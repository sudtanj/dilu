# dilu-ssh: run a command over SSH on a tailnet host

Status: spec, 2026-12-30, with the devops, security and critic reviews folded in (see `plan.md`, Assessments). Nothing was built or run. Based on the tailnet join in `docs/plans/tailscale/spec.md`.

## Problem

A `dilu-env` step with `DILU_TAILNET: "1"` can reach a tailnet address, but the image has no SSH client. `dilu-gcp-ssh` only reaches a GCP VM through IAP with a service account key. The owner wants a CI step to run a command on a tailnet host that takes password SSH. The first use is a read-only health script.

## Scope

A static Go binary, `dilu-ssh`, at `/usr/local/bin/dilu-ssh` in `dilu-runner`:

```
dilu-ssh --host IP [--port P] --user U --command CMD
```

| Variable | Required | Meaning |
|---|---|---|
| `DILU_SSH_PASSWORD` | yes | The password |
| `DILU_SSH_HOST_KEY` | see AC 13 | The server's public key, one `authorized_keys` line |
| `ALL_PROXY` | no | Set by `dilu-env` in proxy mode |

Stdin streams to the command, stdout and stderr stay separate, and a remote exit status of 0 to 199 passes through.

```yaml
jobs:
  health:
    if: github.ref == 'refs/heads/main' && contains(fromJSON('["schedule","workflow_dispatch"]'), github.event_name)
    runs-on: ubuntu-24.04
    environment: tailnet
    timeout-minutes: 10
    container:
      image: docker.io/sudtanj/dilu-runner@sha256:<digest>
      # Proxy mode: actions/checkout writes the workspace as the runner user, and the image runs as 65532.
      options: --user 1001
      # TUN mode instead: --user 0 --cap-add=NET_ADMIN --device=/dev/net/tun
    steps:
      - uses: actions/checkout@<commit-sha>
      - shell: dilu-env bash --noprofile --norc -euo pipefail {0}
        env:
          BWS_ACCESS_TOKEN: ${{ secrets.TAILNET_BWS_ACCESS_TOKEN }}
          DILU_KEYS: "TAILSCALE_OAUTH_CLIENT_SECRET HOST_SSH_USER HOST_SSH_PASSWORD HOST_SSH_HOST_KEY HOST_TAILSCALE_IP HOST_SSH_PORT?"
          DILU_TAILNET: "1"
        run: |
          DILU_SSH_PASSWORD=$HOST_SSH_PASSWORD DILU_SSH_HOST_KEY=$HOST_SSH_HOST_KEY \
            dilu-ssh --host "$HOST_TAILSCALE_IP" --port "${HOST_SSH_PORT:-22}" \
            --user "$HOST_SSH_USER" --command 'bash -s' < scripts/health.sh
      # Then the if: always() cleanup step from "Cancelled jobs" in the README, unchanged.
```

`dilu-env` does not load Bitwarden keys that start with `DILU_`, so the step maps them with the assignments shown. With `dilu-env --` outside a `shell:` line, put the same assignments inside `bash -c`.

The owner gets the pin from the host's console or an already trusted session with `cat /etc/ssh/ssh_host_ed25519_key.pub`, and stores that one line as `HOST_SSH_HOST_KEY`.

## Acceptance criteria

