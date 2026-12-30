# Plan: join the tailnet for one dilu-env step

Status: 2026-12-30, with the devops and security assessments folded in. Nothing was built or run. Spec: `docs/plans/tailscale/spec.md` (AC numbers below are its). There is no design.md; the change has no UI.

Do not build this on the planning VM: no `docker`, `make`, `go build` or test runs there. Builds and tests run in GitHub Actions on a draft pull request.

## Architecture decision

`dilu-env` run mode starts a private `tailscaled` as its own child, runs `tailscale up` with the OAuth secret through a pipe, runs the command, then logs out and stops the daemon. A watchdog subshell does the same if `dilu-env` dies without its traps. `tailscaled` and the CLI are one Go binary (`ts_include_cli`, `tailscale` is a symlink to `tailscaled`), built in its own Dockerfile stage from a wrapper module (`image/tailscale/go.mod` requiring `tailscale.com v1.106.7`) with every unused feature omitted.

The join runs in run mode, after secrets are loaded and masks are built, and before the output maskers start, so the daemon never holds a masker pipe. In a joined step the command runs as a background job in its own process group so that `dilu-env` can trap signals, forward them and clean up. Steps that do not join keep today's code path.

The key lives in a dedicated Bitwarden project read by a dedicated machine account, whose token is a secret of a GitHub environment named `tailnet`.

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
| `TAILSCALE_CI_OAUTH_SECRET` | dedicated Bitwarden project | The only trigger. Never exported to the command, `tailscale`, `tailscaled` or curl. A job variable of this name is unset before `bws` runs. |
| `BWS_ACCESS_TOKEN` | secret of GitHub environment `tailnet` | Token of the dedicated machine account. Never a repository secret. |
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
- `dilu-env: TAILSCALE_CI_OAUTH_SECRET is invalid` (exit 65)
- `dilu-env: tailnet handoff failed` (exit 70)

With Loki shipping on, the joined, failed and warning lines also go to the `job="dilu"` stream. They hold no names and no values.

### Exit codes

65 invalid secret; 69 join failed (no command run); 70 handoff; 128+N when `dilu-env` got signal N, even if the command then exited 0; otherwise today's rules (command status, else 69 on a shipping failure). A logout failure changes nothing.

## Run-mode lifecycle

Order inside `--dilu-run`, only when `DILU_TS=1`:

1. Read the key from fd 9, close it, unset `DILU_TS`. Add the key to `masks`. The `::add-mask::` loop skips it.
2. Choose the mode: TUN when `[[ -e /dev/net/tun ]]`, `(: <>/dev/net/tun) 2>/dev/null` succeeds, and bit 12 of `CapEff` in `/proc/self/status` is set. Else userspace.
3. Set traps: `INT`, `TERM`, `HUP` record the signal name; `PIPE` is `:` (not ignored, so children reset it); `EXIT` calls `ts_leave`, which is idempotent.
4. Start the watchdog: `exec {wd}> >(ts_watchdog >/dev/null 2>&1)`. It ignores `INT TERM HUP PIPE`, unsets the secrets, reads `pid N` and `done` lines, and on end of file without `done` runs the capped logout and kills pid N. Every other child closes `{wd}`: daemon, `up`, logout, maskers, command. Only `dilu-env` holds the write end.
5. Deadline = now (`EPOCHREALTIME`) + 60 s, covering every port try.
6. Start the daemon under `set -m` (own process group, so a runner signal to our group cannot stop it before logout), stdin, stdout and stderr on `/dev/null`, then `set +m`. Send its pid to the watchdog. Poll every 0.1 to 0.2 s until the socket path exists, the daemon died, a signal arrived or the deadline passed.
7. Run `up` the same way (own group, output discarded), each try with a new key pipe, and poll it against the deadline. On timeout or signal, kill it.
8. If `up` failed: give the daemon up to 0.5 s to exit. Daemon dead means `daemon did not start`; in userspace mode retry with the next port, up to 5. Daemon alive means `tailscale up exit N`, no retry. TUN mode never falls back.
9. Failure: print the one line, leave silently, push the line to Loki when shipping is on (skipped after a signal), exit 69 (128+N for a signal).
10. Success: print `tailnet joined`, then start both maskers as process substitutions (each ignores `INT TERM HUP`), then run the command as `( ... "$@" ) <&0 >&out 2>&err &` under `set -m`, `set +m`. The subshell drops credentials as today, restores the core limit, sets the proxy variables in userspace mode, unsets the secret-bearing variables and closes the masker, watchdog and handoff fds.
11. Wait for the command. On a signal: `kill -SIG` to the command's process group, wait up to 2 s, then `kill -KILL` the group.
12. `ts_leave`: if the daemon is alive, run `logout` in its own group, cap 10 s, kill it on expiry; warn once on failure or expiry. Then `TERM` the daemon, wait up to 2 s, `KILL`, `wait`. Write `done` to the watchdog and close `{wd}`. No logout warning on a join failure.
13. Close the masker fds and wait for both maskers (after a signal, at most 1 s). Then the existing status, Loki and exit logic; the join lines ship with the final `dilu` push, stamped when they happened.

