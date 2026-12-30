# dilu-ssh: implementation plan

Status: plan, 2026-12-30, for `spec.md`, with the devops and security assessments folded in. Nothing was built or run.

## Decisions

| Decision | Chosen | Rejected, and why |
|---|---|---|
| Module | Own module `cmd/dilu-ssh` | Sharing `cmd/dilu-gcp-ssh`'s module moves `go.mod` and changes its Dockerfile stages, tests, workflow and Dependabot paths |
| Shared code | Copy the parts needed (session, keepalive, exit codes, `harden`) and trim them | A shared package: about 200 lines, two callers with different transports and scrubbing, and it adds a `replace` or a module move |
| Userspace mode | Support `ALL_PROXY` SOCKS5 with `golang.org/x/net/proxy` | Requiring TUN forces `--user 0` and `NET_ADMIN` on the job. `x/net` is already in the repo (`image/tailscale`). A hand-written SOCKS client is more code to review |
| Host key | Required pin, no other mode (lead decision) | Tailnet ranges without a pin: in proxy mode `tailscaled` dials a non-peer address outside the tunnel. Trust on first use: a CI container keeps no state |
| Password input | `DILU_SSH_PASSWORD`, assigned by the step from a Bitwarden key | `--password-env NAME`: a step can already remap with a bash assignment, so a flag adds surface |
| Auth | `password` only, one attempt | `keyboard-interactive` and keys: not needed for the first host |
| Output scrubbing | Every tool line is a constant; no Go error or server text is printed | A secret list and replacement: short user names would mangle lines |

## Consumer contract

The first consumer pipes a read-only health script to a tailnet host. Step 1 is not done until each named test exists and passes.

| Behaviour | Spec | Test |
|---|---|---|
| Stdin is forwarded to the remote command, so a script can be piped into `bash -s` | AC 2 | `TestStdinReachesRemoteCommand` (a script-sized input and 5 MiB, byte for byte, then EOF) |
| A remote status of 0 to 199 is the exit code; 200 to 207 are the tool's own | AC 1, 9 | `TestExitStatusPassThrough` (0, 1, 127, 199), `TestRemoteHighStatusIs205` (200, 207, 255), `TestExitCodeConstants` |
| Connect (10 s) and handshake (15 s) are bounded, so a host that is off fails within seconds | AC 11 | `TestConnectTimeout` (203), `TestHandshakeTimeout` (204), `TestDefaultTimeouts` |
| The password is never printed, error messages included | AC 4, 10 | `TestPasswordNeverPrinted` (every failure class and success) |
| No connection without a valid pin, and no password to another key | AC 5, 6 | `TestPinRequired`, `TestPinMismatchSendsNoPassword` |

The env names, pin format and result rules are in `spec.md`.

## Files

| File | Change |
|---|---|
| `cmd/dilu-ssh/go.mod`, `go.sum` | New module |
| `cmd/dilu-ssh/main.go` | `harden`, signals, build `app`, call `execute` |
| `cmd/dilu-ssh/config.go` | Flags and environment |
| `cmd/dilu-ssh/connect.go` | Dial (direct or SOCKS5), `trackedConn`, handshake, host key |
| `cmd/dilu-ssh/session.go` | Exec, stdin, keepalive, exit status |
| `cmd/dilu-ssh/run.go` | `app`, `execute`, `report`, `failEarly`, `catch` |
| `cmd/dilu-ssh/errors.go` | Classes, exit codes 200 to 207, `toolOut`, `signalCause` |
| `cmd/dilu-ssh/*_test.go` | Tests below |
| `Dockerfile` | Shared `gobase` stage, stages `sshtest` and `sshbuild`, `COPY --from=sshbuild` |
| `.github/workflows/release.yml` | `gocheck` covers both modules; smoke step for `dilu-ssh` |
| `.github/dependabot.yml` | The `gomod` entry uses `directories: [/cmd/dilu-gcp-ssh, /cmd/dilu-ssh]` |
| `tests/run.sh` | Usage checks inside the image |
| `tests/check-tailscale.sh` | `dilu-ssh` through the real SOCKS5 port |
| `README.md` | Usage section and the edits in step 3 |
| `.specify/memory/constitution.md` | 3.0.0 to 3.1.0: add `dilu-ssh` to principle VIII (both lists) and to Scope |

