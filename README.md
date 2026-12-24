# Dilu (的卢)

Dilu is a distroless container image for CI jobs. You name it as your job image, declare which
Bitwarden Secrets Manager secrets a step needs, and `dilu-env` loads them into that step's
environment before your bash runs. Your secrets stay in Bitwarden, so switching CI vendors means
editing YAML, not migrating secrets.

Image: `docker.io/sudtanj/dilu-runner` (linux/amd64). Tags: `sha-<commit>` and `X.Y.Z`.

The image contains a distroless Debian base (glibc), a static bash 5.3 built without readline,
history, completion or `/dev/tcp`, the `bws` CLI, `dilu-env`, and a `tail` keepalive shim. It has
no package manager, no coreutils and no downloader, and it runs as `nonroot` (uid 65532).

## How it works

Set two environment variables on the step:

- `BWS_ACCESS_TOKEN`: a Bitwarden machine-account access token, stored as a CI secret.
- `DILU_SECRETS`: whitespace-separated `NAME=SECRET_ID` pairs. Names are upper-case (`[A-Z][A-Z0-9_]*`);
  `dilu-env` rejects duplicates, the `BWS_`, `DILU_`, `BASH_` and `LD_` prefixes, and shell variables
  such as `PATH`, `HOME` and `IFS`.

Then run your command through `dilu-env`:

```bash
dilu-env -- ./deploy.sh
```

`dilu-env` fetches the secrets, exports each one under its `NAME`, removes `BWS_ACCESS_TOKEN` and
every undeclared secret from the environment, and replaces secret values with `***` in the
command's stdout and stderr. On GitHub Actions it also registers each value with `::add-mask::`.

It exits before running your command when the token is missing, an entry is malformed (exit 64),
a secret ID does not resolve (exit 65), or Bitwarden returns an error. Otherwise it exits with your
command's exit code.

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
          DILU_SECRETS: >-
            DB_PASSWORD=0b6f1d3e-6c5a-4a8e-9a37-1f0c2d3e4f50
            API_KEY=7c9e6679-7425-40de-944b-e07fc1f90ae7
```

Put the `shell:` line and `BWS_ACCESS_TOKEN` on the steps that need secrets, not on the job, so
other steps never see the token. Steps without them run in the image's plain bash. JavaScript actions such as
`actions/checkout` write to the workspace as the host runner user; add `options: --user 1001` under
`container:` if a step needs to write there.

## GitLab CI

```yaml
deploy:
  image: docker.io/sudtanj/dilu-runner:0.1.0
  variables:
    DILU_SECRETS: "DB_PASSWORD=0b6f1d3e-6c5a-4a8e-9a37-1f0c2d3e4f50"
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
- `bws` fetches every secret the machine account can read, then `dilu-env` drops the ones you did
  not declare. Scope the machine account to the projects a pipeline needs.
- A failed Bitwarden call is not retried, because the retry would re-run your command. Retry the
  CI job instead.

## Development

```bash
make lint             # shellcheck
make image            # docker build -t dilu-runner:dev .
make test             # run tests/run.sh inside the image with a fake bws
make check-size       # fail above 64 MiB
```

The release workflow (`.github/workflows/release.yml`) runs the same targets, scans the image with
Trivy, and on pushes to `main` or `v*.*.*` tags pushes to Docker Hub and runs a smoke job inside
the pushed image. The only GitHub secret it needs is `BWS_ACCESS_TOKEN`, a machine-account token.
`.github/dockerhub-login.sh` runs the built image's `bws` and looks up two Bitwarden secrets by key:

- `DOCKERHUB_TOKEN`: a Docker Hub access token with push rights for the `sudtanj` account.
- `DOCKER_HUB_KEY`: a second access token, tried if the first fails. The smoke job also loads it.

The machine account must see exactly one secret with each key.