Worst case after a signal is 2 + 10 + 2 = 14 s (AC 10, 11).

Userspace proxy variables, command only: `ALL_PROXY`/`all_proxy` = `socks5://127.0.0.1:P`; `HTTP_PROXY`, `http_proxy`, `HTTPS_PROXY`, `https_proxy` = `http://127.0.0.1:P`; `NO_PROXY`/`no_proxy` = the job's `NO_PROXY` and `no_proxy` values (both, if they differ) plus `localhost,127.0.0.1,::1`.

Masking: in a joined step `mask_line` also replaces, under `local LC_ALL=C`:

- one or more `[A-Za-z0-9_-]+.` labels followed by `ts.net` (any case), not preceded by a label character or dot and not followed by `[A-Za-z0-9_-]`. A trailing FQDN dot stays. `host.ts.net.example.com` is over-masked, which is acceptable.
- IPv4 addresses in `100.64.0.0/10` (second octet 64 to 127), not part of a longer dotted number.
- IPv6 text starting `fd7a:115c:a1e0:` (any case), through the rest of the address.

A cheap glob test guards each rule.

## Files

| File | Change |
|---|---|
| `image/tailscale/go.mod`, `go.sum` | New wrapper module: `require tailscale.com v1.106.7`, `tool` directives for `cmd/tailscaled` and `cmd/featuretags`. |
| `Dockerfile` | New `tsbuild` stage (featuretags, `go build`, gates); final stage copies the binary, the symlink and Tailscale's `LICENSE`. |
| `bin/dilu-env` | Dump, outer and run mode changes above; header comment. |
| `Makefile` | `test` mounts the fake and the release workflow and adds two TUN runs gated on the host; new `check-tailscale`, `check-tailscale-sum`; `check-size` cap 100663296, `SIZE` override, prints the storage driver; new files in `SHELL_FILES`. |
| `tests/run.sh` | Tailnet tests, `tun` and `tun-nocap` modes, workflow text test. |
| `tests/fake/tailscale` | New fake for both names. |
| `tests/check-tailscale.sh` | New: AC 18, run inside the real image. |
| `tests/check-size.sh` | New: host test for AC 19. |
| `cmd/dilu-gcp-ssh/source_test.go` | The `-tags` ban applies only to the `gotest` and `gobuild` stages. Today it rejects any `go build -tags` line in the Dockerfile and would fail the build. |
| `.github/workflows/release.yml` | Build checks, Trivy version check, weekly `govulncheck`, jobs `tailnet-smoke` and `tailnet-smoke-tun`, `tag` needs the former. |
| `.github/dependabot.yml` | `gomod` entry for `/image/tailscale`, limited to `tailscale.com`. |
| `README.md` | Tailscale section, cancel step, runbooks, size, `make` targets. |
| `.specify/memory/constitution.md` | 3.0.0. |
| infrastructure repo | Separate PR, step 6. |

## Steps

