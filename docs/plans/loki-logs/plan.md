# Plan: ship step logs to Grafana Cloud Loki

Spec: `docs/plans/loki-logs/spec.md` (edited to match the cuts below). No design.md exists; this plan makes the design calls. Three reviews (engineering, devops, security) are folded in; where they conflicted the lead's decisions apply.

## Decision

`dilu-env` ships in-process, in pure bash, with one static curl for transport.

1. Dump mode (the process `bws` starts) prints the three `DILU_LOKI_*` values as unexported assignments in the same `exports` text it already prints. The parent shell evals them as plain shell variables, validates them, and hands them to run mode through an inherited pipe on fd 8 (a process substitution, so no temp file). It sets `DILU_SHIP=1` as the only signal in the environment. Run mode reads fd 8 once, closes it, and unsets `DILU_SHIP` before the command starts. Run mode fails closed: if `DILU_SHIP=1` and any of the three reads fails or is empty, it exits 70.
2. Run mode already has two masker processes (stdout, stderr). Each becomes its own Loki shipper for its own stream: it prints the masked line to the console as today and appends the line to an in-memory batch. A third push, for the `dilu` stream (load warnings and the final status line), runs in the main process after the pipeline ends.
3. Curl gets the URL and basic-auth credentials from `-K <(printf ...)` (a pipe, not argv) and the body on stdin from `printf '%s' "$body" |`.

### Alternatives rejected

| Option | Why not |
|---|---|
| One shipper process fed by both maskers through one pipe | Writes over 4096 bytes (PIPE_BUF) from two processes can interleave and corrupt lines. Splitting records to fit adds more code than it saves. |
| One shipper polling two fds with `read -t` | Partial reads and polling latency; more code than one shipper per stream. |
| Pipe both stdout and stderr of the command into one masker | Changes console behaviour (stderr would arrive on stdout). |
| Config through a here-string or file | Bash backs larger here-strings with a temp file; `/tmp` writes break Principle II. A process substitution is always a pipe. |
| `--data-binary @-` plus curl's own `--retry` | Curl cannot rewind a stdin pipe, so its retry would send an empty body. |
| Body in argv (`--data-raw`) | Single argument limit is 128 KiB; the body is up to about 1 MiB. |
| Shared "push failed" flag between maskers | They are separate processes; a variable does not cross. Each shipper stops on its own failure and reports through its exit status. Worst case is one failed push per shipper (three), not one. |
| mbedTLS 4.x | Smaller binary, but curl 8.24.0 against mbedTLS 4 was never built here. OpenSSL is the known path and the size headroom is about 25 MiB. |
| Structured metadata for `run_id` | Needs Loki 3 with the feature on. `run_id` as a label costs 3 streams per step per run, and for a single user the active-stream limit counts only recent streams. |
| Vendored Alloy/Promtail | Non-goal. |

### TLS library: OpenSSL 3.5.10 from Alpine apk, static

Alpine 3.25 (pkgs.alpinelinux.org, read 2026-12-25): `openssl-dev` 3.5.10-r0, `openssl-libs-static` 3.5.10-r0 (x86_64). Pin both with `=3.5.10-r0`; curl gets `--with-openssl`. Expected stripped curl: 4 to 5 MiB. The image is 40,822,167 bytes (CI run 51715660280) against a 67,108,864 byte budget, so about 25 MiB of headroom. The real gate is `make check-size` at 64 MiB; there is no separate allowance.

Pinned apk versions disappear from Alpine's index after a superseding release. The build then fails at `apk add`, early and loudly. Bump `OPENSSL_APK_VERSION` (and `CURL_VERSION`) on security releases. Trivy does not see static curl or the OpenSSL inside it, so the owner does these bumps; README Limits says so.

Curl uses musl's resolver in a static build. It reads `/etc/resolv.conf` and `/etc/hosts`, which Docker injects. No NSS libraries are needed, so the glibc distroless base is not a problem (bash and bws are musl-static already).

### Curl version and checksum

Version: curl 8.24.0 (released 2026-12-09). Source: `https://curl.se/download/curl-8.24.0.tar.gz`. SHA-256 of the tarball:

```
879678355aba249bff88332d297dae28c606dbd435720faa52d166c2abf15ef4  curl-8.24.0.tar.gz
```

Verified (devops): both tarballs were downloaded. The `.tar.xz` sha512 matches Alpine aports' APKBUILD for curl 8.24.0-r0, and its decompressed tar stream is identical to the `.tar.gz`, whose sha256 is the line above. No gpg gate. The `.tar.gz` is used because the build stage unpacks it with busybox `tar xzf`.

The checksum goes in a new file `image/curl.sha256`, not in `image/checksums.sha256`: the existing download RUN runs `sha256sum -c checksums.sha256` over every line, so a curl line there would fail it before curl is downloaded, and editing that RUN would invalidate the cached bash and busybox layers.

### CA bundle

`/etc/ssl/certs/ca-certificates.crt`, confirmed by distroless `base/testdata/base.yaml` (the `cc-debian13` image is built on `base`). The PR-time `make check-tls` and the smoke job prove it at run time.

## Cut from spec

| Cut | Reason |
|---|---|
| Two retries with 1 s and 2 s backoff | One retry after 2 s. A failed push fails the step, so one transient 5xx would fail a good deploy; one retry is worth 6 lines. A second adds delay for no new class of recovery. |
| Structured metadata (`sha`, `job_id`, `run_id`, `run_attempt`) | Dropped entirely (review decision). `run_id` becomes a label; `run_attempt` is not shipped; GitHub and GitLab give sha and job from the run id. Removes the Loki 3 dependency. |
| `ci` label | `repo` and `ci_job` already separate vendors. |
| 128-byte label cut | Loki's label value limit is 2048 bytes; CI names are far shorter. |
| Stop all shipping after the first failure | Maskers are separate processes. Each stops on its own failure (at most three failed pushes per step). |
| Warnings shipped in an early first batch | Warnings join the final `dilu` push. |
| Per-sequence U+FFFD replacement of invalid UTF-8 | A line that is not wholly valid UTF-8 has every byte of 0x80 and above replaced with `�`. Far less code than a decoder. |
| `--show-error` and curl stderr | The failure line prints only `HTTP <code>` or `curl exit <n>`; curl's text is discarded. |
| Self-hosted Loki, proxied runners | Non-goals. The URL pattern is `grafana.net` only; curl ignores proxy settings. |
| Success metrics that need a canary or `gh run list` counting | The owner checks by hand. |
| gpg verification of curl | Replaced by the Alpine sha512 cross-check, done. |
| 5 MiB volume test | 2 MiB crosses the 256 KiB flush eight times and keeps the CI test fast in pure bash. |
| One shared 64 MiB cap | The two shippers are separate processes and cannot share a counter. Each gets 32 MiB, which gives 64 MiB per step. |

Kept despite pressure: the 128 KiB line cut. Without it, one long line makes Grafana reject the whole batch with 400 and fails the step.

## Files

