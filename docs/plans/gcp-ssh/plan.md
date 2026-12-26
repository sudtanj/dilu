# Plan: dilu-gcp-ssh

Spec: `docs/plans/gcp-ssh/spec.md`. Research: `docs/plans/gcp-ssh/research.md`. No design.md exists; this plan makes the design calls. Nothing here was built or run (the planning machine has 1 GB RAM); every verification command below runs in CI or on the engineer's machine.

## Decision

Add one static Go binary, `dilu-gcp-ssh`, built in a new digest-pinned Go build stage and copied to `/usr/local/bin/dilu-gcp-ssh` in the final image. It reimplements the IAP TCP relay framing (about 200 lines, `coder/websocket`) and uses `golang.org/x/crypto/ssh` for SSH and `golang.org/x/oauth2` for the service account token. It is one `package main` of about 8 source files.

Layout choice: the Go module lives in `cmd/dilu-gcp-ssh/` with its own `go.mod` and `go.sum`, not at the repo root.

- The Dockerfile copies only that directory into the Go stage, so editing `bin/dilu-env` or the README never invalidates the Go layers, and the Go stage never sees shell files.
- A root `go.mod` would put Go metadata next to a bash project and make every future `go ./...` walk `docs/` and `tests/`.
- Module path: `github.com/sudtanj/dilu/cmd/dilu-gcp-ssh`. Nothing imports it, so the path is cosmetic.

### Alternatives rejected

| Option | Why not |
|---|---|
| Ship `gcloud` in a second image tag | About 240 MB; the infra constitution allows one job image; two images double the digest-pin and test surface. |
| Static `ssh` plus a relay helper in bash | No tool in the image can speak the websocket framing; bash has no `/dev/tcp` here by design (constitution VIII). |
| Use `cedws/iapc` as a library | MIT or GPL-3 dual licence, no reconnect, Go library API, and it wraps a `net.Listener` for local forwarding. We need a `net.Conn` with our own error classes and no listener. The framing is small enough to own and test. Keep it as the cross-check. |
| `davidspek/go-iap-tunnel` | Parses the session ID as `uint64` (wrong; the ID is opaque bytes), one star. |
| `gorilla/websocket` | Last release 2024-06; `coder/websocket` is context-aware, has zero dependencies and exposes `CloseStatus` for the 4xxx codes. |
| `google.CredentialsFromJSON` | Accepts `external_account` and `authorized_user` credentials, which can read files or call other URLs named in the JSON. `google.JWTConfigFromJSON` accepts service account keys only. |
| `golang.org/x/crypto/ssh/knownhosts` | Built for a file. We pin 1 to 3 keys from the API and compare marshalled bytes in a 10-line callback. |
| Run `go test` in `release.yml` with `actions/setup-go` | One more third-party action to pin, a second toolchain copy outside the pinned image, and `make` parity breaks. Tests run inside `docker build` instead (see Dockerfile). |
| Honour the `token_uri` in the key JSON | The key would pick where its signed JWT goes. Production uses the constant Google URL; the test hook overrides it. |
| Env vars to point the tool at fake endpoints | A production foot-gun: an earlier step could plant one and capture the token. Unexported struct fields set only by `_test.go` files are not reachable from the environment or flags. |
| Reconnect in v1 | About 100 more lines and a state machine on a protocol path nobody has run live. A relay drop is exit 206; infra's `setup.sh` is already safe to run twice. |

### Test hooks without a foot-gun

```go
type endpoints struct {
    tokenURL    string // https://oauth2.googleapis.com/token
    osLoginBase string // https://oslogin.googleapis.com/v1
    computeBase string // https://compute.googleapis.com/compute/v1
    iapURL      string // wss://tunnel.cloudproxy.app/v4/connect
}
func prodEndpoints() endpoints
```

`main()` calls `run(prodEndpoints(), ...)`. `_test.go` files build an `app` with `httptest` URLs (`http://127.0.0.1:N`, `ws://127.0.0.1:N`). The websocket and HTTP code accept any scheme, so production needs no special case. Guards:

- `TestProdEndpoints` asserts all four defaults are `https://` or `wss://` on `googleapis.com` or `cloudproxy.app` hosts.
- `TestEnvReads` scans the package's non-test `.go` files and asserts the only `os.Getenv` or `os.LookupEnv` calls are for the four `GCP_*` names, plus `os.Unsetenv` of `SSL_CERT_FILE` and `SSL_CERT_DIR`.
- The clock and sleep are fields on `app` (`now func() time.Time`, `sleep func(context.Context, time.Duration) error`), so retry tests run in microseconds.

## Constitution check

| Principle | Result |
|---|---|
| I. Under 64 MiB, no daemon | PASS. Run 51887803080 on `main` measured 47,166,555 bytes against 67,108,864: 19,942,309 bytes (19.0 MiB) of headroom. The estimated stripped binary is 6 to 8 MB (research section 6, not built), leaving about 11 to 13 MiB. The `make check-size` limit stays 64 MiB. The binary is a short-lived process, not a daemon. |
| II. Stateless, ephemeral secrets | PASS with one clause added (amendment). The tool holds the key, token and generated key in memory only and writes no file. |
| III. Vendor-neutral | PASS. The tool needs only environment variables and a command; nothing GitHub-specific. `make` parity: see Makefile. |
| IV. Security | PASS with one clause added. Never prints a secret. Runs as `nonroot`. |
| V. Fail closed | PASS with one clause added. No host keys means no connection; no retry after the command starts; the remote exit status passes through. |
| VI. Executable verification | AMEND. "Unit tests MUST use a fake `bws` and a fake `curl`" says nothing about Go. Add: Go code is tested by `go test` with in-process fakes, run inside `docker build`. Tests stay deterministic: loopback only, injected clock. |
| VII. Bitwarden provider | PASS, no change. `GCP_*` keys are ordinary upper-case keys: no reserved prefix, not shell variables. They reach the wrapped command, as `DILU_KEYS` intends. |
| VIII. Distroless | AMEND. "Final stage MUST contain only ..." gains the Go binary. "Every download pinned and verified by SHA-256" is met for modules by `go.sum` (`go mod verify` in the build) and for the toolchain by the image digest. "Project tooling MUST be bash scripts" is scoped to tooling: `dilu-gcp-ssh` is a shipped product binary, not tooling. |
| IX. Release pipeline | PASS, no change. Same workflow, same tags. The smoke job gains one step. Trivy reads Go build info in the binary, so the module set is scanned (unlike static curl). |

### Constitution amendment (version 2.2.0, MINOR)

Edit `.specify/memory/constitution.md` in the implementing PR and bump `Version` to 2.2.0, `Last Amended` to the merge date:

- Principle II, new bullet: "`dilu-gcp-ssh` MUST keep its credentials, token and generated SSH key in process memory and MUST NOT write them or any other file."
- Principle IV, new bullet: "`dilu-gcp-ssh` MUST NOT print a secret value, access token or private key, and its error messages MUST name the variable, never the value."
- Principle V, new bullet: "`dilu-gcp-ssh` MUST fail closed: no SSH connection without pinned host keys from the VM's guest attributes, no retry after the remote command starts, and the remote exit status MUST pass through unchanged. Its own failures use exit codes 200 to 207."
- Principle VI, edit the second bullet: "... Unit tests MUST use a fake `bws` and a fake `curl` instead of the network, and Go tests MUST use in-process fakes on loopback (`httptest`, a fake IAP relay, an in-process SSH server) with an injected clock."
- Principle VIII, edit the final-stage bullet: add "and `dilu-gcp-ssh`, a static Go binary built in a separate golang build stage pinned by digest, with its modules pinned and verified by `go.sum`". Edit "Project tooling MUST be bash scripts or Makefile targets" to "Project tooling ...; the one shipped Go program is `dilu-gcp-ssh`".
- Scope & Non-Goals, in scope: add "`dilu-gcp-ssh`, which runs one command on a GCP VM over IAP SSH using a service account key". Out of scope: add "Go programs other than `dilu-gcp-ssh`".
- Development Workflow: "CI MUST run `make lint`, `make test`, ..." gains "and the Go build-stage checks (`gofmt`, `go vet`, `go test`) as part of the image build".

## Files

| Path | Change |
|---|---|
| `cmd/dilu-gcp-ssh/go.mod`, `go.sum` | New. `go 1.26.0`; `golang.org/x/oauth2 v0.38.0`, `golang.org/x/crypto v0.62.0`, `github.com/coder/websocket v1.8.17`. `go.sum` generated by `go mod tidy` once and committed. |
| `cmd/dilu-gcp-ssh/main.go` | New. `main()`, flag parsing, signal handling, `recover` to 207, `scrubEnv`, wiring `app`. |
| `cmd/dilu-gcp-ssh/errors.go` | New. `class`, `toolErr`, exit codes, `scrub`, message formatting. |
| `cmd/dilu-gcp-ssh/config.go` | New. `loadConfig`. The only place that reads the environment. |
| `cmd/dilu-gcp-ssh/retry.go` | New. `app`, `endpoints`, the retry loop and its transient or permanent classification. |
| `cmd/dilu-gcp-ssh/google.go` | New. Token source, OS Login import and delete, guest-attribute host keys, the shared HTTP client and error-body reader. |
| `cmd/dilu-gcp-ssh/iap.go` | New. `dialIAP`, `tunnelConn` (a `net.Conn` over the framing). |
| `cmd/dilu-gcp-ssh/session.go` | New. `runSession`: SSH client config with pinned keys, session, stdin, keepalive, exit mapping. |
| `cmd/dilu-gcp-ssh/run.go` | New. `execute`: the orchestration in the spec's flow, including cleanup. |
| `cmd/dilu-gcp-ssh/*_test.go` | New. `fakes_google_test.go`, `fakes_iap_test.go`, `fakes_ssh_test.go`, plus one `_test.go` per source file and `property_test.go`. |
| `Dockerfile` | Add stage `gobuild` and one `COPY --from=gobuild`. |
| `Makefile` | Add `test-go` and `check-gcp-ssh`; add both to `.PHONY`. |
| `tests/run.sh` | Add the `dilu-gcp-ssh` shell group (spec criterion 14). |
| `.github/workflows/release.yml` | Add `make check-gcp-ssh` step to `build`, and a smoke step. No other change. |
| `README.md` | Add a `dilu-gcp-ssh` section, an image-contents sentence, a Limits entry, Development target list. |
| `.specify/memory/constitution.md` | Amendment above. |

No change to `bin/dilu-env`: the tool reads plain environment variables and the existing `DILU_KEYS` path delivers them.

## Dockerfile

Add after the existing `build` stage and before the final `FROM`:

```dockerfile
# dilu-gcp-ssh: static Go binary. gofmt, vet and the tests run here, so a red test fails `docker build`.
FROM golang:1.26-alpine3.25@sha256:4d2cf55d41880773be5cf6ad35fbdd53d3555d44e476a7892594482eac973bbe AS gobuild
ENV CGO_ENABLED=0 GOTOOLCHAIN=local GOFLAGS="-mod=readonly -buildvcs=false"
WORKDIR /src
COPY cmd/dilu-gcp-ssh/go.mod cmd/dilu-gcp-ssh/go.sum ./
RUN go mod download && go mod verify
COPY cmd/dilu-gcp-ssh/ ./
RUN set -eu; \
    [ -z "$(gofmt -l .)" ] || { gofmt -l . >&2; exit 1; }; \
    go vet ./...; \
    go test -count=1 -timeout 180s ./...; \
    go build -trimpath -ldflags "-s -w" -o /out/dilu-gcp-ssh .; \
    go version -m /out/dilu-gcp-ssh | tee /dev/stderr | grep -q 'CGO_ENABLED=0'
```

Final stage, after `COPY --from=build /out/ /`:

```dockerfile
COPY --from=gobuild --chmod=0755 /out/dilu-gcp-ssh /usr/local/bin/dilu-gcp-ssh
```

Notes for the engineer:

- The digest above is the multi-arch index digest of `golang:1.26-alpine3.25` read from Docker Hub on 2026-12-26. Re-read it with `docker buildx imagetools inspect golang:1.26-alpine3.25` before committing; if it differs, use the new one and say so in the PR. Go 1.27.5 exists but x/crypto and x/oauth2 need only 1.26.0; stay on 1.26 (research item 8) unless 1.26 has gone end of life.
- `GOTOOLCHAIN=local` stops Go from downloading a different toolchain during the build. `go.mod` says `go 1.26.0`, which the pinned image satisfies.
- The first `COPY` of `go.mod`/`go.sum` plus `go mod download` caches modules until dependencies change.
- No `-race`: it needs cgo and a C toolchain.
- Generate `go.sum` once with the same image: `docker run --rm -v "$PWD/cmd/dilu-gcp-ssh:/src" -w /src golang:1.26-alpine3.25@sha256:<digest> sh -c 'go mod tidy'`, after the source imports exist.

## Makefile

```make
.PHONY: ... test-go check-gcp-ssh

# Runs gofmt, go vet and go test in the Go build stage (the same RUN that `make image` runs).
test-go:
	docker build --target gobuild --progress=plain -t $(IMAGE)-go .

# The binary starts as nonroot in the final image and reports a usage error without configuration.
check-gcp-ssh:
	@out=$$(docker run --rm --entrypoint /usr/local/bin/dilu-gcp-ssh $(IMAGE) 2>&1); code=$$?; \
	echo "$$out"; \
	test "$$code" = 200 || { echo "dilu-gcp-ssh exited $$code, want 200" >&2; exit 1; }; \
	printf '%s\n' "$$out" | grep -q '^dilu-gcp-ssh: error\[usage\]' || { echo "no usage line" >&2; exit 1; }
```

Principle III parity: `make image` runs the Go checks locally and the CI `Build` step runs the same Dockerfile, so both run `gofmt`, `go vet` and `go test`. `make test-go` runs only that stage. `make lint` stays shellcheck-only; the Go lint lives in the Dockerfile so no host Go install is needed. `release.yml` Build step is unchanged in shape: the `cache-from: type=gha` cache covers the Go stage.

