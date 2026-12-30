# Join the tailnet for one dilu-env step

Status: spec, 2026-12-30, with the security and devops assessments and the critic review folded in. Nothing was built or run. Scope: `bin/dilu-env`, `Dockerfile`, `image/tailscale/`, `Makefile`, `tests/`, `.github/`, `README.md`, `.specify/memory/constitution.md`; a follow-up in the infrastructure repo.

## Who it is for

The owner of a Dilu pipeline (one person) whose CI job has to open a connection to a machine on the owner's tailnet by its 100.x address.

## Problem

A job in `dilu-runner` cannot reach a tailnet address. The image ships no Tailscale client (`Dockerfile`), and the infrastructure constitution (principle I) makes `dilu-runner` the image for every CI job. The infrastructure repo already runs services that answer on the tailnet: `scripts/gcp-vm/feiyi.sh` limits port 6768 to `lo` and `tailscale0`. A hosted runner is on neither.

The owner asked for this on 2026-12-30: "just connect to my tailnet and let the pipeline connect to my tailnet ip". There is no other support signal or usage data.

## Announcement

A dilu-runner step that sets `DILU_TAILNET=1` and loads `TAILSCALE_OAUTH_CLIENT_SECRET` from Bitwarden is on your tailnet while its command runs. `dilu-env` joins as a throwaway `tag:ci` device, runs your command, and logs out when the command ends or fails. A cancelled GitHub job needs the cleanup step under Leave. To reach tailnet IPs, enable TUN on the job container: then any tool can open 100.x addresses. Without TUN the step falls back to a proxy that only tools honoring proxy variables use. If the join fails, your command does not run.

```yaml
environment: tailnet   # job level; holds the dedicated machine-account token
steps:
  - shell: dilu-env bash --noprofile --norc -euo pipefail {0}
    env:
      BWS_ACCESS_TOKEN: ${{ secrets.TAILNET_BWS_ACCESS_TOKEN }}
      DILU_KEYS: "TAILSCALE_OAUTH_CLIENT_SECRET DB_HOST DB_PASSWORD"
      DILU_TAILNET: "1"
    run: ./migrate.sh   # DB_HOST holds a 100.x address
```

## Read this first: the image has no network client

`dilu-runner` has no `curl`, `ssh`, `nc` or `psql`, its bash has no `/dev/tcp`, and `dilu-gcp-ssh` ignores proxy variables and only speaks IAP. "The job's own tools" therefore means tools the consumer brings: a binary or script in the checked-out repo, or a runtime the CI vendor mounts into the container. This feature adds reachability and no client. The owner excluded SSH and HTTP helpers. No first consumer tool is named yet, and the dilu image is built without one. The consumer pull request in the infrastructure repo does not merge until it names the job, the tool and the mode.

## Smallest version worth shipping

- One fixed secret key, one fixed tag, join and leave around one `dilu-env` command.
- TUN mode when usable (the documented default for reaching raw tailnet IPs), otherwise a loopback SOCKS5/HTTP proxy as the fallback.
- No new flags, variables or settings.

## Behaviour

### Trigger

`dilu-env` joins when the step sets `DILU_TAILNET=1` and `TAILSCALE_OAUTH_CLIENT_SECRET` is among the secrets it loaded from Bitwarden. The opt-in exists because a job may load that key for another use, such as handing it to a server it sets up.

| `DILU_TAILNET` | Key loaded | Result |
|---|---|---|
| `1` | yes (`DILU_KEYS` empty, or lists it with or without `?`) | join; the command never receives the key |
| `1` | no (not listed, or optional and absent) | exit 65; the command does not run |
| unset or empty | yes | no join; the key is exported like any other secret |
| unset or empty | no | no join |
| any other value | either | exit 64 before `bws` runs |

A required listed key that no secret has exits 65 with or without the opt-in (existing missing-key rule).

With the opt-in, a job variable of the key's name is removed and never stands in for the secret. `DILU_TAILNET` does not reach the command. Without the opt-in the step behaves as it did before this feature.

An image older than this feature ignores `DILU_TAILNET`: it exports the secret to the command and joins nothing. No consumer sets the opt-in before it pins an image that has the feature.