| File | Change |
|---|---|
| `Dockerfile` | After the busybox RUN: `ARG CURL_VERSION=8.24.0`, `ARG OPENSSL_APK_VERSION=3.5.10-r0`, `COPY image/curl.sha256`, one RUN that installs the pinned apk packages and downloads and checks the tarball, one RUN that builds, gates and installs curl at `/out/usr/local/libexec/dilu/curl`. The existing RUNs and the first `apk add` line are untouched. |
| `image/curl.sha256` | New. The curl line above. |
| `Makefile` | `check-curl` and `check-tls` targets; add `tests/fake/curl` to `SHELL_FILES`; `test` mounts the fake over `/usr/local/libexec/dilu/curl` and an optional `BODIES_DIR` as `/bodies`; update `.PHONY`. |
| `bin/dilu-env` | Dump, parent and run mode changes (below). |
| `tests/fake/curl` | New fake. |
| `tests/run.sh` | New `# --- Loki shipping ---` section. |
| `.github/workflows/release.yml` | Build job: `make check-curl`, `make check-tls`, `BODIES_DIR` on the Test step, a `jq -e .` step. Smoke job: additions to the existing step plus one new step. |
| `README.md` | Loki section, image contents, "no downloader" sentence, Limits, Development targets. |
| `.specify/memory/constitution.md` | Amendment, version 2.1.0. |
| `docs/plans/loki-logs/spec.md` | Synced to the cuts. |

## Dockerfile

After the busybox RUN, before the `COPY bin/...` lines:

```dockerfile
ARG CURL_VERSION=8.24.0
ARG OPENSSL_APK_VERSION=3.5.10-r0

COPY image/curl.sha256 .
RUN set -eu; \
    apk add --no-cache "openssl-dev=${OPENSSL_APK_VERSION}" "openssl-libs-static=${OPENSSL_APK_VERSION}"; \
    wget -q "https://curl.se/download/curl-${CURL_VERSION}.tar.gz"; \
    sha256sum -c curl.sha256

RUN set -eu; \
    tar xzf "curl-${CURL_VERSION}.tar.gz"; \
    cd "curl-${CURL_VERSION}"; \
    ./configure --disable-shared --enable-static --disable-dependency-tracking --with-openssl \
        --with-ca-bundle=/etc/ssl/certs/ca-certificates.crt \
        --disable-ftp --disable-file --disable-ldap --disable-ldaps --disable-rtsp --disable-dict \
        --disable-telnet --disable-tftp --disable-pop3 --disable-imap --disable-smtp \
        --disable-gopher --disable-mqtt --disable-ipfs --disable-websockets --disable-manual --disable-docs \
        --disable-libcurl-option --disable-cookies --disable-hsts --disable-alt-svc --disable-netrc \
        --without-zlib --without-brotli --without-zstd --without-libpsl --without-nghttp2 \
        --without-libidn2 --without-libssh2 --without-ngtcp2 --without-nghttp3 \
        CFLAGS=-Os; \
    make -j"$(nproc)" LDFLAGS=-all-static; \
    strip src/curl; \
    ./src/curl -V; \
    [ "$(./src/curl -V | sed -n 's/^Protocols: //p')" = "http https" ]; \
    if readelf -lW src/curl | grep -q INTERP; then echo "curl is dynamic" >&2; exit 1; fi; \
    install -D -m 0755 src/curl /out/usr/local/libexec/dilu/curl
```

`LDFLAGS=-all-static` is on `make` only, so configure's feature probes run with ordinary flags. The flag list is the starting point; the engineer checks every flag against `./configure --help` of 8.24.0 and drops unknown ones. The gates are fixed: Protocols line equals exactly `http https`, no `INTERP` header (static), checksum match, and `curl -V` names OpenSSL (`make check-curl`). Dead flags (`--disable-smb`, `--disable-ntlm`, `--without-librtmp`) are gone. If configure cannot find the static OpenSSL, add `PKG_CONFIG` via `apk add pkgconf` in the first RUN, or `--with-openssl=/usr`. `/usr/local/libexec/dilu` is not on `PATH` (distroless `PATH` is `/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin`). No `wget`, no `curl` symlink.

## Makefile

```make
.PHONY: lint image test check-size check-curl check-tls

test:
	docker run --rm -v "$(CURDIR)/tests:/t:ro" -v "$(CURDIR)/tests/fake/bws:/usr/local/bin/bws:ro" \
		-v "$(CURDIR)/tests/fake/curl:/usr/local/libexec/dilu/curl:ro" \
		$(if $(BODIES_DIR),-v "$(BODIES_DIR):/bodies") $(IMAGE) bash /t/run.sh

check-curl:
	@out=$$(docker run --rm --entrypoint /usr/local/libexec/dilu/curl $(IMAGE) -V) || exit 1; \
	echo "$$out"; \
	test "$$(printf '%s\n' "$$out" | sed -n 's/^Protocols: //p')" = "http https" || { echo "curl lists protocols besides http and https" >&2; exit 1; }; \
	printf '%s\n' "$$out" | grep -Eq '^curl .*OpenSSL/' || { echo "curl has no OpenSSL backend" >&2; exit 1; }

check-tls:
	@code=$$(docker run --rm --entrypoint /usr/local/libexec/dilu/curl $(IMAGE) -q --noproxy '*' --tlsv1.2 \
		--proto =https --cacert /etc/ssl/certs/ca-certificates.crt --silent --max-time 30 \
		--output /dev/null --write-out '%{http_code}' https://github.com); \
	echo "https://github.com: HTTP $$code"; \
	test "$$code" = 200 || { echo "TLS or CA bundle check failed" >&2; exit 1; }
```

The test target has no env knob in `dilu-env` for the curl path: the mount replaces the real file. `check-curl` and `check-tls` run on the CI host, which has `sed` and `grep`; only the image lacks them. `check-tls` needs no secrets, so it runs on pull requests.

## Contracts

### Bitwarden keys

| Key | Rule | Example |
|---|---|---|
| `DILU_LOKI_URL` | `^https://[a-z0-9-]+(\.[a-z0-9-]+)*\.grafana\.net/loki/api/v1/push$` | `https://logs-prod-012.grafana.net/loki/api/v1/push` |
| `DILU_LOKI_USER` | `^[0-9]+$` | `123456` |
| `DILU_LOKI_TOKEN` | `^[A-Za-z0-9._~+/=-]+$` | `glc_eyJ...` |

All three or none. Anything else exits 65 before the command, naming keys, never values. The validator runs in a function with `local LC_ALL=C` so `[a-z]` ranges are byte-based; the function returns before the final `exec`, so nothing reaches the command's environment. Self-hosted Loki needs a spec amendment.

### Internal handoff

- Dump stdout adds, besides today's lines: `DILU_LOKI_URL=%q` (and USER, TOKEN) for each present key, and `warns=%q` (load warnings joined by newline) when non-empty. These are plain assignments, never `export`.
- Parent: next to `unset DILU_KEYS`, add `unset DILU_LOKI_URL DILU_LOKI_USER DILU_LOKI_TOKEN DILU_SHIP warns` (drops job-supplied values and a job-exported handoff signal), then `eval "$exports"`, validate, then, only when shipping:
  `exec 8< <({ printf '%s\n' "$DILU_LOKI_URL" "$DILU_LOKI_USER" "$DILU_LOKI_TOKEN"; [[ -z ${warns-} ]] || printf '%s\n' "$warns"; })`, `unset` the four variables, `export DILU_SHIP=1`, then the existing `exec "$0" --dilu-run "$@"`. With no keys, `DILU_SHIP` stays unset.
