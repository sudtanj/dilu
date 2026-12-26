# dilu-gcp-ssh: run a command on a GCP VM over IAP SSH

Status: planned (revision 2, after the devops, critic and security reviews). Plan: `docs/plans/gcp-ssh/plan.md`. Research: `docs/plans/gcp-ssh/research.md` (nothing was built or run; the protocol details come from Google SDK source read through mirrors). Scope: new `cmd/dilu-gcp-ssh/`, `Dockerfile`, `tests/run.sh`, `.github/workflows/release.yml`, `.github/dependabot.yml`, `README.md`, `.specify/memory/constitution.md`; a follow-up in the infra repo.

## Who it is for

The owner of a Dilu pipeline (one person) whose infra repo must run a setup script on a GCP VM from CI. The infra constitution allows only `dilu-runner` as a job image. The image has no `gcloud` and no `ssh`, and `gcloud` (about 240 MB) would break the 64 MiB budget.

## Problem

The VM accepts SSH only through Google's Identity-Aware Proxy (IAP) TCP relay, with OS Login for accounts. Today only `gcloud compute ssh --tunnel-through-iap` does that. A job in `dilu-runner` cannot run it, so the `vm-setup` job in the infra repo cannot use the image its own constitution requires.

## Announcement

`dilu-gcp-ssh` ships in `dilu-runner`. Load four secrets with `dilu-env`, then run one command:

```yaml
- shell: dilu-env bash --noprofile --norc -euo pipefail {0}
  env:
    BWS_ACCESS_TOKEN: ${{ secrets.BWS_ACCESS_TOKEN }}
    DILU_KEYS: "GCP_SA_KEY GCP_PROJECT_ID GCP_ZONE GCP_VM_NAME"
  run: dilu-gcp-ssh --command 'sudo timeout -k 10 840 bash -c "$(cat)"' < scripts/vm/setup.sh
```

It runs your command on the VM, streams your script to its stdin, prints its output, and exits with the remote exit status.

## Smallest version worth shipping

One static Go binary, one command per run, no reconnect. No flags beyond `--command`. Everything else in the decided flow below is required, because each step is a security control or an unavoidable API call.

## Success metric

Hypothesis, no usage data. The infra `vm-setup` job runs `scripts/vm/setup.sh` through `dilu-gcp-ssh` inside `dilu-runner`, and the image was tagged only after the owner ran the CI-built image once against the real VM and that run passed (plan step 8b). Check: that job is green on `main`, and the image stays under 64 MiB.

## Behaviour

### Invocation

```
dilu-gcp-ssh --command CMD
```

- `--command CMD` is required, one non-empty string, run by the remote user's login shell as an SSH `exec` request. No PTY is allocated.
- Stdin is streamed to the remote command's stdin until EOF, then the remote stdin is closed. Redirect `</dev/null` if the command reads nothing: a stdin that never reaches EOF is forwarded forever.
- Remote stdout goes to local stdout and remote stderr to local stderr, separately and unmodified.
- The tool's own lines go to stderr, one line each, and begin with `dilu-gcp-ssh:`.
- Any other flag, a positional argument, or a repeated `--command` is a usage error.

### Configuration (environment only)

| Variable | Content | Check |
|---|---|---|
| `GCP_SA_KEY` | service account JSON key on one line | JSON object, `type` is `service_account`, has `private_key` and a `client_email` matching `^[a-z][a-z0-9-]{4,28}[a-z0-9]@[a-z][-a-z0-9]{4,28}[a-z0-9]\.iam\.gserviceaccount\.com$`; at most 64 KiB |
| `GCP_PROJECT_ID` | project ID | `^[a-z][-a-z0-9]{4,28}[a-z0-9]$` |
| `GCP_ZONE` | zone | `^[a-z]+-[a-z]+[0-9]+-[a-z]$` |
| `GCP_VM_NAME` | instance name | `^[a-z]([-a-z0-9]{0,61}[a-z0-9])?$` |

Names are fixed; there are no flags to rename them. Surrounding whitespace is trimmed from the three plain values, not from the key. A missing, empty or malformed variable is a usage error that names the variable and never prints its value. The service account is the OS Login user, so the tool reads its email from the key.

