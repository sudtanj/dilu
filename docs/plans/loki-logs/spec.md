# Ship step logs to Grafana Cloud Loki

Status: planned (cuts recorded in plan.md, "Cut from spec"); reviewed three times, review decisions folded in. Scope: `bin/dilu-env`, `Dockerfile`, `image/curl.sha256`, `Makefile`, `tests/`, `.github/workflows/release.yml`, `README.md`, `.specify/memory/constitution.md`.

Amendment (2026-12-26, owner request): with shipping on, the console no longer shows the command's output. Each masked line goes to Loki only. Before the command starts, stderr gets `dilu-env: output goes to Grafana Loki only: {job="dilu",run_id="<id>"}` (the `run_id` part only when the CI run ID is all digits). dilu-env's own errors and the final status line still print to stderr. Output in a batch whose push failed, and everything after it on that stream, is dropped, not printed. Where an acceptance criterion below says the console shows the command's output with shipping on, read it as: the console shows none of it, and Loki gets it.

## Who it is for

The owner of a Dilu pipeline (one person today) who runs jobs on GitHub Actions or GitLab CI and wants every step's output kept somewhere searchable, outside the CI vendor, on Grafana Cloud's free tier.

## Problem

Step output lives only in the CI vendor's log viewer. `bin/dilu-env:92` sends masked stdout and stderr to the console and nowhere else. Moving CI vendors, which Dilu exists to make cheap, loses the log history along with the vendor. The owner asked to "export all of its log to a remote grafana cloud free website".

Evidence is one request from the owner. There is no usage data or support history. Treat this as a hypothesis (see Success metric).

Dilu already holds the credentials and already sits on the output path, so it can ship logs with no per-pipeline YAML change beyond adding three secrets to Bitwarden.

## Announcement

Add `DILU_LOKI_URL`, `DILU_LOKI_USER` and `DILU_LOKI_TOKEN` to the Bitwarden project your machine account reads. From the next run, every step wrapped in `dilu-env` pushes its masked stdout, stderr and a final exit-status line to Grafana Cloud Loki, labelled with repository, job and run id. Nothing changes in your YAML, and your command never sees the three keys. If Grafana is unreachable or rejects a push, the step fails with exit 69, unless your command already failed, in which case you get its exit code. The image gains a small HTTPS-only static curl. Missing keys mean shipping is off, silently.

## Smallest version worth shipping

- Ship on `dilu-env` only; no agent, no log files, no step discovery.
- One static curl, HTTPS only, at a path that is not on `PATH`.
- Three streams (`stdout`, `stderr`, `dilu`) with five labels and no structured metadata.
- Grafana Cloud URLs only (`*.grafana.net`).
- Time-and-size batching, one retry of a failed push (never of the command), a 32 MiB cap per stream, fixed limits, no tuning knobs.

## Success metric

Hypothesis: shipping from `dilu-env` gives the owner a complete, searchable log history with no pipeline edits.

The owner checks this by hand after a week: does each CI run with a `dilu-env` step show up in Loki, and does any secret value show up in a search. No canary, no counting script.

Kill rule: if free-tier quota or rate limits fail more than 1 step in 20 in two weeks, remove the three secrets from Bitwarden (shipping turns off) and revisit decision 3.

## Behaviour

### Configuration

- Values come only from Bitwarden. `dilu-env` unsets any `DILU_LOKI_*` and `DILU_SHIP` the job environment already holds before loading, so a CI variable cannot redirect logs or fake the internal handoff signal.
- Shipping is on when all three keys exist. Off when none exist, with no message. One or two present is a configuration error (exit 65, before the command runs, message names the missing keys).
- Validation (exit 65, names the key, never the value):
  - URL matches `^https://[a-z0-9-]+(\.[a-z0-9-]+)*\.grafana\.net/loki/api/v1/push$`.
  - User matches `^[0-9]+$`.
  - Token matches `^[A-Za-z0-9._~+/=-]+$`.
  - No value is empty.
  The token charset keeps curl config-file injection out. The URL pattern keeps logs on Grafana Cloud. A self-hosted Loki needs a spec amendment.