## Contracts

### Environment and flags

As the spec. `loadConfig(getenv func(string) string, args []string) (config, error)` is the single reader. `config{saKey []byte, saEmail, saClientID, project, zone, vm, command string}`.

### Exit codes and classes

```go
const (
    exitUsage    = 200 // class usage
    exitAuth     = 201
    exitHostKey  = 202
    exitTunnel   = 203
    exitSSH      = 204
    exitStatus   = 205
    exitLost     = 206
    exitInternal = 207
)
type toolErr struct {
    class     class
    msg       string // one line, no newline, already scrubbed
    transient bool   // retry allowed before the command starts
    cause     error
}
```

Printed form: `dilu-gcp-ssh: error[auth]: token exchange: HTTP 400 invalid_grant: <message>`. A remote nonzero status prints `dilu-gcp-ssh: remote exit N`. Warnings (key delete failed) print `dilu-gcp-ssh: warning: ...`.

### REST calls (all with `Authorization: Bearer <token>`, `Content-Type: application/json` where a body exists)

| Call | Request | Response used |
|---|---|---|
| Token | JWT bearer grant to `tokenURL` through `oauth2/jwt` with scope `https://www.googleapis.com/auth/cloud-platform` and `cfg.TokenURL` forced to the endpoint field | access token, expiry |
| Host keys | `GET {computeBase}/projects/{p}/zones/{z}/instances/{vm}/getGuestAttributes?queryPath=hostkeys/` | `queryValue.items[]` with `key` (type) and `value` (base64). Parse with `ssh.ParseAuthorizedKey([]byte(key+" "+strings.Fields(value)[0]))`. Keep ed25519, ecdsa-sha2-nistp256, ssh-rsa; skip others with no message. HTTP 404 or zero usable keys: `hostkey`. 403: `auth`. |
| Import | `POST {osLoginBase}/users/{email}:importSshPublicKey?projectId={p}`, body `{"key":"<authorized_keys line>","expirationTimeUsec":"<string>"}`. On HTTP 400 or 404, repeat once with `{client_id}` from the key if it has one. | `loginProfile.posixAccounts[primary].username`; the `sshPublicKeys` entry whose `key` equals ours gives `fingerprint`. Missing primary account or fingerprint: `auth`, "OS Login returned no POSIX account". |
| Delete | `DELETE {osLoginBase}/users/{user}/sshPublicKeys/{fingerprint}` with the same `{user}` form that succeeded | status only |

Path segments go through `url.PathEscape`; the `:` in `:importSshPublicKey` stays literal. The HTTP client has a 15 s per-call timeout, `Proxy: nil`, TLS 1.2 minimum, no redirects followed (`CheckRedirect` returns `http.ErrUseLastResponse`; a 3xx is an `auth` error naming the status). Error bodies are read through `io.LimitReader(.., 4096)`, parsed as `{"error":{"status","message"}}`, and only those two fields (cut to 200 characters) reach the message.

### IAP relay

URL: `{iapURL}?project={p}&port=22&zone={z}&instance={vm}&interface=nic0`. Headers `Authorization: Bearer <token>`, `Origin: bot:iap-tunneler`. Subprotocol `relay.tunnel.cloudproxy.app`. Compression off. Read limit 16384 plus 6 bytes of header. If the handshake fails with HTTP 400, dial once more with `&newWebsocket=True` added (research open risk 4).

Frames (binary messages, big endian), per research section 3:

| tag | name | direction | layout |
|---|---|---|---|
| 0x0001 | CONNECT_SUCCESS_SID | server to client | tag(2) len(4) sid(len) |
| 0x0002 | RECONNECT_SUCCESS_ACK | server to client | tag(2) ack(8) |
| 0x0004 | DATA | both | tag(2) len(4) payload(len <= 16384) |
| 0x0007 | ACK | both | tag(2) ack(8) |

Rules: the first server frame must be tag 0x0001 or the dial fails (`tunnel`); the SID is kept as opaque bytes and never printed. A frame shorter than its header, a `len` that does not match the message size, a DATA frame over 16384 payload bytes, and an ACK that decreases or exceeds the bytes sent are `tunnel` errors. A 0x0002 frame (reconnect only) and unknown tags are ignored. The client sends ACK with the cumulative DATA payload bytes received when unacked bytes exceed 32768, and every 2 s while unacked bytes exist. Writes split at 16384. `tunnelConn.Read` serves from a leftover buffer first, then loops reading frames until a DATA frame arrives; `Write` takes a mutex; `Close` is idempotent; deadline methods are no-ops (the handshake timeout closes the conn from a timer instead).

Close and status mapping, at dial or later:

| Signal | Class | Transient |
|---|---|---|
| HTTP 401, 403 on handshake; close 4033 | `auth` | no |
| HTTP 404; close 4047 | `tunnel` | no |
| HTTP 400 (after the newWebsocket retry) | `tunnel` | no |
| HTTP 429, 5xx; close 1006, 4003, 4077; dial network error | `tunnel` | yes |
| Close 4004 | refresh token, redial once, then as above | n/a |
| Any close after the SSH session started | `lost` (exit 206) | no |

### SSH

`ssh.ClientConfig{User: username, Auth: PublicKeys(signer), HostKeyCallback: pinned, HostKeyAlgorithms: derived}`. Algorithms: ed25519 key gives `ssh-ed25519`; ecdsa gives `ecdsa-sha2-nistp256`; rsa gives `rsa-sha2-512` and `rsa-sha2-256`, never `ssh-rsa`. The callback accepts a key only if `bytes.Equal(key.Marshal(), pinned.Marshal())` for some pinned key, and on a mismatch returns an error carrying the offered key's `ssh.FingerprintSHA256` (public data). `ssh.NewClientConn(tunnelConn, vm+":22", cfg)` runs in a goroutine; a 30 s timer closes the conn on expiry. Session: `StdinPipe`, `Stdout = os.Stdout`, `Stderr = os.Stderr`, `Start(command)`, a goroutine copying `os.Stdin` into the pipe and closing it at EOF (so `Wait` never blocks on stdin), `Wait`. Keepalive: a goroutine sends `keepalive@openssh.com` (want reply) every 30 s; no reply within 15 s closes the conn. Exit mapping from `Wait`:

| `Wait` result | Exit |
|---|---|
| nil | 0 |
| `*ssh.ExitError` | `ExitStatus()` (x/crypto reports `128+signal number` for exit-signal) |
| `*ssh.ExitMissingError` | 205 |
| anything else | 206 |

## Orchestration (`run.go`)

```
execute(ctx, a) int
  cfg      = loadConfig                                  -> 200
  budget   = ctx with 60 s deadline  (pre-start only)
  tok      = retry(budget): tokenSource.Token            -> 201
  keys     = retry(budget): hostKeys(tok)                -> 202 / 201
  signer   = ed25519.GenerateKey (crypto/rand)
  prof     = retry(budget): importKey(tok, signer.pub, now+10m)    -> 201
  defer deleteKey(prof)   // own context, 10 s, no retry, warning only
  conn,cl  = retry(budget): dial -> handshake -> auth, on one attempt   -> 203 / 204 / 201
  // point of no return
  code     = runSession(ctx_without_deadline, conn, ...)
  return code
```