### Flow

0. Before anything else: disable core dumps and same-user reads of the process (`RLIMIT_CORE` 0, `PR_SET_DUMPABLE` 0).
1. Read and check the configuration. Build one HTTP and TLS client for all egress: no proxy, no redirects, TLS 1.2 or later, roots only from `/etc/ssl/certs/ca-certificates.crt`. A missing or empty bundle is a failure, never a fallback to other roots.
2. Exchange the key for an OAuth access token (scope `cloud-platform`). Tokens last about an hour; the run asks for a fresh one on every tunnel dial.
3. Read the VM's SSH host keys from its guest attributes (`hostkeys/`). Only `ssh-ed25519` keys count; certificates are ignored. Fail closed when there are none. No trust on first use, no `known_hosts`, no flag to skip this.
4. Generate a fresh ed25519 key pair in memory.
5. Import the public key into OS Login for the service account, project-scoped, with an expiry 5 minutes ahead. Take the POSIX username from the response; never construct it. Find our key in the response by key blob, not by string.
6. Open the IAP relay websocket to port 22 of the VM and wait for the relay's session ID frame.
7. SSH over the relay with the generated key, accepting only the pinned host keys.
8. Open a session without a PTY and run the command, streaming stdin, stdout and stderr.
9. Pass the remote exit status through unchanged. Remote death by signal N exits `128+N`.
10. In every case that got as far as step 5, delete the OS Login key once, by the fingerprint from the import response (best effort, own 10 s context that a cancel cannot shorten, failure is a warning). If the process is killed, the expiry is the backstop.

The key pair, token and service account key stay in memory. The tool writes no file, including temp files, `known_hosts` and core dumps.

### Retries

Only before the remote command starts. The pre-start budget is 60 seconds from the end of step 1, with 5 seconds between tries, covering steps 2 to 7 (each stage retries itself, not the stages before it). The relay dial and the SSH handshake are capped at 15 seconds each per attempt, so a failing stage always gets at least two attempts. Retried: network errors, HTTP 5xx and 429, relay close codes 1006, 4003 and 4077, and an SSH authentication failure right after the key import (propagation delay). Not retried: HTTP 400, 401, 403 and 404 on a REST or handshake call, relay close codes 4033 and 4047, a missing or mismatched host key, a malformed relay frame. Close code 4004 refreshes the token and redials once.

After the command starts (`Session.Start` is called) there is no retry, ever. A dropped transport there is exit 206.

### Exit codes

Remote exit statuses pass through, so any code can collide. The tool uses 200 to 207, above every shell and signal code (up to 192). A remote script can still exit with 200 to 207, 255 or a sysexits code (64 to 78, which `dilu-env` also uses). A consumer decides success by exit 0 alone and treats those codes as ambiguous. Every tool-originated failure prints exactly one line, `dilu-gcp-ssh: error[CLASS]: DETAIL`; its absence tells a remote 200 to 207 apart, but a compromised VM can forge that line, so remote output and status are trusted exactly as far as the VM is. A nonzero remote status prints `dilu-gcp-ssh: remote exit N`.

| Code | CLASS | When |
|---|---|---|
| 0 to 199 | none | remote status, passed through (signal death is `128+N`) |
| 200 | `usage` | bad flag or argument, or bad or missing variable |
| 201 | `auth` | token exchange fails, HTTP 401 or 403 from OS Login, compute or the relay, close code 4033 |
| 202 | `hostkey` | no guest-attribute ed25519 host keys, an unparsable key, or the server key is not among them |
| 203 | `tunnel` | relay handshake or protocol failure, close code 4003, 4047 or 4077 after retries, pre-start budget used up on network errors |
| 204 | `ssh` | SSH handshake, authentication, session or exec request fails before the command ran |
| 205 | `status` | the remote command ended without an exit status or signal, or reported a status above 255 |
| 206 | `lost` | the transport dropped (including mid-run, even if no status arrived), a keepalive timed out, or the tool was interrupted after the command started: remote state unknown |
| 207 | `internal` | a bug (recovered panic), or a failed hardening call or CA bundle load |