## Interfaces

```
dilu-ssh --host IP [--port P] --user U --command CMD
env: DILU_SSH_PASSWORD (required), DILU_SSH_HOST_KEY (required), ALL_PROXY (optional)
exit: 0-199 remote; 200 usage, 201 auth, 202 hostkey, 203 tunnel, 204 ssh, 205 status, 206 lost, 207 internal
```

```go
type config struct {
	host     netip.Addr
	port     uint16
	user     string
	command  string
	password string
	hostKey  ssh.PublicKey // never nil after loadConfig
	proxy    string        // "127.0.0.1:N" or ""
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
func connect(ctx context.Context, a *app) (*trackedConn, error)
func handshake(ctx context.Context, a *app, conn *trackedConn) (*ssh.Client, error)
func execute(ctx context.Context, a *app) int
```

Error details, the only text after `error[CLASS]:`, are one constant per failure and name a flag or variable where that helps, for example `DILU_SSH_PASSWORD is not set`, `DILU_SSH_HOST_KEY is not one public key line`, `the server host key does not match the pin`, `password authentication refused`, `could not connect to the host`.

## Steps

Order: 1, then 2 and 3 in parallel (different files), then 4 and 5. Every brief: work on branch `dilu-ssh`; public repo, so no real IPs (use loopback and documentation ranges), host names or secrets, and `HOST_SSH_*` placeholders for Bitwarden keys; the VM has about 1 GB RAM, so do not run `docker`, `make`, `go` or test suites there (`bash -n` is fine). CI on the draft pull request is the test run.

### Step 1: the module (goal: AC 1 to 11)

Files: `cmd/dilu-ssh/`. Read `cmd/dilu-gcp-ssh/{main,config,session,run,errors}.go`, `source_test.go` and `fakes_ssh_test.go` first and follow their style.

`go.mod`: module `github.com/sudtanj/dilu/cmd/dilu-ssh`, `go 1.26.0`, require `golang.org/x/crypto v0.62.0` and `golang.org/x/net v0.65.0` (crypto v0.62.0 requires at least that), indirect `golang.org/x/sys v0.51.0`. `go.sum`: the `crypto`, `sys` and `term` lines from `cmd/dilu-gcp-ssh/go.sum`, plus these from `sum.golang.org`:

```
golang.org/x/net v0.65.0 h1:NiZK95UyWpPSIeZVsl5H2z+a8qIkbdgqW0FklA2Bpmw=
golang.org/x/net v0.65.0/go.mod h1:ZX1VKpGHFtZWlJzoohc4zR6CQMLvEsAdDFWxAOLWRwQ=
golang.org/x/text v0.45.0/go.mod h1:HyjXI45nxFL2/k49Jgo8aVuS9htpab6JRFtRaNntmaU=
```