- Run mode, if `DILU_SHIP` is `1`: `unset DILU_SHIP`; read three lines from fd 8 into `loki_url loki_user loki_token`, each read must succeed and each value must be non-empty, else `die "loki handoff failed" 70`; read the remaining lines into `load_warns`; `exec 8<&-`. If `DILU_SHIP` is not `1`, run mode ships nothing. The engineer may use `[[ -e /dev/fd/8 ]]` as the signal instead of `DILU_SHIP` if it is simpler, provided the fail-closed rule holds: the parent still unsets any job-supplied signal, and run mode with the signal but without three good values exits 70.
- Fd 8 is fixed. A job that leaks its own fd 8 into `dilu-env` is out of scope.
- `ulimit -Sc 0` goes near the top of the script, before any mode branch, so dump mode, the parent, run mode and every shipper inherit it. A failing `ulimit` (hard limit already 0 is fine; an error is not expected) must not abort the script: `ulimit -Sc 0 2>/dev/null || true`.

### Loki request

`POST $DILU_LOKI_URL`, `Content-Type: application/json`, basic auth. One body per push, one stream per body:

```json
{"streams":[{"stream":{"job":"dilu","stream":"stdout","repo":"owner/name","ci_job":"build","run_id":"123"},
 "values":[["1766650000123456001","line"]]}]}
```

- Labels `repo` (`GITHUB_REPOSITORY` else `CI_PROJECT_PATH`), `ci_job` (`GITHUB_JOB` else `CI_JOB_NAME`) and `run_id` (`GITHUB_RUN_ID` else `CI_PIPELINE_ID`) are omitted when the source is empty. No structured metadata, no third array element.
- Label values pass through the same escaper as lines, so `"`, `\` and control characters in a job name stay valid JSON.
- Timestamp: `${EPOCHREALTIME/[.,]/}` (microseconds) followed by a 3-digit counter that resets when the microsecond changes. Strictly increasing per stream.
- Success is any HTTP 2xx. Failure text: `dilu-env: loki push failed: HTTP <code>` or `curl exit <n>`, to stderr, no body, no token, no user.

### Curl call

```
printf '%s' "$body" | http_proxy= https_proxy= HTTPS_PROXY= ALL_PROXY= all_proxy= NO_PROXY= no_proxy= \
  CURL_HOME= XDG_CONFIG_HOME= SSLKEYLOGFILE= CURL_CA_BUNDLE= SSL_CERT_FILE= SSL_CERT_DIR= \
  /usr/local/libexec/dilu/curl -q -K <(printf 'url = "%s"\nuser = "%s:%s"\n' "$loki_url" "$loki_user" "$loki_token") \
  --globoff --noproxy '*' --tlsv1.2 --proto =https --proto-redir =https --max-redirs 0 \
  --cacert /etc/ssl/certs/ca-certificates.crt --silent --connect-timeout 10 --max-time 30 \
  -H 'Content-Type: application/json' --data-binary @- --output /dev/null --write-out '%{http_code}' 2>/dev/null
```

- `-q` is the first argument, or curl would read a `.curlrc`. No `-L`. Never `-k`, `--insecure`, `-v`, `--trace`. The config pipe and the body pipe are two separate fds.
- Proxied runners cannot ship in v1: `--noproxy '*'` and the emptied variables make curl connect directly. Documented in README and the spec.
- The call sits in a command substitution so the write-out code and the exit status come back together, with `+e` limited to that capture:

```
out=$(
  set +e
  printf '%s' "$body" | <env> curl ... 
  printf ' %s' "${PIPESTATUS[1]}"
)
code=${out% *}; rc=${out##* }
```

  Curl's exit status comes from `PIPESTATUS[1]` of the `printf | curl` pipeline. The code must match `^[0-9]{3}$`; otherwise, or when `rc` is not 0, the reason is `curl exit $rc`. Retry once after 2 s on a non-zero `rc`, 429 or 5xx. `set -e` stays on everywhere else in the shippers.

### Exit rule

Final status is the command's code if non-zero, else 69 if any shipper or the final push failed, else 0.

- A failed shipper returns the internal status `SHIP_FAIL=199`, never 69, so it cannot be mistaken for a command code in the common case.
- Inner group: `"$@" 2>&1 1>&3 3>&- | mask_stream stderr >&2` leaves `PIPESTATUS` = (command, stderr shipper). The group exits with the command's code if non-zero, else the stderr shipper's status.
- Outer pipeline `PIPESTATUS` = (inner group, stdout shipper). Main derives `cmd` (0 when the inner status is 0 or `SHIP_FAIL`, else the inner status) and `ship_failed` (the inner status is `SHIP_FAIL`, or the stdout shipper returned `SHIP_FAIL`, or the final push fails).
- The final line `dilu-env: command exited with status N` always shows `cmd`. The step exits `cmd` if non-zero, else 69 if `ship_failed`, else 0.
- Known limit: a command that itself exits 199 is read as "command 0, stderr shipper failed" and the step exits 69. Accepted; recorded under Open risks. The engineer may close it (for example with a status byte on a spare pipe) only if the code stays small.

## dilu-env changes in detail

Dump mode:

1. Before the existing loop, for each of the three names: if set and exported (`[[ -v $n && ${!n@a} == *x* ]]`), `printf '%s=%q\n' "$n" "${!n}"`.
2. In the loop, handle the three names before the `-v` found check at line 41: `DILU_LOKI_URL | DILU_LOKI_USER | DILU_LOKI_TOKEN) continue ;;`. This must come first, so a key listed in `DILU_KEYS` but absent never reaches `die "secret $name not found"`, and a listed key never becomes an `export` line. They behave the same listed or not. No "skipping" warning for them.
3. `skip()` in the no-`DILU_KEYS` path also appends to a `warns` array; at the end print `warns=%q` of the newline-joined text when non-empty. The console message stays on stderr as today.

Parent mode: as in Contracts. Validation order: count present keys (0, 1, 2, 3). 0: nothing else changes. 1 or 2: `die "missing DILU_LOKI_<names>; set all three or none" 65`. 3: regex checks, each failing `die "DILU_LOKI_<X> is invalid" 65`. Validation runs after the `bws` call, so a config error exits 65 before the command starts. Errors before the Loki config is read (missing `BWS_ACCESS_TOKEN`, `bws` failure) go to the console only, by design.

Run mode:

- Add the token to `masks` (when 4 or more characters, same rule as secrets) before the longest-first sort, so the existing `::add-mask::` loop covers it.
- Build `head_stdout`, `head_stderr`, `head_dilu` once, label values escaped with the same escaper.
- `loki_esc` sets `esc` from `$1` with no subshell. Order: backslash and `"` by parameter expansion first; then, if `[[ $esc == *[[:cntrl:]]* ]]`, loop an array of the 32 control codes plus DEL (built once with `printf -v`), and for each code run the replacement only when `[[ $esc == *"$code"* ]]` (tab becomes `\t`, the rest `\u00XX`; `\n` and `\r` short forms are optional and the tests pin whatever the code emits); then, if `[[ $esc == *[$'\x80'-$'\xff']* ]]` and the line is not wholly valid UTF-8 (regex built from byte ranges), replace each byte of 0x80 or above with `�`. The image's bash is musl-static, where `printf '%d' "'\xff"` returns 255 or 57343 depending on locale, so never compute byte values: use patterns only.
- `LC_ALL=C` is assigned inside the shipper function (its own process, so the command is not affected) and before the final `dilu` push in the main process, after the pipeline ends. Never `export LC_ALL`. Tests rerun the long-line, 0xFF and `é` cases with `LC_ALL=C.UTF-8` exported by the job and check the command still sees that value.
- Per-line order: join partial reads into `line`, apply masks, console `printf '%s\n' "$line"` (masked, uncut), then cut `line` at 131072 bytes and append ` [truncated]` when longer, then `loki_esc`. Masking before the cut means a secret straddling byte 131072 is masked whole.
- `loki_entry` appends one `["ts","esc"]` to the `batch` array and bumps the counter and `size`. The body is built at flush: `printf -v body '%s%s%s' "$head" "${batch[*]}" ']}]}'` with `local IFS=,`. No string concatenation per line.
- Messages on the `dilu` stream (warnings, final line, dropped-bytes line) go through the same masks before escaping.
- `loki_push BODY` runs the curl call, retries once after 2 s (pause is `read -r -t 2 <> <(:) || true`; the image has no `sleep`, and `|| true` is needed because `read` returns 142 under `set -e`), prints the failure line, returns 1 on failure.
- Cap: each shipper counts the escaped bytes it has put in batches. Past 33554432 (32 MiB) it stops adding entries, counts the dropped bytes, keeps printing to the console, and at the end pushes one `dilu` body `dilu-env: <stream> shipping stopped at the 32 MiB cap, dropped <n> bytes`. The cap does not set `failed` and does not change the exit status; a failed push of that note is an ordinary push failure.
- `mask_stream NAME` keeps today's loop when not shipping. When shipping, `ship_stream` as follows, state in locals so each process has its own:

```
LC_ALL=C
while :; do
  (( count && EPOCHSECONDS - first >= 5 )) && flush
  if (( count )); then t=$(( first + 5 - EPOCHSECONDS )); (( t < 1 )) && t=1
     IFS= read -r -t "$t" part && rc=0 || rc=$?
  else IFS= read -r part && rc=0 || rc=$?; fi
    rc 0: line+=part, line complete
    rc > 128 (timeout): line+=part, keep reading the same line (bash stores the partial text)
    rc 1 (EOF): line+=part; if line is empty, stop; else this is the last line, stop after it
  apply masks; printf '%s\n' "$line"  (console, always, full length)
  unless failed or capped: cut, escape, loki_entry; size += ${#entry}; count++; if size >= 262144 flush
done; flush; note the cap if hit; return $(( failed ? SHIP_FAIL : 0 ))
```

  The timeout is clamped to at least 1 second (`read -t 0` only polls). Only `rc > 128` is a timeout. `rc 1` is EOF only when nothing was read in the whole line; text read with rc 1 is a final unterminated line. `flush` calls `loki_push`; on failure it sets `failed=1` and drops the batch. After `failed`, the console path stays and nothing is buffered.
- Pipeline:

```
set +e +o pipefail
{ "$@" 2>&1 1>&3 3>&- | mask_stream stderr >&2
  s=("${PIPESTATUS[@]}"); exit $(( s[0] ? s[0] : s[1] )); } 3>&1 | mask_stream stdout
s=("${PIPESTATUS[@]}")
```

  `set +e +o pipefail` applies only around this pipeline; restore `set -e` straight after the `PIPESTATUS` copy. With shipping on, main then derives `cmd` and `ship_failed` as in the Exit rule, prints `dilu-env: command exited with status $cmd` to stderr, builds the `dilu` entries (load warnings stamped at read time, then the final line), pushes once, and exits per the rule. With shipping off it exits as today.

Memory: each masker holds one batch (at most 256 KiB plus the last entry; a 128 KiB line escapes to at most 768 KiB, so under 1.1 MiB) and the fork for curl copies it on write. Three processes at most, a few MiB total. Disk is never written.

SIGTERM, SIGKILL, job cancel: no trap (non-goal). The command's own death by signal appears as `128+n` in the final line. Unflushed tail (up to 5 s or 256 KiB per stream) is lost when `dilu-env` or the container is killed.

## Test plan (qa runs, `make test` in CI)

### Fake curl (`tests/fake/curl`)

Bash, `#!/usr/bin/bash`, mounted at `/usr/local/libexec/dilu/curl`. Env: `FAKE_CURL_DIR_PREFIX` (a path prefix under `/tmp`, or under `/bodies` when that directory is mounted and writable; the image has no `mktemp`, `mkdir`, or `rm`) and `FAKE_CURL_STATUS` (space-separated list consumed one per call, last repeats; each item is an HTTP code or `exit:N`). Per call `N`, claimed atomically with `set -o noclobber; : > prefix.N.argv`, it writes `prefix.N.argv` (one arg per line), `prefix.N.env` (`export -p`), `prefix.N.config` (content of the file named after `-K`), `prefix.N.body` (stdin, via `IFS= read -r -d ''`, so trailing newlines survive). It prints the HTTP code, or exits N. Tests do not delete files; they use a new prefix per test. `tests/run.sh` picks `/bodies` as the prefix root when it exists and is writable, else `/tmp`.

Tests assume stdout and stderr runs fit the sequence order: retry tests run commands that print nothing, so the only push is the final `dilu` one.

### JSON validity (host side)

`make test` is run with `BODIES_DIR=$RUNNER_TEMP/bodies` (created `0777`, since the container user is not the runner user). A following CI step runs `jq -e . "$f" >/dev/null` on every `*.body` file there and fails on the first invalid one. It also fails if the directory holds no bodies, so a silently skipped mount cannot pass. `jq` is on the ubuntu runners. The 2 MiB test, the escape test and the label-injection test all land there.

### Map (24 criteria, each a test group in `tests/run.sh`)