Exit 0 only when the remote sent an explicit `exit-status 0`. Interrupt (SIGINT or SIGTERM) before the command starts: delete the key, exit `128+N`. After it starts: close the connection, delete the key, exit 206. Under `dilu-env` (no `trap`, no `exec`) the runner's cancel signal may not reach the tool. Cleanup then does not run and the 5-minute expiry is the only backstop.

### Never printed

The service account key, its private key (JSON-escaped and PEM forms and their base64 lines), the access token, the generated private key, `private_key_id`, `client_id`, the service account email, the OS Login username, and the raw bodies of error responses (OAuth error text embeds the body). Messages name a variable (`GCP_SA_KEY is not set`) and may include an HTTP status plus the `status` and `message` fields of Google's error JSON, with control characters, newlines and a leading `::` removed, cut to 200 characters. A panic prints a fixed line, never the panic value. The scrub sits on the writer that carries every tool line and replaces key material with `***`. Tool lines print after the remote streams have closed, on a fresh line.

### Network

Go's built-in resolver and the CA bundle file in the image. Proxy and CA environment variables are ignored (v1), redirects are never followed, and the `token_uri` in the key is ignored. IAP caps an idle session at one hour; a 30-second SSH keepalive keeps an idle command alive.

## Acceptance criteria

Each is a Go unit or integration test run by `docker build` (see plan, Test plan), unless it says shell.

1. A happy run: the fake services see the token request, the guest-attribute call, one OS Login import with `projectId`, an expiry between 4 and 6 minutes ahead and the public key, one relay dial with the right query, headers and subprotocol, and one SSH login as the username from the import response. The command string arrives unchanged. Remote stdout and stderr land on the matching local streams. The exit is 0 and the fake sees one OS Login delete with the fingerprint from the import response.
2. Stdin of 5 MiB of random bytes, with a remote command that echoes it back, round-trips byte-identical; the DATA frames the tool sends never exceed 16384 payload bytes and the client ACKs by the rule in research section 3. A received DATA frame up to the 64 KiB read limit is accepted.
3. Remote exit 7 gives 7. Remote death by `TERM` gives 143. Remote exit without any status gives 205, as does a status above 255 (256 never becomes 0). A relay close after the command started gives 206 and the delete still runs, including when no status arrived.
4. Each missing, empty or malformed variable gives 200 and a message that names the variable and contains none of the values. `--command` missing, empty or repeated, and an unknown flag, give 200.
5. A key whose `type` is not `service_account` gives 200 (this blocks `external_account` and `authorized_user` credentials, which can make the library read files or call other URLs).
6. The token endpoint answering 400 or 401 gives 201. The OS Login import answering 403 gives 201 with no retry. 503 twice then 200 succeeds.
7. Guest attributes empty, 404, with an empty value, or holding no usable `ssh-ed25519` key give 202 before any key is imported. The server presenting a key not in the list, including a stale list after a VM rebuild, gives 202 and no command runs. The tool offers only `ssh-ed25519`.
8. Relay close 4033 gives 201; 4047 gives 203; 4003 twice then success succeeds; 4004 once refreshes the token and succeeds; a first frame that is not the session ID, a frame shorter than its header, and a `len` that does not match the message size each give 203. Unknown frame tags and server ACKs are ignored.
9. SSH authentication refused twice and then accepted succeeds within the budget. Refused for the whole budget gives 204.
10. The 60-second budget and the 5-second sleeps run on an injected clock, so retry tests take milliseconds. A first attempt that spends its full 15 s dial and 15 s handshake still leaves a second attempt.
11. A run that fails after step 5 still deletes the key once. A failing delete prints one warning and does not change the exit code.
12. No test output, in any scenario (including a panic, a truncated key JSON and a 4xx whose body echoes the assertion), contains the canary private key, key JSON, token, generated key or other material listed under "Never printed". (Property test, see plan.)
13. The key stays out of every process: no file appears in a temp dir for the run, checked by running the happy path with `TMPDIR` and `HOME` pointed at an empty directory and asserting it stays empty.
14. Shell tests in `tests/run.sh`, run in the built image: no arguments gives 200 and a line naming `--command`; with `--command x` and no `GCP_SA_KEY` gives 200 naming `GCP_SA_KEY`; under `dilu-env` the exit code 200 passes through.
15. `make image` fails when a Go test, `go vet`, `gofmt -l` or `govulncheck` fails. The built binary is static (`CGO_ENABLED=0`, `-trimpath` in its build info), is at `/usr/local/bin/dilu-gcp-ssh`, and runs as `nonroot` in the final image. `make check-size` still passes at 64 MiB.
16. The release smoke job runs `dilu-gcp-ssh` from the pushed image with no variables and sees exit 200.
17. Hardening: a redirect from any Google endpoint is not followed; a key whose `token_uri` names another server causes no request to it; a proxy variable causes no request to the proxy; a missing or empty CA bundle exits 207; the package source contains none of the banned constructs (default HTTP client, proxy from environment, skipped TLS or host key verification, `os/exec`, environment enumeration, file creation, build tags) and reads only the four `GCP_*` variables.