1. With a correct password and pin, `dilu-ssh` runs `--command` as one SSH `exec` request without a PTY, byte for byte. A remote status of 0 to 199 is the exit code. A nonzero status prints `dilu-ssh: remote exit N`. A status of 200 to 255 prints that line and exits 205.
2. Stdin reaches the command unchanged, including NUL bytes and input of 5 MiB. Stdout and stderr stay separate. A command that exits before stdin ends does not hang the tool.
3. `--host`, `--user` and `--command` are required and non-empty; `--port` defaults to 22 and must be 1 to 65535. Each flag may appear once. Surrounding whitespace is trimmed from `--host` and `--port`. `--host` must be an IPv4 or IPv6 address without a zone. `--user` holds no carriage return or newline. The password is not trimmed or changed. `DILU_SSH_PASSWORD` must be non-empty. Any violation exits 200 before any network use, and the line names the flag or variable.
4. There is no password flag. The password appears in no argv, no line `dilu-ssh` prints, and no file. The binary starts no process (`os/exec` is banned by test).
5. A `DILU_SSH_HOST_KEY` that is not empty exits 200 before dialing when it still holds a newline after trimming, does not parse as one public key, has options (a `known_hosts` line) or is a certificate.
6. With a pin, only that key is accepted. A server with another key, or no key of the pinned type, exits 202 before the password is sent.
7. With `ALL_PROXY` set to `socks5://` or `socks5h://` on a loopback address with a port, the connection goes through that proxy. Any other non-empty `ALL_PROXY` exits 200.
8. A wrong password, or a server that offers only `keyboard-interactive`, exits 201 after at most one password attempt. A server that disconnects over authentication failures exits 204. Only the TCP or SOCKS5 connect is retried; nothing from the SSH handshake on is.
9. Exit codes for the tool's own failures: 200 usage, 201 auth, 202 hostkey, 203 tunnel (TCP or proxy connect failed), 204 ssh (handshake, session or exec failed before the command ran), 205 status (no exit status, or 200 and above), 206 lost (connection dropped, stdin read error, failed output write or signal after the command started), 207 internal. A signal before the command starts exits 128+N, and a second signal exits 128+N at once.
10. Every failure except a forced exit on a second signal prints a `dilu-ssh: error[CLASS]: DETAIL` line where DETAIL is a constant. No line `dilu-ssh` prints holds an argument, the host, port, user, password, host key, a Go error string, the server's banner or its exit message. The flag package's output is discarded.
11. Time limits: each connect attempt 10 s, retried after a 2 s pause for at most 30 s in total (a new ephemeral node may not be in the peer's netmap yet; a host that is off fails with 203 within 30 s), SSH handshake with authentication 15 s, session setup and exec 15 s, keepalive every 30 s with 15 s for the reply. The command itself has no limit.
12. The image holds `dilu-ssh`, stays at or under 96 MiB, and its build runs `gofmt`, `go vet` and `go test` for it. The release workflow runs `govulncheck` and `go test -race` for it, the smoke job runs it once without configuration, and `make check-tailscale` runs it through the real `tailscaled` SOCKS5 port.
13. `DILU_SSH_HOST_KEY` may be unset or blank when `--host` is a Tailscale address (IPv4 in `100.64.0.0/10` outside `100.100.100.0/24`, or IPv6 in `fd7a:115c:a1e0::/48`), `ALL_PROXY` is unset and the interface `tailscale0` exists and is up. Otherwise it exits 200 before dialing. In this mode `dilu-ssh` accepts any host key, after it checks that the connection's source address belongs to `tailscale0`. A connection with another source address is closed before the handshake, retried like a failed connect, and ends as 203.

## Edge cases

| Case | Behaviour |
|---|---|
| Password with spaces, quotes, `$`, Unicode or a trailing newline | Sent as the exact bytes of the variable |
| `HOST_SSH_PORT` absent | The caller passes `${HOST_SSH_PORT:-22}`; `--port ""` exits 200 |
| Server offers only `keyboard-interactive` | Exits 201. Not supported; the host needs `PasswordAuthentication yes` |
| Tailscale SSH is on for the target | Not supported: it takes over port 22 on the tailnet address and needs an `ssh` rule for `tag:ci`, which the README forbids. The owner turns it off on that host or runs `sshd` on another port. No `ssh` rule is added |
| User name of 4 characters or more that appears in tool lines, such as `dilu` or `root` | `dilu-env` masks it everywhere, including inside `dilu-ssh:`. Use a distinctive name |
| Host reinstalled or its key rotated | 202 until the owner stores the new pin |
| Step joined in proxy mode, `--host` is no tailnet peer | `tailscaled` dials it over the runner's network. Whoever answers lacks the pinned key, so the password is not sent. Without a pin, proxy mode exits 200 |
| No pin, TUN mode, `--host` is no tailnet peer | Linux routes each IPv4 peer as a /32, so the dial leaves by the default route. The source address check closes it, exit 203 |
| Job sets its own `ALL_PROXY` in TUN mode | Exits 200 (AC 7) |
| Remote output holds the password or user | `dilu-env` masks values of 4 characters or more; `dilu-ssh` passes output unchanged |
| Connection drops while a script streams into `bash -s` | The remote shell may run a partial script. Wrap it in `main() { ...; }; main` |
| No input for the command | Redirect `</dev/null` |
| Cancelled GitHub job | The `if: always()` cleanup step in the README |

## Result contract for monitoring

A run is a result only when it exits 0 to 63 and prints no `dilu-ssh: error[` or `dilu-ssh: interrupted` line. Every other outcome is unknown, including 127 and 128+N, the codes of `dilu-env` and `dilu-ssh`, and a run that never happened.

A health script therefore exits with 0 to 63. With Loki shipping on, the tool's lines are only in Loki, and the range alone excludes `dilu-env`'s 64 to 70 and the tool's 200 to 207. A failure in the step's own shell before `dilu-ssh` runs can also exit in that range.

## Out of scope

- Public key or agent authentication for the user, `keyboard-interactive`, PTY, interactive shells, port forwarding, scp or sftp.
- Host names, `known_hosts` files, trust on first use, and skipping the host key check outside AC 13.
- HTTP proxies and SOCKS proxies with credentials or off loopback.
- The workflow that runs the health script: it lives in the consumer repository.
- A live SSH test against a real tailnet host in this repository's CI.

## Why proxy mode needs a pin

Source: `tailscale.com` v1.106.7, the version in `image/tailscale/go.mod`.

- Userspace mode sends a dial through netstack only for addresses that belong to a peer (`cmd/tailscaled/tailscaled.go` 771-776). For any other address `net/tsdial/tsdial.go` 656-661 falls back to `SystemDial`, the runner's own network.
- TUN mode on Linux puts one /32 per IPv4 peer in table 52 and uses the whole `100.64.0.0/10` only above 10,000 peers or with a control knob (`net/routemanager/routemanager.go` 145-148 and 887-892, `ipn/ipnlocal/local.go` 6602-6635). Hence the source address check in AC 13.