### Who is trusted with the key

All code that ran earlier in the same job is trusted with the key. A process of the same user can read `BWS_ACCESS_TOKEN` from `/proc`, or read the key from the pipe before `tailscale` does, and a background process from an earlier step can wait for that. In a root (TUN) job, earlier steps can also replace `dilu-env`, `bws` or `tailscale`. So a joined step sits in its own job: at most a SHA-pinned checkout before it, no dependency installs, no other third-party actions. The consumer guard enforces this.

### Join

- The secret is used as the auth key with `?ephemeral=true&preauthorized=true` appended and `--advertise-tags=tag:ci`.
- It reaches `tailscale` through a pipe (`--auth-key=file:/dev/fd/N`), never argv, a file or `tailscaled`'s environment. Each attempt opens a new pipe. The engineer confirms that the pinned version accepts an OAuth secret this way.
- Flags: `--accept-routes=false`, `--accept-dns=false`, `--shields-up`, no exit node, `--hostname=ci-<run id>` (`GITHUB_RUN_ID`, else `CI_PIPELINE_ID`, else `ci-local`; digits only). In TUN mode `up` also gets `--netfilter-mode=off`, because the image has no `iptables`.
- `tailscaled` runs with `--state=mem:`, log upload off (`--no-logs-no-support`), an empty environment (as curl does today) and a socket path unique to this `dilu-env` process.
- Both binaries live under `/usr/local/libexec/dilu/`, off `PATH`.
- The whole join, from starting `tailscaled` to being connected, has 60 seconds.

### TUN or userspace

TUN mode is used when all three hold: `/dev/net/tun` exists, this process can open it read-write, and its effective capabilities include `CAP_NET_ADMIN`. No job variable changes the choice. If TUN mode was chosen and the join fails, the step fails; it does not fall back. The security assessment recommended userspace mode only. The owner keeps TUN because it gives transparent access to tailnet addresses; the separate-job rule above is the compensation.

TUN is the documented default for a consumer that reaches raw tailnet IPs, because a tool that ignores proxy variables works under TUN without changes. Proxy mode is the fallback for jobs that cannot run as root. The image runs as uid 65532, and `--cap-add` alone does not give a non-root process an effective capability. A GitHub Actions job enables TUN with:

```yaml
container:
  image: docker.io/sudtanj/dilu-runner@sha256:<digest>
  options: --user 0 --cap-add=NET_ADMIN --device=/dev/net/tun
```

This runs every step of the job as root. The owner chooses it per job. Without `--user 0` the step joins in proxy mode and raw TCP clients fail, so check that the join line says `(tun)`.

Otherwise `tailscaled` uses `--tun=userspace-networking` with SOCKS5 and HTTP proxies on one 127.0.0.1 port, and the wrapped command alone gets:

| Variable (upper and lower case) | Value |
|---|---|
| `ALL_PROXY` | `socks5://127.0.0.1:<port>` |
| `HTTP_PROXY`, `HTTPS_PROXY` | `http://127.0.0.1:<port>` |
| `NO_PROXY` | the job's value plus `localhost,127.0.0.1,::1` |

`NO_PROXY` can only list exceptions, so it cannot say "use the proxy for 100.64.0.0/10 only". Proxy-aware tools send their other traffic through the local proxy too. `tailscaled` is expected to dial non-tailnet destinations directly from the runner, so they stay reachable, at the cost of one local hop. AC 18 checks that expectation. Consequences to document:

- Tools that ignore proxy variables (raw TCP clients, most database drivers, OpenSSH without a `ProxyCommand`, Node's built-in client by default) cannot reach the tailnet. They need TUN.
- A job's own proxy variables are replaced for the wrapped command, with one warning line.

### What else can reach the tailnet

In both modes the whole network namespace of the job can reach the tailnet while the step runs. The proxy has no authentication and its port is visible in `/proc/*/cmdline`; on a host-network or Kubernetes runner, other containers share that loopback. The daemon socket is mode 0666: other users get read access, and the same user or root can change preferences, including turning `--shields-up` off. A compromised dependency inside a joined step reaches every granted port, holds the step's other secrets and can send them out. Run no `npm ci`, `pip install` or similar inside a joined step, and grant one port per ACL grant.

### Leave

On every exit after `tailscaled` started (success, command failure, join failure, `INT`, `TERM`, `HUP`), `dilu-env` runs `tailscale logout`, capped at 10 seconds, then stops `tailscaled` and waits for it. A signal is passed to the command. A logout failure prints one warning and does not change the exit code.

One watchdog subshell owns the daemon: it starts it, joins, reports the result to `dilu-env`, and then reads a pipe whose write end only `dilu-env` holds. On end of file it logs out, kills the daemon and prints any warning. `dilu-env` leaves by closing that end and waiting. So the same path covers a normal exit, a signal and `dilu-env` dying without its traps (`SIGKILL`, `kill -9 $PPID` from the command).

Signals cover only what reaches the process. GitHub starts container-job steps with `docker exec`, which does not forward `INT` or `TERM`, so a cancelled job, or a step that hits `timeout-minutes`, is expected to run no trap: the command keeps running, still joined, through later `always()` steps until the container is removed. A consumer adds this step directly after each joined step. It uses `always()` because a step timeout marks the step failed, not cancelled. After a normal exit no process matches and it returns at once:

```yaml
- if: always()
  shell: bash --noprofile --norc {0}
  run: |
    n=0
    for f in /proc/[0-9]*/cmdline; do
      mapfile -d '' a 2>/dev/null <"$f" || continue
      if [[ " ${a[*]} " == *"/dilu-env --dilu-run "* ]]; then p=${f%/cmdline}; kill -TERM "${p#/proc/}" && n=1; fi
    done
    if ((n)); then read -r -t 15 <> <(:) || true; fi
```

This step is untested until AC 22. A destroyed runner skips all cleanup; Tailscale removes ephemeral devices after they go offline, typically in 30 to 60 minutes.

### Logs

`dilu-env` prints only its own fixed lines about the tailnet: `dilu-env: tailnet joined (tun)` or `(proxy)`, `dilu-env: tailnet join failed: <reason>`, and warnings. `<reason>` is one of `daemon did not start`, `timeout`, `tailscale up exit N`. With Loki shipping on, the same lines also go to the `job="dilu"` stream. Output of `tailscale` and `tailscaled` is discarded, so a revoked secret, a missing tag, Tailnet Lock and an outage all read `tailscale up exit 1`; the README lists what to check.

In a joined step the masker also replaces, in the command's output, on the console and in Loki: any `*.ts.net` name, any address in `100.64.0.0/10` and any address in `fd7a:115c:a1e0::/48`. The command can still run `tailscale status` and print device short names and login emails, which are not masked. So a joined step in a public repo keeps Loki shipping on, and no workflow text holds a tailnet literal: GitHub prints `run:` and `env:` before `dilu-env` starts.

The key is masked in output like any secret but is not registered with `::add-mask::`, since the command never receives it.

### Size and contents

The cap becomes 96 MiB (100,663,296 bytes). The last `main` run printed 54,654,509 bytes (overlay2, Docker 28.0.4), which leaves 46.0 MB under the new cap and 12.4 MB under the old 64 MiB one.

The image gets one combined `tailscale`/`tailscaled` binary built in a golang stage from a wrapper module, `image/tailscale/go.mod` with a committed `go.sum`, verified by the Go checksum database, with unused features omitted. [Tailscale's docs](https://tailscale.com/kb/1207/small-tailscale) give about 23 MiB for a combined build, which would put the image near 79 MB. That is an estimate. The engineer must keep OAuth-secret auth keys, userspace networking and both outbound proxies in the build: minimal builds can omit them.

## Acceptance criteria

Criteria 1 to 17 and 23 to 26 are checks in `tests/run.sh`, run by `make test` with fake `tailscale` and `tailscaled` mounted over the real paths, as the fake `bws` and `curl` are. The fakes record argv, environment, the auth key read from the pipe, and start and stop events, and take failure and hang switches.

1. WHEN a step sets `DILU_TAILNET=1` and its loaded secrets include `TAILSCALE_OAUTH_CLIENT_SECRET` THE SYSTEM SHALL start `tailscaled`, join with the flags under Join, run the command after the join succeeded, and exit with the command's code.
2. WHEN `DILU_TAILNET` is unset or empty THE SYSTEM SHALL start no Tailscale process, set no proxy variable, print no Tailscale line and treat `TAILSCALE_OAUTH_CLIENT_SECRET` as any other secret.
3. WHEN `DILU_TAILNET=1` and the key is not loaded THE SYSTEM SHALL exit 65 without starting `tailscaled` or the command; WHEN `DILU_TAILNET` holds another value THE SYSTEM SHALL exit 64 before `bws` runs.
4. WHEN `DILU_TAILNET=1`, the job sets `TAILSCALE_OAUTH_CLIENT_SECRET` itself and Bitwarden does not supply it THE SYSTEM SHALL not use that variable and SHALL not run the command.
5. WHEN a step joins THE SYSTEM SHALL keep the secret out of the command's environment and out of every argv and environment of `tailscale` and `tailscaled`, deliver it through the pipe with the two query parameters, and mask it in command output.
6. WHEN the secret is empty, does not start with `tskey-client-`, or contains `?`, whitespace or a newline, THE SYSTEM SHALL exit 65 before starting `tailscaled`, printing the key name and no part of the value.
7. WHEN `tailscaled` exits early or `tailscale up` returns non-zero THE SYSTEM SHALL exit 69 without running the command, print one `tailnet join failed` line, and leave no daemon process.
8. WHEN the join has not finished after 60 seconds THE SYSTEM SHALL stop it, exit 69 and not run the command; a join that finishes within 55 seconds SHALL succeed.
9. WHEN the command exits non-zero THE SYSTEM SHALL run logout, stop `tailscaled` and exit with that code.
10. WHEN `INT`, `TERM` or `HUP` reaches the `dilu-env` process during the join or during the command THE SYSTEM SHALL end the command, run logout and stop `tailscaled` within 15 seconds, and exit non-zero. A signal that never reaches the process (a GitHub job cancel) is outside this criterion.
11. WHEN `tailscale logout` fails or hangs THE SYSTEM SHALL stop `tailscaled` within 15 seconds, print one warning and keep the command's exit code.
12. WHEN the fakes write a tailnet name, device name or marker string to stdout and stderr THE SYSTEM SHALL show none of it on the console or in the Loki bodies, with shipping off and on.
13. WHEN a joined step's command prints `host.example-tail.ts.net` (twice on one line, and at line start and end) THE SYSTEM SHALL replace each with `***`; `example.ts.network` and a bare `ts.net` SHALL stay unchanged.
14. WHEN the step joins in userspace mode THE SYSTEM SHALL set the proxy variables in the table for the command only: absent from `tailscale`, `tailscaled` and the Loki curl. An existing `NO_PROXY` value SHALL be kept, and an existing proxy variable SHALL produce one warning.
15. WHEN two `dilu-env` commands that join run at the same time THE SYSTEM SHALL give each its own socket and proxy port, trying up to 5 ports, and SHALL exit 69 for the one that finds none free. One ending SHALL not log out the other.
16. WHEN a secret or job variable tries to set the daemon path, socket, port or mode THE SYSTEM SHALL ignore it.
17. WHEN `make test` also runs the image with `--user 0 --cap-add=NET_ADMIN --device=$(TUN_DEVICE)` (default `/dev/net/tun`) THE SYSTEM SHALL choose TUN mode and set no proxy variable; as uid 65532 with the device present and no capability it SHALL choose userspace mode. WHEN `tailscale up` fails in TUN mode THE SYSTEM SHALL exit 69 without a userspace attempt. WHEN the host has no file at `TUN_DEVICE` THE SYSTEM SHALL fail `make test` if `CI=true` and skip these runs otherwise; a test points `TUN_DEVICE` at a missing path and expects the failure.

Image and live checks:

18. WHEN CI runs a new `make check-tailscale` on the built image THE SYSTEM SHALL show that the real binary starts in userspace mode without credentials, accepts every `tailscaled` and `tailscale up` flag named here, listens on the proxy port, and serves a proxied request to a public HTTPS site.
19. WHEN the image is 100,663,296 bytes or smaller THE SYSTEM SHALL pass `make check-size`, and WHEN it is one byte larger it SHALL fail. `check-size` SHALL print the Docker storage driver.
20. WHEN the Tailscale module does not match `go.sum` THE SYSTEM SHALL fail the image build.
21. WHEN the release workflow runs on a push to `main` THE SYSTEM SHALL, in a `tailnet-smoke` job bound to the `tailnet` environment with a two-entry matrix (proxy, tun), load only `TAILSCALE_OAUTH_CLIENT_SECRET`, set `DILU_TAILNET=1`, join the real tailnet in that mode, leave without a warning, print no `.ts.net` name or tailnet address, and fail if the daemon's peak memory exceeds the ceiling. The ceiling is provisionally 80 MiB and is then set to twice the first live peak. Pull request and tag runs SHALL not join. A test in `tests/` checks this workflow text.
22. WHEN the owner runs the first consumer job from `main` once in each mode THE SYSTEM SHALL connect to the granted host:port and be refused on a port that is not granted; and WHEN the owner cancels one run by hand, and lets another hit its step `timeout-minutes`, THE SYSTEM SHALL leave no command running and no `tag:ci` device in the admin console. This is the one manual release check. The plan records pass or fail only, with no host, address or port.
23. WHEN `dilu-env` is killed with `SIGKILL` after `tailscaled` started THE SYSTEM SHALL run logout and stop `tailscaled` within 15 seconds.
24. WHEN Loki shipping is on THE SYSTEM SHALL send the join lines, including a join failure, to the `job="dilu"` stream.
25. WHEN a joined step's command prints an address in `100.64.0.0/10` or `fd7a:115c:a1e0::/48` THE SYSTEM SHALL replace it with `***`; addresses outside those ranges SHALL stay unchanged. A 128 KiB line full of such addresses SHALL be masked, with no address left, within 5 seconds.
26. WHEN a joined step's command is a builtin that lists shell variables THE SYSTEM SHALL show it no copy of the key, and the key SHALL not appear in any `::add-mask::` line.
27. WHEN CI builds the image THE SYSTEM SHALL fail unless Trivy's package list holds `tailscale.com` at the version in `image/tailscale/go.mod`.
28. WHEN the release workflow runs on a `v*` tag THE SYSTEM SHALL tag the version only if the `main` push run for the same commit succeeded, including both `tailnet-smoke` matrix entries, read with `gh api` and `actions: read`; otherwise the `tag` job SHALL fail.

## Documentation and constitution changes

- `README.md`: a Tailscale section with the step example, the `options:` line and its root trade-off, the `(tun)` check, the proxy limits, the client-tool gap, the separate-job rule, the cancel cleanup step, the consumer guard below, the revocation runbook, the rollback order, the new size, a troubleshooting list for `tailscale up exit 1` and the manual bump for indirect Go modules.
- `.specify/memory/constitution.md` (3.0.0, because a MUST NOT is relaxed): 96 MiB cap; `tailscaled` allowed for the length of one `dilu-env` step; the key is never exported; the final image gains the Tailscale binary and a second Go program; a second token is stored in GitHub, as an environment secret; AC 8, AC 10 and the live release gate rely on network and wall-clock timing, which principle VI otherwise bans.

## Consumer guard (infrastructure repo follow-up)

`dilu-env` cannot see what triggered the job. A joined job (one that sets `DILU_TAILNET`, names `TAILNET_BWS_ACCESS_TOKEN`, or declares the `tailnet` environment) must:

- carry `if: github.ref == 'refs/heads/main' && contains(fromJSON('["push","schedule","workflow_dispatch"]'), github.event_name)`;
- declare `environment: tailnet`;
- set `BWS_ACCESS_TOKEN` on its joined steps from `secrets.TAILNET_BWS_ACCESS_TOKEN`, a name no other job reads;
- not run on a `self-hosted` runner;
- list its keys in `DILU_KEYS` on every `dilu-env` step (empty or absent is rejected);
- hold only an optional SHA-pinned checkout, its `dilu-env` steps and their cleanup steps, with no dependency install in any of them. The check for install commands matches a short word list (`npm`, `pip` and the like); it is a reminder, not a control, since `uvx`, `docker`, `go run` and others pass it.

A TUN step runs in its own job under the same rule. In a public repo a joined step keeps Loki shipping on. The repository of the self-hosted runner is never given the dedicated account's token.

Add these as a constitution rule in the infrastructure repo, with `tests/repo.sh` checks. That repo's principle II and its test allow only a `BWS_ACCESS_TOKEN` secret today, so both are amended to admit `TAILNET_BWS_ACCESS_TOKEN` in joined jobs. The guard is a second layer: a branch can edit its own workflow and test. The control that holds is the environment's branch policy.

## Owner setup (before the dilu pull request merges, or AC 21 fails)

1. Tailscale Access controls: add the tag. `tag:ci` owns no other tag and appears in no `ssh` or `autoApprovers` rule.

   ```json
   "tagOwners": { "tag:ci": ["autogroup:admin"] }
   ```

2. Grant only what CI needs, one named host and one port per grant, with your own names and ports in place of the placeholders:

   ```json
   "hosts": { "<service>": "<service-ip>" },
   "grants": [
     { "src": ["tag:ci"], "dst": ["<service>"], "ip": ["tcp:<port>"] }
   ]
   ```

3. Remove or narrow every rule whose source is `*`, including the default allow-all. Grants add up, so one such rule gives `tag:ci` everything it covers. Grant `tag:ci` no `autogroup:internet`, and let nothing connect to it. Add policy `tests` that deny `tag:ci` ports 22 and 6768 on the VM.
4. Reuse the existing OAuth client whose secret is in Bitwarden as `TAILSCALE_OAUTH_CLIENT_SECRET`. Add `tag:ci` to its tags; it needs the `auth_keys` write scope. dilu-env always asks for `tag:ci`, never the VM's tags.
5. Create a machine account for CI that no other workflow uses, and give it read access to the project that holds `TAILSCALE_OAUTH_CLIENT_SECRET` and the projects a joined job needs, including the Loki keys. Never add the key to the project that holds `DOCKERHUB_TOKEN`. The account can read every secret in those projects, and the OAuth secret can mint keys for every tag the client holds, including the VM's. A leak from CI therefore reaches as far as the VM's credentials do.
6. In GitHub, create the environment `tailnet` and store the CI machine account's token there as `TAILNET_BWS_ACCESS_TOKEN`, never as a repository secret. In dilu and in every consumer repo the deployment policy allows branch `main` only. Create the environment before the merge: GitHub creates a referenced but missing environment with no protection. Before a consumer repository gets a token, check that its GitHub plan enforces environment branch policies.
7. Protect dilu `main`. Then list the policy and check that `main` is its only entry: `gh api repos/sudtanj/dilu/environments/tailnet/deployment-branch-policies`.
8. If Tailnet Lock is on, new CI devices are not signed and the join will fail. This spec does not handle it.

### Revoking access

A holder of the secret can mint reusable, non-ephemeral keys for every tag the client holds, and those keys can outlive the secret. To cut CI off: remove `tag:ci` from the OAuth client, revoke every auth key it created for `tag:ci`, remove all `tag:ci` devices and rotate the CI machine account's token. If the secret leaked, also rotate the client secret and update `TAILSCALE_OAUTH_CLIENT_SECRET` in Bitwarden; the VM reads it only on its next fresh login.

### Rolling back to an older image

The order matters, because an older image ignores `DILU_TAILNET` and hands the secret to the command:

1. Remove the key from each consumer's `DILU_KEYS`, or disable the job.
2. Remove the CI machine account's read access to the project that holds the secret. Do not delete the secret: VM setup uses it.
3. Re-pin every consumer to the previous digest.

## Edge cases

| Group | Answer |
|---|---|
| Inputs | Empty, malformed, newline or `?` in the secret: AC 6. Absent, optional, job-planted: AC 2 to 4. Duplicate key: existing `bws` failure. Missing or non-numeric run id: `ci-local`. Unicode: N/A beyond AC 6, the value is otherwise passed as bytes. |
| State | First run: no state (`mem:`). No migration. Failure at daemon start, `up` or logout: AC 7, 8, 11. Retry: each run is a new device; the command is never re-run. `SIGKILL` of `dilu-env`: the watchdog, AC 23. |
| Time and concurrency | Join timeout AC 8, logout cap AC 11, signals AC 10, two callers AC 15. Device names collide across matrix jobs: Tailscale suffixes them. Clock skew breaks TLS and fails closed. A background process left by the command loses the tailnet when the step ends (document). |
| Resources | Disk full: nothing is written except the socket; a failure there is AC 7. The image has no `mkdir` or `rm`, so cleanup cannot depend on them. Daemon memory: ceiling in AC 21. Tailscale outage: AC 8. No unbounded growth, logs are discarded. |
| Permissions | Who can obtain the token: the environment branch policy, the dedicated account, then the consumer guard. What a holder reaches: more than the `tag:ci` ACL. The secret belongs to the reused OAuth client, so it can mint keys for every tag that client holds, including the VM's, and that ACL does not contain a leak. What code in the job reaches: see "Who is trusted with the key" and "What else can reach the tailnet". |
| UI | N/A, no UI. The console lines are listed under Logs. |

## Success metric

Hypothesis: a `dilu-runner` job can reach a granted tailnet service without a VM-side job runner or another image. Over the first 14 days of the first consumer job: at least 10 runs from `main`, at least 95% join on the first try (countable in Loki), no `tag:ci` device left in the admin console 2 hours after a run, and no tailnet or device name in any log. Missing console data means unknown, since nothing alerts on leftover devices. Today the count of successful runs is zero because it cannot be done. If no consumer job uses it within 30 days of release, remove it and go back to the 64 MiB image.

## Non-goals

- The self-hosted `gh-runner`; its tailnet block stays. That block covers only the direct route: the runner has public egress and could join over the internet with the token, so its repository never gets it.
- MagicDNS names. IPs only.
- SSH, HTTP or port-forward helpers, or any network client in the image.
- Subnet routes, exit nodes, inbound connections to the job.
- Configurable tag, hostname, key name, port or Tailscale flags.
- Staying joined across steps.
- Detecting the trigger event inside `dilu-env`.

## Assumptions

- The command not receiving the secret, log upload off, exit 69 for join failure, the 60 second join limit and the live smoke jobs are choices made here, beyond the owner's decisions.
- Tailnet targets are IPv4 100.x addresses.
- Hosted runners allow the outbound connections Tailscale needs (HTTPS to the control server and relays).

## Risks

- **No client tool.** The feature can ship and still be unusable for the first real job. The image is built first; the consumer pull request names the job, tool and mode before it merges.
- **Userspace mode reaches less than it seems.** Many tools ignore proxy variables. TUN fixes that and costs a root job container.
- **TUN is untested.** `--netfilter-mode=off` in a GitHub job container, with routes set over netlink, has not been tried. The source suggests it works. The `tun` smoke entry on `main`, after merge, is the first real test, because pull request CI only sees fakes and a bogus key. If it fails, the fallback is proxy mode only.
- **Code in the job can take the key.** The separate-job rule narrows this and does not remove it.
- **Cancel and step timeout.** Both are cleaned up only by the `if: always()` step, which is untested until AC 22.
- **Owner rights bypass the gate.** An agent or token with owner rights can change the environment policy or push to protected `main`.
- **Size and build.** The combined build may not fit or may drop a needed feature. Spike the build before the rest. The bigger image also pulls slower on every job, including the ones that never join.
- **Long-lived credential.** The reused OAuth secret can create devices with every tag its client holds, including the VM's, until revoked. The `tag:ci` ACL does not contain a leak.
- **Upkeep.** Tailscale releases often. Dependabot proposes bumps, and a fixable critical Trivy finding blocks all dilu releases.
- **Runner memory.** `tailscaled` is unmeasured against the 1 vCPU, 1 GB budget.