Behaviour:
- `config.go`: all four flags reject repeats (copy `commandFlag`); no positional arguments; `fs.SetOutput(io.Discard)` and never print the parse error. Validate in this order: flags, `--host` (`netip.ParseAddr`, empty zone), `--port` (decimal 1 to 65535, default 22), `DILU_SSH_PASSWORD`, `DILU_SSH_HOST_KEY`, `ALL_PROXY`.
- Pin: required. Trim, then reject empty or any remaining `\n` or `\r` before parsing (`ssh.ParseAuthorizedKey` skips bad lines, so a bad first line would otherwise pass). Then reject a parse error, any options or an `*ssh.Certificate`.
- `ALL_PROXY`: empty, or scheme `socks5`/`socks5h`, a loopback IP host, a port, no user info, no path.
- `connect.go`: dial `net.JoinHostPort` under a 10 s context, directly or with `proxy.SOCKS5("tcp", cfg.proxy, nil, a.dialer)` and its `DialContext`. `trackedConn` wraps `net.Conn` and sets an `atomic.Bool` on a read error and on `Close`.
- `handshake`: `conn.SetDeadline` for 15 s, `context.AfterFunc(ctx, conn.Close)`, `ssh.NewClientConn`, then clear the deadline. `Auth: ssh.Password` only. The host key callback compares `Marshal()` bytes and `HostKeyAlgorithms` is the pin's type (for `ssh-rsa`: `rsa-sha2-512`, `rsa-sha2-256`). Set no `BannerCallback`. Classify: pin mismatch or "no common algorithm for host key" is hostkey; "unable to authenticate" is auth; the rest is ssh. No retry.
- `session.go`: `runCommand` from `dilu-gcp-ssh`, with `trackedConn` in place of `tunnelConn`. Keep the stdin error path (close the connection, exit 206) but print a constant instead of `err.Error()`. A remote status of 200 to 255 prints `remote exit N` and then returns a status error (205). Never call `ExitError.Msg()`.
- `run.go`, `errors.go`: `execute` recovers panics (207), `failEarly` turns a signal before start into 128+N, `toolOut` keeps the fresh-line tracking and drops the secrets list. Prefix `dilu-ssh: `.
- `main.go`: copy `harden` and the signal handling.

Tests (same package, in-process fake SSH server with a password callback, trimmed from `fakes_ssh_test.go`):
- `config_test.go`: tables for every AC 3, 5 and 7 rule, including that no error contains an argument, the password, user or host value. `TestPinRequired` covers unset, empty, blank, two lines, a bad first line before a good key, a `known_hosts` line, a certificate and garbage; each exits 200 with a dialer that fails the test if called.
- `connect_test.go`: pin match; `TestPinMismatchSendsNoPassword` (another key, and a key of another type: 202, no password attempt at the server); wrong password exits 201 with exactly one attempt; a fake SOCKS5 server on loopback carries a whole run; closed port exits 203; a dialer that never returns exits 203 within a shortened connect timeout; a silent server exits 204 within a shortened handshake timeout; a server banner is printed nowhere.
- `session_test.go`: status 0, 1, 127, 199; 200, 207, 255, above 255 and no status (205); exit message never printed; drop mid-run (206); 5 MiB stdin round trip with NUL; stdin read error (206); early remote exit with stdin open; stderr separate; command bytes unchanged; only `exec` requested; setup timeout; keepalive timeout; signals before and after start.
- `secrecy_test.go`: `TestPasswordNeverPrinted` runs every failure above plus success with a random marker password, user and host key, and asserts the marker password is in no stdout, stderr or error string, and user, host and port are in no tool line. A test asserts `loadConfig` rejects `--password X` and that its error does not echo `X`.
- `source_test.go`: like `dilu-gcp-ssh`'s: ban `os/exec`, `plugin`, `ssh.InsecureIgnoreHostKey`, `BannerCallback`, `.Msg()`, file writes, `os.Environ` and build tags; environment reads only in `main.go` or through `getenv`, names limited to the three; the Dockerfile has stages ` AS sshtest` and ` AS sshbuild` with no `-tags`.

Acceptance: `gofmt`, `go vet`, `go test` and `go test -race` pass in CI; no `Print` of an `error` value outside tests.

### Step 2: image and CI (goal: AC 12)

Files: `Dockerfile`, `.github/workflows/release.yml`, `.github/dependabot.yml`, `tests/run.sh`, `tests/check-tailscale.sh`.