- The three keys load whether or not `DILU_KEYS` lists them. `dilu-env` handles the three names before the "listed key must exist" check, so a key listed in `DILU_KEYS` but absent from Bitwarden behaves the same as an unlisted one: no "secret not found" error, and the all-or-none rule applies. With no `DILU_KEYS`, they produce no "skipping secret" warning. Listing `DILU_LOKI_TOKEN` in `DILU_KEYS` does not put it in the command's environment.
- `DILU_LOKI_URL` is the full push URL, for example `https://logs-prod-012.grafana.net/loki/api/v1/push`.
- They are never exported to the command and never appear in its environment.
- Config errors before the Loki config is read (missing `BWS_ACCESS_TOKEN`, a `bws` failure) go to the console only. This is deliberate: nothing can ship before the credentials load.

### Streams and labels

Every push uses `POST $DILU_LOKI_URL`, JSON body, basic auth `USER:TOKEN`. No structured metadata, so Loki 3 is not required.

Labels (omitted when the source variable is unset):

| Label | Value | Why |
|---|---|---|
| `job` | `dilu` | Fixed. Loki needs at least one label, and Grafana derives `service_name` from it. |
| `stream` | `stdout`, `stderr` or `dilu` | Splits console output from dilu-env's own lines. |
| `repo` | `GITHUB_REPOSITORY` or `CI_PROJECT_PATH` | Bounded by the number of repositories. |
| `ci_job` | `GITHUB_JOB` or `CI_JOB_NAME` | Bounded by workflow definitions. |
| `run_id` | `GITHUB_RUN_ID` or `CI_PIPELINE_ID` | One run is one value. |

Cardinality trade-off: `run_id` creates up to 3 streams per step per run. For a single user the free tier's 5,000 limit counts only recently active streams, so old runs do not accumulate against it. `run_attempt` is not shipped; a rerun shares the `run_id` and is told apart by time. Woodpecker and Drone get `job`, `stream` and nothing else in v1.

Label values are escaped with the same JSON escaper as log lines, so a quote or backslash in `GITHUB_JOB` cannot break the body.

### Batching and failure

- Each of `stdout` and `stderr` has its own batch, flushed when it reaches 256 KiB or its oldest line is 5 seconds old, and once more at the end. The `dilu` stream is pushed once, after the command ends. Memory holds at most one batch per stream (about 1.1 MiB with one extra line).
- A push is `curl` with 30 s total and 10 s connect timeouts. A network error, HTTP 429 or 5xx is retried once, after 2 s. Other 4xx fail at once. Retrying a batch is safe: Loki drops entries with the same stream, timestamp and text.
- After a stream's first push fails for good, that stream stops shipping for the rest of the step, keeps passing output to the console, and drops the rest. The streams run in separate processes, so each stops on its own failure: at most three failed pushes per step.
- Cap: each of `stdout` and `stderr` ships at most 32 MiB of body text per step (64 MiB for the step). Past the cap that stream stops shipping, the console is unaffected, and one `dilu` line reports the dropped byte count. The cap never fails the step.
- Exit code: the command's non-zero code wins. If the command exited 0 and a push failed, exit 69 (sysexits `EX_UNAVAILABLE`). Both cases print `dilu-env: loki push failed: <reason>` to stderr, where `<reason>` is `HTTP <status>` or `curl exit <n>`. It never includes the token or the response body. This amends Principle V, which says the exit code passes through unchanged. Exit 69 can collide with a command that exits 69; the stderr line tells them apart.
- Internal failures: a failed handoff between `dilu-env`'s two stages exits 70 with `dilu-env: loki handoff failed`, before the command runs.
- Timestamps are `EPOCHREALTIME` at read time, in nanoseconds, with a counter in the last three digits so equal-text lines in the same microsecond stay distinct and increasing.
- The final line, shipped on the `dilu` stream and also printed to stderr when shipping is on, is `dilu-env: command exited with status <n>`. `<n>` is always the command's own code, even when a push failed and the step exits 69. A signal death shows as `128+n`, like bash.
- `dilu-env`'s warnings during loading (`skipping secret X: ...`) ship on the `dilu` stream in the same push as the final line, stamped when run mode starts.

### Limits applied to shipped lines

- Order of work on each line: join partial reads, apply the masks, cut at 131,072 bytes, escape. The console gets the masked, uncut line. A secret that straddles byte 131,072 or a read timeout is therefore masked before the cut. Messages on the `dilu` stream go through the masks too.
- Lines over 131,072 bytes are cut to that length plus ` [truncated]` for shipping. Grafana's cap is 256 KB and rejects the whole push with 400. After escaping, an entry holds at most 240,000 bytes: a line whose escaped text is longer (U+FFFD and \u00XX make a byte up to 6 times longer) is cut shorter, still ending in ` [truncated]`.
- Control bytes are escaped as `\u00XX` (tab as `\t`). A line that is not wholly valid UTF-8 has every byte of 0x80 and above replaced by `�`, so the body is always valid JSON in UTF-8. Valid UTF-8 passes through unchanged. A cut inside a multi-byte character makes the line invalid, so that line takes the replacement. NUL bytes are lost already, since bash `read` drops them.
- The shipper and the `dilu` push run with `LC_ALL=C` set inside `dilu-env` only; the command's environment is untouched. Lengths and patterns are byte-based whatever locale the job exports.