| # | Criterion | Test |
|---|---|---|
| 1 | With no Loki keys, behaviour is unchanged: fake curl never called, console and exit codes as before. `PATH` without `tests/fake` finds neither `curl` nor `wget`. | `run_env` with existing fixtures, assert no `prefix.0.argv`; `PATH=/usr/bin:/usr/local/bin` `command -v` check. |
| 2 | One or two keys exit 65, naming the missing keys, no values, command not run. | Three loops over subsets; assert message and absence of value. |
| 3 | Invalid values exit 65 naming the key: empty, `http://`, `https://example.com/...`, `https://x.grafana.net.evil.com/loki/api/v1/push`, wrong path, uppercase host, URL with space, user `12a`, token with `"` or space. User `0` with a 1-char token passes. | Table-driven. |
| 4 | Command sees none of `DILU_LOKI_*` or `DILU_SHIP`; `LC_ALL` as the job set it; a job-env `DILU_LOKI_URL` is ignored; `DILU_KEYS=DB_PASS` ships and the command sees `DB_PASS`; empty `DILU_KEYS` prints no `skipping secret DILU_LOKI_*`; `DILU_KEYS=DILU_LOKI_TOKEN` keeps the token from the command; a Loki key listed in `DILU_KEYS` but missing from Bitwarden gives no "secret not found" and no extra output versus unlisted. | `bash -c 'echo ${DILU_LOKI_URL-unset}'`, argv URL recorded. |
| 5 | Curl argv, env, config: argv holds none of URL, user, token; env holds none of the three names; config holds URL, `user = "U:T"`; argv starts with `-q` and holds `--globoff`, `--noproxy` `*`, `--tlsv1.2`, `--proto =https`, `--proto-redir =https`, `--cacert /etc/ssl/certs/ca-certificates.crt`, and not `-L`, `-k`, `--insecure`; env has `https_proxy`, `CURL_HOME`, `XDG_CONFIG_HOME`, `SSLKEYLOGFILE`, `CURL_CA_BUNDLE` set empty even when the job exports them. | Read recorded files. |
| 6 | The command reads `/proc/$PPID/environ`, `/proc/$PPID/cmdline`, and its own `/proc/self/environ`: no `DILU_LOKI_` and no token; `/proc/self/fd` lists no fd 8. | `bash -c` scan using `mapfile -d ''`. |
| 7 | Masking: a loaded secret (single, multi-line, on stdout and stderr) and the Loki token print `***` on console and in every recorded body; the secret value appears in no body or argv. A secret that straddles byte 131072 is masked in the body and console. A secret split across a `read -t` timeout (the command prints half, waits 6 s with a bash loop, prints the rest) is masked. A skip warning containing a secret-like value on the `dilu` stream is masked. | Compare bodies. |
| 8 | Streams and labels: `a` on stdout and `b` on stderr yield two bodies with `stream` stdout and stderr, each with `job=dilu`; GitHub vars give `repo`, `ci_job`, `run_id` labels; GitLab vars map the same; unset vars are omitted. A `GITHUB_JOB` of `a"b\c<newline>d` gives a body that parses as JSON (host-side `jq`) and contains the escaped text. | Exact substring matches on bodies. |
| 9 | Three lines, including three identical ones: timestamps are 19 digits and strictly increasing. | Parse bodies with bash. |
| 10 | `dilu` stream: a skipped-secret warning and `dilu-env: command exited with status 3` are shipped; the final line is also on stderr; otherwise console output equals the no-Loki run for a stdout-only command. | Compare. |
| 11 | All pushes 204, command 0: exit 0. | Status check. |
| 12 | Push fails for good (400, `exit:7`, `exit:127`, and a fake printing `abc` as the code): command 0 gives 69, command 3 gives 3; messages `dilu-env: loki push failed: HTTP 400` or `curl exit N`; none holds token, user or body; command runs once (marker count); rest of output still on console; the final line reads `status 0` for command 0 even when exit is 69. A stderr-only push failure with command 0 also exits 69 with `status 0`. | Table. |
| 13 | Retry once: `503 204` exits 0 after 2 calls; `503 503` exits 69 after 2 calls; `exit:28 204` exits 0; `400` makes 1 call; `401`, `413` the same. | Count `argv` files. |
| 14 | Command `kill -9 $$` exits 137 and ships `status 137`; earlier lines flushed. | Status and body. |
| 15 | No output: only the `dilu` stream is pushed, exit 0. Output `x` without newline ships line `x`, no newline character. | Bodies. |
| 16 | Line of 131072 bytes intact; 131073 bytes ships 131072 plus ` [truncated]`; console shows all 131073. Rerun with `LC_ALL=C.UTF-8` exported. | Length checks. |
| 17 | Escapes: `"`, `\`, tab, `0x01`, `é`, a separate line `0xFF`, a line mixing `é` and `0xFF`, ANSI `0x1b`: exact body text, including `�` replacement of every high byte on the mixed line. Rerun the `é`, `0xFF` and mixed cases with `LC_ALL=C.UTF-8` exported. | Exact compare. |
| 18 | 2 MiB over many lines: every body at most 1 MiB, every line once and in order, finishes. Budget starts at 60 s; tune it after the first CI run to about three times the observed time. All bodies valid JSON (host-side `jq`). | Concatenate bodies, count. |
| 19 | One line, then the command waits (bash loop, gives up after 30 s) until the fake has logged a body: pushed within 5 s while the command runs. | Loop with `EPOCHSECONDS`. |
| 20 | `dilu-env --dilu-run` with `DILU_SHIP=1` and no fd 8 exits 70 with `loki handoff failed`, command not run; same with fd 8 holding only two lines or an empty line; a job-exported `DILU_SHIP=1` with no Loki keys runs the command normally with shipping off. | Direct run-mode calls with prepared fds. |
| 21 | Cap: past the cap the console still shows every line, bodies hold at most the capped bytes, one `dilu` body reports the dropped count, exit 0. | Run a copy of `bin/dilu-env` with the constant lowered (see note). |
| 22 | Build: `make check-size` (64 MiB) and `make check-curl` (Protocols exactly `http https`, OpenSSL named), `curl -V` in the log; the Dockerfile fails on checksum or dynamic binary. | CI job steps. |
| 23 | `make check-tls` returns 200 from `https://github.com` on pull requests. | CI job step. |
| 24 | Smoke: `DILU_KEYS=DOCKERHUB_TOKEN` plus the three real keys; the assert step sees `dilu-env: command exited with status 0` in the captured output; it fails when the keys are missing; `/proc/*` environ and cmdline hold no `DILU_LOKI_` name and no `glc_` string within uid 1001's reach; the `0xFF` line is accepted. | `release.yml` smoke. |

Row 21 note: 32 MiB is too slow to push through pure bash in CI, and the spec allows no env knob in `dilu-env`. The cap is the shell variable `ship_cap=33554432`. `tests/run.sh` reads `bin/dilu-env` into a variable, writes it to `/tmp/dilu-env-cap` with `${script/ship_cap=33554432/ship_cap=262144}`, makes it executable and runs that copy with 2 MiB of output. The copy runs the same code with one constant changed.

Existing tests must all pass unchanged. The "no DILU_ prefix" tests show `DILU_LOKI_*` is the only exempt family: one new test keeps `DILU_OTHER` skipped with a warning.

### Release smoke (`release.yml`, smoke job)

The existing step runs under `dilu-env bash` as its shell, so the final status line prints after the step's own commands finish. The assertion therefore needs a second step that captures the output.

Existing step additions (edit only the `run:` block):

- `echo "dilu smoke $GITHUB_SHA"` and `printf 'invalid byte: \xff\n'`.
- Extend the `/proc/[0-9]*/environ` loop: fail on `DILU_LOKI_*` names and on any value containing `glc_` (write the pattern as `glc"_"` so the script text does not match itself in cmdline scans). Add a `/proc/[0-9]*/cmdline` scan with the same patterns. Both scans cover only processes the job user (1001) can read; the comment in the script says so. Assert `[[ ! -e /proc/self/fd/8 ]]`.

New step "Assert logs were shipped", normal shell (`bash --noprofile --norc -euo pipefail {0}`), env `BWS_ACCESS_TOKEN` and `DILU_KEYS: DOCKERHUB_TOKEN`:

```
if ! out=$(dilu-env bash --noprofile --norc -c 'echo "dilu smoke $GITHUB_SHA"' 2>&1); then printf '%s\n' "$out"; exit 1; fi
printf '%s\n' "$out"
[[ $out == *"dilu-env: command exited with status 0"* ]] || { echo "::error::no shipped final status line; are the DILU_LOKI_* keys in Bitwarden?"; exit 1; }
```

When the keys are missing, shipping is off, the line is absent, and the step fails. A failed push exits 69 and fails the step through the `if`. No log read-back (needs a second token; Open question 1 default stays no).

## Constitution amendment (version 2.1.0, MINOR)

Edit `.specify/memory/constitution.md`:

- Principle I: unchanged text.
- Principle V, last bullet becomes: "The wrapped command's exit code MUST pass through unchanged, except that `dilu-env` MUST exit 69 when the command exited 0 and shipping its output to Loki failed."
- Principle VI second bullet: "Unit tests MUST use a fake `bws` and a fake `curl` instead of the network."
- Principle VII third bullet: append "The exception is `DILU_LOKI_URL`, `DILU_LOKI_USER` and `DILU_LOKI_TOKEN`: `dilu-env` MUST always load them when present, MUST NOT export them to the wrapped command, and MUST keep them out of every process environment and argument list."
- Principle VIII final-stage list: add "a static curl built with only HTTP and HTTPS, at `/usr/local/libexec/dilu/curl`, off `PATH`, used only by `dilu-env`". Add the rationale: keeping curl off `PATH` guards against accidental use only; a command that knows the path can run it.
- Principle VIII last bullet: "No final image may contain a package manager, `wget`, `curl` anywhere but `/usr/local/libexec/dilu/curl`, `sudo`, or setuid binaries."
- Scope, in scope for v1: add "shipping each step's masked output to Grafana Cloud Loki with a static curl".
- Footer: `**Version**: 2.1.0 | **Ratified**: 2026-12-24 | **Last Amended**: 2026-12-25`.