- Dockerfile: add one `FROM golang:1.26-alpine3.25@<the current gotest digest> AS gobase` stage holding the shared `ENV`. `gotest` becomes `FROM gobase AS gotest`. Add `FROM gobase AS sshtest` for `cmd/dilu-ssh` (include `COPY Dockerfile /src/Dockerfile`), `FROM sshtest AS sshbuild` with the same `go build` gates writing `/out/dilu-ssh`, and `COPY --from=sshbuild --chmod=0755 /out/dilu-ssh /usr/local/bin/dilu-ssh`. Keep the names `gotest` and `gobuild`: a gcp test reads them.
- `gocheck`: keep the job name (checks may require it). Add `govulncheck` and `go test -race` steps with `working-directory: cmd/dilu-ssh`, and list both `go.sum` files in `cache-dependency-path`.
- Smoke job: copy the `dilu-gcp-ssh` usage step for `dilu-ssh` (exit 200, `error[usage]`).
- `tests/run.sh`, after the gcp-ssh block: no arguments exits 200; a full command line without `DILU_SSH_PASSWORD` exits 200 and names it; with a password and no `DILU_SSH_HOST_KEY` exits 200 and names that. Neither line holds the host or user. One case under `dilu-env` shows the 200 passes through.
- `tests/check-tailscale.sh`, userspace mode, next to the curl proxy loop: run `dilu-ssh --host 127.0.0.1 --port "$port" --user dummy --command true </dev/null` with `ALL_PROXY=socks5://127.0.0.1:$port`, `DILU_SSH_PASSWORD=dummy` and the throwaway pin `ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI` followed by 43 `A` characters. Expect exit 204. 203 means the SOCKS path is broken. Dialing the daemon's own loopback listener through its proxy is unverified; if it gives 203 while the curl cases pass, target a public address on port 443.

Acceptance: `bash -n` on the two shell files; `make lint`, `make test`, `make check-tailscale` and `make check-size` green in CI; the build log shows the `sshtest` tests ran.

### Step 3: docs (goal: constitution and README match the image)

Files: `README.md`, `.specify/memory/constitution.md`. Load `feiyi-anti-slop-writing`. Write "a tailnet host" and `HOST_SSH_*` placeholders.

README section after "Joining your tailnet":
- The YAML from the spec with the pin in it, the flags, variables, exit table and result contract. How to get the pin: `cat /etc/ssh/ssh_host_ed25519_key.pub` on the host's console or a trusted session, stored as one line.
- A public repository must have Loki shipping on. Before the real script, the owner runs a harmless command (`--command true </dev/null`) and confirms the `dilu-env: output goes to Grafana Loki only` line.
- Consumer workflows run from `main` only, under an environment with a `main` branch policy; they never use `pull_request_target` or a `workflow_run` that runs pull request code, and they take scripts from the trusted ref.
- `</dev/null` when the command reads nothing, `timeout-minutes` on the job, the `if: always()` cleanup step, and scripts wrapped in `main() { ...; }; main`.
- How to tell a remote status from a `dilu-env` code (spec, result contract).
- Owner notes: keep the `HOST_*` secrets in a Bitwarden project that only the tailnet machine account reads; use a dedicated unprivileged account on the host and remove default passwords; grant `tag:ci` one host and one port; `tag:ci` is shared, so every job that joins with this OAuth client gets that grant.

Other README edits:
- Line 14 (image contents) and the "no client such as `ssh`" sentence.
- Lines 360-361: the advice to deny `tag:ci` SSH in policy `tests` must except the granted host and port.
- Lines 414-416 (golang images and Go modules under Dependabot) and 450-452 (`make image` Go checks): name both modules.

Constitution: version 3.1.0, amended date, the two lists in principle VIII and the Scope section.

Acceptance: every flag, variable and exit code in the README matches `spec.md`.

### Step 4: draft PR and rebase

The lead opens a draft pull request as soon as step 1 is pushed, because CI runs only on pull requests and `main`. Its base is `tailscale-plan` while PR #8 is open.

After #8 merges (preconditions: #8's owner gate is met and its `main` run is green):

```
git fetch origin && git rebase --onto origin/main 9fc5265 dilu-ssh
```

Then retarget the PR to `main`. Updating the pushed branch needs `git push --force-with-lease`, which the lead approves at that point.

### Step 5: release

1. Before merging, record the digest of the post-#8 `main` image. This is the rollback floor.
2. Merge. Wait for the `main` run, including `smoke` and `tailnet-smoke`, to pass.
3. Tag the merge commit with the next `vX.Y.Z` (no git tag existed on 2026-12-30) so the `tag` job publishes a version.
4. Give the consumer the new digest.

## AC to test

