# Plan: join the tailnet for one dilu-env step

Status: 2026-12-30, with the devops and security assessments and the critic review folded in. Nothing was built or run. Spec: `docs/plans/tailscale/spec.md` (AC numbers below are its). There is no design.md; the change has no UI.

Changed by owner decision on 2026-12-31: dilu's CI does not join a tailnet, and the real join is verified in the consuming infrastructure repo. The `tailnet-smoke` job, the `tag` job's `main`-run check (`check-main-run.sh`, its test and fake `gh`), the dilu `tailnet` environment and AC 21 and AC 28 are removed. Where the text below mentions them, it records the earlier design.

Do not build this on the planning VM: no `docker`, `make`, `go build` or test runs there. Builds and tests run in GitHub Actions on a draft pull request.

## Architecture decision

`dilu-env` run mode starts one watchdog subshell that owns the Tailscale daemon: it starts a private `tailscaled`, runs `tailscale up` with the OAuth secret through a pipe, reports the result, and on end of file of its control pipe logs out and stops the daemon. `dilu-env` runs the command, then closes that pipe and waits. `tailscaled` and the CLI are one Go binary (`ts_include_cli`, `tailscale` is a symlink to `tailscaled`), built in its own Dockerfile stage from a wrapper module (`image/tailscale/go.mod` requiring `tailscale.com v1.106.7`) with every unused feature omitted.

The join runs in run mode, after secrets are loaded and masks are built, and before the output maskers start, so the daemon never holds a masker pipe. In a joined step the command runs as a background job in its own process group so that `dilu-env` can trap signals, forward them and clean up. Steps that do not join keep today's code path.

The key is the existing `TAILSCALE_OAUTH_CLIENT_SECRET` (the OAuth client gains `tag:ci`), read by a CI machine account, whose token is the secret `TAILNET_BWS_ACCESS_TOKEN` of a GitHub environment named `tailnet`, limited to `main`.

TUN is the documented default for a consumer that reaches raw tailnet IPs, since tools that ignore proxy variables work under it. Userspace proxy mode is the fallback. The image picks the mode by detection, as before.

Rejected:

| Alternative | Reason |
|---|---|
| Userspace mode only (security recommendation) | Rejected by the lead: the owner wants transparent access to tailnet IPs. Compensated by the separate-job guard (step 6). |
| Official `tailscale`/`tailscaled` release tarball | Two binaries with every feature; expected far above the cap, and not measured (spec). |
| `tsnet` inside a new or existing Go program | A second proxy implementation to own, and no TUN mode. |
| Building the GitHub source tarball with a pinned SHA-256 | One unsigned, generated archive; Trivy would likely record the version as `(devel)` and Dependabot cannot see the pin. |
| `build_dist.sh --box --extra-small` as is | Omits `outboundproxy`, `netstack` and `oauthkey`, all of which this needs. |
| `TS_AUTHKEY` | It does not appear in the CLI or daemon code of this version. |
| The key on a repository secret's machine account | Any same-repo pull request or branch could use it. |
| Daemon owned by `dilu-env` with a second watchdog copy of logout and kill | Two implementations of leave and a pid protocol between them. |
| Live join on `v*` tags | Needs a `v*` environment policy whose only control is a tag ruleset. The `tag` job reads the `main` run instead. |
| Joining in the outer (pre-`exec`) pass | That process is replaced by `exec` and could not clean up. |
| `timeout`-based limits, `wait -n` with sleepers | No coreutils. A poll loop with `read -t` on a pipe (as `bin/tail` does) is enough. |

### Facts read from the v1.106.7 source (not run)

- `go.mod` needs Go 1.27.4 or newer. The repo's golang stage is 1.26, so Tailscale gets its own stage: `golang:1.27.5-alpine3.25@sha256:8a75a689dd0c842764e6df05ff6d8a06fd2c2824f3668352f747bef28e6b39fa` (digest matches Docker Hub).
- Upstream `go.mod` has about 550 require lines, so do not `go mod download` everything.
- `--auth-key=file:PATH` reads the file and trims whitespace; the value then goes through OAuth resolution if it starts with `tskey-client-` and `oauthkey` is built in. It needs `--advertise-tags`. AC 18 proves it on the real binary.
- `--netfilter-mode` is a flag of `tailscale up`, not of `tailscaled`.
- `--socks5-server` and `--outbound-http-proxy-listen` on the same address share one port. A failed bind is fatal to the daemon. The daemon binds the proxy before it answers LocalAPI requests, so a successful `up` proves its own proxy is listening.
- The LocalAPI socket is created before the proxy bind, so socket presence alone does not prove the port was free. The socket is mode 0666.
- `shouldRunCLI` is true when `argv[0]` has base name `tailscale`, so a symlink works.

### Build tags

`go run tailscale.com/cmd/featuretags --min --add=cli,netstack,outboundproxy,oauthkey,osrouter,nattraversal,ipnbus,unixsocketidentity`

`netstack` and `outboundproxy` give userspace mode and the proxies, `oauthkey` the OAuth secret, `osrouter` TUN routes, `nattraversal` (pulls `udptransport`) direct connections, `ipnbus` normal `up` behaviour, `unixsocketidentity` keeps LocalAPI writes limited to root and the daemon's user. `logtail` is omitted, so log upload is compiled out as well as switched off.

## Contracts

### Secret and variables

| Name | Where | Contract |
|---|---|---|
| `TAILSCALE_OAUTH_CLIENT_SECRET` | the Bitwarden project VM setup already uses | Joins only with `DILU_TAILNET=1`; without it an ordinary exported key. Never exported to the command, `tailscale`, `tailscaled` or curl. With the opt-in, a job variable of this name is unset before `bws` runs. |
| `DILU_TAILNET` | step environment | `1` asks for the join; unset or empty does not; any other value exits 64 before `bws`. Unset before the command. With `1` and no loaded key, exit 65. Dump mode learns it from a `+tailnet` word in its argument. |
| `TAILNET_BWS_ACCESS_TOKEN` | secret of GitHub environment `tailnet` | Token of the dedicated machine account. Never a repository secret. Joined steps map it to the `BWS_ACCESS_TOKEN` env var; a missing environment secret then cannot fall back to the repository token by name. |
| `ts_key` | dump mode to outer mode | Dump mode prints `ts_key=<quoted value>` (not exported) when the secret exists and is wanted (list empty, or listed with or without `?`). |
| fd 9 and `DILU_TS=1` | outer to run mode | Same pattern as the Loki handoff on fd 8. Outer mode unsets a job's `DILU_TS`. `DILU_TS=1` with an unreadable or empty fd 9 exits 70 before the command. |