Order: 1, then 2, then 3, then 4 and 5 (parallel, both after 3). Step 6 is in another repo and can run at any time. Steps 1 to 5 share one branch `tailscale` and one draft pull request in dilu; do not mark it ready until the owner gate under Rollout is met.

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
- Acceptance: AC 18, 19, 20, 27 green in CI. Report the image size (baseline 54,654,509 bytes, overlay2), binary size, storage driver, idle `VmHWM`, and whether Trivy lists the version.
- Stop rule: if `check-size` fails, stop. Report the image size, the binary size and the tag list to the lead. Do not raise the cap, add `ts_omit` tags beyond the list, compress the binary or drop another component. Also stop and report if the tag set fails to compile or AC 18 or 27 cannot pass.
- Constraints: never build locally. Every download pinned and verified. No `-tags` in the `gotest`/`gobuild` stages. PR runs do not write the build cache, so each push recompiles Tailscale until `main` has built it once; accept that.

### Step 2: join and leave in dilu-env

- Goal: the lifecycle above, with fakes.
- Files: `bin/dilu-env`, `tests/run.sh`, `tests/fake/tailscale`, `Makefile`.
- Do:
  - Dump mode: handle `TAILSCALE_CI_OAUTH_SECRET` after the found check in the name loop (so a required missing key still exits 65), print `ts_key=%q`, `continue`. It is never added to `names`.
  - Outer mode: `unset TAILSCALE_CI_OAUTH_SECRET DILU_TS ts_key` before `bws`. After `eval`, when `ts_key` is set: under `LC_ALL=C` require `tskey-client-` plus at least one character and no `?` or whitespace, else exit 65 naming the key only. Open fd 9, export `DILU_TS=1`, unset `ts_key`.
  - Run mode: the lifecycle above, including the watchdog and the Loki join lines (the `ctl` tables must exist before the join). The not-joined path keeps today's behaviour.
  - Fake: one bash script mounted over `/usr/local/libexec/dilu/tailscaled`, dispatching on `${0##*/}`. Records under `FAKE_TS_PREFIX` (read from the parent's startup environment, as `tests/fake/curl` does): argv, `export -p`, the text read from the `--auth-key` file, and `start`/`stop`/`logout` events with times. The daemon creates the socket path as a plain file, claims its port with a `noclobber` file (exit 1 if taken), and waits for `TERM`. Switches: daemon exits early (first N starts or always), daemon never creates the socket, `up` exit N, `up` hangs, `up` succeeds after N seconds, logout fails, logout hangs, marker text on stdout and stderr.
  - TUN tests: `bash /t/run.sh tun` and `tun-nocap` run only their block and exit. The Makefile checks `/dev/net/tun` on the host: when present, run both with `--cap-add=NET_ADMIN --device=/dev/net/tun` (as `--user 0` and as 65532); when absent, fail if `CI=true`, else print a skip line.
  - Tests that send signals start `dilu-env` under `set -m`; a plain background job ignores `INT`. Run the 55 s and never-finishing join tests concurrently.
  - `declare -p` test: inside a joined command, `eval` a loop over `declare -p` output that looks for the key prefix written as two concatenated strings (output masking would otherwise hide a leak). Use `FAKE_BWS_SECRETS_FILE` so the key is not in the environment.
- Acceptance: AC 1 to 11, 14 to 17, 23, 24, 26. Also: stdin reaches the command in a joined step; a job's `DILU_TS=1` with no key runs without joining; no `tailscaled` in `/proc/*/cmdline` after any test; a second `up` try reads the key from a fresh pipe.
- Constraints: bash builtins only (no `mkdir`, `rm`, `cat`, `sleep`, `timeout`, `grep`). The secret never in argv, environment, a file or a here-string. Daemon and `up` output is discarded, never captured to a variable that can be printed. `make lint` passes. Existing tests unchanged and green.

### Step 3: log masking

- Goal: no tailnet name or address reaches the console or Loki from a joined step's command output.
- Files: `bin/dilu-env`, `tests/run.sh`.
- Do: the three replacements above, switched on only for joined steps, in `mask_line`, so the console, the Loki streams and the `dilu` lines all get them.
- Acceptance: AC 12 (shipping off and on; markers from both fakes, in join, failure and logout paths), AC 13 (twice on a line, start and end, `example.ts.network` and bare `ts.net` unchanged, mixed case, trailing dot), AC 25 (range edges: second octet 63 and 128 unchanged, 64 and 127 masked; `fd7a:115c:a1e1:` unchanged; address followed by a sentence dot, a port or a prefix length). A 128 KiB line with a match adds at most a few seconds. A non-joined step's output is unchanged.
- Constraints: no new external tool. Build test addresses inside the test; the repo is public, so use only range edges, no real address.

### Step 4: constitution and README

- Files: `.specify/memory/constitution.md`, `README.md`.
- Constitution 2.2.0 to 3.0.0, Last Amended set to the merge date, reason in the PR description:
  - I: cap 96 MiB; "MUST NOT run a daemon" becomes: no daemon except `tailscaled`, started by `dilu-env` for the length of one step that loads `TAILSCALE_CI_OAUTH_SECRET` and stopped before it exits.
  - II and VII: that key is held by `dilu-env`, passed to `tailscale` through a pipe, never exported.
  - III: TUN needs vendor-specific container options; proxy mode needs none.
  - V: a failed join exits 69 without running the command.
  - VI: unit tests also use a fake `tailscale`.
  - VIII: the final stage gains the combined Tailscale binary, its symlink and licence; shipped Go programs are `dilu-gcp-ssh` and Tailscale, each built in a golang stage pinned by digest with modules verified by `go.sum`.
  - IX: besides the repository secret `BWS_ACCESS_TOKEN`, the environment `tailnet` holds a second one for a dedicated machine account; the release workflow joins before it tags.
  - Scope: add joining the owner's tailnet for one step; "Go programs other than `dilu-gcp-ssh`" becomes "other than `dilu-gcp-ssh` and Tailscale".
- README, Tailscale section, taken from the spec: step example with `environment:`; empty `DILU_KEYS` joins once the account can read the key; TUN `options:`, its root cost and "look for `(tun)`"; proxy limits; no client in the image; who else in the job can reach the tailnet and the key; no `npm ci`, `pip install` or similar in a joined step; separate job; the `if: cancelled()` step, copied exactly; consumer guard; what is masked and what is not (short device names, login emails from `tailscale status`), Loki on in public repos, no tailnet literal in workflow text; owner setup; revocation runbook; the three-step rollback; re-pin before naming the key; Dependabot bumps of Tailscale; size and `make` targets. Fix the existing cancel caveat wording only where the new section would contradict it.
- Acceptance: the spec's documentation section is covered; no real address, tailnet, host or email in either file.
- Constraints: load `feiyi-anti-slop-writing` and `stop-slop` first. The repo is public.

### Step 5: release workflow live join

- Files: `.github/workflows/release.yml`, `tests/run.sh`, `Makefile` (mount `.github/workflows` read-only into the test container).
- Do:
  - Job `tailnet-smoke`: `needs: build`, `if: github.event_name == 'push'` (pushes to `main` and `v*` tags), `environment: tailnet`, `timeout-minutes: 10`, container `needs.build.outputs.ref` with `options: --user 1001`. One step, no checkout or other action, `shell: bash --noprofile --norc -euo pipefail {0}`, `env:` `BWS_ACCESS_TOKEN` and `DILU_KEYS: TAILSCALE_CI_OAUTH_SECRET`. It runs `dilu-env bash -c '<write tailscaled VmRSS and VmHWM from /proc/*/status to /tmp/ts-mem>'`, captures console output, asserts status 0, `tailnet joined (proxy)`, no `.ts.net`, no `100.` range address, no logout warning; prints both memory values and fails when `VmHWM` exceeds the ceiling.
  - Job `tailnet-smoke-tun`: the same with `if: github.event_name == 'push' && github.ref == 'refs/heads/main'`, `options: --user 0 --cap-add=NET_ADMIN --device=/dev/net/tun`, asserting `(tun)`.
  - Ceiling: `VmHWM` 262144 kB (256 MiB, a quarter of the constitution's 1 GB). This is the em's default; the lead confirms or lowers it after step 1's figure.
  - `tag` gains `needs: [build, smoke, tailnet-smoke]`. The TUN job is not in `needs`: it is skipped on tags, and a skipped need would skip `tag`.
  - The existing `smoke` job is unchanged and never declares the environment.
  - Test in `tests/run.sh`: the key name appears only in the two new jobs; both declare `environment: tailnet` and the push guard; the TUN job has the `main` guard and the options; `DILU_KEYS` is exactly the one key; neither has a `uses:` step; `tag` needs `tailnet-smoke`; no `pull_request_target`.
- Acceptance: AC 21. The live part is proven only by the first `main` run after merge.
- Constraints: no new repository secret; actions stay SHA-pinned; `permissions: contents: read`.

### Step 6: infrastructure repo consumer guard (separate small PR)

- Goal: a mistake cannot put the key or the dedicated token in an unsafe job there.
- Repo: `/home/paseo/workspace/infrastructure` (detached HEAD: branch from `origin/main`; pick the next spec number unused by any local or remote branch).
- Files: `.specify/memory/constitution.md` (1.5.0 to 1.6.0, new rule under Principle I), `tests/repo.sh` (checks plus mutation cases), `README.md`, `specs/NNN-tailnet-consumer-guard/{spec,plan,tasks}.md` (that constitution requires Spec Kit).
- A joined job is one that names `TAILSCALE_CI_OAUTH_SECRET` anywhere (match the whole name, so `TAILSCALE_OAUTH_CLIENT_SECRET` is not caught; a `DILU_KEYS` built from an expression counts) or declares `environment: tailnet`. Checks, failing closed on forms the line parser cannot read:
  1. Job-level `if:` exactly `github.ref == 'refs/heads/main' && contains(fromJSON('["push","schedule","workflow_dispatch"]'), github.event_name)`.
  2. `environment: tailnet`.
  3. No `self-hosted` in `runs-on`.
  4. Every `dilu-env` step has a non-empty `DILU_KEYS`.
  5. Each joined step is followed directly by the cancel cleanup step with the exact text in the spec.
  6. Steps are only: an optional SHA-pinned `actions/checkout`, `dilu-env` steps and cleanup steps. No `run:` text in the job holds `npm`, `npx`, `yarn`, `pnpm`, `pip`, `pip3` or `apt`.
  7. A job with TUN container options (`--cap-add=NET_ADMIN` or `/dev/net/tun`) obeys 6 with exactly one joined step, so TUN has its own job.
- Constitution rule, also covering what a text check cannot: a joined step in a public repo has Loki shipping on; no tailnet name or address in workflow text; no consumer names the key before it pins a digest that has the feature; the self-hosted runner's repository never gets the token; the token exists only as a secret of environment `tailnet` with a `main`-only branch policy.
- Acceptance: a mutation case fails for each of checks 1 to 7, plus a key on a `pull_request` path; existing workflows stay green; `tests/repo.sh` and `tests/public.sh` pass in CI. No workflow there loads the key yet.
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
| 17 | `tun`, `tun-nocap`, TUN `up` failure with one daemon start; `CI=true` without the device fails | `tests/run.sh` via `make test` |
| 18 | real binary | `make check-tailscale` |
| 19 | exact cap and cap plus one; driver printed | `tests/check-size.sh`, `make check-size` |
| 20 | corrupted `go.sum` fails the build | `make check-tailscale-sum` |
| 21 | workflow text; live joins | `tests/run.sh`, `tailnet-smoke`, `tailnet-smoke-tun` |
| 22 | owner, manual: once per mode, allowed and refused port, one hand cancel | pass/fail below |
| 23 | `kill -9` of `dilu-env` from outside and as `kill -9 $PPID`: logout and stop recorded within 15 s | `tests/run.sh` |
| 24 | join, failure and warning lines in the `dilu` stream bodies | `tests/run.sh` |
| 25 | address range edges | `tests/run.sh` |
| 26 | `eval 'declare -p'` finds no key; no `::add-mask::` of it | `tests/run.sh` |
| 27 | Trivy package list holds the version | release `build` job |

AC 22 result (pass or fail only, never a host, address or port): proxy not run; TUN not run; cancel not run.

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
| GitHub job cancel | signal stops at `docker exec` | none inside `dilu-env` | the `if: cancelled()` step sends `TERM`; without it the step stays joined until the container is removed | AC 22 |
| `dilu-env` killed | `SIGKILL`, `kill -9 $PPID` | watchdog end of file | logout, daemon killed | AC 23 |
| Daemon dies mid-command | crash, OOM | logout fails | one warning, command code kept | AC 11 |
| Logout | hang, error | 10 s cap | warning; ephemeral device expires | AC 11 |
| Container destroyed | runner lost, watchdog killed too | none | Tailscale removes the device, typically in 30 to 60 minutes | not testable |
| Masking | short device name, login email, other forms | none | passes through; Loki keeps it off a public console | documented |
| Release | secret or environment missing | `tailnet-smoke` exits non-zero | `main` run red, version tag blocked | owner gate |
| Release, TUN | TUN job fails | `main` run red | version tag not blocked automatically; owner does not tag | step 5 |

## Pre-mortem

1. The first consumer cannot connect because its tool ignores proxy variables, or it has no client at all. Prevention: the README states it, and the consumer's tool is named before release (owner gate).
2. A cancelled job stays joined, or the command survives the cancel. Prevention: the cancel step, required by the guard, and one hand cancel in AC 22. Traps and process groups cover only signals that arrive.
3. The join passes against fakes and fails for real: a tag omitted something needed, OAuth resolution is missing, or `tailscaled` needs a variable the empty environment lacks. Prevention: AC 18 runs the real binary with `exec -c`; the live join runs on `main`.
4. A dependency release raises a fixable critical Trivy finding and blocks every dilu release. Prevention: Dependabot proposes the `tailscale.com` bump; the weekly `govulncheck` report gives early notice.
5. TUN mode fails in a real GitHub job container (routes over netlink with netfilter off). Prevention: `tailnet-smoke-tun` on `main` finds it before any consumer. If it fails, remove TUN mode in a follow-up and keep proxy mode.

## Invariants for property tests

1. For any secret value, it never appears in any recorded argv or environment, in console or Loki text, or in the command's shell variables.
2. For any exit path of `dilu-env`, including `SIGKILL` of it alone, every daemon start has a matching stop.
3. The command runs only if `up` returned 0.
4. A step that does not join behaves as before: same output, exit code and environment.
5. For any command exit code 0 to 255 and any logout outcome, a joined step exits with that code (shipping rules aside).
6. For any `DILU_KEYS` list, the step joins exactly when the list is empty or names the key, and Bitwarden has it.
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
| Permissions | Token: environment branch policy, dedicated account, consumer guard. Key inside a job: all earlier code is trusted (separate job). Tailnet: ACL, one port per grant; the whole network namespace reaches it. Job variables trusted only for the run id and `NO_PROXY`. |
| UI | N/A, no UI. Console lines are listed under Contracts. |

## Rollout and rollback

Owner gate, before the dilu PR merges (spec "Owner setup" 1 to 7), because the PR's own CI does not prove any of it:

- `tag:ci` owned by admins only, owning no tag, in no `ssh` or `autoApprovers` rule; OAuth client with `auth_keys` and `tag:ci`.
- ACL: named hosts, one port per grant, `*` rules removed or narrowed, `tests` denying the VM's ports 22 and 6768.
- A dedicated Bitwarden project and machine account; the key never in the `DOCKERHUB_TOKEN` project.
- GitHub environment `tailnet` in dilu holding that account's token: deployment policy `main` plus `v*` tags, with a tag ruleset so only the owner creates `v*` tags. Consumer environments allow `main` only.
- dilu `main` protected.
- The first consumer job and its client tool named.

The lead asked for a `main`-only environment and also for the live join on `v*` tags. An environment limited to `main` rejects tag runs, so dilu's policy adds `v*` tags under the tag ruleset. Without the ruleset anyone with write access could reach the token by pushing a tag.

Order:

1. The step 6 PR can merge first; it has no effect until a job names the key.
2. Merge the dilu PR. `main` builds, pushes `sha-<commit>`, and both tailnet smoke jobs join the real tailnet.
3. The owner checks the admin console 2 hours later for leftover `tag:ci` devices.
4. The consumer re-pins the new digest first (the infrastructure repo moves every pin together), and only then names the key. It adds the cancel step with the job.
5. AC 22 in each mode, plus one hand cancel.
6. Tag a version only after AC 22 and a green `main` run, including the TUN job.

Rollback, in this order, because an older image exports the key to the command:

1. Remove the key from each consumer's `DILU_KEYS`, or disable the job.
2. Delete the Bitwarden secret, or remove it from that machine account's project.
3. Re-pin every consumer to `sha256:cd825a668a964ffe081a5daec0df149bde530d647ce4a617cfc715f00cbfdfc9` (tag `sha-1ba532b…`, still published; all infrastructure pins use it today).

If access must be cut: delete the OAuth client, revoke every auth key it created, remove all `tag:ci` devices, rotate the machine token. To remove the feature, revert the merge commit and amend the constitution back to a 64 MiB cap. If no consumer uses it within 30 days of release, do that (spec).

## Devops infrastructure assessment

Delivered to the lead and passed to the em on 2026-12-30. Nothing was run. No new paid resource was identified. All findings are adopted.

| # | Severity | Finding | Where it went |
|---|---|---|---|
| 1 | blocker | A cancelled GitHub job never reaches `dilu-env` | AC 10 narrowed; spec Leave; cancel step in README (step 4) and guard check 5 (step 6); hand cancel in AC 22; metric 2 hours |
| 2 | blocker | An older digest gives the key to the command | Three-step rollback; re-pin before naming the key |
| 3 | should | A failed live join did not block a version tag | `tailnet-smoke` runs on `v*` tags and `tag` needs it (step 5) |
| 4 | should | TUN first run for real after release | `tailnet-smoke-tun` on `main` (step 5) |
| 5 | should | TUN tests could skip silently in CI | Host check in the Makefile (step 2) |
| 6 | should | `go mod download` fetches far more than needed | Dropped; `-mod=readonly` (step 1) |
| 7 | should | Join failures never reached Loki | AC 24 |
| 8 | should | Adding the key to the Docker Hub project would break publishing | Owner setup 5 |
| 9 | should | Memory sampled at the least useful moment | `VmHWM` and a ceiling (step 5); traffic measurement in step 1 |
| 10 | nit | Stale size figure; `.Size` depends on the store | 54,654,509 bytes; `check-size` prints the driver |
| 11 | nit | Cache and repeat-run time | Recompiles accepted; 20x run is one-off |
| 12 | nit | A retried `up` needs a fresh key pipe | Lifecycle 7 |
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

## Open risks

- Image size is unmeasured. 54,654,509 bytes (last `main` run, overlay2, Docker 28.0.4) plus Tailscale's figure of about 23 MiB gives about 79 MB; that is an estimate.
- TUN mode with real routes is untested until the first `main` run.
- The cancel step is untested until AC 22.
- Code that runs earlier in a joined job can take the key; the separate-job rule narrows this only.
- The guard is text checks on the consumer's own branch. The environment branch policy is the control. `development-private` may be on a plan that does not enforce it: check before giving it the token.
- "Loki on in public repos" is a rule a text check cannot prove.
- A failing TUN smoke job does not by itself block a version tag.
- Two joined TUN steps in one container: the second fails on `tailscale0`.
- A joined command runs in its own process group. A local interactive run that reads a terminal would stop on `SIGTTIN`; CI has no terminal.
- Long-lived OAuth secret, no client tool, proxy-mode reach: as in the spec's Risks.