| AC | Test |
|---|---|
| 1 | session: status, command bytes, only exec, `TestRemoteHighStatusIs205` |
| 2 | session: stdin round trip, stderr, early exit |
| 3 | config tables |
| 4 | secrecy, source rules |
| 5 | `TestPinRequired` |
| 6 | connect: pin match, `TestPinMismatchSendsNoPassword` |
| 7 | config proxy table; connect SOCKS run |
| 8 | connect: one attempt, 201 |
| 9 | exit constants; one test per class; signal tests |
| 10 | secrecy; banner, exit message, flag parse errors |
| 11 | connect, handshake, setup and keepalive timeouts with shortened values; `TestDefaultTimeouts` asserts 10 s, 15 s, 15 s |
| 12 | CI build, `make check-size`, `make check-tailscale`, `tests/run.sh`, smoke step, `gocheck` |

## Test plan for qa

1. CI on the pull request: `gocheck` and `build` (lint, `make test`, `make check-tailscale`, size, Trivy).
2. Record the image size before and after. Estimate: 3 to 4 MB more on about 73 MB, under the 100,663,296-byte cap. Not measured.
3. Review the built binary's strings and the README against the spec.
4. After merge, one manual run by the owner against a real host, in proxy mode and in TUN mode, with a read-only command. This repository's CI has no SSH target.

## Failure modes

| Step | What fails | Detection | Behaviour | Test |
|---|---|---|---|---|
| Config | Missing or bad value, no pin | validation | 200, names it, no dial | config |
| Dial | Not joined, peer offline, ACL denies | dial error or timeout | 203 within 10 s | connect |
| SOCKS | Real `tailscaled` port refuses the client | `check-tailscale.sh` | 203 | step 2 case |
| Handshake | Wrong key, wrong password, silent server | callback, error, deadline | 202, 201, 204 | connect |
| Exec | Server refuses or stalls | request reply, timer | 204 or 206 | session |
| Run | Connection drops | `trackedConn` flag, keepalive | 206 | session |
| Stdin | Read error | captured error | close, 206 | session |
| Status | Remote 200 to 255 | range check | 205 | session |
| Any | Panic | recover | 207 | session |

## Pre-mortem

| Likely cause of breakage | Prevention |
|---|---|
| The tailnet policy has no grant to the host's SSH port, so every run is 203 | README prerequisite; rollout step |
| The pin is missing, stale or has two lines | 200 or 202 names the cause; README says how to get it |
| `go.sum` or `go.mod` is incomplete and the build fails | Hashes above; `go mod verify`; CI catches it before merge |
| The host allows only keys or `keyboard-interactive` | 201 line; README lists `PasswordAuthentication yes` |
| The step does not map the Bitwarden keys to `DILU_SSH_*` | 200 names the variable; README example |

## Invariants for property tests

1. For any password and any fault, the password is in no output or error string.
2. The exit code is a remote status of 0 to 199 that the server sent, or 200 to 207, or 128+N.
3. Nothing is dialed without a valid pin.
4. No password reaches a server with another host key.
5. At most one authentication attempt per run.
6. Stdin bytes that the server receives are a prefix of the input, and equal it on a clean 0.

## Edge cases (feiyi-edge-cases)

| Group | Answer |
|---|---|
| Inputs | Applies: empty, repeated and malformed flags (AC 3), pin formats (AC 5, 6), binary stdin and large input (AC 2), any password bytes (spec table). Unicode in command and user passes as bytes |
| State | N/A: no stored state. A rerun repeats the command; the first use is read-only. A dropped run leaves the remote state unknown (206) |
| Time and concurrency | Applies: AC 11 limits; parallel runs share nothing. N/A: clocks, time zones, event order |
| Resources | Applies: streamed stdin and output, no growing buffers; image size gate. N/A: disk, the tool writes no file. Command run time is unbounded by design; the CI step timeout bounds it |
| Permissions and trust | Applies: password from the environment, required pin, `ALL_PROXY` limited to loopback, remote output untrusted (it can print `::` runner commands, as with `dilu-gcp-ssh`; README) |
| UI | N/A: a CLI. Its error states are AC 9 and 10 |

## Rollout and rollback

