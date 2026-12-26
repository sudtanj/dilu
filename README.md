# Dilu (的卢)

Dilu is a distroless container image for CI jobs. You name it as your job image, give a step a
Bitwarden Secrets Manager access token, and `dilu-env` loads the machine account's secrets into
that step's environment before your bash runs. Your secrets stay in Bitwarden, so switching CI vendors means
editing YAML, not migrating secrets.

Image: [`docker.io/sudtanj/dilu-runner`](https://hub.docker.com/r/sudtanj/dilu-runner) (linux/amd64). Tags:
`sha-<commit>` and `X.Y.Z`.

The image contains a distroless Debian base (glibc), a static bash 5.3 built without readline,
history, completion or `/dev/tcp`, the `bws` CLI, `dilu-env`, a `tail` keepalive shim, a static busybox `tar` built with only the tar applet
(gzip included), so `actions/checkout` can unpack the repo without git, and a static HTTPS-only
curl at `/usr/local/libexec/dilu/curl` that only `dilu-env` uses. It has no package manager and no
coreutils, and steps have no `curl` or `wget` on `PATH`. It runs as `nonroot` (uid 65532).

## How it works

Set `BWS_ACCESS_TOKEN` on the step to a Bitwarden machine-account access token stored as a CI
secret, then run your command through `dilu-env`:

```bash
dilu-env -- ./deploy.sh
```

`dilu-env` loads every secret the machine account can read and exports each one under its
Bitwarden key, so a secret keyed `DB_PASSWORD` becomes `$DB_PASSWORD`. It removes
`BWS_ACCESS_TOKEN` from the environment and replaces secret values with `***` in the command's
stdout and stderr. On GitHub Actions it also registers each value with `::add-mask::`.

Keys must be upper-case (`[A-Z][A-Z0-9_]*`). `dilu-env` skips, with a warning, lower-case keys,
the `BWS_`, `DILU_`, `BASH_` and `LD_` prefixes, and variables bash itself uses, such as `HOME`,
`IFS`, `UID`, `RANDOM` and `TMOUT`. It ignores a secret keyed `PATH`. Two secrets with the same key
make `bws` fail. A secret replaces a job variable with the same name, such as `GITHUB_TOKEN`.

To load only some secrets, list their keys in `DILU_KEYS`, separated by spaces or commas:

```bash
DILU_KEYS="DB_PASSWORD,API_KEY" dilu-env -- ./deploy.sh
```

Each listed key must name a secret the machine account can read. `dilu-env` stops if a key is
missing or reserved (exit 65) or is not upper-case (exit 64). An empty `DILU_KEYS` loads every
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
make test             # run tests/run.sh inside the image with a fake bws and curl
make check-size       # fail above 64 MiB
make check-curl       # curl lists only http and https, with OpenSSL
make check-tls        # the image's curl gets HTTP 200 from https://github.com
```

The release workflow (`.github/workflows/release.yml`) runs the same targets, scans the image with
Trivy, and on pushes to `main` or `v*.*.*` tags pushes to Docker Hub and runs a smoke job inside
the pushed image. The only GitHub secret it needs is `BWS_ACCESS_TOKEN`, a machine-account token.
`.github/dockerhub-login.sh` runs the built image's `bws` and looks up two Bitwarden secrets by key:

- `DOCKERHUB_TOKEN`: a Docker Hub access token with push rights for the `sudtanj` account. The
  smoke job loads it alone through `DILU_KEYS`.
- `DOCKER_HUB_KEY`: a second access token, tried if the first fails.

The machine account must see exactly one secret with each key.