### Credentials and curl

- URL, user and token reach curl through a config on a file descriptor (`-K <(...)`), never in argv. They are never in curl's environment or in any file.
- The token lives in dilu-env's memory and in the run-mode process family only. The three values must not sit in the run-mode process's startup environment, since the command can read `/proc/$PPID/environ`; pass them to run mode over an inherited pipe fd, read once, then close the fd for the command. This is the same rule as the one that keeps `BWS_ACCESS_TOKEN` out of live ancestors.
- Run mode fails closed. The parent unsets `DILU_SHIP` first and sets it only when it hands over the keys. Run mode needs all three reads from the pipe to succeed and be non-empty; otherwise it exits 70 before the command runs, never ships nothing silently.
- Curl flags: `-q` as the first argument, then `--globoff --noproxy '*' --tlsv1.2 --proto =https --proto-redir =https --max-redirs 0 --cacert /etc/ssl/certs/ca-certificates.crt --silent --connect-timeout 10 --max-time 30`, no `-L`, never `-k`, `--insecure`, `-v` or `--trace`. Curl runs with the proxy variables (`http_proxy`, `https_proxy`, `HTTPS_PROXY`, `ALL_PROXY`, `all_proxy`, `NO_PROXY`, `no_proxy`), `CURL_HOME`, `XDG_CONFIG_HOME`, `SSLKEYLOGFILE`, `CURL_CA_BUNDLE`, `SSL_CERT_FILE` and `SSL_CERT_DIR` set empty.
- Proxied runners cannot ship in v1: curl ignores proxy settings and connects directly.
- The token joins the mask list, so a command that echoes it prints `***` on the console and in Loki, and GitHub gets `::add-mask::` for it.

Residual risk. A command running as the same uid can race `/proc/<curl pid>/fd` for the config pipe, or read the shipper's memory, and so obtain the token. The impact is a token that can only write logs. Scope the Grafana token to `logs:write` and nothing else. Removing the pipe on fd 8 from the command, and keeping the token off argv and out of every environment, narrows the window but does not close it. `curl` off `PATH` guards against accidental use only, not against a command that knows the path.

### Image

- Static curl, pinned version, SHA-256 in `image/curl.sha256`, built in the build stage in its own layers after busybox, stripped, at `/usr/local/libexec/dilu/curl`. Not on `PATH`: steps still have no downloader by default.
- Built with only `http` and `https` in `curl -V` Protocols (HTTP is the base of HTTPS), no FTP, LDAP, SMTP, telnet, TFTP, file, gopher or the rest. TLS library: static OpenSSL from Alpine, apk versions pinned. No `wget`.
- Image stays at or under 67,108,864 bytes. The last CI run (51715660280) measured 40,822,167 bytes, so curl and OpenSSL (about 4 to 5 MiB) fit with about 25 MiB to spare. The 64 MiB check is the gate.

## Acceptance criteria

Tags: [T] `tests/run.sh` with fake `bws` and a new `tests/fake/curl`, which records argv, its environment, its config input and each body, and returns a status set by `FAKE_CURL_STATUS` (HTTP code, or `exit:N`). [S] release smoke job against real Grafana Cloud. [B] build or CI check. The Makefile `test` target mounts the fake curl over the real path, as it does for `bws`. The plan maps each criterion to a test.