1. PR #8 merges and its `main` run is green; rebase (step 4).
2. Owner: grant `tag:ci` the one host and SSH port; adjust any policy test that denies it. Create the unprivileged host account. Store `HOST_SSH_USER`, `HOST_SSH_PASSWORD`, `HOST_SSH_HOST_KEY`, `HOST_TAILSCALE_IP` and optionally `HOST_SSH_PORT` in a Bitwarden project only the tailnet machine account reads.
3. Release (step 5).
4. The consumer pins the new digest, runs a harmless command, confirms the Loki-only line, then enables the health script.

Rollback:
1. Disable the consumer step first: older images have no `dilu-ssh`.
2. Never pin below the rollback floor while a step sets `DILU_TAILNET`: an image without the join exports the OAuth secret to the command and joins nothing.
3. If the image itself is bad, revert the merge commit and release again.

No data or state to migrate.

## Open risks

- The password of a host account is in CI. A read-only script does not limit what the account can do.
- `tag:ci` is shared by every job that joins with this client, so each of them can reach the granted port.
- Dialing a loopback listener through `tailscaled`'s own SOCKS5 port is unverified (step 2).
- The image size estimate and `go.mod`/`go.sum` are unbuilt.

## Assessments

The lead handed both to this plan. The `tailscaled` source lines were verified by the security assessment, not here.

### Security

| Finding | Resolution |
|---|---|
| B1, B2 (blockers): without a pin the password can leave the tunnel. `tailscaled` v1.106.7's userspace SOCKS5 dials non-peer addresses through `SystemDial` (`cmd/tailscaled/proxy.go:98-101`, `net/tsdial/tsdial.go:645-675`) | Pin required always (AC 5, 6). Tailnet-only mode and local-address check removed. Proxy mode stays |
| Remote statuses 200 to 255 look like tool failures | Mapped to 205, `remote exit N` kept (AC 1) |
| Errors can echo input or server text | Constant details only, no `BannerCallback`, no `ExitError.Msg()`, flag output discarded, stdin error made constant (AC 10, step 1) |
| A multi-line pin with a bad first line could parse | Any newline after trimming is rejected and tested (step 1) |
| Consumer workflow and logging safety | README: pin in the example, Loki shipping required on public repos and confirmed first, `main`-only environment, no `pull_request_target` or `workflow_run` on PR code, trusted ref, `</dev/null`, `timeout-minutes`, `main` wrapper (step 3) |
| Secret and host scope | Owner notes: separate Bitwarden project, unprivileged account without default passwords, one host and port, update the README policy test (step 3, rollout) |

### Devops

| Finding | Resolution |
|---|---|
| B1: rollback could leak the OAuth secret or break the consumer | Rollback floor recorded before merge; disable the consumer first; never below the floor with `DILU_TAILNET`; revert if the image is bad |
| S1: the branch sits on unmerged PR #8 | `git rebase --onto origin/main 9fc5265 dilu-ssh` after #8's owner gate and green `main` run (step 4) |
| S2: nothing exercises the real SOCKS5 server | Case in `tests/check-tailscale.sh`, 204 expected (step 2); loopback dialing unverified |
| S3: no monitoring contract | "Result contract for monitoring" in `spec.md`; consumer sets `timeout-minutes` and the `if: always()` cleanup |
| S5: `tag:ci` is shared | Stated in owner notes and open risks |
| S6: dilu docs named a particular host and its keys | "A tailnet host" and `HOST_SSH_*`; history not rewritten |
| N1: duplicated golang `FROM` | Shared `gobase` stage (step 2) |
| N2: `dilu-env` does not load `DILU_*` keys from Bitwarden | Checked `bin/dilu-env`: the filter applies only while loading secrets, so the step assigns `DILU_SSH_PASSWORD` and `DILU_SSH_HOST_KEY` in bash. Documented; `--password-env` rejected |
| N4: README lines 414-416 and 450-452 | Step 3 |
| N5: no release step | Step 5 |
| N6: remote statuses and `dilu-env` codes overlap | Result contract: `remote exit N` marks a remote status; health scripts use 0 to 63 |