## README

New section after "How it works" (draft; the engineer polishes and runs stop-slop):

> ## Shipping logs to Grafana Cloud Loki
>
> Add three secrets to the Bitwarden project your machine account reads: `DILU_LOKI_URL` (the Grafana Cloud push URL, `https://<stack>.grafana.net/loki/api/v1/push`), `DILU_LOKI_USER` (the numeric user) and `DILU_LOKI_TOKEN` (a token scoped to `logs:write` and nothing else). From the next run, `dilu-env` pushes each step's masked stdout and stderr, and a final `dilu-env: command exited with status N` line, to Loki. Streams carry the labels `job=dilu`, `stream`, `repo`, `ci_job` and `run_id`. Each run adds up to three streams per step; that is fine for one user because Grafana counts only recently active streams. Remove the secrets to turn it off. If the keys are missing, shipping is off and `dilu-env` says nothing.
>
> Your command never sees the three keys. If a push fails, the step fails with exit 69 unless your command already failed; the stderr line `dilu-env: loki push failed: ...` says why. A failed push is retried once after 2 seconds. Only Grafana Cloud URLs are accepted, and runners behind an HTTP proxy cannot ship.

Also: image contents sentence lists curl at `/usr/local/libexec/dilu/curl`; the "no downloader" sentence says steps have no `curl` or `wget` on `PATH`; Development: add `make check-curl` and `make check-tls`.

Limits gets these points, in the README's own voice:

- Grafana keeps shipped lines for 14 days on the free tier. Anything the masker misses (a secret split over two lines, encoded, or under 4 characters) is stored there.
- Shipping adds bash work per line. Logs over a few MB slow the step. A push failure or an exhausted quota fails the step.
- Lines up to 128 KiB ship whole; longer ones are cut in Loki only. Each stream stops shipping at 32 MiB per step.
- A job cancelled or killed loses up to 5 seconds of unflushed output.
- Config errors before the Loki config is read (missing `BWS_ACCESS_TOKEN`, a `bws` failure) go to the console only.
- Trivy does not see the static curl or its OpenSSL. Bump `CURL_VERSION` and the pinned apk versions on security releases.
- A command running as the same user can race the config pipe or read shipper memory and obtain the Loki token; scope the Grafana token to `logs:write`.

## Ordered steps and briefs

Parallel group A = {1, 2, 6}. Steps 1 and 2 both edit `Makefile` and `release.yml` in separate hunks; merge by hand. Then 3 (needs 2), 4 (needs 3), 5 (needs 4 and 1).

### Step 1: static curl in the image (parallel)

Goal: the image has a static HTTPS-only OpenSSL curl at `/usr/local/libexec/dilu/curl`, checksum-pinned, size within budget, and CI shows `curl -V` and proves TLS works before merge.

Files: `Dockerfile`, `image/curl.sha256` (new), `Makefile` (`check-curl`, `check-tls`, `.PHONY`), `.github/workflows/release.yml` (build job only: steps `make check-curl IMAGE=dilu-runner:ci` and `make check-tls IMAGE=dilu-runner:ci` after "Size budget"; both run on pull requests, no secrets).

Do exactly what the "Dockerfile" and "Makefile" sections above say: own layers after busybox, `image/curl.sha256` with the line `879678355aba249bff88332d297dae28c606dbd435720faa52d166c2abf15ef4  curl-8.24.0.tar.gz`, pinned `openssl-dev=3.5.10-r0` and `openssl-libs-static=3.5.10-r0`, `--with-openssl`, `LDFLAGS=-all-static` on `make` only, `--disable-dependency-tracking`, no dead flags, the `readelf` gate `if readelf -lW src/curl | grep -q INTERP; then echo "curl is dynamic" >&2; exit 1; fi`.

Acceptance: the build fails if the checksum differs, if Protocols is not exactly `http https`, or if the binary is dynamic; `make check-curl` prints `curl -V` and passes; `make check-tls` returns 200; `make check-size` passes and the PR reports the image size before and after (CI `image size:` line from main versus the branch; main is 40,822,167 bytes).

Constraints: no new line in `image/checksums.sha256`; no curl symlink or copy on `PATH`; no `wget` in the final stage; flags checked against 8.24.0 `./configure --help`; no docker on the 1 GB dev VM, so verify with `bash -n` and CI only; the existing RUN steps stay byte-identical so their cache survives.

Verify: CI "Build", "Size budget", "check-curl", "check-tls" steps.

### Step 2: fake curl and Makefile mount (parallel)

Goal: a test double that records every call and returns scripted statuses, plus the plumbing that lets CI validate recorded bodies with `jq`.

Files: `tests/fake/curl` (mode 0755, shebang `#!/usr/bin/bash`), `Makefile` (`test` mounts the fake over `/usr/local/libexec/dilu/curl` and `BODIES_DIR` as `/bodies` when set; `SHELL_FILES` adds the fake), `.github/workflows/release.yml` (build job: Test step creates `$RUNNER_TEMP/bodies` with mode 0777 and passes `BODIES_DIR`; a new step after Test checks every `*.body` with `jq -e .` and fails when there are none).

Acceptance: as in "Fake curl" above; `shellcheck tests/fake/curl` passes; two concurrent calls never share a call number; the fake never reads the real network.

Constraints: bash builtins only, no `mkdir`, `rm`, `cat`, `mktemp`; no env knob added to `dilu-env`; the new `release.yml` steps use no new action.

Verify: `make lint`; exercised by the step 4 tests in CI.

### Step 3: config transport, validation, fail-closed handoff (after 2)

Goal: with all three keys in Bitwarden, `dilu-env` validates them and carries them to run mode over fd 8 without exporting; with none, behaviour is unchanged. No shipping yet: run mode reads and discards. Run mode fails closed.

Files: `bin/dilu-env`, `tests/run.sh`.

Do: `ulimit -Sc 0 2>/dev/null || true` near the top; dump-mode changes (three names handled before the found check, plain assignments, `warns`); parent: unset `DILU_LOKI_*`, `DILU_SHIP` and `warns`, count, validate with the `grafana.net` URL regex under `local LC_ALL=C`, hand over on fd 8, set `DILU_SHIP=1`; run mode: read three non-empty lines or `die "loki handoff failed" 70`, read remaining lines into `load_warns`, `exec 8<&-`, `unset DILU_SHIP`.

Acceptance: map rows 1 to 4, 6 and 20 pass; existing tests pass unchanged; `DILU_SHIP` is unset before the command runs; `make lint` passes.

Constraints: bash 5.3 builtins only; the three values never go through `export`, argv or a file; fd 8 closed before `"$@"` runs; `set -euo pipefail` and `-p` stay; keep the `case` order so `GITHUB_ACTIONS` and the other skips are unchanged; error messages name keys, never values.

Verify: `make lint` and `make test IMAGE=dilu-runner:ci` in CI (release workflow Test step).

