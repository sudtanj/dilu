# dilu-ssh: implementation plan

Status: plan, 2026-12-30, for `spec.md`. Nothing was built or run.

## Decisions

| Decision | Chosen | Rejected, and why |
|---|---|---|
| Module | Own module `cmd/dilu-ssh` | Sharing `cmd/dilu-gcp-ssh`'s module moves `go.mod` and changes its Dockerfile stages, tests, workflow and Dependabot paths |
| Shared code | Copy the parts needed (session, keepalive, exit codes, `harden`) and trim them | A shared package: about 200 lines, two callers with different transports and scrubbing, and it adds a `replace` or a module move |
| Userspace mode | Support `ALL_PROXY` SOCKS5 with `golang.org/x/net/proxy` | Requiring TUN forces `--user 0` and `NET_ADMIN` on the job. `x/net` is already in the repo (`image/tailscale`). A hand-written SOCKS client is more code to review |
| Host key | Optional pin; without it, tailnet ranges only | Required pin: the owner has no pin in Bitwarden. Trust on first use: a CI container keeps no state. This is a deliberate simplification: WireGuard authenticates a tailnet peer, and `dilu-ssh` cannot prove the peer in proxy mode (see open risks) |
| Unpinned direct dial | Also require a tailnet local address | Destination range alone would send the password over the default route when the step never joined |
| Auth | `password` only, one attempt | `keyboard-interactive` and keys: not needed for the first host |
| Output scrubbing | Every tool line is a constant; no Go error text is printed | A secret list and replacement: short user names would mangle lines |

## Consumer contract

The first consumer (infrastructure spec 021, an Orange Pi health test) depends on four behaviours. Step 1 is not done until each named test exists and passes.

| Behaviour | Spec | Test |
|---|---|---|
| Stdin is forwarded to the remote command, so `health.sh` can be piped into `bash -s` | AC 2 | `TestStdinReachesRemoteCommand` (a script-sized input and 5 MiB, byte for byte, then EOF) |
| The remote status 0 to 199 is the exit code; the tool's own failures are 200 to 207 | AC 1, 10 | `TestExitStatusPassThrough` (0, 1, 127, 199), `TestExitCodeConstants`, one test per failure class |
| Connect (10 s) and handshake (15 s) are bounded, so a host that is off fails within seconds | AC 12 | `TestConnectTimeout` (203), `TestHandshakeTimeout` (204), `TestDefaultTimeouts` |
| The password is never printed, error messages included | AC 4, 11 | `TestPasswordNeverPrinted` (every failure class and success) |

`DILU_SSH_HOST_KEY` stays an optional pin. Without it, only tailnet addresses are accepted (AC 6, 7).

A remote status of 200 to 255 also passes through, so the caller cannot tell it from a tool code. Keep `health.sh` below 200. The `dilu-ssh: error[CLASS]` line marks a tool failure.

## Files

| File | Change |
|---|---|
| `cmd/dilu-ssh/go.mod`, `go.sum` | New module |
| `cmd/dilu-ssh/main.go` | `harden`, signals, build `app`, call `execute` |
| `cmd/dilu-ssh/config.go` | Flags and environment |
| `cmd/dilu-ssh/connect.go` | Ranges, dial (direct or SOCKS5), `trackedConn`, handshake, host key |
| `cmd/dilu-ssh/session.go` | Exec, stdin, keepalive, exit status |
| `cmd/dilu-ssh/run.go` | `app`, `execute`, `report`, `failEarly`, `catch` |
| `cmd/dilu-ssh/errors.go` | Classes, exit codes 200 to 207, `toolOut`, `signalCause` |
| `cmd/dilu-ssh/*_test.go` | Tests below |
| `Dockerfile` | Stages `sshtest` and `sshbuild`; `COPY --from=sshbuild` |
| `.github/workflows/release.yml` | `gocheck` covers both modules; smoke step for `dilu-ssh` |
| `.github/dependabot.yml` | The `gomod` entry uses `directories: [/cmd/dilu-gcp-ssh, /cmd/dilu-ssh]` |
| `tests/run.sh` | Usage checks inside the image |
| `README.md` | Usage section, image contents, "no client such as `ssh`" line, limits |
| `.specify/memory/constitution.md` | 3.0.0 to 3.1.0: add `dilu-ssh` to principle VIII (both lists) and to Scope |

