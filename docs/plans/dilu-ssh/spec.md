# dilu-ssh: run a command over SSH on a tailnet host

Status: spec, 2026-12-30. Nothing was built or run. Based on the tailnet join in `docs/plans/tailscale/spec.md`.

## Problem

A `dilu-env` step with `DILU_TAILNET: "1"` can reach a tailnet address, but the image has no SSH client. `dilu-gcp-ssh` only reaches a GCP VM through IAP with a service account key. The owner wants a CI step to run a command on a host that takes password SSH. The first user is a workflow that runs a read-only health script on the owner's Orange Pi Zero 3, with `OPI_SSH_USER`, `OPI_SSH_PASSWORD`, `OPI_TAILSCALE_IP` and optionally `OPI_SSH_PORT` in Bitwarden.

## Scope

A static Go binary, `dilu-ssh`, at `/usr/local/bin/dilu-ssh` in `dilu-runner`:

```
dilu-ssh --host IP [--port P] --user U --command CMD
```

The password comes from `DILU_SSH_PASSWORD`. An optional `DILU_SSH_HOST_KEY` pins the server key. Stdin streams to the command, stdout and stderr stay separate, and the remote exit status passes through.

```yaml
- shell: dilu-env bash --noprofile --norc -euo pipefail {0}
  env:
    BWS_ACCESS_TOKEN: ${{ secrets.TAILNET_BWS_ACCESS_TOKEN }}
    DILU_KEYS: "TAILSCALE_OAUTH_CLIENT_SECRET OPI_SSH_USER OPI_SSH_PASSWORD OPI_TAILSCALE_IP OPI_SSH_PORT?"
    DILU_TAILNET: "1"
  run: |
    DILU_SSH_PASSWORD=$OPI_SSH_PASSWORD dilu-ssh --host "$OPI_TAILSCALE_IP" \
      --port "${OPI_SSH_PORT:-22}" --user "$OPI_SSH_USER" --command 'bash -s' < health.sh
```

The assignment prefix is needed because `dilu-env` skips Bitwarden keys that start with `DILU_`.

## Acceptance criteria

1. With a correct password, `dilu-ssh` runs `--command` as one SSH `exec` request without a PTY, byte for byte, and exits with the remote status (0 to 255). A nonzero status also prints `dilu-ssh: remote exit N`.
2. Stdin reaches the command unchanged, including NUL bytes and input of 5 MiB. Stdout and stderr stay separate. A command that exits before stdin ends does not hang the tool.
3. `--host`, `--user` and `--command` are required and non-empty; `--port` defaults to 22 and must be 1 to 65535. Each flag may appear once. `--host` must be an IPv4 or IPv6 address without a zone. `DILU_SSH_PASSWORD` must be non-empty. Any violation exits 200 before any network use, and the line names the flag or variable.
4. There is no password flag. The password appears in no argv, no line `dilu-ssh` prints, and no file. The binary starts no process (`os/exec` is banned by test).
5. With `DILU_SSH_HOST_KEY` set to one `authorized_keys` line (type, base64, optional comment), only that key is accepted. A different key exits 202 before the password is sent. A value that does not parse, has options (a `known_hosts` line) or has a second line exits 200.
6. Without a pin, a `--host` outside `100.64.0.0/10` and `fd7a:115c:a1e0::/48` exits 202 without any network use.
7. Without a pin and without a proxy, the connection's local address must also be in those ranges, which shows the route goes through the tailnet interface. Otherwise `dilu-ssh` exits 202 before it sends a byte.
8. With `ALL_PROXY` set to `socks5://` or `socks5h://` on a loopback address with a port (what `dilu-env` sets in proxy mode), the connection goes through that proxy. Any other non-empty `ALL_PROXY` exits 200.
9. A wrong password exits 201 after one authentication attempt. No failure is retried.
10. Exit codes for the tool's own failures: 200 usage, 201 auth, 202 hostkey, 203 tunnel (TCP or proxy connect failed), 204 ssh (handshake, session or exec failed before the command ran), 205 status (no exit status, or above 255), 206 lost (connection dropped, stdin read error or signal after the command started), 207 internal. A signal before the command starts exits 128+N.
11. Every failure prints one line, `dilu-ssh: error[CLASS]: DETAIL`. No line `dilu-ssh` prints holds the host, port, user, password, host key or the text of a Go network error.
12. Time limits: connect 10 s (so a host that is off fails with 203 within seconds), SSH handshake with authentication 15 s, session setup and exec 15 s, keepalive every 30 s with 15 s for the reply. The command itself has no limit.
13. The image holds `dilu-ssh`, stays at or under 96 MiB, and its build runs `gofmt`, `go vet` and `go test` for it. The release workflow runs `govulncheck` and `go test -race` for it, and the smoke job runs it once without configuration.

## Edge cases

| Case | Behaviour |
|---|---|
| Password with spaces, quotes, `$`, Unicode or a trailing newline | Sent as the exact bytes of the variable |
| `OPI_SSH_PORT` absent | The caller passes `${OPI_SSH_PORT:-22}`; `--port ""` exits 200 |
| Server offers only `keyboard-interactive` | Exits 201. Not supported |
| Tailscale SSH serves port 22 on the target | It logs in without using the password, under tailnet ACLs. Not a `dilu-ssh` concern |
| Step joined in proxy mode, host is in the range but is no tailnet peer | `tailscaled` may dial it over the runner's network. Without a pin the password can reach whoever answers. See the security section of the plan |
| Runner whose own network uses `100.64.0.0/10`, step not joined | AC 7 cannot tell that network from a tailnet. Pin the host key there |
| Job sets its own `ALL_PROXY` in TUN mode | Exits 200 (AC 8) |
| Remote output holds the password or user | `dilu-env` masks values of 4 characters or more; `dilu-ssh` passes output unchanged |
| Cancelled GitHub job | Same as any joined step: the cleanup step in the README |

## Out of scope

- Public key or agent authentication, `keyboard-interactive`, PTY, interactive shells, port forwarding, scp or sftp.
- Host names, `known_hosts` files, trust on first use.
- A flag to skip host key checks.
- HTTP proxies and SOCKS proxies with credentials or off loopback.
- The workflow that runs the health script: it lives in the consumer repository.
- A live SSH test against a real tailnet host in this repository's CI.