Every new internal variable is initialised before use: a job can export lower-case names (AC 16). No new environment variable is read to configure anything. The command subshell unsets `ts_key` and every other variable that holds a secret (`masks`, `line`, `v`, `loki_*` and any new one).

### Paths, processes, argv

- `/usr/local/libexec/dilu/tailscaled` (binary), `/usr/local/libexec/dilu/tailscale` (symlink to it). Always invoked by absolute path through `exec -c`.
- Socket: `/tmp/dilu-ts-$$-$SRANDOM.sock`.
- Daemon: `tailscaled --state=mem: --no-logs-no-support --socket=S` plus `--tun=userspace-networking --socks5-server=127.0.0.1:P --outbound-http-proxy-listen=127.0.0.1:P` in proxy mode. TUN mode adds nothing (default device `tailscale0`).
- `P`: `10000 + SRANDOM % 20000`, up to 5 distinct tries.
- Up: `tailscale --socket=S up --auth-key=file:/dev/fd/N --advertise-tags=tag:ci --hostname=ci-<id> --accept-routes=false --accept-dns=false --shields-up`, plus `--netfilter-mode=off` in TUN mode.
- Fd N carries `<secret>?ephemeral=true&preauthorized=true`, written by the `printf` builtin in a process substitution. Never a here-string. Each attempt opens a new one.
- `<id>`: `GITHUB_RUN_ID`, else `CI_PIPELINE_ID`, else `local`; anything that is not 1 to 20 digits becomes `local`.
- Logout: `tailscale --socket=S logout`.

### Console lines (stderr, all of them)

- `dilu-env: tailnet joined (tun)` / `dilu-env: tailnet joined (proxy)`
- `dilu-env: tailnet join failed: daemon did not start` / `timeout` / `tailscale up exit N`
- `dilu-env: warning: the job's proxy variables are replaced for this command`
- `dilu-env: warning: tailnet logout failed`
- `dilu-env: TAILSCALE_OAUTH_CLIENT_SECRET is invalid` (exit 65)
- `dilu-env: tailnet handoff failed` (exit 70)

With Loki shipping on, the joined, failed and warning lines also go to the `job="dilu"` stream. They hold no names and no values.

### Exit codes

65 invalid secret; 69 join failed (no command run); 70 handoff; 128+N when `dilu-env` got signal N, even if the command then exited 0; otherwise today's rules (command status, else 69 on a shipping failure). A logout failure changes nothing.

## Run-mode lifecycle

Order inside `--dilu-run`, only when `DILU_TS=1`:

1. Read the key from fd 9, close it, unset `DILU_TS`. Add the key to `masks`. The `::add-mask::` loop skips it.
2. Choose the mode: TUN when `[[ -e /dev/net/tun ]]`, `(: <>/dev/net/tun) 2>/dev/null` succeeds, and bit 12 of `CapEff` in `/proc/self/status` is set. Else userspace.
3. Set traps: `INT`, `TERM`, `HUP` record the signal name; `PIPE` is `:` (not ignored, so children reset it); `EXIT` calls `ts_leave`, which is idempotent.
4. Start the watchdog with two pipes: a control pipe whose write end `{wd}` only `dilu-env` holds, and a status pipe back. It ignores `INT TERM HUP PIPE`, unsets every secret but the key (and the key after the join), and keeps the console as stderr for its one warning. Every other child closes `{wd}`: daemon, `up`, logout, maskers, command. The bash construct for the two pipes (a `coproc` or two process substitutions) is prototyped first in step 2.
5. In the watchdog: deadline = now (`EPOCHREALTIME`) + 60 s, covering every port try. Start the daemon under `set -m` (own process group, so a runner signal cannot stop it before logout), stdin, stdout and stderr on `/dev/null`, then `set +m`. Poll every 0.1 to 0.2 s until the socket path exists, the daemon died, the control pipe closed or the deadline passed.
6. In the watchdog: run `up` the same way (own group, output discarded), each try with a new key pipe, polled against the deadline and the control pipe. If `up` failed, give the daemon up to 0.5 s to exit. Daemon dead means `daemon did not start`; in userspace mode retry with the next port, up to 5. Daemon alive means `tailscale up exit N`, no retry. TUN mode never falls back.
7. The watchdog writes one status line: `joined <port>`, `failed daemon`, `failed timeout` or `failed up <N>`.
8. `dilu-env` reads that line in a loop that signals can interrupt, with a 65 s backstop. End of file without a line counts as `daemon did not start`.
9. Failure or signal: print the one line, `ts_leave`, push the line to Loki when shipping is on (skipped after a signal), exit 69 (128+N for a signal).
10. Success: print `tailnet joined`, then start both maskers as process substitutions (each ignores `INT TERM HUP`), then run the command as `( ... "$@" ) <&0 >&out 2>&err &` under `set -m`, `set +m`. The subshell drops credentials as today, restores the core limit, sets the proxy variables in userspace mode, unsets the secret-bearing variables and closes the masker, watchdog and handoff fds.
11. Wait for the command. On a signal: `kill -SIG` to the command's process group, wait up to 2 s, then `kill -KILL` the group.
12. `ts_leave`: close `{wd}` and read the status pipe to end of file, at most 15 s. The watchdog, on end of file of the control pipe: if the join had succeeded, or `up` was started and the daemon is still alive (join failure, timeout, signal during the join), run `logout` in its own group, cap 10 s; on failure or expiry of a joined step, print the warning and send it back on the status pipe (for Loki). Then `TERM` the daemon, wait up to 2 s, `KILL`, `wait`, exit. No logout warning after a join failure. This one path covers normal exit, signals and `SIGKILL` of `dilu-env`.
13. Close the masker fds and wait for both maskers (after a signal, at most 1 s). Then the existing status, Loki and exit logic; the join lines ship with the final `dilu` push, stamped when they happened.

Worst case after a signal is 2 + 10 + 2 = 14 s (AC 10, 11).

Userspace proxy variables, command only: `ALL_PROXY`/`all_proxy` = `socks5://127.0.0.1:P`; `HTTP_PROXY`, `http_proxy`, `HTTPS_PROXY`, `https_proxy` = `http://127.0.0.1:P`; `NO_PROXY`/`no_proxy` = the job's `NO_PROXY` and `no_proxy` values (both, if they differ) plus `localhost,127.0.0.1,::1`.

Masking: in a joined step `mask_line` also replaces, under `local LC_ALL=C`:

- one or more `[A-Za-z0-9_-]+.` labels followed by `ts.net` (any case), not preceded by a label character or dot and not followed by `[A-Za-z0-9_-]`. A trailing FQDN dot stays. `host.ts.net.example.com` is over-masked, which is acceptable.
- IPv4 addresses in `100.64.0.0/10` (second octet 64 to 127), not part of a longer dotted number.
- IPv6 text starting `fd7a:115c:a1e0:` (any case), through the rest of the address.

A cheap glob test guards each rule. A long line full of matches must not go quadratic on a 1 vCPU host: the engineer either walks the line once, or replaces the whole line with `***` above a match count. Either must pass the 128 KiB timed test (AC 25).

## Files

| File | Change |
|---|---|
| `image/tailscale/go.mod`, `go.sum` | New wrapper module: `require tailscale.com v1.106.7`, `tool` directives for `cmd/tailscaled` and `cmd/featuretags`. |
| `Dockerfile` | New `tsbuild` stage (featuretags, `go build`, gates); final stage copies the binary, the symlink and Tailscale's `LICENSE`. |
| `bin/dilu-env` | Dump, outer and run mode changes above; header comment. |
| `Makefile` | `test` mounts the fake and the release workflow and adds two TUN runs gated on the host through `check-tun-device` and `TUN_DEVICE`; new `check-tailscale`, `check-tailscale-sum`; `check-size` cap 100663296, `SIZE` override, prints the storage driver; new files in `SHELL_FILES`. |
| `tests/run.sh` | Tailnet tests, `tun` and `tun-nocap` modes, workflow text test. |
| `tests/fake/tailscale` | New fake for both names. |
| `tests/check-tailscale.sh` | New: AC 18, run inside the real image. |
| `tests/check-size.sh` | New: host test for AC 19. |
| `tests/check-tun.sh` | New: host test that a missing `TUN_DEVICE` fails under `CI=true`. |
| `.github/check-main-run.sh`, `tests/check-main-run.sh`, `tests/fake/gh` | New: the `tag` job's check of the `main` run, and its host test (AC 28). |
| `cmd/dilu-gcp-ssh/source_test.go` | The `-tags` ban applies only to the `gotest` and `gobuild` stages. Today it rejects any `go build -tags` line in the Dockerfile and would fail the build. |
| `.github/workflows/release.yml` | Build checks, Trivy version check, weekly `govulncheck`, a `tailnet-smoke` matrix job, the `main`-run check in `tag`. |
| `.github/dependabot.yml` | `gomod` entry for `/image/tailscale`, limited to `tailscale.com`. |
| `README.md` | Tailscale section, cancel step, runbooks, size, `make` targets. |
| `.specify/memory/constitution.md` | 3.0.0. |
| infrastructure repo | Separate PR, step 6. |

## Steps

Order: 1, then 2, then 3, then 4 and 5 (parallel, both after 3; step 5 also waits for the memory ceiling from step 1). Step 6 is in another repo and can run at any time. Steps 1 to 5 share one branch `tailscale` and one draft pull request in dilu; do not mark it ready until the owner gate under Rollout is met.

### Step 1: build the binary and measure the image

- Goal: the image holds a working combined Tailscale binary, and we know its size and idle memory. Nothing else starts until this is known.
- Files: `image/tailscale/go.mod`, `go.sum`, `Dockerfile`, `Makefile`, `tests/check-tailscale.sh`, `tests/check-size.sh`, `cmd/dilu-gcp-ssh/source_test.go`, `.github/workflows/release.yml` (build and `gocheck` steps only), `.github/dependabot.yml`.
- Do:
  - Wrapper module. There is no Go on the planning VM: generate `go.sum` with a temporary CI step on the draft PR (`go mod tidy`, upload both files), commit the result, delete the step.
  - `tsbuild` from the Go 1.27.5 digest above: `CGO_ENABLED=0 GOTOOLCHAIN=local GOPROXY=https://proxy.golang.org GOSUMDB=sum.golang.org GOFLAGS="-mod=readonly -buildvcs=false"`. No `go mod download` or `go mod verify`: `-mod=readonly` checks each fetched module against `go.sum`. Version `V` from `go list -m -f '{{.Version}}' tailscale.com` (without the `v`). Tags from the featuretags command above. `go build -tags "$tags" -trimpath -ldflags "-s -w -X tailscale.com/version.longStamp=$V -X tailscale.com/version.shortStamp=$V" tailscale.com/cmd/tailscaled`. Gates: `go version -m` shows `CGO_ENABLED=0`, `-trimpath=true` and `tailscale.com` at the `go.mod` version; the tag string contains `ts_include_cli` and none of `ts_omit_netstack`, `ts_omit_outboundproxy`, `ts_omit_oauthkey`, `ts_omit_osrouter`.
  - `check-tailscale`: run `tests/check-tailscale.sh` in the image as uid 65532, daemon started with `exec -c` and the exact flags under Contracts. Assert: socket appears; every daemon flag accepted; `up` with all flags including `--netfilter-mode=off`, `--login-server` on an unused loopback port and a short `--timeout`, fed `tskey-client-bogus?ephemeral=true&preauthorized=true&baseURL=<unused loopback URL>` through `file:/dev/fd/N`, fails with an error naming `/api/v2/oauth/token` (proves OAuth support; no external traffic) and no "flag provided but not defined"; the image's curl gets HTTP 200 from `https://github.com` through both `http://127.0.0.1:P` and `socks5h://127.0.0.1:P`; `logout` is a known command. Print the daemon's `VmRSS` and `VmHWM` after the proxied requests. A second run with `--user 0 --cap-add=NET_ADMIN --device=/dev/net/tun` asserts the daemon starts in TUN mode and its socket appears.
  - `check-size`: `size=$(SIZE)` when set, else `docker image inspect`; print `docker info --format '{{.Driver}}'`; cap 100663296. `tests/check-size.sh` runs `SIZE=100663296` (passes) and `SIZE=100663297` (fails).
  - `check-tailscale-sum`: copy the build context to a temp directory, corrupt the `h1:` value of `tailscale.com` in `go.sum`, run `docker build --target tsbuild`, and succeed only if it fails with a checksum mismatch.
  - CI: add `make check-tailscale`, `make check-tailscale-sum`, `tests/check-size.sh` to `build`. After the Trivy scan, a second run of the same pinned action with `list-all-pkgs: true` and JSON output, then `jq` for `tailscale.com` at the `go.mod` version. On `schedule` only, a report-only (`continue-on-error`) `govulncheck@v1.11.0 -mode=binary` on the binary copied out of the image. This one step is both assessments' `govulncheck` requirement.
  - Dependabot: `gomod`, `directory: /image/tailscale`, `allow: dependency-name: tailscale.com`, weekly.
