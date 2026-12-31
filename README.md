# Dilu (的卢)

Dilu is a distroless container image for CI jobs. You name it as your job image, give a step a
Bitwarden Secrets Manager access token, and `dilu-env` loads the machine account's secrets into
that step's environment before your bash runs. Your secrets stay in Bitwarden, so switching CI vendors means
editing YAML, not migrating secrets.

Image: [`docker.io/sudtanj/dilu-runner`](https://hub.docker.com/r/sudtanj/dilu-runner) (linux/amd64). Tags:
`sha-<commit>`, `sha-<commit>-<run id>-<attempt>` (builds from `main`) and `X.Y.Z`.

The image contains a distroless Debian base (glibc), a static bash 5.3 built without readline,
history, completion or `/dev/tcp`, the `bws` CLI, `dilu-env`, a `tail` keepalive shim, a static busybox `tar` built with only the tar applet
(gzip included), so `actions/checkout` can unpack the repo without git, and a static HTTPS-only
curl at `/usr/local/libexec/dilu/curl` that only `dilu-env` uses. Two static Go binaries run remote
commands: `dilu-gcp-ssh` on a GCP VM over IAP SSH, and
[`dilu-ssh`](#running-a-command-on-a-tailnet-host) on a tailnet host over password SSH. It also holds
Tailscale (one binary for `tailscaled` and `tailscale`, under `/usr/local/libexec/dilu/`) so a step can
[join your tailnet](#joining-your-tailnet). It has no package manager and no coreutils, and steps have
no `curl` or `wget` on `PATH`. It runs as `nonroot` (uid 65532).
The image is about 73 MB uncompressed; the build fails above 96 MiB.

## How it works

Set `BWS_ACCESS_TOKEN` on the step to a Bitwarden machine-account access token stored as a CI
secret, then run your command through `dilu-env`:

```bash
dilu-env -- ./deploy.sh
```

`dilu-env` loads every secret the machine account can read and exports each one under its
Bitwarden key, so a secret keyed `DB_PASSWORD` becomes `$DB_PASSWORD`. It removes
`BWS_ACCESS_TOKEN` from the environment and replaces secret values with `***` in the command's
stdout and stderr. On GitHub Actions it also registers each value with `::add-mask::`. The Loki keys
are the exception: your command never receives them. The same holds for the
[Tailscale key](#joining-your-tailnet) in a step that joins your tailnet, unless the step
[asks for it](#passing-the-key-to-your-command).

Keys must be upper-case (`[A-Z][A-Z0-9_]*`). `dilu-env` skips, with a warning, lower-case keys,
the `BWS_`, `DILU_`, `BASH_` and `LD_` prefixes, and variables bash itself uses, such as `HOME`,
`IFS`, `UID`, `RANDOM` and `TMOUT`. It ignores a secret keyed `PATH`. Two secrets with the same key
make `bws` fail. A secret replaces a job variable with the same name, such as `GITHUB_TOKEN`.

To load only some secrets, list their keys in `DILU_KEYS`, separated by spaces or commas:

```bash
DILU_KEYS="DB_PASSWORD,API_KEY" dilu-env -- ./deploy.sh
```

Each listed key must name a secret the machine account can read. `dilu-env` stops if a key is
missing or reserved (exit 65) or is not upper-case (exit 64). A trailing `?` makes a key optional:
`dilu-env` skips it without a message when no secret has it, and does not set it.

```bash
DILU_KEYS="CODEX_API_KEY ANTHROPIC_API_KEY?" dilu-env -- ./deploy.sh
```

An optional key is still an error when a secret by that name exists but the name is reserved. An empty `DILU_KEYS` loads every
secret; one holding only spaces or commas is an error (exit 64). Your command never sees `DILU_KEYS`.

It exits before running your command when the token is missing (exit 64) or Bitwarden returns an
error. Otherwise it exits with your command's exit code.

## Shipping logs to Grafana Cloud Loki

Add three secrets to the Bitwarden project your machine account reads: `DILU_LOKI_URL` (the push
URL from the Loki **Details** page in the Grafana Cloud portal plus `/loki/api/v1/push`, like
`https://logs-prod-012.grafana.net/loki/api/v1/push`; your stack URL `<stack>.grafana.net` fails
with HTTP 302), `DILU_LOKI_USER` (the numeric user) and `DILU_LOKI_TOKEN` (a token scoped to
`logs:write` and nothing else). From the next run, `dilu-env` sends each step's masked stdout and
stderr to Loki instead of the CI console, plus a final `dilu-env: command exited with status N`
line. Streams carry the labels `job=dilu`, `stream`, `repo`, `ci_job` and `run_id`. Each run adds
up to three streams per step, which is fine for one user because Grafana counts only recently
active streams. Remove the secrets to turn shipping off and get console output back. With none of
the three keys, shipping is off and `dilu-env` says nothing.

With shipping on, the console shows only `dilu-env`'s own lines: one
`dilu-env: output goes to Grafana Loki only: {job="dilu",run_id="N"}` line to paste into Grafana
Explore, any errors, and the final status line. Workflow commands your command prints, such as
`::error::` or `::group::`, reach Loki and not the runner, so GitHub does not act on them. This
includes steps that use `shell: dilu-env ...`: their own `echo` output goes to Loki too.

Your command never sees the three keys. If a push fails, the step exits 69 unless your command
already failed, and the stderr line `dilu-env: loki push failed: ...` gives the reason. Output that
failed to ship is dropped, not printed. Each push is retried once after 2 seconds. Only Grafana
Cloud URLs are accepted, and runners behind an HTTP proxy cannot ship. One or two of the keys, or
an invalid value, exits 65 before your command runs.

## GitHub Actions

```yaml
jobs:
  deploy:
    runs-on: ubuntu-24.04
    container:
      image: docker.io/sudtanj/dilu-runner:0.1.0
    steps:
      - run: ./deploy.sh
        shell: dilu-env bash --noprofile --norc -euo pipefail {0}
        env:
          BWS_ACCESS_TOKEN: ${{ secrets.BWS_ACCESS_TOKEN }}
```

Put the `shell:` line and `BWS_ACCESS_TOKEN` on the steps that need secrets, not on the job, so
other steps never see the token. Steps without them run in the image's plain bash. JavaScript actions such as
`actions/checkout` write to the workspace as the host runner user; add `options: --user 1001` under
`container:` if a step needs to write there. With no git in the image, `actions/checkout` downloads
the commit as a tarball: you get the files but no `.git` history.

## GitLab CI

```yaml
deploy:
  image: docker.io/sudtanj/dilu-runner:0.1.0
  script:
    - dilu-env -- ./deploy.sh
```

Store `BWS_ACCESS_TOKEN` as a masked CI/CD variable.

## Running a command on a GCP VM

`dilu-gcp-ssh` runs one command on a GCP VM over Google's Identity-Aware Proxy (IAP) SSH relay. The
image has no `gcloud` or `ssh`, so this binary does the whole job: it exchanges a service account key
for a token, pins the VM's host keys, imports a throwaway SSH key into OS Login, opens the relay,
runs your command and deletes the key. It streams stdin to the command, prints its stdout and stderr,
and exits with the remote exit status.

```yaml
- shell: dilu-env bash --noprofile --norc -euo pipefail {0}
  env:
    BWS_ACCESS_TOKEN: ${{ secrets.BWS_ACCESS_TOKEN }}
    DILU_KEYS: "GCP_SA_KEY GCP_PROJECT_ID GCP_ZONE GCP_VM_NAME"
  run: dilu-gcp-ssh --command 'sudo timeout -k 10 840 bash -c "$(cat)"' < scripts/vm/setup.sh
```

Outside a workflow: `dilu-env -- dilu-gcp-ssh --command 'uptime' </dev/null`.

`--command` is the only flag. The command runs as an SSH `exec` request without a PTY. Redirect
`</dev/null` when it reads nothing, because stdin is forwarded until EOF.

Store these four secrets in Bitwarden:

| Key | Value |
|---|---|
| `GCP_SA_KEY` | the service account JSON key, on one line (`tr -d '\n'`) |
| `GCP_PROJECT_ID` | for example `my-project-123` |
| `GCP_ZONE` | for example `us-central1-a` |
| `GCP_VM_NAME` | for example `my-vm` |

Prerequisites on the Google side:

- The VM has `enable-oslogin=TRUE` and `enable-guest-attributes=TRUE`. After you enable guest
  attributes, reboot the VM once so it publishes its host keys.
- The service account holds `roles/iap.tunnelResourceAccessor`, `roles/compute.osAdminLogin`, and a
  custom role with `compute.instances.get` and `compute.instances.getGuestAttributes` on the VM.
- A firewall rule allows `35.235.240.0/20` to reach tcp:22.
- The OS Login user can `sudo` without a password.

Exit codes:

| Code | Meaning |
|---|---|
| 0 to 199 | the remote status, unchanged (death by signal N is `128+N`) |
| 200 | usage: bad flag, or a missing or malformed variable |
| 201 | auth: token, OS Login, compute or relay refused the service account |
| 202 | hostkey: no ed25519 host key in guest attributes, or the server key is not among them |
| 203 | tunnel: relay handshake or protocol failure |
| 204 | ssh: handshake, authentication or exec failed before the command ran |
| 205 | status: the command ended without a status, or reported one above 255 |
| 206 | lost: the connection dropped or the run was interrupted after the command started |
| 207 | internal: a bug, a failed hardening call, or no CA bundle |

Every tool failure prints one line, `dilu-gcp-ssh: error[CLASS]: DETAIL`. A nonzero remote status
prints `dilu-gcp-ssh: remote exit N`.

Limits of `dilu-gcp-ssh`:

- There is no reconnect. A dropped relay after the command started is exit 206 and the remote state
  is unknown, so the remote script must be safe to run twice.
- A stdin read error closes the connection at once and exits 206, so a truncated script cannot run to
  a clean exit 0.
- Decide success by exit 0 alone. A remote script can exit with 200 to 207, 64 to 78 (which
  `dilu-env` also uses) or 255, so those codes are ambiguous.
- Remote output and status are as trustworthy as the VM. A compromised VM can print a fake
  `error[...]` line. Lines that start with `::` are runner commands on GitHub Actions, so have the
  script print only its own prefixed lines.
- Proxy and CA environment variables are ignored, redirects are never followed, and the `token_uri`
  in the key is ignored. Roots come from `/etc/ssl/certs/ca-certificates.crt`.
- Host keys are pinned from the VM's guest attributes. Only `ssh-ed25519` keys count. There is no
  trust on first use and no flag to skip the check.
- `GCP_SA_KEY` sits in the process environment of the step's bash and of `dilu-env`'s run-mode bash
  (readable through `/proc`), and reaches every process of the step. Keep the step to the one
  `dilu-gcp-ssh` line.
- Under `dilu-env` the runner's cancel signal may not reach the tool. Then the key is not deleted
  and its 5-minute expiry is the only backstop.
- `dilu-env` masks the four values as substrings, so a zone or VM name in remote output prints as
  `***`. Values under 4 characters are not masked. The service account email, `client_id` and
  `private_key_id` are not masked; the tool scrubs them from its own lines.
- With Loki shipping on, the tool's error lines go to Loki and the console shows the pointer line.
- The binary disables core dumps and same-user reads of its memory.

## Joining your tailnet

A step that sets `DILU_TAILNET: "1"` and loads the secret `TAILSCALE_OAUTH_CLIENT_SECRET` from
Bitwarden is on your tailnet while its command runs. `dilu-env` joins as a throwaway `tag:ci` device,
runs your command and logs out when the command ends or fails. If the join fails, your command does
not run (exit 69). The command does not receive the secret unless the step sets
[`DILU_TAILNET_PASS_KEY`](#passing-the-key-to-your-command). Do the [owner setup](#owner-setup) first.

```yaml
jobs:
  migrate:
    if: github.ref == 'refs/heads/main' && contains(fromJSON('["push","schedule","workflow_dispatch"]'), github.event_name)
    runs-on: ubuntu-24.04
    environment: tailnet
    container:
      image: docker.io/sudtanj/dilu-runner@sha256:<digest>
      options: --user 0 --cap-add=NET_ADMIN --device=/dev/net/tun
    steps:
      - uses: actions/checkout@<commit-sha>
      - shell: dilu-env bash --noprofile --norc -euo pipefail {0}
        env:
          BWS_ACCESS_TOKEN: ${{ secrets.TAILNET_BWS_ACCESS_TOKEN }}
          DILU_KEYS: "TAILSCALE_OAUTH_CLIENT_SECRET DB_HOST DB_PASSWORD"
          DILU_TAILNET: "1"
        run: ./migrate.sh # DB_HOST holds a 100.x address
      # The next step is for cancelled jobs, see below.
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

`DILU_TAILNET: "1"` is what asks for the join. The key must also be loaded: list it in `DILU_KEYS`,
or leave `DILU_KEYS` empty when the machine account can read it. If it is not loaded, the step exits
65 and your command does not run. A value other than `1` exits 64; an empty one counts as unset. In a
joined step a job variable named `TAILSCALE_OAUTH_CLIENT_SECRET` is removed, and a loaded value that
does not start with `tskey-client-`, or holds `?` or whitespace, exits 65.

Without `DILU_TAILNET`, the key is an ordinary secret: `dilu-env` exports it to your command like any
other, and nothing joins. A job that hands the OAuth secret to a server it sets up works that way.

The image has no general client such as `ssh`, `psql`, `nc` or `curl` on `PATH`, and bash has no
`/dev/tcp`. For SSH with a password, use [`dilu-ssh`](#running-a-command-on-a-tailnet-host).
For anything else, bring your own tool in the repository or through the CI runner. Use IP addresses:
MagicDNS names do not resolve.

### Passing the key to your command

A joined step that must hand the OAuth secret to a server it sets up adds `DILU_TAILNET_PASS_KEY: "1"`
to its `env:`. The step still joins, and your command gets `TAILSCALE_OAUTH_CLIENT_SECRET` with the
value Bitwarden holds, masked like any other secret. `DILU_TAILNET_PASS_KEY` needs
`DILU_TAILNET: "1"`: without it, or with a value other than `1`, the step exits 64 before it loads
secrets. An empty value counts as unset.

With `DILU_TAILNET_PASS_KEY` set, your command and every process it starts hold the OAuth client
secret. It works until you rotate it, gives API access with every scope the client has, and can mint
auth keys for every tag the client holds. Any process of the same user in the job can read it from
`/proc` while the step runs, even after your script unsets it. Do not capture or redirect
`dilu-env`'s own stdout on such a step, because the `::add-mask::` lines carry the value. The flag
comes from the job environment, including `GITHUB_ENV` written by an earlier step; set
`DILU_TAILNET_PASS_KEY: ""` on a joined step to pin it off. Set it only on a step that needs the
secret, and read [revoking access](#revoking-access) before you do.

An image without this feature ignores `DILU_TAILNET_PASS_KEY`: the step joins and your command does
not get the secret. Pin a digest that has it before a step depends on it.

### TUN and proxy mode

Use TUN mode to reach raw tailnet IPs with any tool. The `options:` line above enables it, at the
cost of running every step of the job as root. After a run, look for
`dilu-env: tailnet joined (tun)`. The image runs as uid 65532, so without `--user 0` the capability
has no effect and the step joins in proxy mode.

`dilu-env` picks TUN mode when `/dev/net/tun` opens read-write and the process has `CAP_NET_ADMIN`.
If the join then fails, the step fails without trying proxy mode.

Otherwise the join line reads `(proxy)`. `tailscaled` serves SOCKS5 and HTTP proxies on one
`127.0.0.1` port, and `dilu-env` sets `ALL_PROXY`, `HTTP_PROXY`, `HTTPS_PROXY` and `NO_PROXY` (upper
and lower case) for your command. It replaces the job's own proxy variables with a warning and keeps
your `NO_PROXY` entries. Tools that ignore these variables, such as raw TCP clients, most database
drivers, OpenSSH without a `ProxyCommand` and Node's built-in client by default, cannot reach the
tailnet in this mode.

### Who else can reach the tailnet

Trust all code that ran earlier in the job with the key. A process of the same user can read
`BWS_ACCESS_TOKEN` or the key, and in a root (TUN) job it can replace `dilu-env`, `bws` or
`tailscale`. While the step runs, the job's whole network namespace can reach the tailnet: the proxy
has no password, and on a host-network or Kubernetes runner other containers share that loopback. A
compromised dependency inside a joined step can reach each granted port and send out the step's other
secrets.

In TUN mode your command also runs as root: it could read the key from `dilu-env`'s memory or use the
`tailscaled` socket. Holding the secret back means `dilu-env` does not hand it over. It is not a
barrier against root; the control is the separate job below.

So give joined steps their own job. Put at most a SHA-pinned checkout before them, install no
dependencies (`npm ci`, `pip install` and the like) before or in them, and use no other third-party
actions. A TUN step also needs its own job.

For any job that sets `DILU_TAILNET`, names `TAILNET_BWS_ACCESS_TOKEN` or declares the `tailnet`
environment:

- use the `if:` line from the example, so only trusted events on `main` run it;
- declare `environment: tailnet` and take `BWS_ACCESS_TOKEN` on joined steps from
  `secrets.TAILNET_BWS_ACCESS_TOKEN`;
- do not run it on a self-hosted runner;
- set a non-empty `DILU_KEYS` on every `dilu-env` step;
- keep [Loki shipping](#shipping-logs-to-grafana-cloud-loki) on if the repository is public.

`dilu-env` cannot check these: it does not know what triggered the job, and a branch can edit its own
workflow. The environment's `main`-only branch policy is the control that holds.

### Cancelled jobs

GitHub does not forward a cancel or a `timeout-minutes` signal into a container step, so the command
can keep running, still joined, until the container is removed. Add the `if: always()` step from the
example above, unchanged, directly after each joined step.

After a normal exit no process matches and the step returns at once. A destroyed runner skips all
cleanup; Tailscale removes the ephemeral device some time after it goes offline, typically 30 to 60
minutes. A background process your command leaves behind loses the tailnet when the step ends.

### What is masked

In a joined step, `dilu-env` also writes `***` over `*.ts.net` names (including `*.example.ts.net`
forms) and addresses in `100.64.0.0/10` and `fd7a:115c:a1e0::/48`, on the console and in Loki. A
line with more than 256 matches, or an unbroken run over 4 KiB that holds a match, becomes `***` as a
whole.

Two other forms of an address or name pass through: reverse DNS (`1.0.64.100.in-addr.arpa`, or the
`ip6.arpa` form) and percent-encoding (`100%2E64%2E0%2E1`, `fd7a%3A115c%3Aa1e0%3A%3A1`).

Short device names and login emails, which `tailscale status` prints, are not masked. GitHub prints
`run:` and `env:` before `dilu-env` starts, so write no tailnet name or address in workflow files.
Public repositories must keep Loki shipping on.

### Troubleshooting

`dilu-env` discards the output of `tailscale` and `tailscaled`, so the console shows only
`dilu-env: tailnet join failed: <reason>`.

For `tailscale up exit 1`, check that:

- the OAuth secret is the right one and its client has not been revoked or deleted;
- `tag:ci` is in `tagOwners` and on the OAuth client;
- the client has the `auth_keys` write scope;
- Tailnet Lock is off (new CI devices are not signed);
- Tailscale has no outage.

For `timeout` (the join has 60 seconds), check Tailscale's status, the runner clock and whether the
runner can reach the internet over HTTPS. For `daemon did not start`, check that `/tmp` is writable.
In proxy mode, `dilu-env` tries up to 5 ports before it reports this.

A `dilu-env: warning: tailnet logout failed` line does not change the exit code. Tailscale removes
the device after it goes offline.

### Owner setup

1. In Tailscale Access controls, add the tag. `tag:ci` owns no other tag and appears in no `ssh` or
   `autoApprovers` rule.

   ```json
   "tagOwners": { "tag:ci": ["autogroup:admin"] }
   ```

2. Grant only what CI needs, one named host and one port per grant:

   ```json
   "hosts": { "<service>": "<service-ip>" },
   "grants": [
     { "src": ["tag:ci"], "dst": ["<service>"], "ip": ["tcp:<port>"] }
   ]
   ```

3. Remove or narrow each rule whose source is `*`, including the default allow-all, because grants
   add up. Grant `tag:ci` no `autogroup:internet` and let nothing connect to it. Add policy `tests`
   that deny `tag:ci` the ports it must not reach, such as SSH on every host and port you did not
   grant.
4. Reuse the existing OAuth client whose secret is in Bitwarden as `TAILSCALE_OAUTH_CLIENT_SECRET`. Add `tag:ci` to its tags; it needs the `auth_keys` write scope. dilu-env always asks for `tag:ci`, never the VM's tags.
5. Create a machine account for CI that no other workflow uses, and give it read access to the project that holds `TAILSCALE_OAUTH_CLIENT_SECRET` and the projects a joined job needs, including the Loki keys. Never add the key to the project that holds `DOCKERHUB_TOKEN`. The account can read every secret in those projects, and the OAuth secret can mint keys for every tag the client holds, including the VM's. A leak from CI therefore reaches as far as the VM's credentials do.
6. In GitHub, create the environment `tailnet` with a deployment policy that allows the branch `main`
   only, then store the CI machine account's token in it as `TAILNET_BWS_ACCESS_TOKEN`, never as a repository
   secret. Do this in each consumer repository, before any workflow names the
   environment: GitHub creates a missing environment with no protection. For a private repository,
   check that your GitHub plan enforces environment branch policies.
7. Protect `main`, then check that the policy lists `main` and nothing else:
   `gh api repos/<owner>/<repo>/environments/tailnet/deployment-branch-policies`.

### Revoking access

A holder of the secret gets API access with every scope the client has, which may include deleting or retagging devices and approving routes, and can mint reusable, non-ephemeral keys for every tag the client holds; those keys can outlive the secret. To cut CI off: remove `tag:ci` from the OAuth client, revoke every auth key it created for `tag:ci`, remove all `tag:ci` devices and rotate the CI machine account's token. If the secret leaked, also rotate the client secret and update `TAILSCALE_OAUTH_CLIENT_SECRET` in Bitwarden; the VM reads it only on its next fresh login.

### Upgrades and rollback

An image without this feature ignores `DILU_TAILNET`: it exports the secret to your command and joins
nothing. Pin the new digest in a consumer before a step sets `DILU_TAILNET`.

To go back to an older image, keep this order:

1. Remove the key from each consumer's `DILU_KEYS`, or disable the job.
2. Remove the CI machine account's read access to the project that holds the secret. Do not delete the secret: VM setup uses it.
3. Pin each consumer to the previous digest.

## Running a command on a tailnet host

`dilu-ssh` runs one command over password SSH on a tailnet host. It checks the host against the public
key you pin, or, [without a pin](#without-a-host-key), relies on WireGuard. It streams
stdin to the command, keeps stdout and stderr apart and exits with the remote status. Use it in a
step that [joins your tailnet](#joining-your-tailnet).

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
      # Add the `if: always()` step from "Cancelled jobs" here, unchanged.
```

The step maps your `HOST_SSH_*` keys to the two variables with assignments because `dilu-env` does
not load Bitwarden keys that start with `DILU_`. With `dilu-env --` outside a `shell:` line, put the
same assignments inside `bash -c`.

The flags are `--host`, `--port`, `--user` and `--command`. Give each at most once. `--host` takes an
IPv4 or IPv6 address without a zone, and `--port` is 1 to 65535 (default 22). `--user` and
`--command` must be non-empty. The command runs as an SSH `exec` request without a PTY. Redirect
`</dev/null` when it reads nothing, because `dilu-ssh` forwards stdin until EOF. There is no password
flag.

| Variable | Required | Value |
|---|---|---|
| `DILU_SSH_PASSWORD` | yes | the password, sent byte for byte |
| `DILU_SSH_HOST_KEY` | see [below](#without-a-host-key) | the server's public key, one line, no options and no certificate |
| `ALL_PROXY` | no | `dilu-env` sets it in proxy mode; anything but `socks5://` or `socks5h://` on a loopback address with a port exits 200 |

To get the pin, run `cat /etc/ssh/ssh_host_ed25519_key.pub` on the host's console or in a session you
already trust, and store that one line as `HOST_SSH_HOST_KEY`. After a reinstall or a key rotation
you get exit 202 until you store the new line.

### Without a host key

You can leave `DILU_SSH_HOST_KEY` unset or empty when all of these hold:

- The step joins in TUN mode, so the job runs with `--user 0 --cap-add=NET_ADMIN
  --device=/dev/net/tun`, `tailscale0` is up and `ALL_PROXY` is unset.
- `--host` is a Tailscale address: `100.64.0.0/10` outside `100.100.100.0/24`, or
  `fd7a:115c:a1e0::/48`.
- The connection leaves from an address of `tailscale0`, which `dilu-ssh` checks before it speaks SSH.
  It also binds the socket to `tailscale0`, so a peer route that vanishes mid-run cannot send the
  connection out by the default route.

`dilu-ssh` then accepts any host key, and the WireGuard key of the peer that owns the address is what
identifies the host. Your tailnet's control server and whoever can change which device holds that
address are trusted. Drop `HOST_SSH_HOST_KEY` from `DILU_KEYS` and the assignment from the step.

Proxy mode always needs a pin, because userspace `tailscaled` dials an address that is no peer over the
runner's own network. A missing condition exits 200, or 203 for the third one.

| Code | Meaning |
|---|---|
| 0 to 199 | the remote status, unchanged; a remote command killed by signal N exits `128+N` and prints `dilu-ssh: remote exit 128+N` |
| 200 | usage: bad flag, or a missing or malformed variable |
| 201 | auth: password refused, or the server offers no password authentication, or it wants a further step after the password |
| 202 | hostkey: the server key does not match the pin |
| 203 | tunnel: could not connect (10 s per attempt, 2 s apart, 30 s in total), or without a pin the connection did not go through `tailscale0` |
| 204 | ssh: handshake (15 s limit), session or exec failed before the command ran |
| 205 | status: the command ended without a status, or reported 200 or above |
| 206 | lost: the connection dropped, stdin failed, writing output failed or a signal arrived after the command started |
| 207 | internal: a bug |
| 128+N | a signal arrived before the command started, or a second signal forced the exit |

Each tool failure prints `dilu-ssh: error[CLASS]: DETAIL`, and a nonzero remote status prints
`dilu-ssh: remote exit N`. The command itself has no time limit, so set `timeout-minutes` on the job.

### Reading the result

For monitoring, have your script exit with 0 to 63. Count a run as a result only when it exits in that
range and prints no `dilu-ssh: error[` or `dilu-ssh: interrupted` line. Treat every other outcome as
unknown: 127, 128+N, the codes of `dilu-env` (64 to 70) and of `dilu-ssh`, and a run that never
happened. A `remote exit N` line tells you the status came from the host and not from `dilu-env`.
With Loki shipping on, those lines are in Loki alone and you have the code to go by. The range
excludes `dilu-env`'s and the tool's own codes, but a command in your step that fails before
`dilu-ssh` runs can exit inside it.

### Before the first run

On the host:

- `sshd` has `PasswordAuthentication yes`. A server that offers only `keyboard-interactive` gives
  exit 201.
- The account is not root and has a distinctive name. `dilu-env` masks values of 4 characters or
  more, so a user such as `root` or `dilu` also turns into `***` inside the `dilu-ssh:` lines.
- Tailscale SSH is off, or `sshd` listens on another port. Add no `ssh` rule to your policy.

In your tailnet and Bitwarden:

- Grant `tag:ci` that one host and SSH port, and narrow any policy test that denies it. Every job
  that joins with this OAuth client gets the grant, because they share `tag:ci`.
- Keep the `HOST_*` secrets in a Bitwarden project that the tailnet machine account alone reads.
- Use a dedicated unprivileged account on the host and remove default passwords. A read-only script
  does not limit what the account can do.

In the consumer repository:

- A public repository must have [Loki shipping](#shipping-logs-to-grafana-cloud-loki) on. Before the
  real script, run `--command true </dev/null` and check for the
  `dilu-env: output goes to Grafana Loki only` line.
- Run the workflow from `main` only, under an environment with a `main` branch policy. Do not use
  `pull_request_target`, or a `workflow_run` that runs pull request code, and take scripts from the
  trusted ref.
- Add the [cleanup step for cancelled jobs](#cancelled-jobs) and set `timeout-minutes`.

### Limits of `dilu-ssh`

- It tries password authentication once. It has no keys, `keyboard-interactive`, PTY, port
  forwarding or file copy.
- `--host` takes an address, not a name, and there is no `known_hosts` file or trust on first use.
  Only the [case without a pin](#without-a-host-key) accepts a key it has not seen.
- It retries the connect and nothing after it. If the connection drops while a script streams into
  `bash -s`, the host may run part of it, so wrap the script in `main() { ...; }; main`.
- Remote output is untrusted. The GitHub runner reads `::cmd::` at the start of a line, even after
  spaces, and `##[cmd]` anywhere in it. Prefixing lines does not help. Keep Loki shipping on, give
  the `dilu-ssh` step no `id`, and never put its output into another step's `run:`.
- Older images have no `dilu-ssh`. To roll back, disable the consumer step first, and never pin an
  image without the tailnet join while a step sets `DILU_TAILNET`.

## Limits

- Masking works line by line. A secret that a command prints split across two lines, encoded
  (base64, URL-encoded), or shorter than 4 characters is not masked. Masking covers stdout and
  stderr only: a command can still write a secret to a file, `GITHUB_ENV` or `GITHUB_OUTPUT`.
- Masking runs every output line through bash, so stdout and stderr lose their relative order, a
  final line without a newline gains one, binary output breaks, and very large logs run slowly.
- `bws` runs and exits before your command starts, so no process above your command still holds
  the token. On GitLab the token is a job variable, so the job's own shell keeps it.
- Variables that steer `bws`, such as `BWS_SERVER_URL`, pass through. An earlier step that can
  write `GITHUB_ENV` can point them at another server; keep untrusted steps out of jobs that
  load secrets.
- `DILU_KEYS` limits what your command receives, but `bws` still fetches every secret the machine
  account can read. Give each pipeline its own machine account, scoped to the projects it needs.
- A failed Bitwarden call is not retried, because the retry would re-run your command. Retry the
  CI job instead.
- Grafana keeps shipped lines for 14 days on the free tier. Anything the masker misses (a secret
  split over two lines, encoded, or under 4 characters) is stored there.
- Shipping adds bash work per line, so logs over a few MB slow the step. A push failure or an
  exhausted quota fails the step.
- Lines up to 128 KiB ship whole; longer ones are cut in Loki only. Each stream stops shipping at
  32 MiB per step.
- A job that is cancelled or killed loses up to 5 seconds of unflushed output. With shipping on,
  that output reaches neither Loki nor the console.
- Config errors before the Loki config is read (a missing `BWS_ACCESS_TOKEN`, a `bws` failure) go
  to the console only.
- Trivy does not see the static curl or the OpenSSL inside it. Bump `CURL_VERSION` and the pinned
  apk versions in the Dockerfile on security releases.
- Trivy does not scan the golang build images. Bump their digests on Go security releases; Dependabot
  proposes the digests and the Go modules in `cmd/dilu-gcp-ssh/go.mod` and `cmd/dilu-ssh/go.mod`.
- Dependabot proposes only `tailscale.com` bumps in `image/tailscale`. When a fixable critical Trivy
  finding in an indirect module such as `golang.org/x/net` or `gvisor.dev/gvisor` blocks a release,
  bump it by hand: run `go get <module>@<version>` and `go mod tidy` in `image/tailscale`, then commit
  `go.mod` and `go.sum`.
- A red `gofmt`, `go vet`
  or Go test fails the `Build` step: read the `gotest` or `sshtest` RUN output. `govulncheck` and a `-race` test run
  are the `gocheck` job, which `build` waits for, so a new advisory blocks a release. The
  `govulncheck` version is pinned in that job's `go run ...@v1.11.0` line, which Dependabot cannot
  see: bump it by hand.
- A command running as the same user can race the config pipe or read shipper memory and obtain
  the Loki token. Scope the Grafana token to `logs:write`.
- `dilu-env` turns core dumps off for its own processes so a crash cannot write a token to disk.
  Your command keeps the soft core limit the job set, so core dumps of your command are unaffected.
- Curl runs with an empty environment, so proxy variables, `OPENSSL_CONF` and similar settings from
  earlier steps do not reach it.

## Development

```bash
make lint             # shellcheck
make image            # docker build -t dilu-runner:dev .
make test             # run tests/run.sh inside the image with fake bws, curl and tailscale
make check-size       # fail above 96 MiB
make check-curl       # curl lists only http and https, with OpenSSL
make check-tls        # the image's curl gets HTTP 200 from https://github.com
make check-tailscale  # the real Tailscale binary starts and proxies; needs /dev/net/tun
make check-tailscale-sum  # a wrong go.sum fails the image build
```

`make test` also runs the TUN tests when `/dev/net/tun` exists (`TUN_DEVICE` overrides the path), and
fails without it when `CI=true`. No dilu workflow joins a tailnet: the real join is checked in the
repository that consumes the image.

`make image` also runs the Go checks for `dilu-gcp-ssh` and `dilu-ssh` (`gofmt`, `go vet`, `go test`)
in build stages, so a Go failure fails the build. `govulncheck` and `go test -race` run in the
`gocheck` job of the release workflow. There is no separate `make` target for them.

The release workflow (`.github/workflows/release.yml`) runs the same targets, scans the image with
Trivy, and on pushes to `main` or `v*.*.*` tags pushes to Docker Hub and runs a smoke job inside
the pushed image. The only GitHub secret it needs is `BWS_ACCESS_TOKEN`, a machine-account token.
`.github/dockerhub-login.sh` runs the built image's `bws` and looks up two Bitwarden secrets by key:

- `DOCKERHUB_TOKEN`: a Docker Hub access token with push rights for the `sudtanj` account. The
  smoke job loads it alone through `DILU_KEYS`.
- `DOCKER_HUB_KEY`: a second access token, tried if the first fails.

The machine account must see exactly one secret with each key.
