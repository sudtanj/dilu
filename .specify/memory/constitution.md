# Dilu Constitution

Dilu (的卢, Hex Mark) is an open-source, distroless container image that CI pipelines use as their
job environment. A pipeline YAML on any vendor (GitHub Actions, GitLab CI, Woodpecker, Drone)
names the image, and Dilu loads the job's credentials from Bitwarden Secrets Manager before each
bash step runs. Your pipeline keeps its secrets in Bitwarden, so moving CI vendors means editing
YAML, not migrating secrets. Liu Bei's horse Dilu leapt across the Tan River to save its rider;
the image carries your jobs across vendors the same way.

## Core Principles

### I. Lightweight & Low-Resource First

- The published image MUST NOT exceed 96 MiB uncompressed. CI MUST fail a build that does.
- Dilu MUST NOT run a daemon, except `tailscaled`, which `dilu-env` MAY start for one step that
  sets `DILU_TAILNET=1` and MUST stop before it exits. Otherwise the only long-lived
  process is the keepalive that container-job vendors require, and it MUST use no CPU while idle.
- Loading secrets and masking output MUST fit in a job on a 1 vCPU, 1 GB RAM host.

Rationale: self-hosters run CI on free-tier and spare machines; pulling and running the image
must not crowd out the job.

### II. Stateless Image, Ephemeral Secrets

- The image MUST contain no credentials, tokens, caches or per-user state.
- Dilu MUST hold secret values only in the environment of the wrapped command and its children.
  It MUST NOT write them to files, the CI vendor's environment files (for example `GITHUB_ENV`),
  or step outputs.
- Secrets loaded for one step MUST NOT be visible to a later step unless that step loads them
  again.
- A process that holds a secret MUST disable core dumps: core dumps count as files.
- `dilu-env` MUST join the tailnet only in a step that sets `DILU_TAILNET=1`. In that step it MUST
  keep `TAILSCALE_OAUTH_CLIENT_SECRET` to itself: it passes the key to `tailscale`
  through a pipe and MUST NOT export it or put it in a file, argument list or the environment of
  another process. The one exception: when the job itself sets `DILU_TAILNET_PASS_KEY=1`,
  `dilu-env` exports the key to the wrapped command and masks it like any loaded secret, including
  `::add-mask::` on GitHub. A secret of that name in Bitwarden MUST NOT turn the exception on.

Rationale: CI vendors reuse workspaces and env files across steps; keeping secrets in process
memory scopes them to the step that asked.

### III. Vendor-Neutral Pipeline Environment

- Dilu MUST work as the job image on any CI vendor that runs steps inside a container with
  `bash`. Using it MUST need only the image reference, one environment variable
  (`BWS_ACCESS_TOKEN`) and the `dilu-env` command in YAML.