### Step 4: shipping (after 2 and 3)

Goal: batching, escaping, push, retry, cap, exit rules and final line, per "dilu-env changes in detail", "Loki request", "Curl call" and "Exit rule" above.

Files: `bin/dilu-env`, `tests/run.sh`.

Acceptance: map rows 5, 7 to 19 and 21 pass; existing tests pass; no change to console output when shipping is off.

Constraints: no subshell per line (a command substitution per push is fine); no external binary besides `/usr/local/libexec/dilu/curl`; token only in memory and curl's config pipe; `-q` first; no `-k`; never print the response body; `set -e` stays inside shippers with `+e` only around the `PIPESTATUS` capture; `LC_ALL=C` never exported; shipper failure returns `SHIP_FAIL=199` and the final line shows the command's own code; mask, then cut, then escape; no new flags or knobs; if the escaper is too slow for the 2 MiB test under 60 s in CI, say so in the PR before widening scope. Re-check on the image's bash 5.3 that `read -t` keeps the partial text after a timeout.

Verify: `make test IMAGE=dilu-runner:ci` in CI; the `jq` step.

### Step 5: smoke additions (after 4 and 1)

Goal: the release smoke pushes one real line, scans `/proc` for leaks, and fails if shipping did not happen.

Files: `.github/workflows/release.yml` smoke job only.

Do: the existing step additions and the new "Assert logs were shipped" step described under "Release smoke".

Acceptance: row 24 behaviour; the job fails with the `DILU_LOKI_*` keys absent; no new action; no new permissions.

Constraints: owner lifted the no-workflow-edit rule for this repo on 2026-11-29 for the smallest change only; edit only the smoke steps and the Step 1 and 2 build hunks. Use the Write tool, not a shell heredoc, for any script that mentions secrets. The `/proc` scans cover only uid 1001; say so in a comment.

Verify: the `smoke` job on the first push to `main`; `curl exit 77` means the CA path is wrong, `curl exit 60` means the bundle did not validate Grafana.

### Step 6: docs and constitution (parallel)

Goal: README and constitution state the new behaviour; version 2.1.0.

Files: `README.md`, `.specify/memory/constitution.md`.

Acceptance: text matches "Constitution amendment" and "README" above, including every Limits point; no em dashes; `stop-slop` applied.

Verify: `grep -n 'Version' .specify/memory/constitution.md` shows 2.1.0; read-through.

## Failure modes

| Step | What can fail | Detection | Behaviour | Test |
|---|---|---|---|---|
| Config | One or two keys set | Count in parent | Exit 65 before command | 2 |
| Config | Bad value, non-Grafana URL, injection chars | Regex | Exit 65 names key | 3 |
| Config | Loki key listed in `DILU_KEYS` but missing | Handled before found check | Same as unlisted | 4 |
| Handoff | Job-supplied `DILU_LOKI_URL` redirects logs | `unset` before eval | Ignored, not exported | 4 |
| Handoff | Job-exported `DILU_SHIP=1` | Parent unsets; run mode checks fd 8 | Shipping off with no keys; exit 70 if run mode sees the signal without values | 20 |
| Handoff | Values reach the command's environ or fds | Command scans `/proc` | Never exported, fd 8 closed | 6, 24 |
| Handoff | Reads from fd 8 fail or are empty | Check each read | Exit 70 `loki handoff failed` | 20 |
| Curl | Binary missing | Exit 127 | Push failed, step 69 or command code | 12 |
| Curl | Ambient proxy, `.curlrc`, key-log env redirect or capture traffic | `-q`, `--noproxy`, emptied env | Ignored | 5 |
| Curl | TLS validation fails | Curl exit 60 or 77 | Push failed | 22, 23, 24 |
| Curl | Write-out is not three digits | Regex check | Reported as `curl exit N` | 12 |
| Push | 5xx, 429, reset | Code or exit | One retry after 2 s, then fail | 13 |
| Push | 400, 401, 413 | Code | No retry, fail | 13 |
| Push | Grafana slow | `--max-time 30` | Fail after retry, at most about 66 s per shipper | 12 |
| Escape | Control or invalid bytes | Test | Escaped, valid JSON | 17, 18 |
| Escape | Hostile `GITHUB_JOB` | Label escaper | Valid JSON, escaped | 8 |
| Batch | Huge line | Length check after masking | Cut at 131072 | 16 |
| Batch | Secret straddles cut or timeout | Mask before cut, join partials | Masked | 7 |
| Batch | Huge output | Flush at 256 KiB, 32 MiB cap | Bounded memory and Grafana volume | 18, 21 |
| Batch | Quiet command | Timed read, clamp to 1 s | Flush by 5 s | 19 |
| Exit | Shipper failure hides or replaces command code | `PIPESTATUS`, `SHIP_FAIL` | Command code wins; final line shows it | 12 |
| Signal | Command killed | Status 137 | Final line shipped | 14 |
| Signal | `dilu-env` or job killed | None | Tail lost, documented | none |
| Build | Checksum differs, dynamic curl, extra protocol | Build gates | Build fails | 22 |
| Build | Pinned apk version gone from Alpine | `apk add` error | Build fails early; bump pins | 22 |
| Build | CA path or TLS broken | `make check-tls` on PRs | PR fails | 23 |
| Release | Shipping silently off in smoke | Final-line assertion | Job fails | 24 |

## Pre-mortem

Assume it shipped and broke.

1. **A step fails with 69 after Grafana is down or over quota.** Prevented: kill rule in the spec, retry once, message names the reason, cap stops a runaway stream at 32 MiB. Residual risk accepted by the owner's decision.
2. **A secret or the token appears in Loki or `/proc`.** Prevented: values travel by pipe only; token masked; mask runs before the cut and covers `dilu`-stream messages; rows 6, 7 and the smoke `/proc` scan. Residual: same-uid race on the config pipe (see Security assessment) and masker gaps in README Limits.
3. **The escaper or timed read corrupts or splits lines.** Prevented: partial-read handling on timeout, clamp to 1 s, rows 15 to 19 pin exact bodies, `jq -e .` on every body. The partial-read behaviour was checked on bash 5.2 only; step 4 re-checks on the image's 5.3.
4. **Curl is dynamic, lists extra protocols, or TLS does not work in the image.** Prevented: build-stage `INTERP`, Protocols and checksum gates, `check-curl`, `check-tls` on every PR, the smoke assertion.
5. **Shipping is silently off in production, or a handoff glitch drops it.** Prevented: run mode fails closed with exit 70, the smoke job fails when the final line is missing, `DILU_SHIP` is unset by the parent so a job cannot fake it. Image size and Trivy blindness: `check-size` at 64 MiB with 25 MiB headroom; README tells the owner to bump `CURL_VERSION` and the apk pins.

## Invariants for property tests

1. For any output, the concatenation of shipped `stdout` lines in order equals the console stdout lines (modulo the 131072 cut and the 32 MiB cap).
2. Every pushed body is valid JSON (`jq -e .`) and is at most about 1.1 MiB.
3. Timestamps in one stream strictly increase.
4. The token, user and URL appear in no argv, no environ and no body; the token appears only in the config pipe.
5. With no Loki keys, the console bytes and exit code equal those of the previous release.
6. The command runs exactly once whatever the push results.
7. Exit code is the command's when non-zero, else 69 exactly when a push failed, else 0; the final line always shows the command's own code.
8. No shipped body holds a masked secret value, wherever the line is cut or split.
9. After a failed push in a stream, that stream makes no further curl calls.
10. `DILU_SHIP` and `DILU_LOKI_*` are never in the command's environment; `LC_ALL` there equals what the job set.
11. Run mode with the handoff signal and fewer than three non-empty values never runs the command.
12. A stream ships at most 32 MiB of body text per step.