The 60 s budget context ends before `runSession` starts; the session runs under the signal context only. One retry attempt covers dial, SSH handshake and authentication together so a key-propagation auth failure redials. Each attempt takes a fresh token from the token source. Sleep is 5 s via `a.sleep`. When the budget runs out the last error decides the class. The delete runs for every exit path after the import succeeded, including panics (via `defer` before the recover in `main`) and signal exits.

## Test plan (run by `docker build`; qa reads the results and adds cases)

Everything lives in `cmd/dilu-gcp-ssh/*_test.go`, package `main`, loopback only, no files.

### Fakes

- `fakeGoogle` (httptest): token endpoint accepting a JWT bearer grant (verify the assertion's signature against the test key, claim `scope`, `aud`), OS Login import and delete, compute `getGuestAttributes`. Records every request. Fault knobs per route: status, delay, number of failures before success, body garbage.
- `fakeRelay` (httptest + `coder/websocket`): checks the query, headers and subprotocol, sends the SID frame, then forwards frames to a loopback TCP listener running the fake sshd and back, enforcing the ACK rules. Knobs: first frame wrong, close with code N after K bytes or at dial, oversize DATA, unknown tag, ACK too high, reject handshake with an HTTP status, count handshakes.
- `fakeSSHD`: `ssh.NewServerConn` on the accepted loopback connection. Host key and allowed username are test inputs. `PublicKeyCallback` accepts only the key the import recorded, optionally refusing the first N attempts. Handles `exec`: records the command, runs a scripted behaviour (echo stdin to stdout, write to both streams, exit with status N, exit-signal, close without a status, drop the TCP connection mid-run), replies to `keepalive@openssh.com`, can stop replying.
- Test key material is generated in `TestMain` with `crypto/rand`. Canary strings: the test private key PEM, the token `test-token-CANARY` and the SA JSON appear in the fakes only.

### Map

| Criterion | Test |
|---|---|
| 1 | `TestHappyPath` |
| 2 | `TestStdinRoundTrip5MiB`, `TestFrameLimitsAndAcks` |
| 3 | `TestExitStatusPassThrough` (0, 7, 255), `TestExitSignal` (143), `TestExitMissing`, `TestRelayDropAfterStart` |
| 4 | `TestConfigErrors` (table: each variable missing, empty, malformed, whitespace-only, over 64 KiB; flags) |
| 5 | `TestKeyTypeRejected` (`authorized_user`, `external_account`) |
| 6 | `TestTokenFailure`, `TestImport403NoRetry`, `TestTransient503ThenOK` |
| 7 | `TestHostKeysEmpty`, `TestHostKeys404`, `TestHostKeysUnparsable`, `TestHostKeyMismatch`, `TestOfferedAlgorithms` |
| 8 | `TestRelayCloseCodes` (table), `TestRelayProtocolErrors` (table), `TestRelay4004Refresh`, `TestUnknownTagIgnored`, `TestNewWebsocketFallback` |
| 9 | `TestAuthPropagationRetry`, `TestAuthRefusedForBudget` |
| 10 | all retry tests use the injected clock; `TestBudgetBoundary` checks attempt counts at 59.9 s and 60.1 s |
| 11 | `TestDeleteAfterFailure`, `TestDeleteFailureIsWarning` |
| 12 | `TestNoSecretInOutput` (see invariants) |
| 13 | `TestNoFilesWritten` |
| 14 | shell group in `tests/run.sh`: `gcp-ssh usage`, `gcp-ssh names variable`, `gcp-ssh under dilu-env` |
| 15 | the Dockerfile `RUN`, `make check-size`, `make check-gcp-ssh` |
| 16 | smoke step in `release.yml` |

Also: `TestProdEndpoints`, `TestEnvReads`, `TestScrubEnv` (sets `SSL_CERT_FILE`, calls `scrubEnv`, asserts unset), `TestEmailFallbackToClientID`, `TestOSLoginNoPrimaryAccount`, `TestSignalBeforeStart` (exit 130, delete ran), `TestSignalAfterStart` (206), `TestRemoteExitsEarlyWithStdinPending` (no hang, status passes).

### Shell group (`tests/run.sh`, runs in the image under `make test`)

Follow the existing `run_env` helper. Three cases: bare `dilu-gcp-ssh` gives 200 and an `error[usage]` line naming `--command`; `GCP_SA_KEY` unset with `--command x` gives 200 and the line names `GCP_SA_KEY` and contains no value (set the other three to dummy values and check they are absent from the output); `dilu-env` around `dilu-gcp-ssh` (fake `bws` with `GCP_*` keys, `DILU_KEYS` listing them) passes exit 200 through. The fake `bws` in `tests/fake/bws` may need the four keys: add them only if the fake does not already serve arbitrary keys (read it first).

### Release smoke

In the `smoke` job after "Load Bitwarden secrets through dilu-env": a step with `shell: bash --noprofile --norc -euo pipefail {0}` that runs `set +e; out=$(dilu-gcp-ssh 2>&1); code=$?` and requires `code == 200` and `error[usage]` in `out`. Proves the pushed binary starts as uid 1001 on the runner's kernel.

## Ordered steps and briefs

Dependency graph: 1, then 2, 3 and 4 in parallel, then 5; 6 runs in parallel with 2 to 5 (go.sum finalized after 5); 7 runs in parallel with 2 to 5 for docs and after 6 for shell tests; 8 after 5, 6 and 7; 9 after 8; 10 is the owner. Steps 2 to 4 write disjoint files; they share only the types from step 1. One branch, one PR (`gcp-ssh`), several commits.

### Step 1: scaffold, types, config, retry (engineer, first)

- Goal: the module compiles and the shared types exist so steps 2 to 4 can run in parallel.
- Files: `cmd/dilu-gcp-ssh/go.mod`, `main.go`, `errors.go`, `config.go`, `retry.go` plus `config_test.go`, `errors_test.go`, `retry_test.go`.
- Do: write `class`, `toolErr`, `exitCode`, `scrub(msg, secrets...)`; `endpoints`, `prodEndpoints`, `app` (fields: `ep`, `cfg`, `client *http.Client`, `now`, `sleep`, `stdin io.Reader`, `stdout`, `stderr io.Writer`); `loadConfig` with the checks in the spec; `retry(ctx, a, fn)` implementing the 60 s budget and 5 s sleeps, treating a `toolErr` with `transient` as retryable and everything else as final; `main()` with flag parsing (`flag.ContinueOnError`, output to a buffer so usage text becomes the one-line message), `scrubEnv`, signal context, `recover` to 207, and a `run` stub that returns `exitUsage` after `loadConfig`. Declare `execute` with a TODO-free stub body that step 5 replaces.
- Acceptance: criteria 4 and 10 pass for config and retry (`TestConfigErrors`, `TestScrubEnv`, `TestBudgetBoundary` on a stub operation, `TestProdEndpoints`, `TestEnvReads`). Messages name variables and never values.
- Constraints: one `package main`; no globals except constants; no new modules beyond the three; comments only where the code cannot say why (for example the 64 KiB cap, why `Proxy: nil`).
- Verify: `docker run --rm -v "$PWD/cmd/dilu-gcp-ssh:/src" -w /src golang:1.26-alpine3.25@sha256:<digest> sh -c 'gofmt -l . ; go vet ./... && go test -count=1 ./...'`.

### Step 2: Google REST client and fakes (engineer, parallel with 3 and 4)

- Goal: token, host keys, OS Login import and delete against `fakeGoogle`.
- Files: `google.go`, `google_test.go`, `fakes_google_test.go`.
- Acceptance: criteria 5, 6, 7 (host key list parsing and failures), 11 (delete), plus `TestEmailFallbackToClientID`, `TestOSLoginNoPrimaryAccount`, the 3xx and body-size cases. Class and transient flags follow the Contracts table exactly.
- Constraints: `google.JWTConfigFromJSON` only; force `TokenURL`; pass the shared `http.Client` through `context.WithValue(ctx, oauth2.HTTPClient, c)`; never log or format the key, token or raw body; errors go through `scrub`.
- Verify: as step 1 with `go test -count=1 -run 'Token|HostKeys|Import|Delete|OSLogin|KeyType' ./...`.

### Step 3: IAP relay conn and fake relay (engineer, parallel with 2 and 4)

- Goal: `dialIAP(ctx, a, tokenFn) (net.Conn, error)` and `tunnelConn`.
- Files: `iap.go`, `iap_test.go`, `fakes_iap_test.go`.
- Acceptance: criteria 2 (framing and ACK half), 8, and the transient or permanent mapping in the Contracts table. The dial waits for the SID frame. `TestFrameLimitsAndAcks` checks that no DATA frame exceeds 16384 bytes and that ACKs appear when unacked bytes pass 32768 and after 2 s idle (injected ticker).
- Constraints: `coder/websocket` message API only, never `websocket.NetConn`; set the read limit; an `io.Reader`-style leftover buffer for partial reads; use the cedws/iapc source and gcloud `iap_tunnel_websocket_utils.py` as cross-checks, and if any code is copied keep the MIT notice in the file header.
- Verify: as step 1 with `-run 'Relay|Frame|Tunnel|IAP|NewWebsocket'`.

### Step 4: SSH session and fake sshd (engineer, parallel with 2 and 3)

- Goal: `runSession` over any `net.Conn`, plus the pinned host key callback.
- Files: `session.go`, `session_test.go`, `fakes_ssh_test.go`.
- Acceptance: criteria 2 (stdin half), 3 (status mapping), 7 (offered algorithms, mismatch), 9. Includes `TestRemoteExitsEarlyWithStdinPending` and a keepalive timeout test on the injected clock.
- Constraints: no PTY; stdout and stderr stay separate; stdin copy runs in its own goroutine and is not waited for; the handshake deadline closes the conn rather than relying on `ClientConfig.Timeout`.
- Verify: as step 1 with `-run 'Session|Exit|HostKey|Offered|Stdin|Keepalive'`.

### Step 5: orchestration, end to end and property tests (engineer, after 2 to 4)

- Goal: `execute` per the Orchestration section; `main` wired to it.
- Files: `run.go`, `run_test.go`, `property_test.go`; remove the step 1 stub.
- Acceptance: criteria 1, 3, 11, 12, 13 and the two signal tests. `TestHappyPath` runs all three fakes together. `go.sum` is final and `go mod tidy` leaves no diff.
- Constraints: delete runs once on every path after a successful import; no retry once `Start` is called; the delete context is independent of the cancelled run context.
- Verify: whole suite as step 1, then `docker build --target gobuild .` from the repo root.

### Step 6: Dockerfile and Makefile (engineer, parallel with 2 to 5)

- Goal: the image builds the binary, and `make image` fails on a red Go check.
- Files: `Dockerfile`, `Makefile`.
- Acceptance: the Dockerfile and Makefile sections above, with the digest re-checked. A deliberate `gofmt` violation or failing test makes `docker build` fail (try once, revert). `make check-gcp-ssh` and `make check-size` pass on the result. The image still has no Go toolchain: `docker run --rm --entrypoint /usr/bin/bash dilu-runner:dev -c 'ls /usr/local/go /root/go 2>&1'` finds nothing.
- Constraints: smallest change to existing lines; keep the existing stage and comment style; no new `apk add`.
- Verify: `make lint && make image && make test && make check-size && make check-curl && make check-tls && make check-gcp-ssh`.

### Step 7: shell tests, smoke step, README, constitution (engineer, parallel; shell tests after 6)

- Goal: criteria 14 and 16, the amendment, user docs.
- Files: `tests/run.sh`, `tests/fake/bws` only if needed, `.github/workflows/release.yml`, `README.md`, `.specify/memory/constitution.md`.
- Acceptance: the amendment text above; `release.yml` gets the `make check-gcp-ssh IMAGE=dilu-runner:ci` step after "TLS through the image's curl", and the smoke step; third-party actions stay SHA-pinned, no new action. README: (a) image-contents paragraph names the binary; (b) a "Running a command on a GCP VM" section with the YAML from the spec's Announcement and the shell form `dilu-env -- dilu-gcp-ssh --command '...' < script`; the four variables; the exit-code table; the prerequisites (OS Login, guest attributes, IAM roles, firewall range); (c) Limits entries: no reconnect and what exit 206 means; stdin must reach EOF; proxies ignored; `GCP_SA_KEY` reaches every process of the loading step; with Loki shipping on, remote output goes to Loki only and the console shows the pointer line; `dilu-env` masks the four values (a zone or VM name inside remote output prints as `***`); (d) Development: the two new make targets.
- Constraints: stop-slop applies to prose; no em dashes; placeholders only in examples (`my-project-123`, `us-central1-a`, `my-vm`); no real emails.
- Verify: `make lint && make test`; `bash -n tests/run.sh`; read the README section once for placeholders.

### Step 8: PR and CI (engineer, after 5, 6, 7)

- Goal: green CI on the PR.
- Do: `git pull --rebase`, push branch `gcp-ssh`, open the PR to `main`. Do not merge without the owner.
- Acceptance: the `release` workflow `build` job is green: Lint, Build (with Go stage), Test, Size budget, Static curl, TLS, `check-gcp-ssh`, Trivy. Record the new image size from the `Size budget` log line in the PR text.
- Verify: `gh pr checks <n> -R sudtanj/dilu --watch`.

### Step 9: release (engineer, after the owner merges)

- Version: no tags exist locally or on origin (`git tag` is empty, `git ls-remote --tags origin` is empty), and the README already uses `0.1.0` in its examples. Propose `v0.1.0`. First confirm `docker buildx imagetools inspect docker.io/sudtanj/dilu-runner:0.1.0` reports "not found"; if the tag exists, use the next minor (`v0.2.0`).
- Do: wait for the `main` push run to finish green (it pushes `sha-<commit>`), then `git tag v0.1.0 <merge commit>` and `git push origin v0.1.0`. The tag run rebuilds, finds the `sha-` tag already present and keeps the published image, runs smoke against that digest, then the `tag` job creates `0.1.0` pointing at it. The workflow never overwrites an existing version tag.
- Acceptance: `docker buildx imagetools inspect docker.io/sudtanj/dilu-runner:0.1.0 --format '{{.Manifest.Digest}}'` prints a digest; record it for step 10. Smoke job, including the new step, is green.
- Verify: `gh run list -R sudtanj/dilu --branch v0.1.0` then `gh run view <id> -R sudtanj/dilu`.

### Step 10: infra follow-up (engineer, separate repo `sudtanj-infrastructure`, after step 9; separate PR)

- Goal: `vm-setup` runs in `dilu-runner` with `dilu-gcp-ssh`, and the repo's tests and docs say so.
- Files:
  - `.github/workflows/ci.yml`: every job moves to the new dilu digest (the `digest` rule in `tests/repo.sh` requires one digest across workflows). Add or change `vm-setup`: `container: image: docker.io/sudtanj/dilu-runner@sha256:<new>`, `environment: vm`, the existing `needs`, `if`, `concurrency` and `timeout-minutes` guards unchanged, and the steps: checkout, then a step with `shell: dilu-env bash --noprofile --norc -euo pipefail {0}`, `env` holding `BWS_ACCESS_TOKEN: ${{ secrets.BWS_ACCESS_TOKEN }}` and `DILU_KEYS: "GCP_SA_KEY GCP_PROJECT_ID GCP_ZONE GCP_VM_NAME"`, and `run:` the exact command in the header of `scripts/vm/setup.sh` (it uses `sudo timeout -k 10 840 bash -c "$(cat)"` so a dropped stream cannot run a truncated script; do not substitute `bash -s` without checking that header and `tests/vm-setup.sh`). Note `shell: dilu-env {0}` alone would try to execute the step script file directly; the README's `dilu-env bash ... {0}` form is the working one.
  - `tests/repo.sh`: remove the gcloud-image rules (`re_gcloud`, `gcloud-pin`, `vm-image`, `gcloud-job`, `gcloud-once`, the `gimg` fixtures and their `mutate` and `must_fail` cases). Change `vm-token` to: `BWS_ACCESS_TOKEN` appears exactly once in `vm-setup`, as an `env:` entry of the step whose `shell:` starts with `dilu-env`. Keep `vm-env`, `vm-if`, `vm-needs`, `vm-concurrency`, `vm-timeout`, `vm-artifact`, `vm-run-expr`. Make the smallest change that keeps every remaining mutation test meaningful.
  - `README.md` line about `bitwarden/sm-action`, and `specs/001-ci-vm-iap/{plan,spec,research,tasks}.md`: record the changed decision (D3 and the job image, the `sm-action` and `google-github-actions/auth` steps retired, T019 redefined). Edit only the lines that are now false; add a dated note at the top of `plan.md`.
  - Infra constitution: Principle I needs no exception any more. If the 1.1.0 amendment (a gcloud-image exception and a no-`dilu-env` allowance for the VM job) was already applied, revert those bullets in a MINOR bump; if it never landed, change nothing.
- Acceptance: infra `tests/repo.sh`, `tests/public.sh`, `tests/vm-setup.sh` pass in the infra `test` job; the `vm-setup` job has no non-dilu image; no project ID, VM name, email or key anywhere in the diff.
- Verify: whatever `ci.yml` `test` job runs (`bash tests/repo.sh` and siblings) plus `gh pr checks`.
- Owner tasks (not engineer): create the GitHub Environment `vm` in the infra repo and add `BWS_ACCESS_TOKEN` as an environment secret; give a machine account read access to a Bitwarden project holding only `GCP_SA_KEY`, `GCP_PROJECT_ID`, `GCP_ZONE` and `GCP_VM_NAME` (`bws` fetches every secret the account can read, so scope it to those four); confirm each key exists once; run `vm-setup` from `main` and report the first line starting `dilu-gcp-ssh:` if it fails (see Live-only unknowns).

## Live-only unknowns

Nothing below can be settled without a real project. The first live run prints one of these.

| # | Unknown (research open risk) | What the first live run shows | Fix |
|---|---|---|---|
| 1 | OS Login import needs `projectId`, and `osAdminLogin` may not allow importing the service account's own key | Success, or `dilu-gcp-ssh: error[auth]: OS Login import: HTTP 403 PERMISSION_DENIED: <Google's message naming the permission>`. A 400 or 404 on the email form retries with the client ID; if that fails too the message ends `(tried email and client_id forms)`. Exit 201, no retry. | Add the named permission to the service account in infra `scripts/gcp/bootstrap.sh`. |
| 2 | `compute.viewer` may not include `compute.instances.getGuestAttributes` | `error[auth]: guest attributes: HTTP 403 PERMISSION_DENIED: <message>`. Exit 201 (before any key is imported). | Add a custom role holding that permission in bootstrap. |
| 3 | Guest attributes may be empty until the VM reboots after `enable-guest-attributes=TRUE` | `error[hostkey]: no host keys in guest attributes (is enable-guest-attributes TRUE, and has the VM restarted since?)`. Exit 202. | Reboot the VM once. |
| 4 | The relay may want `newWebsocket=True`, and the IAP scope may differ | The tool retries once with `newWebsocket=True` on HTTP 400. A remaining failure prints `error[tunnel]: relay handshake: HTTP 400 ...` (exit 203) or `error[auth]: relay handshake: HTTP 403 ...` (exit 201; also means the IAP IAM binding or the firewall rule is missing; read the Google message). | Change the constant (one line), release a patch version, repin infra. |
| 5 | Close codes 4033 and 4047 come from non-Google sources | Appear as `error[auth]: relay closed 4033` or `error[tunnel]: relay closed 4047`. A different code prints `relay closed N` with class `tunnel` and is retried only if 1006, 4003 or 4077. | Add the code to the table after reading it. |
| 6 | Relay framing details (frame layouts, ACK cadence) from mirrors only | A protocol error prints `error[tunnel]: relay protocol: <which rule>`, for example `first frame was tag 0x0003`. | Fix `iap.go` against the printed rule. |
| 7 | Whether the 30 s keepalive holds a 14-minute quiet session open | A long silent `setup.sh` ends with `error[lost]: connection lost after the command started; remote state unknown` and exit 206. | Shorten the keepalive or add reconnect (v2). |

## Failure modes

| Step | What can fail | Detection | Behaviour | Test |
|---|---|---|---|---|
| Config | variable missing, malformed, oversized | `loadConfig` | exit 200, names the variable | `TestConfigErrors` |
| Token | bad key, clock skew, Google 5xx | HTTP status | 400 or 401: 201 at once; 5xx or network: retried | `TestTokenFailure`, `TestTransient503ThenOK` |
| Host keys | 403, 404, empty, junk | status or parse | 403: 201; others: 202; never connects | `TestHostKeys*` |
| Key generation | entropy read fails | error from `crypto/rand` | exit 207 | `TestInternalError` |
| Import | 403, 5xx, no POSIX account | status or missing field | 403: 201 no retry; 5xx retried; missing field: 201 | `TestImport403NoRetry`, `TestOSLoginNoPrimaryAccount` |
| Import succeeds then run fails | key left in OS Login | the failure path | delete in `defer`; the 10 min expiry is the backstop | `TestDeleteAfterFailure` |
| Relay dial | handshake HTTP error, close code, protocol error | status or code | table in Contracts | `TestRelayCloseCodes`, `TestRelayProtocolErrors` |
| SSH handshake | timeout, host key mismatch, auth refused | error type | timeout: 204 retried; mismatch: 202 final; auth refused: retried to budget then 204 | `TestAuthPropagationRetry`, `TestHostKeyMismatch` |
| Exec request | server rejects it | `Start` error | 204, no retry (the request may have reached the server) | `TestExecRejected` |
| Run | remote status nonzero | `ExitError` | pass through | `TestExitStatusPassThrough` |
| Run | no status | `ExitMissingError` | 205 | `TestExitMissing` |
| Run | relay drop, keepalive timeout | transport error | 206, no retry, delete still runs | `TestRelayDropAfterStart`, `TestKeepaliveTimeout` |
| Run | stdin read error | copy goroutine | closes remote stdin, command decides; tool prints one warning, no exit change | `TestStdinReadError` |
| Run | job cancelled (SIGTERM) | signal context | before start: `128+N`; after: 206; delete runs | `TestSignalBeforeStart`, `TestSignalAfterStart` |
| Cleanup | delete fails or times out | status or deadline | one warning line, exit code unchanged | `TestDeleteFailureIsWarning` |
| Panic | any bug | `recover` | exit 207 after cleanup | `TestPanicExit207` |
| Build | module cannot download | `go mod download` | `docker build` fails early | CI |
| Build | pinned digest or module disappears | build error | same; bump deliberately | CI |
| Image | binary not runnable as nonroot | `make check-gcp-ssh` | CI fails | `check-gcp-ssh`, smoke |

## Pre-mortem

Assume the release shipped and the infra job broke. Five likeliest causes:

1. **A frame detail is wrong (SID parsing, ACK cadence, subprotocol, `newWebsocket`).** The fake relay only proves the code matches our reading of the spec. Prevent: every rule is a named test in both directions; the protocol error message names the violated rule so one live run points at the line; the 400 fallback covers the one documented variant. Residue: the first live run.
2. **An IAM permission is missing (guest attributes, OS Login import).** Prevent: errors surface Google's message, the class is `auth`, the failure comes before any key import where possible (host keys first), and the unknowns table says which bootstrap line to change.
3. **A secret leaks to a log.** Prevent: one error formatting path through `scrub`, error bodies reduced to two Google fields, `TestNoSecretInOutput` runs every failure scenario with canaries, `dilu-env` masks again on top, and the SA key JSON is one line so line-based masking covers it.
4. **A long `setup.sh` run dies mid-way (relay drop, 1 h idle, keepalive).** No reconnect in v1. Prevent: exit 206 with a message that says state is unknown, never a retry, `setup.sh` is idempotent with a lock, and the 14-minute cap keeps runs under IAP's limits. Residue accepted in the spec.
5. **The build or image breaks (Go toolchain, size, Trivy).** Prevent: digest-pinned golang, `GOTOOLCHAIN=local`, `go mod verify`, size gate unchanged with 19 MiB of headroom, `check-gcp-ssh` and the smoke step exec the binary as the image's user, Trivy reads the Go build info.

A close sixth: hanging on stdin. The infra job redirects a file, so EOF arrives; the README states it and the step 10 command always has `<`.

## Invariants for property tests (`property_test.go`)

1. For any failure scenario in the fake matrix, the combined stdout and stderr of the run contain none of: the SA key JSON, the private key PEM, the access token, the generated private key bytes (PEM and base64 forms), the OS Login `value` of the key. (Matrix: every fault knob, every class.)
2. The exit code is in `0..199` only when the remote command ran and reported (or was killed by a signal); 200 to 207 only with exactly one `dilu-gcp-ssh: error[...]` line; the class in the line matches the code.
3. Exactly one `Session.Start` happens per run, and after it no further dial, token, import or host key request reaches the fakes.
4. Every OS Login import is followed by exactly one delete with that import's fingerprint, on every path including panics and signals, unless the import itself failed.
5. The set of bytes the remote command receives on stdin equals the bytes read from local stdin, for random lengths 0 to 5 MiB and random chunking on both sides.
6. Retry count is bounded: for any sequence of transient failures, requests per stage never exceed `budget/5s + 1`, and total sleep never exceeds the budget.
7. No SSH connection completes unless the server key is byte-equal to one pinned key. A random key never passes.
8. For random relay frame sequences (length, tag, payload), the client never panics, never allocates more than a frame limit, and ends in `tunnel` or a clean stream.
9. DATA frames the client writes never exceed 16384 payload bytes and the concatenated payloads equal the SSH bytes written.
10. Config validation accepts a value only if it matches the stated pattern; random strings with NUL, newline, `/`, `?`, `#` and `%` in project, zone or VM are rejected before any request.

## Edge-case checklist (feiyi-edge-cases)

| Group | Answer |
|---|---|
| Inputs: empty, one, max, over | Handled: `TestConfigErrors` (empty, whitespace, 64 KiB cap, flag repeated). Command up to the environment's argv limit; no tool-side cap. Stdin 0 bytes and 5 MiB: `TestStdinRoundTrip5MiB`, invariant 5. |
| Inputs: duplicates | Handled: repeated `--command` rejected. Duplicate host keys in guest attributes are harmless (the set is compared by bytes). Two runs with the same fingerprint cannot happen: a fresh key each time. |
| Inputs: Unicode, NUL, newlines | Handled: the command and stdin are bytes. The command comes from argv, which cannot hold a NUL; newlines are allowed. Stdin may hold NUL bytes and passes through. Variables reject anything outside the patterns (invariant 10). Remote output is not interpreted. |
| Inputs: malformed or truncated | Handled: bad JSON key, wrong `type`, frames shorter than header, `len` mismatch, truncated Google JSON, non-base64 host key (`TestRelayProtocolErrors`, `TestHostKeysUnparsable`, `TestConfigErrors`). |
| State: first run, migration | N/A: no stored state. The only server-side state is the OS Login key, expiring at 10 minutes. |
| State: crash mid-operation | Handled: a crash after import leaves a key that expires in 10 minutes; remote command effects are the script's concern (idempotent by infra design). |
| State: partial failure | Handled: failure-mode table; the delete runs after any post-import failure. |
| State: retry idempotence | Handled: retries happen only before `Start`; each attempt re-dials with the same imported key; import runs once per run. A rerun of the whole job gets a new key. |
| Time: concurrent callers | Handled: each run has its own key and relay session; the VM's `flock` in `setup.sh` serializes work (exit 75 passes through). Key import races on one service account are independent by fingerprint. |
| Time: timeouts on every external call | Handled: 15 s per REST call, 30 s dial plus SID, 30 s SSH handshake, 60 s pre-start budget, 10 s delete, 30 s keepalive with 15 s reply timeout. No timeout on the remote command (the infra script has its own `timeout 840`). |
| Time: clock skew, expiry boundary | Handled: the expiry is computed from the local clock; Google compares with its own, so a 10-minute window tolerates minutes of skew; the JWT `iat/exp` use the library's clock. A skewed runner clock shows as `error[auth]: token exchange: ... invalid_grant`. Documented in README Limits. A run that outlives the key expiry is fine: the key matters only at login. |
| Time: ordering | Handled: ACK and frame ordering rules (invariants 8, 9); stdout and stderr interleaving is per-stream only. |
| Resources: disk | N/A: writes nothing (`TestNoFilesWritten`). |
| Resources: large input | Handled: streaming only, 16 KiB frames, constant memory; 5 MiB test. Error bodies capped at 4 KiB. |
| Resources: dependency slow, down, garbage | Handled: timeouts above, retries for 5xx, garbage bodies become scrubbed errors, never panics (invariant 8). |
| Resources: unbounded growth | N/A: no logs, caches or queues; the retry loop is bounded (invariant 6). |
| Resources: smallest machine | Handled: expected RSS under 30 MB; the 1 vCPU, 1 GB host runs it with the job. Not measured. |
| Permissions: who can call | The step that loads the four keys. Least privilege is IAM's (`iap.tunnelResourceAccessor` with a port 22 condition, `osAdminLogin` and `viewer` on the VM). |
| Permissions: what the caller must not see | Handled: invariant 1; `GCP_SA_KEY` is still in the step's environment (README Limits). |
| Permissions: trusted client values | Handled: the username comes from OS Login's response, not from us; host keys come from the Compute API, not from the VM's SSH banner; the SA key's `token_uri` is ignored; proxy and CA environment variables are ignored or cleared. |
| UI | N/A: CLI. Its states are the one-line messages and exit codes in the spec. |

## Rollout and rollback

Rollout: PR, CI green, owner merges, tag `v0.1.0`, record the digest, infra PR pins it, owner prepares the Environment and machine account, owner triggers `vm-setup` from `main`. The first run may need one fix for the Live-only unknowns; each fix is a patch release (`v0.1.1`) and an infra re-pin.

Rollback: Docker Hub version tags are immutable and the workflow refuses to overwrite them, so a bad release is superseded, not deleted. Infra pins by digest, so rollback is a one-line re-pin to the previous digest (the infra `test` and other jobs also move, since one digest is required across workflows). The image change is additive: the existing `dilu-env` and `bws` paths are untouched, so a bad `dilu-gcp-ssh` cannot break other jobs. If the whole feature must go, revert the PR; the binary disappears with the next image.

## Infrastructure assessment (devops)

The lead's devops assessment was not included in the brief. This section is the plan author's own read of the pipeline, to be replaced or confirmed by the lead's.

- Build cost: one extra stage (golang alpine, about 330 MB pulled in CI, not in the image). Module download and compile fit the `build` job's 30-minute timeout with minutes to spare; cached by the GHA cache.
- Reproducibility: golang image by digest, modules by `go.sum` and `go mod verify`, `-trimpath`, `GOTOOLCHAIN=local`. The Go build is deterministic for a given input; no network access after `go mod download`.
- Vulnerabilities: Trivy reads Go build info embedded in the binary, so module CVEs gate release at CRITICAL with fixes. The golang base image is not scanned by Trivy (it is a build stage), so bump its digest on Go security releases; add this to the README maintenance note next to `CURL_VERSION`.
- Release: unchanged workflow. Version tag is pushed by hand after the `main` run is green. The `tag` job needs `BWS_ACCESS_TOKEN` and the Docker Hub secrets already in Bitwarden.
- Size: headroom 19.0 MiB before; estimated 11 to 13 MiB after. Record the real number from the PR's Size budget line.
- Runtime: needs outbound 443 to four Google hosts from the infra runner. GitHub-hosted runners have it.
- Infra repo: the `vm` Environment and machine account are owner tasks (step 10).

## Security assessment

The lead's security assessment was not included in the brief. This is the plan author's own, to be replaced or confirmed by the lead's.

| Concern | Position |
|---|---|
| Credential in environment | `GCP_SA_KEY` reaches every process of the loading step and is readable by same-user processes via `/proc`. Accepted; mitigate by keeping the step small and the service account scoped. `dilu-env` already masks it in output. |
| Token and key never printed | One error path, `scrub`, Google error fields only, invariant 1. |
| TLS to Google | System roots from `/etc/ssl/certs/ca-certificates.crt` (proved present by `make check-tls`). `SSL_CERT_FILE` and `SSL_CERT_DIR` are cleared at start so an earlier step cannot add a root. Proxy variables ignored. TLS 1.2 minimum. |
| Credential type confusion | `JWTConfigFromJSON` accepts service account keys only; `token_uri` ignored. |
| Host authenticity | Pinned keys from the Compute API; no TOFU, no skip flag; weak algorithms (`ssh-rsa` SHA-1) never offered. Residual: a compromised VM can write its own guest attributes. |
| Key lifetime | Fresh ed25519 key per run, memory only, OS Login expiry 10 minutes, deleted at the end. A leaked public key is useless without the private key; the private key never leaves memory. |
| Relay abuse | The tool connects only to the URL built from validated project, zone and VM, with fixed port 22 and `nic0`. Variable patterns block URL injection. |
| Privilege on the VM | The remote command runs as the OS Login service account user with sudo (osAdminLogin). Whoever holds `GCP_SA_KEY` or the Bitwarden token is root on the VM. This is infra's recorded trade-off. |
| Supply chain | Three direct modules, all pinned by `go.sum`; `coder/websocket` has no dependencies. If code from `cedws/iapc` is copied, its licence notice stays. |
| Public repo | Placeholders only in code, tests, docs and examples; test fixtures generate keys at run time. Step 7 and 10 verify no real project ID, VM name or email. |

## Open risks

1. Relay framing and close codes come from mirrors and third-party code: first live run decides (Live-only unknowns 4 to 6).
2. IAM details for OS Login import and guest attributes are unverified (1 and 2).
3. No reconnect: a mid-run drop is exit 206 with unknown remote state.
4. 1 h IAP idle drop and the 30 s keepalive's effect are untested (7).
5. The Go stage adds a second thing to keep current: the golang digest and three modules. Dependabot is not configured; the owner bumps them with `CURL_VERSION`.
6. The infra change moves every infra job to a new dilu digest at once.
7. Version number is a proposal (`v0.1.0`); the owner may prefer another.
8. Image size after the build is an estimate until CI reports it.
9. No devops or security assessment from the lead was supplied; sections above are the plan author's.