- Vendor-specific behaviour (for example GitHub's `::add-mask::`) MUST be an addition that
  switches on from the vendor's own environment variables, never a requirement.
- Tailnet TUN mode needs vendor-specific container options; proxy mode MUST need none.
- `make lint` and `make test` MUST run the same checks locally that CI runs.

Rationale: the point of Dilu is avoiding vendor lock-in; a vendor-only feature defeats it.

### IV. Security & Least Privilege

- Dilu MUST NOT write secrets into images, layers, caches or logs. Images MAY include
  secret-manager tooling; they MUST NOT include tokens, passwords or vault data.
- Dilu MUST mask loaded secret values in the wrapped command's stdout and stderr.
- The image MUST run as a non-root user by default.
- `dilu-env` MUST remove `BWS_ACCESS_TOKEN` from the wrapped command's environment.

Rationale: a pipeline image holds deploy keys and tokens. One leaked log line can hand them out.

### V. Fail Closed

- If the access token is missing or Bitwarden is unreachable or returns an error, `dilu-env` MUST
  exit non-zero without running the wrapped command. Error messages MUST name the secret key,
  never a value.
- If joining the tailnet fails, `dilu-env` MUST exit 69 without running the wrapped command.
- `dilu-env` MUST NOT retry by re-running the wrapped command, since that command may have side
  effects. Pipeline-level retries are the user's choice.
- The wrapped command's exit code MUST pass through unchanged, except that `dilu-env` MUST exit 69
  when the command exited 0 and shipping its output to Loki failed.

Rationale: a deploy step that runs with half its credentials does more damage than one that
never starts.

### VI. Executable Verification Over Vibes

- Every feature task MUST list the exact commands that verify it: unit tests, integration tests
  and linters as they apply.
- Verification commands MUST be deterministic: same code, same result, no reliance on network
  timing or wall-clock luck. Unit tests MUST use a fake `bws`, `curl` and `tailscale` instead of
  the network.
- Exception: the tailnet join-limit test (spec AC 8) and the signal tests (AC 10) rely on
  wall-clock timing.
- A task is complete only when its verification commands pass in CI. "Works on my machine" and
  manual inspection do not count.
- Bug fixes MUST add a test that fails before the fix and passes after it.

Rationale: people trust this image with their credentials; that trust needs proof.

### VII. Bitwarden Credential Provider

- v1 supports Bitwarden Secrets Manager through the `bws` CLI, authenticated with a
  machine-account access token in `BWS_ACCESS_TOKEN`.
- `dilu-env` MUST export every secret the machine account can read, under its Bitwarden key,
  unless `DILU_KEYS` lists keys; then it MUST export only those and fail closed if one is
  missing or reserved. Machine-account project access remains the security boundary.
- Keys MUST be upper-case variable names. `dilu-env` MUST skip keys that use the `BWS_`, `DILU_`,
  `BASH_` or `LD_` prefixes or shadow shell variables such as `PATH`, `HOME` and `IFS`. One
  exception is `DILU_LOKI_URL`, `DILU_LOKI_USER` and `DILU_LOKI_TOKEN`: `dilu-env` MUST always load
  them when present, MUST NOT export them to the wrapped command, and MUST keep them out of every
  process environment and argument list.
  The other exception is `TAILSCALE_OAUTH_CLIENT_SECRET` in a step that sets `DILU_TAILNET=1`:
  `dilu-env` MUST NOT export it to the
  wrapped command unless the job sets `DILU_TAILNET_PASS_KEY=1` (Principle II).
- `bws` MUST exit before the wrapped command starts, so no ancestor of that command holds the
  token in its process environment.
- The Bitwarden password manager vault (`bw`, usernames and passwords) is deferred to a later
  version; adding it MUST keep the base image within Principle I's budget, for example as a
  separate image tag.

Rationale: one place for credentials, and each step sees only the values it named.

### VIII. Distroless Images & Bash Steps

- The image MUST use a Google distroless base (`gcr.io/distroless/*`), pinned by digest, running
  as `nonroot`. The Dockerfile MUST be multi-stage; compilers, package managers and download
  tools stay in the build stage.
- The final stage MUST contain only: the distroless base, one static bash (with `sh` linking to
  it), `bws`, `dilu-env`, the `tail` keepalive shim that GitHub container jobs call, and a
  busybox `tar` built with only the tar applet, which `actions/checkout` needs when git is absent,
  and a static curl built with only HTTP and HTTPS, at `/usr/local/libexec/dilu/curl`, off `PATH`,
  used only by `dilu-env`, and `dilu-gcp-ssh` and `dilu-ssh`, static Go binaries built in golang stages
  pinned by digest, their modules pinned and verified by `go.sum`, and Tailscale: one binary for
  `tailscaled` under `/usr/local/libexec/dilu/`, its `tailscale` symlink and its licence, built the
  same way.
- Dilu MUST build bash from pinned upstream source and patches, checksum-verified, statically
  linked, stripped, with no readline, no history, no programmable completion, no network
  redirections (`/dev/tcp`, `/dev/udp`) and no loadable builtins.
- No final image may contain a package manager, `wget`, `curl` anywhere but
  `/usr/local/libexec/dilu/curl`, `sudo`, or setuid binaries.
- Every download in the build stage MUST be pinned by version and verified by SHA-256.
- Project tooling MUST be bash scripts or Makefile targets and MUST pass `shellcheck` in CI; the
  shipped Go programs are `dilu-gcp-ssh`, `dilu-ssh` and Tailscale, each built in a golang stage
  pinned by digest with modules verified by `go.sum`.
- CI MUST scan the image for known vulnerabilities; a fixable critical finding blocks release.

Rationale: distroless leaves an attacker who escapes a step with almost nothing to work with.
Steps still need a shell, so Dilu adds exactly one and nothing around it. Keeping curl off `PATH`
guards against accidental use only: a command that knows the path can run it.

### IX. Release Pipeline (GitHub Actions to Docker Hub)

- A GitHub Actions workflow MUST lint, build, test, size-check and scan the image, then push it
  to `docker.io/sudtanj/dilu-runner`, then smoke-test the pushed image as a container job that
  loads a real secret through `dilu-env`.
- Pull requests MUST build and test without pushing. Only pushes to `main` and version tags MAY
  push images.
- Images MUST carry immutable tags: `sha-<commit>` for every push, and `X.Y.Z` for version tags.
  The workflow MUST NOT overwrite a version tag that already exists, and MUST point a version tag
  only at the digest the smoke job passed.
- The workflow MUST load Docker Hub credentials from Bitwarden Secrets Manager into
  `DOCKERHUB_TOKEN` and `DOCKER_HUB_KEY` (access tokens; the user is the image namespace). GitHub
  MUST store only one Bitwarden credential, the repository secret `BWS_ACCESS_TOKEN`. The workflow
  finds each secret by its Bitwarden key, so GitHub holds no secret IDs.
- The workflow MUST pass the token to `docker login` through stdin and log out in a step that
  runs even when earlier steps fail.
- Every third-party action MUST be pinned by full commit SHA. The workflow MUST declare minimal
  `permissions:` (`contents: read`) and MUST NOT use `pull_request_target`.
- dilu's workflows MUST NOT join a tailnet or hold a tailnet token. The real join is checked in the
  consuming infrastructure repository.

Rationale: one pipeline builds what users run, so a release is reproducible from a commit, and
the Docker Hub token rotates in Bitwarden, not in GitHub.

## Scope & Non-Goals (v1)

In scope for v1: the `sudtanj/dilu-runner` image (linux/amd64) with static bash, `bws` and
`dilu-env`; shipping each step's masked output to Grafana Cloud Loki with a static curl; the release
workflow; usage docs for GitHub Actions and GitLab CI; `dilu-gcp-ssh`, which runs one command on a
GCP VM over IAP SSH using a service account key; joining the owner's tailnet for one step; `dilu-ssh`,
which runs one command over password SSH on a tailnet host with a pinned public key, or without a pin
when the connection to its Tailscale address goes through `tailscale0`.

Out of scope for v1:

- A runner daemon, job scheduler or self-hosted runner protocol.
- The Bitwarden password manager vault (`bw`).
- linux/arm64 images.
- Full parity with every GitHub Actions marketplace action; JavaScript actions that need tools
  beyond glibc and bash may not work inside the image.
- Multi-tenant SaaS billing, web UI, or distributed clustering.
- Go programs other than `dilu-gcp-ssh`, `dilu-ssh` and Tailscale.

A spec that needs any of these MUST first amend this section.

## Development Workflow & Quality Gates

- Feature work follows the Spec Kit flow: `/speckit-specify`, `/speckit-plan`, `/speckit-tasks`,
  `/speckit-implement`.
- Each plan MUST pass the Constitution Check against Principles I to IX before design starts,
  and again after design. The plan MUST record any violation in its Complexity Tracking table
  with a justification.
- Code review MUST confirm: secrets masked and never written to disk, `BWS_ACCESS_TOKEN` removed
  from the wrapped command, fail-closed paths covered by tests, distroless final stage with no
  extra binaries, and passing verification commands.
- CI MUST run `make lint`, `make test`, the size check and the vulnerability scan on every pull
  request, and the Go checks (`gofmt`, `go vet`, `go test` in the image build; `govulncheck` and
  `go test -race` in a release workflow job that gates the image push). A red CI blocks merge.

## Governance

- This constitution overrides conflicting practices, docs and plans in this repository.
- Amendments go through a pull request that edits this file, explains the reason, and updates
  any affected templates or docs in the same change.
- Versioning follows semantic versioning: MAJOR for removing or redefining a principle, MINOR
  for adding a principle or section or materially expanding guidance, PATCH for wording fixes.
- Reviewers MUST check each pull request against these principles. Unjustified complexity or a
  principle violation without a Complexity Tracking entry blocks merge.

**Version**: 3.3.0 | **Ratified**: 2026-12-24 | **Last Amended**: 2026-12-31