## Interfaces

```
dilu-ssh --host IP [--port P] --user U --command CMD
env: DILU_SSH_PASSWORD (required), DILU_SSH_HOST_KEY (optional), ALL_PROXY (optional)
exit: 0-199 remote; 200 usage, 201 auth, 202 hostkey, 203 tunnel, 204 ssh, 205 status, 206 lost, 207 internal
```

```go
type config struct {
	host    netip.Addr
	port    uint16
	user    string
	command string
	password string
	hostKey ssh.PublicKey // nil: no pin
	proxy   string        // "127.0.0.1:N" or ""
}
func loadConfig(getenv func(string) string, args []string) (config, error)

type dialer interface { // *net.Dialer satisfies it, and it is also a proxy.Dialer
	Dial(network, addr string) (net.Conn, error)
	DialContext(ctx context.Context, network, addr string) (net.Conn, error)
}
type app struct {
	cfg    config
	dialer dialer
	stdin  io.Reader
	stdout, stderr io.Writer
	sleep     func(context.Context, time.Duration) error
	newTicker func(time.Duration) (<-chan time.Time, func())
	connectTimeout, handshakeTimeout, sessionSetup time.Duration // zero: 10 s, 15 s, 15 s
	abort context.CancelCauseFunc
}
func inTailnet(netip.Addr) bool // 100.64.0.0/10, fd7a:115c:a1e0::/48
func connect(ctx context.Context, a *app) (*trackedConn, error)
func handshake(ctx context.Context, a *app, conn *trackedConn) (*ssh.Client, error)
func execute(ctx context.Context, a *app) int
```

Fixed error details (the only text after `error[CLASS]:`): one constant per failure, naming a flag or variable where that helps, for example `DILU_SSH_PASSWORD is not set`, `no host key is pinned and the host is not a tailnet address`, `the connection does not use the tailnet interface`, `password authentication refused`, `could not connect to the host`.

## Steps

Order: 1, then 2 and 3 in parallel (different files), then 4. One engineer can run them in sequence; 2 and 3 are small. Every brief: work on branch `dilu-ssh`; public repo, so no real IPs (use 100.64.0.1, loopback, documentation ranges), names or secrets; the VM has about 1 GB RAM, so do not run `docker`, `make`, `go` or test suites there. CI on a pushed pull request is the test run.

### Step 1: the module (goal: AC 1 to 12)

Files: `cmd/dilu-ssh/`. Read `cmd/dilu-gcp-ssh/{main,config,session,run,errors}.go`, `source_test.go` and `fakes_ssh_test.go` first and follow their style.

`go.mod`: module `github.com/sudtanj/dilu/cmd/dilu-ssh`, `go 1.26.0`, require `golang.org/x/crypto v0.62.0` and `golang.org/x/net v0.65.0` (crypto v0.62.0 requires at least that), indirect `golang.org/x/sys v0.51.0`. `go.sum`: the `crypto`, `sys` and `term` lines from `cmd/dilu-gcp-ssh/go.sum`, plus these from `sum.golang.org`:

```
golang.org/x/net v0.65.0 h1:NiZK95UyWpPSIeZVsl5H2z+a8qIkbdgqW0FklA2Bpmw=
golang.org/x/net v0.65.0/go.mod h1:ZX1VKpGHFtZWlJzoohc4zR6CQMLvEsAdDFWxAOLWRwQ=
golang.org/x/text v0.45.0/go.mod h1:HyjXI45nxFL2/k49Jgo8aVuS9htpab6JRFtRaNntmaU=
```