1. WHEN Bitwarden holds none of the three keys THE SYSTEM SHALL run exactly as today: fake curl is never called, console output and exit codes are unchanged, and `PATH` holds no `curl` or `wget`. [T]
2. WHEN Bitwarden holds one or two of the keys THE SYSTEM SHALL exit 65 before running the command, naming the missing keys and printing no value. [T]
3. WHEN a value is empty, the URL does not match the `grafana.net` push pattern (wrong scheme, wrong host, extra path, whitespace, uppercase), the user has a non-digit, or the token has a character outside the allowed set THE SYSTEM SHALL exit 65 naming the key, without running the command. User `0` with a one-character token SHALL be accepted. [T]
4. WHEN the three keys exist THE SYSTEM SHALL keep every `DILU_LOKI_*` name and `DILU_SHIP` out of the command's environment, leave `LC_ALL` as the job set it, ignore a job-supplied `DILU_LOKI_URL`, load the keys even when `DILU_KEYS=DB_PASS` (the command sees `DB_PASS`), print no `skipping secret DILU_LOKI_*` warning when `DILU_KEYS` is empty, keep `DILU_LOKI_TOKEN` out of the command when `DILU_KEYS=DILU_LOKI_TOKEN`, and treat a Loki key listed in `DILU_KEYS` but missing from Bitwarden like an unlisted one (no "secret not found"). [T] [S]
5. WHEN curl runs THE SYSTEM SHALL pass no part of the URL, user or token in argv, hold none of the three names in curl's environment, put `-q` first, and include `--globoff`, `--noproxy *`, `--tlsv1.2`, `--proto =https`, `--proto-redir =https` and `--cacert <bundle>`, but not `-L`, `-k` or `--insecure`, with the proxy, `CURL_HOME`, `XDG_CONFIG_HOME`, `SSLKEYLOGFILE` and `CURL_CA_BUNDLE` variables set empty. [T]
6. WHEN the command reads `/proc/$PPID/environ`, `/proc/$PPID/cmdline`, its own environ and its fd list THE SYSTEM SHALL show no `DILU_LOKI_` name, no token and no fd 8. [T] [S] (smoke scans `/proc/*` environ and cmdline for `glc_` and `DILU_LOKI_`, within user 1001's reach)
7. WHEN the command prints a loaded secret (single-line, multi-line, on stdout and stderr) or the Loki token THE SYSTEM SHALL write `***` on the console and in every pushed body, and the value SHALL appear in no body or argv. This holds for a secret that straddles byte 131,072 of a line and for a secret split across a read timeout. A secret in a `dilu`-stream message (a skip warning) is masked too. [T]
8. WHEN the command prints `a` on stdout and `b` on stderr THE SYSTEM SHALL push a `stdout` stream with `a` and a `stderr` stream with `b`, each labelled `job=dilu`. WHEN the GitHub or GitLab variables are set THE SYSTEM SHALL add `repo`, `ci_job` and `run_id` labels, and SHALL omit any label whose variable is unset. A `GITHUB_JOB` or `CI_JOB_NAME` holding quotes, backslashes or newlines SHALL still produce a valid JSON body with the value escaped. [T]
9. WHEN the command prints 3 lines, including 3 identical ones, THE SYSTEM SHALL send nanosecond timestamps strictly increasing within the stream. [T]
10. WHEN the command ends, or loading skipped a secret with a warning, THE SYSTEM SHALL ship `dilu-env: command exited with status <n>` and the warning on the `dilu` stream, print the final line to stderr, and otherwise leave the console identical to today's. [T]
11. WHEN the command exits 0 and every push returns 204 THE SYSTEM SHALL exit 0. [T] [S]
12. WHEN a push fails for good (HTTP 400, curl exit 7, curl exit 127, or a response whose status code is not three digits) THE SYSTEM SHALL exit 69 if the command exited 0 and the command's own code otherwise, print `dilu-env: loki push failed: HTTP <status>` or `curl exit <n>` without token, user or response body, run the command exactly once, keep printing its output on the console, and print a final line showing the command's own status (`0` when the command exited 0, not `69`). [T]
13. WHEN a push returns 429 or 503, or curl exits 28, once and then 204 THE SYSTEM SHALL exit 0; WHEN it fails twice THE SYSTEM SHALL fail as in 12; WHEN it returns 400, 401 or 413 THE SYSTEM SHALL NOT retry. [T]
14. WHEN the command kills itself with SIGKILL THE SYSTEM SHALL ship the final line with status 137, flush all earlier lines and exit 137. [T]
15. WHEN the command prints nothing THE SYSTEM SHALL send only the `dilu` stream. WHEN it prints `x` with no trailing newline THE SYSTEM SHALL ship the line `x` without a newline character. [T]
16. WHEN a line is exactly 131,072 bytes THE SYSTEM SHALL ship it intact; WHEN it is 131,073 bytes THE SYSTEM SHALL ship 131,072 bytes plus ` [truncated]` and the console SHALL show all 131,073. The same SHALL hold with `LC_ALL=C.UTF-8` exported by the job. [T]
17. WHEN the output holds `"`, a backslash, a tab, byte 0x01, ESC, a valid multi-byte UTF-8 character, a line of byte 0xFF alone, and a line mixing a valid character with 0xFF THE SYSTEM SHALL send `\"`, `\\`, `\t`, `\u0001`, `\u001b`, the character unchanged, `�`, and `�` for every byte of 0x80 or above on the mixed line. Tests compare exact body text, and run the 0xFF, `é` and long-line cases a second time with `LC_ALL=C.UTF-8` exported. [T]
18. WHEN the command prints 2 MiB across many lines THE SYSTEM SHALL send every body at 1 MiB or less, ship every line once and in order, and finish. A host-side CI step SHALL pass every recorded body through `jq -e .` and fail on invalid JSON. [T] [B]
19. WHEN the command prints one line, then runs a bash wait loop until the fake curl has logged a body, THE SYSTEM SHALL have pushed that line within 5 seconds of printing it, while the command still runs. The loop gives up after 30 s and fails the test. [T]
20. WHEN run mode starts with `DILU_SHIP=1` but cannot read all three non-empty values from fd 8 THE SYSTEM SHALL exit 70 with `dilu-env: loki handoff failed` before running the command. WHEN the job exports `DILU_SHIP=1` and Bitwarden holds no Loki keys THE SYSTEM SHALL run the command with shipping off. [T]
21. WHEN a stream has shipped 32 MiB of body text THE SYSTEM SHALL stop shipping that stream, leave the console unchanged, ship one `dilu` line with the dropped byte count, and not fail the step because of the cap. [T]
22. WHEN the image is built THE SYSTEM SHALL pass `make check-size` at 67,108,864 bytes or less, and `curl -V` of the shipped binary SHALL list `http https` as its only protocols and show OpenSSL as its TLS backend (`make check-curl`, run in the `release.yml` build job, which also prints `curl -V` in the log). The Docker build SHALL fail if the checksum differs or the binary is dynamic. [B]
23. WHEN the build job runs on a pull request, without secrets, THE SYSTEM SHALL run the built image's curl against `https://github.com` with `--proto =https` and the CA bundle and get HTTP 200 (`make check-tls`), so TLS or CA breakage shows before merge. [B]
24. WHEN the smoke job runs with `DILU_KEYS=DOCKERHUB_TOKEN` and the three real keys THE SYSTEM SHALL push the step's lines to Grafana Cloud and exit 0, and the job SHALL assert that the step's captured output contains `dilu-env: command exited with status 0`. WHEN the `DILU_LOKI_*` keys are missing THE SYSTEM SHALL fail the job, because the line is absent. [S]

## Edge cases checklist

- Inputs: empty output and no trailing newline (15), long line (16), binary and non-UTF-8 (17), blank lines (shipped as empty entries; Loki may drop them, assumed harmless), duplicate lines (9), hostile label values (8).
- State: first run with no keys (1); restart or crash mid-step loses at most the unflushed tail, up to 5 s or 256 KiB; no state kept between steps. Retry safety: a repeated batch is deduplicated by Loki. A leaked `DILU_SHIP` fails closed (20).
- Time: one-hour command (19 plus the 30 s curl timeout per push; no timer longer than a push); runner clock off by more than Grafana's accepted window gives a 400 and a failed step, with the status in the message; the 1-hour out-of-order window does not apply because lines are stamped at read time; two steps in parallel share streams but not timestamps.
- Resources: huge output (18, 21; about 1.1 MiB buffered per stream, 32 MiB shipped per stream); disk is never written; shipping adds bash work per line, so logs over a few MB slow the step (README says so); Grafana limits are 5 MB/s per tenant (429, retried once) and 50 GB a month on the free tier.
- Trust: shipped lines pass through the same masker as the console (7). The masker's limits remain, and Grafana keeps its copy for 14 days on the free tier: a secret split across two lines, base64 or URL encoded, or under 4 characters reaches Loki. README Limits says so. Same-uid race on the config pipe: see Credentials and curl.
- Signals: a command killed by a signal (14). `dilu-env` itself killed by SIGKILL, or a job cancelled, loses the unflushed tail. No trap in v1.
- Core dumps: `ulimit -Sc 0` in dump mode, the parent and every shipper, so a crash does not write the token to disk.

## Constitution amendments (same PR, version 2.1.0)

1. Principle VIII, final-stage list: add "a static curl built with only HTTP and HTTPS, at `/usr/local/libexec/dilu/curl`, off `PATH`, used only by `dilu-env`". Rationale line: keeping curl off `PATH` guards against accidental use only; a command that knows the path can run it.
2. Principle VIII, last bullet: replace "`curl`/`wget`" with "`wget`, or `curl` anywhere but that path".
3. Principle V: the command's exit code passes through unchanged unless the command exited 0 and shipping to Loki failed; then `dilu-env` exits 69.
4. Principle VII: the `DILU_` skip does not apply to `DILU_LOKI_URL`, `DILU_LOKI_USER`, `DILU_LOKI_TOKEN`, which `dilu-env` always loads when present and never exports to the command.
5. Scope: add curl and Loki shipping to the v1 in-scope list.
6. Principle VI: unit tests also use a fake `curl`.
7. Principle I: size gate unchanged.

Also update README: image contents, "no downloader" sentence, a Loki section, Limits (see the plan for the text).

## Non-goals

- Grafana Alloy, Promtail or any agent or daemon; no sidecar.
- Metrics, traces, annotations or dashboards. Dashboards are the owner's job in Grafana.
- Re-running the command on a push failure. Only the HTTP push retries.
- Steps that do not run through `dilu-env`; the CI vendor's own setup and post steps; log lines from before `dilu-env` loads secrets.
- Self-hosted Loki, OTLP, or non-HTTPS endpoints. Self-hosted Loki needs a spec amendment (the URL pattern is `grafana.net` only).
- Runners behind an HTTP proxy.
- Structured metadata, and `run_attempt`.
- Tuning knobs (batch size, interval, labels, retry count, cap). Fixed in v1.
- Preserving relative order of stdout and stderr (already lost in the masker).
- A signal trap or flush on job cancellation.
- A flag to downgrade push failures to warnings. Turning shipping off means removing the secrets from Bitwarden.

## Assumptions

- Grafana Cloud Loki only. Basic auth with `USER:TOKEN` works on the owner's stack.
- Free-tier limits checked 2026-12-25 in Grafana's docs: line size 256 KB (not changeable), 5 MB/s ingestion per tenant (429 on excess; Cloud adjusts it), push request 64 MB decompressed (413), 15 labels per stream, 5,000 active streams, 50 GB a month, 14-day retention. Free-tier hard-stop behaviour when the 50 GB is gone was not found in the docs.
- Distroless `cc-debian13` keeps its CA bundle at `/etc/ssl/certs/ca-certificates.crt` (confirmed in distroless `base/testdata/base.yaml`).
- `/proc` and `/dev/fd` are available in the job container, as today.
- The owner adds the three keys to the Bitwarden project the release machine account reads, for the smoke job.
- Trivy does not see a static curl or the OpenSSL inside it. The owner bumps `CURL_VERSION` and the pinned apk versions on security releases.

## Risks

- Quota failure stops pipelines. Decision 3 makes a Grafana outage or an exhausted quota fail every wrapped step, including deploys that succeeded. The kill rule above is the guard. Recommended follow-up if it bites: a `DILU_LOKI_STRICT=0` key, not built now.
- Release smoke depends on Grafana being up, so a Grafana outage blocks a release. Rerun the job.
- A bash-only JSON escaper and batcher is slow on huge logs and is the likeliest place for bugs. Tests 17 and 18 cover it. If it proves too slow, the engineer says so before widening scope.
- Failure state spans subshells: stdout and stderr maskers run in separate processes, so each stops on its own failure and reports through its exit status.
- A curl in the image adds a downloader for anyone who escapes a step. Mitigated by the off-`PATH` location, HTTPS-only build and CA pinning to the system bundle; not removed.
- Masking gaps (see Edge cases, Trust) now copy to a third party that keeps logs for 14 days.
- Closing the pipe fd for the command and keeping the token out of `/proc/$PPID/environ` is the easiest requirement to break. Tests 6 and 20 guard it.
- Pinned apk versions vanish from Alpine's index once superseded, which breaks the build until the pins are bumped. The failure is loud and early.

## Open questions

1. Should the smoke job also read the log back from Loki (needs a separate `logs:read` token in Bitwarden)? Default in this spec: no, a 204 from the push plus the final-line assertion is the proof.
2. Free-tier behaviour at 50 GB is unconfirmed. The owner should check the Grafana Cloud billing page for a hard stop or an overage setting.

Sources for Grafana limits: https://grafana.com/docs/grafana-cloud/send-data/logs/loki-limits/ and https://grafana.com/docs/grafana-cloud/platform/pricing-and-usage/usage-limits/
