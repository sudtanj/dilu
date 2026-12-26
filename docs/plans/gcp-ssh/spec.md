# dilu-gcp-ssh: run a command on a GCP VM over IAP SSH

Status: planned. Plan: `docs/plans/gcp-ssh/plan.md`. Research: `docs/plans/gcp-ssh/research.md` (nothing was built or run; the protocol details come from Google SDK source read through mirrors). Scope: new `cmd/dilu-gcp-ssh/`, `Dockerfile`, `Makefile`, `tests/run.sh`, `.github/workflows/release.yml`, `README.md`, `.specify/memory/constitution.md`.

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
  run: dilu-gcp-ssh --command 'sudo bash -s' < scripts/vm/setup.sh
```

It runs your command on the VM, streams your script to its stdin, prints its output, and exits with the remote exit status.

## Smallest version worth shipping

One static Go binary, one command per run, no reconnect. No flags beyond `--command`. Everything else in the decided flow below is required, because each step is a security control or an unavoidable API call.

## Success metric

Hypothesis, no usage data. The infra `vm-setup` job runs `scripts/vm/setup.sh` through `dilu-gcp-ssh` inside `dilu-runner` on its first live run or on the second after one fix for a live-only unknown (see "Live-only unknowns" in the plan). Check: that job is green on `main`, and the image stays under 64 MiB.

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
| `GCP_SA_KEY` | service account JSON key on one line | JSON object, `type` is `service_account`, has `client_email` and `private_key`; at most 64 KiB |
| `GCP_PROJECT_ID` | project ID | `^[a-z][-a-z0-9]{4,28}[a-z0-9]$` |
| `GCP_ZONE` | zone | `^[a-z]+-[a-z]+[0-9]+-[a-z]$` |
| `GCP_VM_NAME` | instance name | `^[a-z]([-a-z0-9]{0,61}[a-z0-9])?$` |

Names are fixed; there are no flags to rename them. Surrounding whitespace is trimmed from the three plain values, not from the key. A missing, empty or malformed variable is a usage error that names the variable and never prints its value. The service account is the OS Login user, so the tool reads its email from the key.

### Flow

1. Read and check the configuration. Clear `SSL_CERT_FILE` and `SSL_CERT_DIR` from the process before any TLS use.
2. Exchange the key for an OAuth access token (scope `cloud-platform`). Tokens last about an hour; the run asks for a fresh one on every tunnel dial.
3. Read the VM's SSH host keys from its guest attributes (`hostkeys/`). Fail closed when there are none. No trust on first use, no `known_hosts`, no flag to skip this.
4. Generate a fresh ed25519 key pair in memory.
5. Import the public key into OS Login for the service account, project-scoped, with an expiry 10 minutes ahead. Take the POSIX username from the response; never construct it.
6. Open the IAP relay websocket to port 22 of the VM and wait for the relay's session ID frame.
7. SSH over the relay with the generated key, accepting only the pinned host keys.
8. Open a session without a PTY and run the command, streaming stdin, stdout and stderr.
9. Pass the remote exit status through unchanged. Remote death by signal N exits `128+N`.
10. In every case that got as far as step 5, delete the OS Login key (best effort, own 10 s timeout, failure is a warning).

The key pair, token and service account key stay in memory. The tool writes no file, including temp files and `known_hosts`.

### Retries

Only before the remote command starts. The pre-start budget is 60 seconds from the end of step 1, with 5 seconds between tries, covering steps 2 to 7 (each stage retries itself, not the stages before it). Retried: network errors, HTTP 5xx and 429, relay close codes 1006, 4003 and 4077, and an SSH authentication failure right after the key import (propagation delay). Not retried: HTTP 401, 403 and 404 on a REST or handshake call, relay close codes 4033 and 4047, a missing or mismatched host key, a malformed relay frame. Close code 4004 refreshes the token and redials once.

After the command starts (`Session.Start` is called) there is no retry, ever. A dropped transport there is exit 206.

### Exit codes

Remote exit statuses pass through, so any code can collide. The tool uses 200 to 207, above every shell and signal code (up to 192) and clear of `ssh` (255), sysexits (64 to 78, which `dilu-env` uses) and common tool codes. Every tool-originated failure prints exactly one line, `dilu-gcp-ssh: error[CLASS]: DETAIL`, so a remote exit of 200 to 207 is told apart by the absence of that line. A nonzero remote status prints `dilu-gcp-ssh: remote exit N`.

| Code | CLASS | When |
|---|---|---|
| 0 to 199 | none | remote status, passed through (signal death is `128+N`) |
| 200 | `usage` | bad flag or argument, or bad or missing variable |
| 201 | `auth` | token exchange fails, HTTP 401 or 403 from OS Login, compute or the relay, close code 4033 |
| 202 | `hostkey` | no guest-attribute host keys, an unparsable key, or the server key is not among them |
| 203 | `tunnel` | relay handshake or protocol failure, close code 4003, 4047 or 4077 after retries, pre-start budget used up on network errors |
| 204 | `ssh` | SSH handshake, authentication, session or exec request fails before the command ran |
| 205 | `status` | the remote command ended without an exit status or signal |
| 206 | `lost` | the transport dropped, a keepalive timed out, or the tool was interrupted after the command started: remote state unknown |
| 207 | `internal` | a bug (recovered panic) |

Interrupt (SIGINT or SIGTERM) before the command starts: delete the key, exit `128+N`. After it starts: close the connection, delete the key, exit 206.

### Never printed

The service account key, its private key, the access token, the generated private key, and the raw bodies of error responses. Messages name a variable (`GCP_SA_KEY is not set`) and may include an HTTP status plus the `status` and `message` fields of Google's error JSON, cut to 200 characters. A last-pass scrub replaces any occurrence of the key material and token in a message with `***`.

### Network

Go's built-in resolver and the system CA bundle in the image. Proxy environment variables are ignored (v1), as `dilu-env`'s curl does. IAP caps an idle session at one hour; a 30-second SSH keepalive keeps an idle command alive.

## Acceptance criteria

Each is a Go unit or integration test run by `docker build` (see plan, Test plan), unless it says shell.

1. A happy run: the fake services see the token request, the guest-attribute call, one OS Login import with `projectId`, an expiry between 9 and 11 minutes ahead and the public key, one relay dial with the right query, headers and subprotocol, and one SSH login as the username from the import response. The command string arrives unchanged. Remote stdout and stderr land on the matching local streams. The exit is 0 and the fake sees one OS Login delete with the fingerprint from the import response.
2. Stdin of 5 MiB of random bytes, with a remote command that echoes it back, round-trips byte-identical; the relay frames never exceed 16384 payload bytes and the client ACKs by the rule in research section 3.
3. Remote exit 7 gives 7. Remote death by `TERM` gives 143. Remote exit without any status gives 205. A relay close after the command started gives 206 and the delete still runs.
4. Each missing, empty or malformed variable gives 200 and a message that names the variable and contains none of the values. `--command` missing, empty or repeated, and an unknown flag, give 200.
5. A key whose `type` is not `service_account` gives 200 (this blocks `external_account` and `authorized_user` credentials, which can make the library read files or call other URLs).
6. The token endpoint answering 400 or 401 gives 201. The OS Login import answering 403 gives 201 with no retry. 503 twice then 200 succeeds.
7. Guest attributes empty, 404, or holding only unparsable keys give 202 before any key is imported. The server presenting a key not in the list gives 202 and no command runs. The tool offers only the pinned key algorithms (never `ssh-rsa` with SHA-1).
8. Relay close 4033 gives 201; 4047 gives 203; 4003 twice then success succeeds; 4004 once refreshes the token and succeeds; a first frame that is not the session ID, a DATA frame over 16384 bytes, and a server ACK above the bytes sent each give 203. Unknown frame tags are ignored.
9. SSH authentication refused twice and then accepted succeeds within the budget. Refused for the whole budget gives 204.
10. The 60-second budget and the 5-second sleeps run on an injected clock, so retry tests take milliseconds.
11. A run that fails after step 5 still deletes the key once. A failing delete prints one warning and does not change the exit code.
12. No test output, in any scenario, contains the canary private key, key JSON, token or generated key. (Property test, see plan.)
13. The key stays out of every process: no file appears in a temp dir for the run, checked by running the happy path with `TMPDIR` and `HOME` pointed at an empty directory and asserting it stays empty.
14. Shell tests in `tests/run.sh`, run in the built image: no arguments gives 200 and a line naming `--command`; with `--command x` and no `GCP_SA_KEY` gives 200 naming `GCP_SA_KEY`; under `dilu-env` the exit code 200 passes through.
15. `make image` fails when a Go test, `go vet` or `gofmt -l` fails. The built binary is static (`CGO_ENABLED=0`, `-trimpath` in its build info), is at `/usr/local/bin/dilu-gcp-ssh`, and runs as `nonroot` in the final image. `make check-size` still passes at 64 MiB.
16. The release smoke job runs `dilu-gcp-ssh` from the pushed image with no variables and sees exit 200.

## Edge cases checklist

Answered in the plan. Summary of the ones that shape behaviour: a command with newlines or non-UTF-8 bytes, and a script on stdin with any bytes including NUL, pass through (the tool does not interpret them); a stdin that never reaches EOF hangs by design and is documented; the remote exiting while stdin is still being written closes the stdin copy without failing the run; two runs at once use two different keys and do not interfere.

## Constitution amendments (same PR, version 2.2.0)

See the plan, "Constitution amendment". Summary: Principle VIII lets one Go binary into the final stage and its pinned build stage into the Dockerfile; Principle VI adds Go tests with in-process fakes; Principles II, IV and V gain one line each for `dilu-gcp-ssh`; the Scope section adds the tool.

## Non-goals

- Reconnect after a dropped relay (the protocol supports it; v1 does not). A drop mid-run is exit 206.
- A PTY, interactive sessions, port forwarding, file copy, `scp`/`sftp`, agent forwarding.
- Several commands or hosts per run, or an inventory.
- Any credential other than a service account JSON key. No metadata server, no Workload Identity Federation, no `gcloud` config.
- Non-OS Login VMs, project-level SSH metadata keys, VMs without guest attributes.
- Renaming the four variables, extra flags, a verbose mode, `--version`.
- Proxy support, IPv6-only tunnels, a non-default network interface (`nic0` is fixed).
- A Go toolchain in the final image.

## Assumptions

- The VM has `enable-oslogin=TRUE` and `enable-guest-attributes=TRUE` and has published host keys (the infra bootstrap enabled both after VM creation; see Live-only unknowns).
- The service account holds `roles/iap.tunnelResourceAccessor`, `roles/compute.osAdminLogin` and `roles/compute.viewer` as the infra bootstrap grants them, and the firewall allows `35.235.240.0/20` to tcp:22.
- Passwordless sudo for OS Login admins, as with the stock images.
- The distroless base ships `/etc/ssl/certs/ca-certificates.crt`. `make check-tls` already proves this for curl.
- Runners reach `oauth2.googleapis.com`, `oslogin.googleapis.com`, `compute.googleapis.com` and `tunnel.cloudproxy.app` on 443.

## Risks

- The relay protocol is reimplemented from Google SDK source read through mirrors and two third-party clients. A framing detail may be wrong until a live run.
- Pinning host keys from guest attributes proves the key reached the VM's metadata through Google, not that the VM is clean: anything on the VM that reaches the metadata server can write guest attributes.
- With no reconnect, a relay drop during a long command fails the job with the remote state unknown. The remote script must be safe to run twice.
- `GCP_SA_KEY` sits in the process environment of everything in the step that loads it. Keep the step small and give the service account only the roles above.
- The Go dependency set (about three modules) adds supply chain surface that the shell-only image did not have. `go.sum` pins it and Trivy scans the Go build info.

## Open questions

None blocking. The next version number is a proposal in the plan.