Behaviour:
- `config.go`: all four flags reject repeats (copy `commandFlag`); no positional arguments. Validate in this order: flags, `--host` (`netip.ParseAddr`, empty zone), `--port` (decimal 1 to 65535, default 22), `DILU_SSH_PASSWORD`, `DILU_SSH_HOST_KEY`, `ALL_PROXY`. Pin: `ssh.ParseAuthorizedKey` on the trimmed value; reject a parse error, any options, a non-blank rest, or an `*ssh.Certificate`. `ALL_PROXY`: empty, or scheme `socks5`/`socks5h`, a loopback IP host, a port, no user info, no path.
- `connect.go`: with no pin, refuse a host outside the ranges before dialing. Dial `net.JoinHostPort` under a 10 s context, directly or with `proxy.SOCKS5("tcp", cfg.proxy, nil, a.dialer)` and its `DialContext`. With no pin and no proxy, require `inTailnet` of `conn.LocalAddr()`'s IP, else close and return hostkey. `trackedConn` wraps `net.Conn` and sets an `atomic.Bool` on a read error and on `Close`.
- `handshake`: `conn.SetDeadline` for 15 s, `context.AfterFunc(ctx, conn.Close)`, `ssh.NewClientConn`, then clear the deadline. `Auth: ssh.Password` only. With a pin, the callback compares `Marshal()` bytes and `HostKeyAlgorithms` is the pin's type (for `ssh-rsa`: `rsa-sha2-512`, `rsa-sha2-256`). Without a pin the callback returns nil. Classify: pin mismatch or "no common algorithm for host key" is hostkey; "unable to authenticate" is auth; the rest is ssh. No retry.
- `session.go`: `runCommand` from `dilu-gcp-ssh`, with `trackedConn` in place of `tunnelConn`. Keep the stdin error path (close the connection, exit 206).
- `run.go`, `errors.go`: `execute` recovers panics (207), `failEarly` turns a signal before start into 128+N, `toolOut` keeps the fresh-line tracking and drops the secrets list. Prefix `dilu-ssh: `.
- `main.go`: copy `harden` and the signal handling.

Tests (same package, in-process fake SSH server with a password callback, trimmed from `fakes_ssh_test.go`):
- `config_test.go`: tables for every AC 3, 5 and 8 rule, including that no error contains the password, user or host value.
- `connect_test.go`: unpinned non-tailnet host does no dial; unpinned tailnet host with a test dialer that redirects to the fake server and reports a tailnet `LocalAddr` succeeds, with a loopback `LocalAddr` exits 202 and the server receives no byte; pin match; pin mismatch and pin of another key type exit 202 with no password attempt at the server; wrong password exits 201 with exactly one attempt; a fake SOCKS5 server on loopback carries a whole run; closed port exits 203; a dialer that never returns exits 203 within a shortened connect timeout; silent server exits 204 within the shortened handshake timeout.
- `session_test.go`: status 0, 1, 199, 255; above 255 and no status (205); drop mid-run (206); 5 MiB stdin round trip with NUL; stdin read error (206); early remote exit with stdin open; stderr separate; command bytes unchanged; only `exec` requested; setup timeout; keepalive timeout; signals before and after start.
- `secrecy_test.go`: run every failure above plus success with a random marker password, user and host key, and assert the marker password is in no stdout, stderr or error string, and user, host and port are in no tool line. A test asserts `loadConfig` rejects `--password X` and that its error does not echo `X`.
- `source_test.go`: like `dilu-gcp-ssh`'s: ban `os/exec`, `plugin`, `ssh.InsecureIgnoreHostKey`, file writes, `os.Environ`, build tags; environment reads only in `main.go` or through `getenv`, names limited to the three; the Dockerfile has stages ` AS sshtest` and ` AS sshbuild` with no `-tags`.

Acceptance: `gofmt`, `go vet`, `go test` and `go test -race` pass in CI; no `Print` of an `error` value outside tests.