- Acceptance: AC 18, 19, 20, 27 green in CI. Report the image size (baseline 54,654,509 bytes, overlay2), binary size, storage driver, `VmHWM` after the proxied requests, and whether Trivy lists the version. The lead writes the memory ceiling, about twice that `VmHWM`, into this plan: ceiling provisionally 80 MiB (81,920 kB) `VmHWM`, to be set to twice the first live peak. Step 1 measured about 20,200 kB after proxied requests, with a daemon that was not logged in.
- Stop rule: if `check-size` fails, stop. Report the image size, the binary size and the tag list to the lead. Do not raise the cap, add `ts_omit` tags beyond the list, compress the binary or drop another component. Also stop and report if the tag set fails to compile or AC 18 or 27 cannot pass.
- Constraints: never build locally. Every download pinned and verified. No `-tags` in the `gotest`/`gobuild` stages. PR runs do not write the build cache, so each push recompiles Tailscale until `main` has built it once; accept that.

### Step 2: join and leave in dilu-env

- Goal: the lifecycle above, with fakes.
- Files: `bin/dilu-env`, `tests/run.sh`, `tests/fake/tailscale`, `Makefile`.
- Do:
  - Dump mode: with `+tailnet`, handle `TAILSCALE_OAUTH_CLIENT_SECRET` after the found check in the name loop (so a required missing key still exits 65), print `ts_key=%q`, `continue`. It is never added to `names`.
  - Outer mode: read and check `DILU_TAILNET`, then `unset DILU_TAILNET DILU_TS ts_key` before `bws`, and `TAILSCALE_OAUTH_CLIENT_SECRET` too with the opt-in (without `ts_key` after `eval`, exit 65). After `eval`, when `ts_key` is set: under `LC_ALL=C` require `tskey-client-` plus at least one character and no `?` or whitespace, else exit 65 naming the key only. Open fd 9, export `DILU_TS=1`, unset `ts_key`.
  - First, prototype the watchdog's two pipes and the join-status line back to `dilu-env` (lifecycle 4, 7, 8, 12) against the fake, including end of file while the join is in progress and `kill -9` of `dilu-env`. Report which construct works before building the rest. Stop and report if none does.
  - Run mode: the lifecycle above, including the watchdog and the Loki join lines (the `ctl` tables must exist before the join). The not-joined path keeps today's behaviour.
  - Fake: one bash script mounted over `/usr/local/libexec/dilu/tailscaled`, dispatching on `${0##*/}`. Records under `FAKE_TS_PREFIX` (read from the parent's startup environment, as `tests/fake/curl` does): argv, `export -p`, the text read from the `--auth-key` file, and `start`/`stop`/`logout` events with times. The daemon creates the socket path as a plain file, claims its port with a `noclobber` file (exit 1 if taken), and waits for `TERM`. Switches: daemon exits early (first N starts or always), daemon never creates the socket, `up` exit N, `up` hangs, `up` succeeds after N seconds, logout fails, logout hangs, marker text on stdout and stderr.
  - TUN tests: `bash /t/run.sh tun` and `tun-nocap` run only their block and exit. The Makefile has `TUN_DEVICE ?= /dev/net/tun` and a `check-tun-device` target that `test` uses: when the file is present, run both with `--cap-add=NET_ADMIN --device=$(TUN_DEVICE)` (as `--user 0` and as 65532); when absent, fail if `CI=true`, else print a skip line. `tests/check-tun.sh` runs the target with a missing path, expects failure with `CI=true` and a skip without, and runs in the CI `build` job.
  - Tests that send signals start `dilu-env` under `set -m`; a plain background job ignores `INT`. Run the 55 s and never-finishing join tests concurrently.
  - `declare -p` test: inside a joined command, `eval` a loop over `declare -p` output that looks for the key prefix written as two concatenated strings (output masking would otherwise hide a leak). Use `FAKE_BWS_SECRETS_FILE` so the key is not in the environment.
- Acceptance: AC 1 to 11, 14 to 17, 23, 24, 26. Also: stdin reaches the command in a joined step; a job's `DILU_TS=1` with no key runs without joining; no `tailscaled` in `/proc/*/cmdline` after any test; a second `up` try reads the key from a fresh pipe.
- Constraints: bash builtins only (no `mkdir`, `rm`, `cat`, `sleep`, `timeout`, `grep`). The secret never in argv, environment, a file or a here-string. Daemon and `up` output is discarded, never captured to a variable that can be printed. `make lint` passes. Existing tests unchanged and green.

### Step 3: log masking

- Goal: no tailnet name or address reaches the console or Loki from a joined step's command output.
- Files: `bin/dilu-env`, `tests/run.sh`.
- Do: the three replacements above, switched on only for joined steps, in `mask_line`, so the console, the Loki streams and the `dilu` lines all get them.
- Acceptance: AC 12 (shipping off and on; markers from both fakes, in join, failure and logout paths), AC 13 (twice on a line, start and end, `example.ts.network` and bare `ts.net` unchanged, mixed case, trailing dot), AC 25 (range edges: second octet 63 and 128 unchanged, 64 and 127 masked; `fd7a:115c:a1e1:` unchanged; address followed by a sentence dot, a port or a prefix length). A 128 KiB line full of addresses is masked with none left within 5 s (the test measures with `EPOCHREALTIME`), on the console and in the Loki body. A non-joined step's output is unchanged.
- Constraints: no new external tool. Build test addresses inside the test; the repo is public, so use only range edges, no real address.

### Step 4: constitution and README

- Files: `.specify/memory/constitution.md`, `README.md`.
- Constitution 2.2.0 to 3.0.0, Last Amended set to the merge date, reason in the PR description:
  - I: cap 96 MiB; "MUST NOT run a daemon" becomes: no daemon except `tailscaled`, started by `dilu-env` for the length of one step that sets `DILU_TAILNET=1` and stopped before it exits.
  - II and VII: that key is held by `dilu-env`, passed to `tailscale` through a pipe, never exported.
  - III: TUN needs vendor-specific container options; proxy mode needs none.
  - V: a failed join exits 69 without running the command.
  - VI: unit tests also use a fake `tailscale`. State the exception: the join-limit test (AC 8), the signal tests (AC 10) and the live release gate rely on wall-clock and network timing.
  - VIII: the final stage gains the combined Tailscale binary, its symlink and licence; shipped Go programs are `dilu-gcp-ssh` and Tailscale, each built in a golang stage pinned by digest with modules verified by `go.sum`.
  - IX: besides the repository secret `BWS_ACCESS_TOKEN`, the environment `tailnet` holds `TAILNET_BWS_ACCESS_TOKEN` for a dedicated machine account; the release workflow joins on `main` and tags a version only after that run succeeded; the `tag` job also has `actions: read`.
  - Scope: add joining the owner's tailnet for one step; "Go programs other than `dilu-gcp-ssh`" becomes "other than `dilu-gcp-ssh` and Tailscale".
- README, Tailscale section, taken from the spec: step example with `environment:`; `DILU_TAILNET=1` is the join trigger (an empty `DILU_KEYS` loads the key once the account can read it); TUN `options:` as the default for reaching raw tailnet IPs, its root cost and "look for `(tun)`"; proxy mode as the fallback and its limits; no client in the image; who else in the job can reach the tailnet and the key; no `npm ci`, `pip install` or similar in a joined step; separate job; the `if: always()` cleanup step, copied exactly; a troubleshooting list for `tailscale up exit 1` (revoked or wrong secret, `tag:ci` missing from `tagOwners` or the client, client without `auth_keys`, Tailnet Lock, Tailscale outage, runner clock or outbound network) and for `timeout`; how to bump an indirect module by hand in `image/tailscale` (Dependabot's `allow` proposes only `tailscale.com`, and a fixable critical finding in `x/net` or `gvisor` blocks releases until bumped); consumer guard; what is masked and what is not (short device names, login emails from `tailscale status`), Loki on in public repos, no tailnet literal in workflow text; owner setup; revocation runbook; the three-step rollback; re-pin before setting `DILU_TAILNET`; Dependabot bumps of Tailscale; size and `make` targets. Fix the existing cancel caveat wording only where the new section would contradict it.
- Acceptance: the spec's documentation section is covered; no real address, tailnet, host or email in either file.
- Constraints: load `feiyi-anti-slop-writing` and `stop-slop` first. The repo is public.

### Step 5: release workflow live join (removed, see the note at the top)

- Precondition: the lead has written the memory ceiling into step 1.
- Files: `.github/workflows/release.yml`, `.github/check-main-run.sh`, `tests/check-main-run.sh`, `tests/fake/gh`, `tests/run.sh`, `Makefile` (mount `.github/workflows` read-only into the test container; lint the new scripts).
- Do:
  - Job `tailnet-smoke`: `name: tailnet-smoke (${{ matrix.mode }})`, `needs: build`, `if: github.event_name == 'push' && github.ref == 'refs/heads/main'`, `environment: tailnet`, `timeout-minutes: 10`, `strategy.fail-fast: false`, matrix `include` of `proxy` (`options: --user 1001`) and `tun` (`options: --user 0 --cap-add=NET_ADMIN --device=/dev/net/tun`), container `needs.build.outputs.run_ref`. One step, no checkout or other action, `shell: bash --noprofile --norc -euo pipefail {0}`, `env:` `BWS_ACCESS_TOKEN: ${{ secrets.TAILNET_BWS_ACCESS_TOKEN }}` and `DILU_KEYS: TAILSCALE_OAUTH_CLIENT_SECRET`, `DILU_TAILNET: "1"`. It runs `dilu-env bash -c '<write tailscaled VmRSS and VmHWM from /proc/*/status to /tmp/ts-mem>'`, captures console output, asserts status 0, `tailnet joined (<mode>)`, no `.ts.net`, no `100.` range address, no logout warning; prints both memory values and fails when `VmHWM` exceeds the ceiling.
  - `tag` does no live join. It keeps `needs: [build, smoke]`, gains `permissions: contents: read, actions: read`, and before tagging runs `.github/check-main-run.sh "$GITHUB_SHA"` with `GH_TOKEN: ${{ github.token }}`.
  - The script uses `gh api`: find a successful `push` run of `release.yml` on branch `main` with `head_sha` equal to the commit; then list that run's latest jobs and require both `tailnet-smoke (proxy)` and `tailnet-smoke (tun)` with conclusion `success`. No run, a run still in progress, an API error or a missing or skipped entry fails. A tag pushed before the `main` run finished therefore fails; re-run the job afterwards.
  - `tests/check-main-run.sh` (host, in `build`) puts `tests/fake/gh` on `PATH`: no run, API error, one entry missing, one entry failed, both successful.
  - The existing `smoke` job is unchanged and never declares the environment.
  - Test in `tests/run.sh`: the key name and `TAILNET_BWS_ACCESS_TOKEN` appear only in `tailnet-smoke`; it declares `environment: tailnet`, the `main` guard and both matrix options; `BWS_ACCESS_TOKEN` there comes from that secret; `DILU_KEYS` is exactly the one key; no `uses:` step; `tag` runs the check script before it tags and has `actions: read`; no `pull_request_target`.
- Acceptance: AC 21, 28. The live part is proven only by the first `main` run after merge.
- Constraints: no new repository secret; actions stay SHA-pinned; workflow `permissions: contents: read`, widened only on `tag`.

### Step 6: infrastructure repo consumer guard (separate small PR)

- Goal: a mistake cannot put the key or the dedicated token in an unsafe job there.
- Repo: `/home/paseo/workspace/infrastructure` (detached HEAD: branch from `origin/main`; pick the next spec number unused by any local or remote branch).
- Files: `.specify/memory/constitution.md` (1.5.0 to 2.0.0: new rule under Principle I, and Principle II "exactly one secret" redefined to allow `TAILNET_BWS_ACCESS_TOKEN` as an environment secret), `tests/repo.sh` (checks plus mutation cases; its rule that only `secrets.BWS_ACCESS_TOKEN` may be read must allow `TAILNET_BWS_ACCESS_TOKEN` in a joined job with `environment: tailnet` and nowhere else), `README.md`, `specs/NNN-tailnet-consumer-guard/{spec,plan,tasks}.md` (that constitution requires Spec Kit).
- A joined job is one that names `DILU_TAILNET` anywhere or `TAILNET_BWS_ACCESS_TOKEN`, or declares `environment: tailnet`. Checks, failing closed on forms the line parser cannot read:
  1. Job-level `if:` exactly `github.ref == 'refs/heads/main' && contains(fromJSON('["push","schedule","workflow_dispatch"]'), github.event_name)`.
  2. `environment: tailnet`.
  3. No `self-hosted` in `runs-on`.
  4. Every `dilu-env` step has a non-empty `DILU_KEYS`, and `BWS_ACCESS_TOKEN` on a joined step is exactly `${{ secrets.TAILNET_BWS_ACCESS_TOKEN }}`.
  5. Each joined step is followed directly by the cleanup step with the exact text in the spec, including `if: always()`.
  6. Steps are only: an optional SHA-pinned `actions/checkout`, `dilu-env` steps and cleanup steps. No `run:` text in the job holds `npm`, `npx`, `yarn`, `pnpm`, `pip`, `pip3` or `apt`. The word list is a reminder, not a control (`uvx`, `docker`, `go run` and others pass it), and the constitution rule says so.
  7. A job with TUN container options (`--cap-add=NET_ADMIN` or `/dev/net/tun`) obeys 6 with exactly one joined step, so TUN has its own job.
- Constitution rule, also covering what a text check cannot: a joined step in a public repo has Loki shipping on; no tailnet name or address in workflow text; no consumer sets `DILU_TAILNET` before it pins a digest that has the feature; the self-hosted runner's repository never gets the token; the token exists only as `TAILNET_BWS_ACCESS_TOKEN` in environment `tailnet` with a `main`-only branch policy; the pull request that first sets `DILU_TAILNET` states the consumer job, its client tool and the mode (TUN unless it cannot run as root).
- Acceptance: a mutation case fails for each of checks 1 to 7, plus `DILU_TAILNET` on a `pull_request` path; existing workflows stay green; `tests/repo.sh` and `tests/public.sh` pass in CI. No workflow there sets `DILU_TAILNET` yet. `gcp-vm-run.yml` loads the key without the opt-in, so the guard keys on `DILU_TAILNET` and not on the key name.
- Constraints: public repo, no identifiers. No change to the self-hosted runner's tailnet block.

## Test plan for qa

All in CI on the draft PR. Nothing runs on the planning VM.

| AC | Test | Where |
|---|---|---|
| 1 | join flags and order, command exit code | `tests/run.sh` |
| 2 | not listed, unreadable and optional or absent: no fake records, no proxy, no line | `tests/run.sh` |
| 3 | listed, required, missing: 65, no daemon | `tests/run.sh` |
| 4 | job-planted variable: no join, hidden | `tests/run.sh` |
| 5 | secret absent from all argv and env, read from pipe with both parameters, masked | `tests/run.sh` |
| 6 | empty, wrong prefix, `?`, space, tab, newline: 65, value not printed | `tests/run.sh` |
| 7 | daemon exits early, `up` non-zero: 69, one line, no daemon | `tests/run.sh` |
| 8 | hang: 69 at about 60 s; 55 s join succeeds | `tests/run.sh` |
| 9 | failing command: logout, stop, code kept | `tests/run.sh` |
| 10 | `INT`, `TERM`, `HUP` during join and during command, to the pid and to its group; command ignoring the signal | `tests/run.sh` |
| 11 | logout fails, logout hangs | `tests/run.sh` |
| 12 | markers, shipping off and on, console and Loki bodies | `tests/run.sh` |
| 13 | `ts.net` masking cases | `tests/run.sh` |
| 14 | proxy variables for the command only, `NO_PROXY` kept, one warning | `tests/run.sh` |
| 15 | two concurrent joins; busy ports: retry, then 69 after 5; one ending leaves the other joined | `tests/run.sh` |
| 16 | job and secrets setting lower-case internals, `TS_*`, socket and port names: ignored | `tests/run.sh` |
| 17 | `tun`, `tun-nocap`, TUN `up` failure with one daemon start; `CI=true` without the device fails | `tests/run.sh` via `make test`, `tests/check-tun.sh` |
| 18 | real binary | `make check-tailscale` |
| 19 | exact cap and cap plus one; driver printed | `tests/check-size.sh`, `make check-size` |
| 20 | corrupted `go.sum` fails the build | `make check-tailscale-sum` |
| 21 | removed; no workflow names the tailnet key, token, environment or opt-in | `tests/run.sh` |
| 22 | owner, manual: once per mode, allowed and refused port, one hand cancel, one step timeout | pass/fail below |
| 23 | `kill -9` of `dilu-env` from outside and as `kill -9 $PPID`: logout and stop recorded within 15 s | `tests/run.sh` |
| 24 | join, failure and warning lines in the `dilu` stream bodies | `tests/run.sh` |
| 25 | address range edges; 128 KiB of addresses within 5 s | `tests/run.sh` |
| 26 | `eval 'declare -p'` finds no key; no `::add-mask::` of it | `tests/run.sh` |
| 27 | Trivy package list holds the version | release `build` job |
| 28 | removed | none |

AC 22 result (pass or fail only, never a host, address or port): proxy not run; TUN not run; cancel not run; step timeout not run.

qa also: run each new fake-based test against the unchanged `bin/dilu-env` to see it fail first. Repeat the signal and concurrency tests 20 times as a one-off CI run on the draft PR, outside the permanent workflow.

## Failure modes

| Step | What can fail | Detection | Behaviour | Test |
|---|---|---|---|---|
| Fetch source | module differs from `go.sum` | Go checksum check | build fails | AC 20 |
| Build | omitted feature needed at run time | AC 18 | CI red, no release | AC 18 |
| Load | key missing, required | dump mode | 65 | AC 3 |
| Validate | malformed secret | pattern | 65, name only | AC 6 |
| Handoff | fd 9 missing or empty | read check | 70 | step 2 |
| Daemon start | crash, `/tmp` not writable, disk full | process exit or no socket | port retry, then 69 | AC 7, 15 |
| Port | taken | daemon exits | next port, 5 max | AC 15 |
| TUN | `tailscale0` busy (second joined step), no permission | daemon exit or `up` non-zero | 69, no fallback | AC 17 |
| Up | bad or revoked secret, ACL tag missing, Tailnet Lock, outage, clock skew | non-zero or deadline | 69, line shipped to Loki | AC 7, 8, 24 |
| Command | fails | status | logout, code kept | AC 9 |
| Signal reaching the process | Ctrl-C, `kill` | trap | forward, leave, 128+N | AC 10 |
| GitHub job cancel or step timeout | signal stops at `docker exec` | none inside `dilu-env` | the `if: always()` step sends `TERM`; without it the step stays joined until the container is removed | AC 22 |
| `dilu-env` killed | `SIGKILL`, `kill -9 $PPID` | watchdog end of file | logout, daemon killed | AC 23 |
| Watchdog killed | `SIGKILL` of it | status pipe end of file | during the join: `daemon did not start`; later the daemon is orphaned until the container ends | accepted |
| Daemon dies mid-command | crash, OOM | logout fails | one warning, command code kept | AC 11 |
| Logout | hang, error | 10 s cap | warning; ephemeral device expires | AC 11 |
| Container destroyed | runner lost, watchdog killed too | none | Tailscale removes the device, typically in 30 to 60 minutes | not testable |
| Masking | short device name, login email, other forms | none | passes through; Loki keeps it off a public console | documented |
| Release | secret or environment missing | `tailnet-smoke` exits non-zero | `main` run red, version tag blocked | owner gate |
| Release tag | `main` run failed, unfinished or absent | `check-main-run.sh` | `tag` fails | AC 28 |
| Memory | daemon above the ceiling | `tailnet-smoke` | `main` run red, version tag blocked | step 5 |

## Pre-mortem

1. The first consumer cannot connect because its tool ignores proxy variables, or it has no client at all. Prevention: TUN is the documented default, and the consumer pull request names job, tool and mode before it merges.
2. A cancelled or timed-out step stays joined, or the command survives it. Prevention: the `always()` cleanup step, required by the guard, and both cases in AC 22. Traps and process groups cover only signals that arrive.
3. The join passes against fakes and fails for real: a tag omitted something needed, OAuth resolution is missing, or `tailscaled` needs a variable the empty environment lacks. Prevention: AC 18 runs the real binary with `exec -c`; the live join runs on `main`.
4. A dependency release raises a fixable critical Trivy finding and blocks every dilu release. Prevention: Dependabot proposes the `tailscale.com` bump; the weekly `govulncheck` report gives early notice.
5. TUN mode fails in a real GitHub job container (routes over netlink with netfilter off). Prevention: the `tun` entry of `tailnet-smoke` on `main` finds it before any consumer and blocks the version tag. If it fails, remove TUN mode in a follow-up and keep proxy mode.

## Invariants for property tests

1. For any secret value, it never appears in any recorded argv or environment, in console or Loki text, or in the command's shell variables.
2. For any exit path of `dilu-env`, including `SIGKILL` of it alone, every daemon start has a matching stop.
3. The command runs only if `up` returned 0.
4. A step that does not join behaves as before: same output, exit code and environment.
5. For any command exit code 0 to 255 and any logout outcome, a joined step exits with that code (shipping rules aside).
6. A step joins exactly when `DILU_TAILNET=1` and the key is loaded; with `1` and no key the command does not run.
7. No job variable or secret changes the daemon path, socket, port or mode.
8. For any line, masking leaves no `<label>.ts.net` and no address in either range, and a line with none of the three is unchanged by the new rules.
9. For any argument list and stdin, the joined command receives the same bytes as the not-joined one.
10. A signal that reaches `dilu-env` ends it within 15 s of cleanup whatever the fakes do.

## feiyi-edge-cases

| Group | Answer |
|---|---|
| Inputs | Handled: empty, malformed, newline, `?` secret (AC 6); absent, optional, planted (AC 2 to 4); non-digit or over-long run id (step 2 tests); long and repeated masked values (AC 13, 25). Duplicate key: existing `bws` failure test. NUL: cannot be held in a bash variable. |
| State | First run is the only state (`mem:`); no migration. Crash mid-operation: `EXIT` trap, watchdog (AC 23). Partial failure: every start is paired with a stop (invariant 2). Retry: only daemon start is retried, never the command. Old image with new config: rollback order and re-pin rule. |
| Time and concurrency | 60 s join (AC 8), 10 s logout (AC 11), signals (AC 10), two callers (AC 15; TUN allows one at a time). A wall-clock jump can shorten or lengthen the join limit: accepted. TLS clock skew fails closed. Loki push timeouts unchanged. |
| Resources | Only a socket is written. Disk full: AC 7. Daemon output discarded, nothing grows. Memory: ceiling in `tailnet-smoke`. Outage: AC 8. Image size: AC 19. |
| Permissions | Token: environment branch policy, dedicated account, consumer guard. Key inside a job: all earlier code is trusted (separate job). Tailnet: ACL, one port per grant, which does not contain a leaked secret (the reused client can mint keys for the VM's tags too); the whole network namespace reaches it. Job variables trusted only for the run id and `NO_PROXY`. |
| UI | N/A, no UI. Console lines are listed under Contracts. |

## Rollout and rollback

Owner gate, before the dilu PR merges (spec "Owner setup" 1 to 7), because the PR's own CI does not prove any of it:

- `tag:ci` owned by admins only, owning no tag, in no `ssh` or `autoApprovers` rule; OAuth client with `auth_keys` and `tag:ci`.
- ACL: named hosts, one port per grant, `*` rules removed or narrowed, `tests` denying the VM's ports 22 and 6768.
- A machine account for CI that no other workflow uses; the key never in the `DOCKERHUB_TOKEN` project.
- GitHub environment `tailnet` in dilu holding `TAILNET_BWS_ACCESS_TOKEN`, deployment policy `main` only, created before the merge. Consumer environments the same.
- dilu `main` protected.
- Pre-merge check, run and read by whoever marks the PR ready: `gh api repos/sudtanj/dilu/environments/tailnet/deployment-branch-policies` lists exactly one policy, `main`, of type branch; `gh api repos/sudtanj/dilu/environments/tailnet` shows custom branch policies on. An error or any other entry blocks the merge.

No consumer tool is needed for the dilu merge; that gate sits on the consumer pull request.

Order:

1. The step 6 PR can merge first; it has no effect until a job sets `DILU_TAILNET`.
2. Merge the dilu PR. `main` builds, pushes `sha-<commit>`, and both `tailnet-smoke` entries join the real tailnet. This is the first real join and the first real TUN run: PR CI sees only fakes and a bogus key.
3. The owner checks the admin console 2 hours later for leftover `tag:ci` devices.
4. The consumer re-pins the new digest first (the infrastructure repo moves every pin together). Its pull request that sets `DILU_TAILNET` states the job, tool and mode, adds the cleanup step, and does not merge without them.
5. AC 22 in each mode, plus one hand cancel and one step timeout.
6. Tag a version only after AC 22. The `tag` job itself checks the `main` run.

Rollback, in this order, because an older image ignores `DILU_TAILNET` and exports the key to the command:

1. Remove the key from each consumer's `DILU_KEYS`, or disable the job.
2. Remove the CI machine account's read access to the project that holds the secret. Do not delete the secret: VM setup uses it.
3. Re-pin every consumer to `sha256:cd825a668a964ffe081a5daec0df149bde530d647ce4a617cfc715f00cbfdfc9` (tag `sha-1ba532b…`, still published; all infrastructure pins use it today).

If access must be cut: remove `tag:ci` from the OAuth client, revoke its `tag:ci` auth keys, remove all `tag:ci` devices, rotate the CI machine token; rotate the client secret too if it leaked. To remove the feature, revert the merge commit and amend the constitution back to a 64 MiB cap. If no consumer uses it within 30 days of release, do that (spec).

## Devops infrastructure assessment

Delivered to the lead and passed to the em on 2026-12-30. Nothing was run. No new paid resource was identified. All findings are adopted.

| # | Severity | Finding | Where it went |
|---|---|---|---|
| 1 | blocker | A cancelled GitHub job never reaches `dilu-env` | AC 10 narrowed; spec Leave; `always()` cleanup step in README (step 4) and guard check 5 (step 6); hand cancel in AC 22; metric 2 hours |
| 2 | blocker | An older digest gives the key to the command | Three-step rollback; re-pin before naming the key |
| 3 | should | A failed live join did not block a version tag | `tag` requires a successful `main` run with both joins (AC 28; this is devops' alternative fix) |
| 4 | should | TUN first run for real after release | `tun` entry of `tailnet-smoke` on `main` (step 5) |
| 5 | should | TUN tests could skip silently in CI | Host check in the Makefile (step 2) |
| 6 | should | `go mod download` fetches far more than needed | Dropped; `-mod=readonly` (step 1) |
| 7 | should | Join failures never reached Loki | AC 24 |
| 8 | should | Adding the key to the Docker Hub project would break publishing | Owner setup 5 |
| 9 | should | Memory sampled at the least useful moment | `VmHWM` and a ceiling (step 5); traffic measurement in step 1 |
| 10 | nit | Stale size figure; `.Size` depends on the store | 54,654,509 bytes; `check-size` prints the driver |
| 11 | nit | Cache and repeat-run time | Recompiles accepted; 20x run is one-off |
| 12 | nit | A retried `up` needs a fresh key pipe | Lifecycle 6 |
| 13 | nit | No vulnerability coverage below fixable critical | Weekly report-only `govulncheck -mode=binary` |
| 14 | nit | TUN falls back quietly without `--user 0` | README: look for `(tun)` |

Checked by devops with no change needed: Go version and golang digest, `file:` key passing over `TS_AUTHKEY`, both proxy flags, and that the old digest is published. Not verified: binary size, the tag set compiling, TUN mode, userspace proxying before login, memory, cancel behaviour.

## Security assessment

Delivered to the lead and passed to the em on 2026-12-30. Verdict: argv, environment, files and logs are sound for the key; the pull request guard could not be enforced as first written. All fixes are adopted except userspace-only.

| # | Severity | Finding | Where it went |
|---|---|---|---|
| 1 | high | The consumer guard is a lint; a branch can edit it | Dedicated project and account; environment `tailnet`; protected `main`; guard checks 2 to 4 |
| 2 | medium | Cancel skips cleanup; `kill -9 $PPID` leaves the daemon | Watchdog (AC 23); cancel step; hand cancel; announcement fixed |
| 3 | medium | Same-user code in the job can read the key from the pipe (reproduced with a dummy value) | Stated in the spec; separate job, guard check 6 |
| 4 | medium-high | TUN makes 3 worse | TUN kept by lead decision; own job, no installs before it, guard checks 6 and 7 |
| 5 | medium | Tailnet details can reach public logs past the name mask | Address masking (AC 25); Loki on in public repos; no literals; AC 22 pass/fail only |
| 6 | medium | Whole network namespace gets the tailnet; proxy has no auth; socket 0666 | Spec "What else can reach the tailnet"; no installs in joined steps; one port per grant |
| 7 | medium | No reliable advisory coverage of the source build | Wrapper module, `go.sum`, `GOPROXY`/`GOSUMDB`, `govulncheck`, Dependabot, AC 27 |
| 8 | low-medium | Runner block covers only the direct route | Spec non-goal; guard check 3; never give that repo the token |
| 9 | low-medium | Revocation and ACL incomplete | Revocation runbook; `tag:ci` rules; ACL deny tests |
| 10 | low | Extra copies of the key inside `dilu-env` | No `add-mask`; unset in the subshell; AC 26 |

Not verified by security: the cancel behaviour, Trivy's version record, which secrets exist where, Bitwarden access, the tailnet ACL and the `go.sum` tree.

## Critic review

No blockers. Decisions by the lead, 2026-12-30.

| # | Finding | Decision |
|---|---|---|
| 1 | Consumer tool unnamed while the build starts | Build anyway; TUN is the documented default; job, tool and mode gate the consumer pull request |
| 2 | A step timeout skips `if: cancelled()` | `if: always()`; step-timeout run in AC 22 |
| 3, 4 | A failed TUN join did not block a tag; a `v*` policy leans on a ruleset | `main`-only environment, one matrix job, `tag` reads the `main` run |
| 5 | A missing environment secret falls back to the repository token | `TAILNET_BWS_ACCESS_TOKEN` |
| 6 | 256 MiB too loose, sampled before traffic | About twice step 1's `VmHWM` after proxied requests |
| 7 | Many masked matches on one line can stall | Timed 128 KiB test (AC 25) |
| 8 | Two implementations of leave | The watchdog owns the daemon; status line prototyped first |
| 9 | Every join error reads `up exit 1` | README troubleshooting list |
| 10 | Indirect modules are never proposed | Manual bump documented |
| 11 | Principle VI bans timing reliance | Exception stated in 3.0.0 |
| 12 | The `CI=true` failure had no test | `TUN_DEVICE` variable and `tests/check-tun.sh` |
| 13 | Install word list is incomplete | The rule calls it a reminder, not a control |

## Open risks

- The first real join and TUN run happen on `main` after merge.
- Anyone with owner rights, including an agent or token that has them, can change the environment policy or push to `main`.
- Image size is unmeasured. 54,654,509 bytes (last `main` run, overlay2, Docker 28.0.4) plus Tailscale's figure of about 23 MiB gives about 79 MB; that is an estimate.
- TUN mode with real routes is untested until the first `main` run.
- The cleanup step is untested until AC 22.
- The watchdog's two-pipe construct is unproven until step 2's prototype.
- The 80 MiB memory ceiling is provisional: step 1 measured only a daemon that was not logged in (about 20,200 kB). Set it to twice the peak of the first `main` run.
- Code that runs earlier in a joined job can take the key; the separate-job rule narrows this only.
- The guard is text checks on the consumer's own branch. The environment branch policy is the control. A consumer repository may be on a plan that does not enforce it: check before giving it the token.
- "Loki on in public repos" is a rule a text check cannot prove.
- Two joined TUN steps in one container: the second fails on `tailscale0`.
- A joined command runs in its own process group. A local interactive run that reads a terminal would stop on `SIGTTIN`; CI has no terminal.
- Long-lived OAuth secret, no client tool, proxy-mode reach: as in the spec's Risks.