## Edge cases checklist

Answered in the plan. Summary of the ones that shape behaviour: a command with newlines or non-UTF-8 bytes, and a script on stdin with any bytes including NUL, pass through (the tool does not interpret them); a stdin that never reaches EOF hangs by design and is documented; the remote exiting while stdin is still being written closes the stdin copy without failing the run; two runs at once use two different keys and do not interfere.

## Constitution amendments (same PR, version 2.2.0)

See the plan, "Constitution amendment". Summary: Principle VIII lets one Go binary into the final stage and its pinned build stage into the Dockerfile; Principle II gains one clause (core dumps count as files); the Scope section adds the tool; Development Workflow names the Go checks.

## Non-goals

- Reconnect after a dropped relay (the protocol supports it; v1 does not). A drop mid-run is exit 206.
- A PTY, interactive sessions, port forwarding, file copy, `scp`/`sftp`, agent forwarding.
- Several commands or hosts per run, or an inventory.
- Any credential other than a service account JSON key. No metadata server, no Workload Identity Federation (recorded as the v2 replacement for the long-lived key), no `gcloud` config.
- Non-OS Login VMs, project-level SSH metadata keys, VMs without guest attributes.
- Renaming the four variables, extra flags, a verbose mode, `--version`.
- Proxy support, RSA or ECDSA host keys, IPv6-only tunnels, a non-default network interface (`nic0` is fixed).
- A Go toolchain in the final image.

## Assumptions

- The VM has `enable-oslogin=TRUE` and `enable-guest-attributes=TRUE` and has published ed25519 host keys (the infra bootstrap enabled both after VM creation, so one reboot may be needed; the bootstrap checks and says so).
- The service account holds `roles/iap.tunnelResourceAccessor`, `roles/compute.osAdminLogin` and a custom role with `compute.instances.get` and `compute.instances.getGuestAttributes` on the VM, as the infra bootstrap grants them after plan step 10a, and the firewall allows `35.235.240.0/20` to tcp:22.
- Passwordless sudo for OS Login admins, as with the stock images.
- The distroless base ships `/etc/ssl/certs/ca-certificates.crt`. `make check-tls` already proves this for curl.
- Runners reach `oauth2.googleapis.com`, `oslogin.googleapis.com`, `compute.googleapis.com` and `tunnel.cloudproxy.app` on 443.

## Risks

- The relay protocol is reimplemented from Google SDK source read through mirrors and two third-party clients. A framing detail may be wrong until the live run before tagging (plan step 8b).
- Pinning host keys from guest attributes proves the key reached the VM's metadata through Google, not that the VM is clean: anything on the VM that reaches the metadata server can write guest attributes.
- With no reconnect, a relay drop during a long command fails the job with the remote state unknown. The remote script must be safe to run twice.
- `GCP_SA_KEY` sits in the process environment of everything in the step that loads it. It is also in `/proc/<pid>/environ` of the step's shells. Keep the step to the one `dilu-gcp-ssh` line and give the service account only the roles above. Whoever can merge to the infra `main` branch gets the key and root on the VM; the GitHub settings in the plan's owner tasks are the control.
- The Go dependency set (about three modules) adds supply chain surface that the shell-only image did not have. `go.sum` pins it, Trivy scans the Go build info, `govulncheck` runs in the build and Dependabot proposes bumps.

## Open questions

None blocking. The next version number is a proposal in the plan.