### Step 2: image and CI (goal: AC 13)

Files: `Dockerfile`, `.github/workflows/release.yml`, `.github/dependabot.yml`, `tests/run.sh`.

- Dockerfile: after `gobuild`, add `FROM golang:1.26-alpine3.25@<same digest as gotest> AS sshtest`, a copy of the `gotest` stage for `cmd/dilu-ssh` (include `COPY Dockerfile /src/Dockerfile`), then `FROM sshtest AS sshbuild` with the same `go build` gates writing `/out/dilu-ssh`, and `COPY --from=sshbuild --chmod=0755 /out/dilu-ssh /usr/local/bin/dilu-ssh`. Leave the `gotest` and `gobuild` names alone: a gcp test reads them.
- `gocheck`: keep the job name (checks may require it). Add `govulncheck` and `go test -race` steps with `working-directory: cmd/dilu-ssh`, and list both `go.sum` files in `cache-dependency-path`.
- Smoke job: copy the `dilu-gcp-ssh` usage step for `dilu-ssh` (exit 200, `error[usage]`).
- `tests/run.sh`, after the gcp-ssh block: no arguments exits 200; a full command line without `DILU_SSH_PASSWORD` exits 200, names it and prints neither host nor user; under `dilu-env` with a fake secret the 202 for host `192.0.2.1` passes through and the line holds no marker.

Acceptance: `make lint`, `make test`, `make check-size` green in CI; the build log shows the `sshtest` tests ran.

### Step 3: docs (goal: constitution and README match the image)

Files: `README.md`, `.specify/memory/constitution.md`. Load `feiyi-anti-slop-writing`. README: a section after "Joining your tailnet" with the YAML from the spec, the flags, the exit table, the host key rule and both of its limits (proxy mode, CGNAT runner), how to get a pin (`ssh-keyscan -t ed25519 <host>` from a trusted machine, then drop the host field), and the owner prerequisite: a tailnet grant from `tag:ci` to that host on its SSH port, with any policy `test` that denies it updated. Update line 14's image contents, the "no client such as `ssh`" sentence, the Dependabot and `make image` sentences. Constitution: version 3.1.0, amended date, the two lists in principle VIII and the Scope section.

Acceptance: every flag, variable and exit code in the README matches `spec.md`; `git grep -n "other than .dilu-gcp-ssh"` shows the amended text.

### Step 4: review and release (goal: draft PR green)

The lead opens a draft pull request as soon as step 1 is pushed, because CI runs only on pull requests and `main`. Its base is `tailscale-plan` while PR #8 is open, else `main` after a rebase.

## AC to test

| AC | Test |
|---|---|
| 1 | session: status, command bytes, only exec |
| 2 | session: stdin round trip, stderr, early exit |
| 3 | config tables |
| 4 | secrecy, source rules |
| 5 | config pin table; connect pin match and mismatch |
| 6 | connect: unpinned non-tailnet does no dial |
| 7 | connect: loopback local address gives 202, server receives nothing |
| 8 | config proxy table; connect SOCKS run |
| 9 | connect: one attempt, 201 |
| 10 | exit constants; one test per class; signal tests |
| 11 | secrecy |
| 12 | handshake, setup and keepalive timeouts with shortened values; one test asserts the defaults are 10 s, 15 s, 15 s |
| 13 | CI build, `make check-size`, `tests/run.sh`, smoke step, `gocheck` |

## Test plan for qa

1. CI on the pull request: `gocheck`, `build` (lint, `make test`, size, Trivy).
2. Record the image size before and after. Estimate: 3 to 4 MB more on about 73 MB, under the 100,663,296-byte cap. Not measured.
3. Review the built binary's strings and the README against the spec.
4. After merge, one manual run by the owner against a real host, in proxy mode and in TUN mode, with a read-only command. This repository's CI has no SSH target.

## Failure modes