## Edge-case checklist (feiyi-edge-cases)

- Inputs: empty output (handled, test 15); one line, the maximum 131072 and one over (handled, 16); duplicates (handled, 9); Unicode, control bytes, invalid UTF-8, also under an exported UTF-8 locale (handled, 17); embedded newline or quote in a label value (handled, 8); embedded newline in a key name (it splits into several warning lines, harmless); NUL (lost, bash drops it); malformed or missing config (handled, 2 and 3); a Loki key listed in `DILU_KEYS` but absent (handled, 4).
- State: first run with no keys (handled, 1); crash mid-step loses the unflushed tail (documented); retry is safe because Loki dedupes identical entries; partial failure (a stdout push fails, stderr succeeds) gives a partial log plus exit 69 (handled, 12); no state kept between steps; no migration (old images never had the keys); leaked `DILU_SHIP` (handled, 20).
- Time and concurrency: two shippers push at once, separate streams and processes (handled, fake claims call numbers atomically); curl timeouts 10 s and 30 s (handled); `read -t` clamped to 1 s and partial lines joined (handled, 7 and 19); runner clock drift gives a 400 and a failed step (accepted, in README); timestamp counter handles same-microsecond lines (handled, 9); late events cannot occur because lines are stamped at read time.
- Resources: disk never written, and core dumps disabled with `ulimit -Sc 0` (by design); memory bounded to one batch per process (handled, 18); huge output (handled, 18, 21); Grafana down or garbage (handled, 12; garbage is judged by status code only); a quiet long-running command (handled, 19); 1 GB host (a few MiB); image size (handled, 22).
- Permissions and trust: only Bitwarden values count, job variables are unset (handled, 4); config-injection characters blocked by regex (handled, 3); logs pinned to `grafana.net` (handled, 3); token never in argv, environ or fds of the command (handled, 6); ambient proxy, `.curlrc` and key-log variables neutralised (handled, 5); fd 8 inherited from a hostile job is out of scope. A same-uid command can race `/proc/<curl pid>/fd` for the config pipe or read shipper memory (residual risk, see Security assessment); this is new exposure, not the same as secrets already in the process.
- UI: N/A (no UI). The console is the only surface; its content is unchanged except the final status line.

## Rollout and rollback

Rollout: merge, release workflow publishes `sha-<commit>`; the owner adds the three keys to Bitwarden when ready (nothing ships before; shipping is silently off without them). Watch the first smoke job log and confirm the assert step passes. Push a `v*` tag only after a green smoke that shows `command exited with status`.

Rollback: remove the three Bitwarden secrets (shipping off at once, no image change); or re-point pipelines at the previous `sha-` or version tag. A push to `main` never moves version tags, so consumers on a version tag stay on the previous image. Do not push a `v*` tag if the smoke fails. The image change is additive, and the old image ignores the keys (it skips them with a warning).

## Infrastructure assessment (devops)

- Curl source checksum is verified, not just computed: both `.tar.xz` and `.tar.gz` were downloaded; the `.tar.xz` sha512 matches Alpine aports' APKBUILD for curl 8.24.0-r0, the decompressed tar streams are identical, and the `.tar.gz` sha256 is `879678355aba249bff88332d297dae28c606dbd435720faa52d166c2abf15ef4`. No gpg gate.
- CA bundle path `/etc/ssl/certs/ca-certificates.crt` confirmed by distroless `base/testdata/base.yaml`.
- Size: current image 40,822,167 bytes (CI run 51715660280); about 25 MiB under the 64 MiB gate; curl with OpenSSL adds 4 to 5 MiB. The 64 MiB check is the gate.
- OpenSSL packages pinned in Alpine 3.25 at 3.5.10-r0. Curl gets its own Dockerfile layers and checksum file, so version bumps rebuild only those layers and do not touch bash or busybox.
- Static gate in the build: no `INTERP` header; Protocols exactly `http https`; `curl -V` printed in CI.
- PR-time TLS check (`make check-tls`, no secrets) shows TLS and CA breakage before merge.
- Trivy does not scan static curl or its OpenSSL; the owner bumps pins on security releases (README Limits).
- Tests: fake curl mounted over the image path; recorded bodies validated on the host with `jq -e .` (on ubuntu runners); the 2 MiB timing budget is tuned after the first CI run.
- Release: smoke needs the owner to add the three keys to Bitwarden first; the smoke job fails without them by design. No new third-party action, no new GitHub secret.
- Required changes folded in: steps 1, 2 and 5.

## Security assessment

- Exposure added: a curl binary in the image (off `PATH`, HTTPS-only, TLS 1.2 minimum, CA bundle pinned by `--cacert`, URL pinned to `*.grafana.net`); the token in the memory of the run-mode process family and in the curl config pipe; masker gaps reach a third party for 14 days.
- Controls: values enter only from Bitwarden; job-supplied `DILU_LOKI_*` and `DILU_SHIP` are unset; handoff over fd 8 closed before the command, run mode fails closed (exit 70); config validated against curl config injection; curl run with `-q`, `--noproxy '*'`, `--globoff`, no `-L`, and proxy, `CURL_HOME`, `XDG_CONFIG_HOME`, `SSLKEYLOGFILE`, `CURL_CA_BUNDLE` emptied; `LC_ALL=C` inside the shipper only; mask before cut, so a secret cannot straddle the cut; label values escaped; `ulimit -Sc 0` in every process; `/proc` leak test and smoke scan of environ and cmdline (uid 1001 scope).
- Residual risk: a command running as the same uid can race `/proc/<curl pid>/fd` for the config pipe, or read the shipper's memory, and obtain the token. Impact is a token that can only write logs. Users must scope the Grafana token to `logs:write`. This is new exposure; the earlier claim that it matches existing exposure of secrets in the same process is withdrawn.
- Constitution rationale: curl off `PATH` guards against accidental use only.
- Required changes folded into steps 1, 3, 4 and 5.

## Open risks

- Unverified: curl 8.24.0 configures against the static OpenSSL 3.5.10 packages and links with `-all-static` (step 1 closes this in CI); `printf` high-byte behaviour in the musl bash (the plan avoids it); the escaper's speed in pure bash; `read -t` partial-text behaviour on bash 5.3.
- A command that itself exits 199 is read as a stderr shipper failure: it reports final-line status 0 and the step exits 69.
- Up to three failed pushes per step (about 66 s worst case with Grafana fully down) before the step exits.
- Quota exhaustion fails every wrapped step; `DILU_LOKI_STRICT=0` is the follow-up if the kill rule fires.
- Release smoke depends on Grafana being up, and on the owner adding the keys first.
- The invalid-UTF-8 line policy is coarser than the original spec; if the regex route does not work in musl bash, fall back to shipping high bytes unchanged and let the smoke job's `0xFF` line show whether Loki accepts them. A cut inside a multi-byte character makes that line take the replacement.
- Same-uid token theft (see Security assessment) is accepted, not closed.
- Pinned apk versions vanish from Alpine's index after a superseding release; the build breaks until the pins are bumped.
- Open questions 1 and 2 in the spec stand (smoke read-back; free-tier behaviour at 50 GB).