| Step | What fails | Detection | Behaviour | Test |
|---|---|---|---|---|
| Config | Missing or bad value | validation | 200, names it | config |
| Host check | Non-tailnet host, no pin | range | 202, no network | connect |
| Dial | Not joined, peer offline, ACL denies | dial error or timeout | 203 within 10 s | connect |
| Route check | Dial left by another interface | local address | 202, nothing sent | connect |
| Handshake | Wrong key, wrong password, silent server | callback, error, deadline | 202, 201, 204 | connect |
| Exec | Server refuses or stalls | request reply, timer | 204 or 206 | session |
| Run | Connection drops | `trackedConn` flag, keepalive | 206 | session |
| Stdin | Read error | captured error | close, 206 | session |
| Any | Panic | recover | 207 | session |

## Pre-mortem

| Likely cause of breakage | Prevention |
|---|---|
| The tailnet policy has no grant to the host's SSH port, so every run is 203 | README prerequisite; owner note in rollout |
| `go.sum` or `go.mod` is incomplete and the build fails | Hashes above; `go mod verify`; CI catches it before merge |
| The host allows only keys or `keyboard-interactive` | 201 line; README lists `PasswordAuthentication yes` |
| `OPI_SSH_PASSWORD` not mapped to `DILU_SSH_PASSWORD` | 200 names the variable; README example |
| Bitwarden value has a trailing space or newline (user, port, IP) | IP and port fail with 200 naming the flag; password is sent as is and gives 201 |

## Invariants for property tests

1. For any password and any fault, the password is in no output or error string.
2. The exit code is a remote status the server sent, or 200 to 207, or 128+N.
3. Without a pin, no byte reaches a server unless the host is in the ranges and, without a proxy, so is the local address.
4. With a pin, no password reaches a server with another key.
5. At most one authentication attempt per run.
6. Stdin bytes that the server receives are a prefix of the input, and equal it on a clean 0.

## Edge cases (feiyi-edge-cases)

| Group | Answer |
|---|---|
| Inputs | Applies: empty, repeated and malformed flags (AC 3), pin formats (AC 5), binary stdin and large input (AC 2), any password bytes (spec table). Unicode in command and user passes as bytes |
| State | N/A: no stored state. A rerun repeats the command; the first use is read-only. A dropped run leaves the remote state unknown (206) |
| Time and concurrency | Applies: AC 12 limits; parallel runs share nothing. N/A: clocks, time zones, event order |
| Resources | Applies: streamed stdin and output, no growing buffers; image size gate. N/A: disk, the tool writes no file. Command run time is unbounded by design; the CI step timeout bounds it |
| Permissions and trust | Applies: password from the environment, host key rules, `ALL_PROXY` limited to loopback, remote output untrusted (it can print `::` runner commands, as with `dilu-gcp-ssh`; README) |
| UI | N/A: a CLI. Its error states are AC 10 and 11 |

## Rollout and rollback

1. Merge after PR #8. The push to `main` builds and pushes the image.
2. Owner: add a grant from `tag:ci` to the Orange Pi on its SSH port; adjust any policy test that denies `tag:ci` SSH, which the current README recommends.
3. Optional: store the host key in Bitwarden and pass it as `DILU_SSH_HOST_KEY`.
4. The consumer workflow pins the new digest and runs the health script, read-only.

Rollback: pin the previous digest in the consumer. Remove the grant. No data or state to migrate.

## Open risks

- Proxy mode, no pin: `tailscaled` can dial a `100.64.0.0/10` address that is no peer over the runner's own network (from memory of its dialer, not verified in source). A removed device or a wrong IP would then receive the password from whoever answers. A pin closes this.
- A network that uses `100.64.0.0/10` passes the route check without a join.
- The password of a host account is in CI. A read-only script does not limit what the account can do; use a dedicated unprivileged account on the host.
- The image size estimate and `go.mod`/`go.sum` contents are unbuilt.

## Devops assessment

Pending.

## Security assessment

Pending.
