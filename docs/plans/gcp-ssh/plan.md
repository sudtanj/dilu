# Plan: dilu-gcp-ssh

Spec: `docs/plans/gcp-ssh/spec.md`. Research: `docs/plans/gcp-ssh/research.md`. No design.md exists; this plan makes the design calls. Revision 2 (2026-12-26) folds in the devops, critic and security reviews. Nothing here was built or run. The planning machine and the engineer's machine have no Go, Docker, make or gcloud and 1 GB RAM, so Go compiles and tests run only in CI (`docker build`). The engineer iterates by pushing to the PR branch.

## Decision

Add one static Go binary, `dilu-gcp-ssh`, built in a digest-pinned Go stage and copied to `/usr/local/bin/dilu-gcp-ssh` in the final image. It reimplements the IAP TCP relay framing (about 200 lines, `coder/websocket`) and uses `golang.org/x/crypto/ssh` for SSH and `golang.org/x/oauth2` for the service account token. One `package main`, about 9 source files.

The Go module lives in `cmd/dilu-gcp-ssh/` with its own `go.mod` and `go.sum`. The Dockerfile copies only that directory into the Go stage, so editing `bin/dilu-env` or the README never invalidates the Go layers, and a root `go.mod` does not make `go ./...` walk `docs/` and `tests/`. Module path: `github.com/sudtanj/dilu/cmd/dilu-gcp-ssh`.

### Alternatives rejected

| Option | Why not |
|---|---|
| Ship `gcloud` in a second image tag | About 240 MB; the infra constitution allows one job image. |
| Static `ssh` plus a relay helper in bash | Nothing in the image speaks the websocket framing; two moving parts instead of one. |
| `cedws/iapc` as a library | Dual MIT or GPL-3, no reconnect, wraps a `net.Listener`. We need a `net.Conn` with our own error classes. Kept as the cross-check. |
| `davidspek/go-iap-tunnel` | Parses the session ID as `uint64`; the ID is opaque bytes. |
| `gorilla/websocket` | Last release 2024-06; `coder/websocket` is context-aware, has no dependencies and exposes `CloseStatus`. |
| `google.CredentialsFromJSON` | Accepts `external_account` and `authorized_user` keys, which can read files or call URLs named in the JSON. `google.JWTConfigFromJSON` takes service account keys only. |
| `x/crypto/ssh/knownhosts` | Built for a file. We pin 1 to 3 ed25519 keys and compare marshalled bytes in a short callback. |
| `go test` in `release.yml` via `actions/setup-go` | One more action to pin and a second toolchain. Tests run inside `docker build` (`gotest` stage), so `make image` and CI are identical. |
| Honour `token_uri` in the key | The key would choose where its signed JWT goes. Production uses the constant. |
| Env vars to point the tool at fake endpoints | An earlier step could plant one and capture the token. Unexported struct fields set from `_test.go` are unreachable from environment, flags or files. |
| Reconnect in v1 | About 100 lines on a protocol path nobody has run live. A drop is exit 206; infra's `setup.sh` is safe to run twice. |
| `client_id` fallback for the OS Login user, `newWebsocket` retry, ecdsa and RSA host keys, `make test-go`, `make check-gcp-ssh` | Cut after review: guesses or duplicates. The live run (step 8b) settles the first two; ed25519 is what every Linux guest agent publishes. |
| Vendoring modules (`go mod vendor`) | Deferred (v1): `go.sum`, `govulncheck` and Dependabot cover it. |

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

`main()` calls `run(prodEndpoints(), ...)`. `_test.go` files build an `app` with `httptest` URLs, plain HTTP clients, an injected clock and tickers. The `endpoints` literal appears only inside `prodEndpoints`; `TestSourceRules` (below) enforces that.

## Constitution check

| Principle | Result |
|---|---|
| I. Under 64 MiB, no daemon | PASS. `Size budget` in `main` run 51887803080: 47,166,555 bytes of 67,108,864 (19.0 MiB headroom; confirmed by devops). Binary estimated 6 to 8 MB, not built. Limit stays 64 MiB. A short-lived process, not a daemon. |
| II. Stateless, ephemeral secrets | PASS, one clause added: "no file" includes core dumps (the binary disables them). |
| III. Vendor-neutral | PASS. Plain environment variables; `make image` runs the same Dockerfile as CI. |
| IV, V | PASS, no edit. The spec carries the tool's own rules. |
| VI. Executable verification | PASS, no edit. It demands fakes for the shell code and does not bar Go tests. |
| VII. Bitwarden provider | PASS. `GCP_*` are ordinary keys. |
| VIII. Distroless | AMEND. The closed final-stage list gains the Go binary. "Tooling MUST be bash" is scoped: `dilu-gcp-ssh` is a shipped binary. Downloads: modules pinned by `go.sum`, the golang image by digest. |
| IX. Release pipeline | PASS. Same tags. The smoke job gains a step. Trivy reads the Go build info, so modules and the embedded stdlib version are scanned. |

### Constitution amendment (2.2.0, MINOR)

Edit `.specify/memory/constitution.md`, bump `Version` to 2.2.0 and `Last Amended`:

- Principle VIII, final-stage bullet: add "and `dilu-gcp-ssh`, a static Go binary built in a golang stage pinned by digest, its modules pinned and verified by `go.sum`". Change "Project tooling MUST be bash scripts or Makefile targets" to add "; the one shipped Go program is `dilu-gcp-ssh`".
- Principle II: add "Core dumps count as files: a process holding a secret MUST disable them."
- Scope: in scope gains "`dilu-gcp-ssh`, which runs one command on a GCP VM over IAP SSH using a service account key"; out of scope gains "Go programs other than `dilu-gcp-ssh`".
- Development Workflow: after "CI MUST run `make lint`, `make test`, ..." add "and the Go checks (`gofmt`, `go vet`, `go test`, `govulncheck`) as part of the image build".

## Files

| Path | Change |
|---|---|
| `cmd/dilu-gcp-ssh/go.mod`, `go.sum` | New. `go 1.26.0`; `golang.org/x/oauth2`, `golang.org/x/crypto`, `github.com/coder/websocket` at versions the engineer verifies (step 1). |
| `cmd/dilu-gcp-ssh/main.go` | New. Process hardening, flag parsing, signals, `recover` to 207, wiring. |
| `errors.go` | New. `class`, `toolErr`, exit codes, `scrub`, one scrubbed writer for the tool's lines. |
| `config.go` | New. `loadConfig`, the only reader of the environment. |
| `httpclient.go` | New. `newHTTPClients(caFile)`: the one hardened client pair. |
| `retry.go` | New. `app`, `endpoints`, retry loop, transient or permanent classification. |
| `google.go` | New. Token, OS Login import and delete, host keys, error-body reader. |
| `iap.go` | New. `dialIAP`, `tunnelConn`. |
| `session.go` | New. `runSession`: SSH client config with pinned keys, session, stdin, keepalive, exit mapping. |
| `run.go` | New. `execute`: orchestration and cleanup. |
| `*_test.go` | New. Fakes (`fakes_google_test.go`, `fakes_iap_test.go`, `fakes_ssh_test.go`), one test file per source file, `source_test.go`, `property_test.go`. |
| `Dockerfile` | Add stages `gotest` and `gobuild`, one `COPY --from=gobuild`. |
| `tests/run.sh` | Add the `dilu-gcp-ssh` shell group. |
| `.github/workflows/release.yml` | Add a smoke step and `schedule: cron "0 5 * * 1"`; give the Build step an `id`. |
| `.github/dependabot.yml` | New: `gomod` at `/cmd/dilu-gcp-ssh`, `docker` at `/`, `github-actions`; weekly; gomod grouped. |
| `README.md` | Section, Limits, maintenance note, Development note. |
| `.specify/memory/constitution.md` | Amendment above. |

No change to `bin/dilu-env` or the `Makefile`. Infra repo changes are in step 10.

## Dockerfile

Add after the existing `build` stage, before the final `FROM`:

```dockerfile
# dilu-gcp-ssh: gofmt, vet, tests and govulncheck run here, so a red check fails `docker build`.
FROM golang:1.26-alpine3.25@sha256:<verified-digest> AS gotest
ENV CGO_ENABLED=0 GOTOOLCHAIN=local GOPROXY=https://proxy.golang.org GOFLAGS="-mod=readonly -buildvcs=false"
RUN GOFLAGS= go install golang.org/x/vuln/cmd/govulncheck@v<verified-version>
WORKDIR /src
COPY cmd/dilu-gcp-ssh/go.mod cmd/dilu-gcp-ssh/go.sum ./
RUN go mod download && go mod verify
COPY cmd/dilu-gcp-ssh/ ./
RUN set -eu; \
    [ -z "$(gofmt -l .)" ] || { gofmt -l . >&2; exit 1; }; \
    go vet ./...; \
    go test -count=1 -timeout 180s ./...; \
    govulncheck ./...

FROM gotest AS gobuild
RUN go build -trimpath -ldflags "-s -w" -o /out/dilu-gcp-ssh . \
 && go version -m /out/dilu-gcp-ssh | tee /dev/stderr | grep -q 'CGO_ENABLED=0' \
 && go version -m /out/dilu-gcp-ssh | grep -q -- '-trimpath=true'
```

Final stage, after `COPY --from=build /out/ /`:

```dockerfile
COPY --from=gobuild --chmod=0755 /out/dilu-gcp-ssh /usr/local/bin/dilu-gcp-ssh
```

- Never set `GONOSUMDB`, `GOFLAGS=-insecure` or `GOPRIVATE`; keep `GOSUMDB` at its default.
- `GOTOOLCHAIN=local` stops a toolchain download. Stay on Go 1.26 unless it is end of life.
- Tests run as root with only loopback up: fakes bind `127.0.0.1`, not `::1`; no test may need a non-root user or a writable `$HOME`.
- No `-race` (needs cgo). Run the suite twice in CI-iteration before merge; a flaky test blocks every image build.
- `govulncheck` needs the vulnerability database over the network at build time. If vuln.go.dev is down the build is red; re-run. A new stdlib or module advisory also blocks an unrelated `dilu-env` hotfix until the digest or module moves. Accepted: that is the gate.
- Build output on failure: a red Go test fails the `Build` step and the test name is in the `gotest` RUN output. Add `-v` only if the plain log is too terse.

## Contracts

### Environment and flags

As the spec. `loadConfig(getenv func(string) string, args []string) (config, error)` is the single reader. `config{saKey []byte, saEmail, project, zone, vm, command string}`. `saEmail` must match `^[a-z][a-z0-9-]{4,28}[a-z0-9]@[a-z][-a-z0-9]{4,28}[a-z0-9]\.iam\.gserviceaccount\.com$` or the key is a usage error naming `GCP_SA_KEY`. Allowed `os.Getenv` names: the four `GCP_*`.

### Process hardening (first statements of `main`)

`syscall.Setrlimit(RLIMIT_CORE, {0,0})` (soft and hard), then `prctl(PR_SET_DUMPABLE, 0)` via `syscall.RawSyscall(syscall.SYS_PRCTL, 4, 0, 0)`. A failure of either exits 207 with `error[internal]`. No `os/exec`, no child process, no `Session.Setenv`, no agent or X11 forwarding.

### One hardened client for all egress

`newHTTPClients(caFile string) (api, ws *http.Client, err error)`: one `http.Transport` config with `Proxy: nil`, `TLSClientConfig{MinVersion: TLS12, RootCAs: pool}` built from `/etc/ssl/certs/ca-certificates.crt`, `DisableKeepAlives`, `ForceAttemptHTTP2: false`; `CheckRedirect` returns `http.ErrUseLastResponse`. `api` has a 15 s `Timeout`; `ws` has none (the websocket dial rejects or mishandles a client timeout; context deadlines bound it). A missing, unreadable or empty CA file, or a pool with no certificate, returns an error: exit 207 `error[internal]: no CA bundle`, never the system pool. The `api` client goes to the token source through `context.WithValue(ctx, oauth2.HTTPClient, api)`, to REST calls, and `ws` to `websocket.DialOptions.HTTPClient`.

### Exit codes and classes

```go
const (
    exitUsage = 200; exitAuth = 201; exitHostKey = 202; exitTunnel = 203
    exitSSH = 204; exitStatus = 205; exitLost = 206; exitInternal = 207
)
type toolErr struct {
    class class; msg string /* one line, scrubbed */; transient bool; cause error
}
```

Printed form: `dilu-gcp-ssh: error[auth]: token exchange: invalid_grant: <description>`. A nonzero remote status prints `dilu-gcp-ssh: remote exit N`. Warnings print `dilu-gcp-ssh: warning: ...`.

Remote status mapping from `Session.Wait`:

| `Wait` result | Exit |
|---|---|
| nil (explicit `exit-status 0`) | 0 |
| `*ssh.ExitError`, `ExitStatus()` in 0..255 | that status (signal death is `128+N`, as x/crypto reports) |
| `*ssh.ExitError`, status above 255 | 205 |
| `*ssh.ExitMissingError`, connection still open | 205 |
| `*ssh.ExitMissingError` or any other error, and the transport closed before the channel closed (tracked by a flag on `tunnelConn`) | 206 |

### Error, panic and log hygiene

- One writer carries every line the tool prints (`errors.go`); `scrub` is installed on that writer, not at call sites. It replaces with `***`: the whole key JSON, `private_key` in both forms (JSON-escaped with literal `\n`, and real PEM) and each base64 body line, the access token, `private_key_id`, `client_id`, `client_email`, the OS Login POSIX username.
- Never print `err.Error()` of `*oauth2.RetrieveError` (it embeds the response body): use `errors.As` and print only `ErrorCode` and `ErrorDescription`. Reduce `*url.Error` and websocket dial errors to a status code or a fixed phrase.
- `recover` prints the fixed line `dilu-gcp-ssh: error[internal]: unexpected failure`, never the panic value or a stack.
- Google's `message` field: strip control characters and newlines and a leading `::`, cut to 200 characters. Tool error lines are printed only after the remote streams have closed; if the last remote byte was not `\n`, start a fresh line first.

### REST calls (Bearer token; JSON body where one exists)

| Call | Request | Response used |
|---|---|---|
| Token | `oauth2/jwt` JWT grant, scope `cloud-platform`, `cfg.TokenURL` forced to `endpoints.tokenURL` | token, expiry |
| Host keys | `GET {computeBase}/projects/{p}/zones/{z}/instances/{vm}/getGuestAttributes?queryPath=hostkeys/` | `queryValue.items[]`: keep `key == "ssh-ed25519"` only. An item with an empty or whitespace `value` is unparsable (no `strings.Fields(...)[0]` on empty). Parse `key+" "+first field` with `ssh.ParseAuthorizedKey`; ignore certificates. Zero usable keys or 404: `hostkey`. 403: `auth`. |
| Import | `POST {osLoginBase}/users/{email}:importSshPublicKey?projectId={p}`, body `{"key":"<line>","expirationTimeUsec":"<now+5m, string>"}` | primary `posixAccounts` entry gives `username` (several accounts: use the one with `primary` true, none: `auth`, "OS Login returned no POSIX account"). The `sshPublicKeys` entry whose parsed key blob equals ours (compare `Marshal()` bytes, not the string) gives `fingerprint`; none: `auth`. |
| Delete | `DELETE {osLoginBase}/users/{email}/sshPublicKeys/{fingerprint}` | status only. Once, no retry. |

Every dynamic path segment goes through `url.PathEscape`; the `:` in `:importSshPublicKey` stays literal. No URL taken from a response body is ever requested. Error bodies are read through `io.LimitReader(.., 4096)` and parsed as `{"error":{"status","message"}}`; only those two fields reach a message. A 3xx is an `auth` error naming the status.

### IAP relay

URL: `{iapURL}?project={p}&port=22&zone={z}&instance={vm}&interface=nic0&newWebsocket=True` (what current gcloud sends; no fallback). Headers `Authorization: Bearer <token>`, `Origin: bot:iap-tunneler`. Subprotocol `relay.tunnel.cloudproxy.app`. Compression off. Read limit 64 KiB per message. Dial plus SID wait is capped at 15 s per attempt.

| tag | name | direction | layout |
|---|---|---|---|
| 0x0001 | CONNECT_SUCCESS_SID | server to client | tag(2) len(4) sid(len) |
| 0x0002 | RECONNECT_SUCCESS_ACK | server to client | tag(2) ack(8) |
| 0x0004 | DATA | both | tag(2) len(4) payload(len) |
| 0x0007 | ACK | both | tag(2) ack(8) |

Rules, strict only where we have evidence or where the tool itself sends: the first server frame must be 0x0001, else `tunnel`; the SID is opaque and never printed. A frame shorter than its header, or a `len` that does not match the message size, is a `tunnel` error. Received DATA up to the 64 KiB read limit is accepted (research shows 16384 as the usual size, with no live proof of a hard cap). Server ACKs and tag 0x0002 are parsed for length and otherwise ignored; unknown tags are ignored. The client sends DATA in payloads of at most 16384 bytes, and an ACK with the cumulative received payload bytes when unacked bytes exceed 32768, and every 2 s while unacked bytes exist. `tunnelConn.Read` serves a leftover buffer first; `Write` splits into DATA frames and takes no lock (the websocket library serialises writes); ACKs go out from one separate goroutine, so `Read` never waits on a write; `Close` is idempotent and records that the transport closed; deadline methods are no-ops.

| Signal | Class | Transient |
|---|---|---|
| HTTP 401, 403 on handshake; close 4033 | `auth` | no |
| HTTP 400, 404; close 4047 | `tunnel` | no |
| HTTP 429, 5xx; close 1006, 4003, 4077; dial network error | `tunnel` | yes |
| Close 4004 | refresh token, redial once, then as above | n/a |
| Any close after the SSH session started | `lost` (206) | no |

### SSH

`ssh.ClientConfig{User: username, Auth: PublicKeys(signer), HostKeyCallback: pinned, HostKeyAlgorithms: []string{"ssh-ed25519"}}`. The callback accepts a key only if `bytes.Equal(key.Marshal(), pinned.Marshal())` for a pinned key; on a mismatch it returns an error carrying `ssh.FingerprintSHA256` of the offered key (public data) and nothing else. `ssh.NewClientConn(tunnelConn, ...)` runs in a goroutine; a 15 s timer closes the conn on expiry. Session: `StdinPipe`, `Stdout = os.Stdout`, `Stderr = os.Stderr`, `Start(command)`, a goroutine copying stdin and closing the pipe at EOF (never waited for), `Wait`. Keepalive: `keepalive@openssh.com` with reply every 30 s; no reply within 15 s closes the conn.

## Orchestration (`run.go`)

```
execute(ctx, a) int
  cfg      = loadConfig                                  -> 200
  budget   = ctx with 60 s deadline (pre-start only)
  tok      = retry(budget): token                        -> 201
  keys     = retry(budget): hostKeys(tok)                -> 202 / 201
  signer   = ed25519.GenerateKey (crypto/rand)
  prof     = retry(budget): importKey(tok, pub, now+5m)  -> 201
  defer deleteKey(prof)   // independent context, 10 s, once, warning only
  conn     = retry(budget): dial (15 s) -> SSH handshake (15 s) -> auth, one attempt  -> 203 / 204 / 201
  // point of no return
  code     = runSession(signal ctx, conn, ...)
```

The budget is 60 s for steps token to SSH auth. Each attempt's dial and handshake are capped at 15 s each, so a 60 s budget always allows at least two attempts of a failing stage. A retry attempt covers dial, handshake and auth together so a key-propagation auth failure redials, and takes a fresh token. Sleep is 5 s via `a.sleep`. The delete runs on every path after a successful import, including panics (`defer` before `recover` in `main`) and signals, with its own context unaffected by cancellation. Delete matches by the fingerprint from the import response. A SIGKILL or lost runner skips it; the 5-minute expiry is the backstop. Under `dilu-env` (no `trap`, no `exec`) the runner's cancel signal may not reach this process, so cancel-time cleanup is not guaranteed; the README says so.

## Test plan (run by `docker build`; qa reads results and adds cases)

All in `cmd/dilu-gcp-ssh/*_test.go`, package `main`, loopback only, no files.

### Fakes

- `fakeGoogle` (httptest): token endpoint verifying the JWT assertion signature and claims, OS Login import and delete, compute `getGuestAttributes`. Records every request including host. Knobs: status, delay, failures before success, garbage body, echo the assertion in an error body.
- `fakeRelay` (httptest + `coder/websocket`): checks query, headers, subprotocol; sends the SID frame; forwards frames to a loopback fake sshd. Knobs: wrong first frame, close code N at dial or after K bytes, DATA of 20000 bytes, unknown tag, handshake HTTP status, handshake count.
- `fakeSSHD`: `ssh.NewServerConn` on loopback. Host key and username are inputs; accepts only the imported key, optionally refusing the first N attempts. `exec` runs scripted behaviours: echo stdin, write both streams, exit N, exit-signal, exit-status 256 or `0xFFFFFFFF`, close without a status, drop the TCP connection mid-run. Answers `keepalive@openssh.com`, can stop answering.
- Key material is generated in `TestMain`. Canary strings (PEM, token, SA JSON, assertion) exist only in the fakes.

### Map

| Criterion | Tests |
|---|---|
| 1 happy path | `TestHappyPath`, `TestImportExpiryFiveMinutes` |
| 2 stdin, framing | `TestStdinRoundTrip5MiB`, `TestFrameLimitsAndAcks` (sent DATA at most 16384; ACK at 32768 unacked and after 2 s idle on an injected ticker), `TestRelayAcceptsLargeData` (20000-byte DATA passes) |
| 3 exit mapping | `TestExitStatusPassThrough` (0, 7, 255), `TestExitSignal` (143), `TestExitMissing`, `TestExitStatus256`, `TestExitStatusHuge`, `TestDropMidRunIs206`, `TestRelayDropAfterStart` |
| 4 config | `TestConfigErrors` (table: each variable missing, empty, malformed, whitespace, over 64 KiB; flags; invalid `client_email`) |
| 5 key type | `TestKeyTypeRejected` |
| 6 Google errors | `TestTokenFailure`, `TestImport403NoRetry`, `TestTransient503ThenOK` |
| 7 host keys | `TestHostKeysEmpty`, `TestHostKeys404`, `TestHostKeysUnparsable`, `TestHostKeyEmptyValue`, `TestHostKeyNonEd25519Skipped`, `TestHostKeyMismatch`, `TestStaleHostKeysAfterRebuild` (202, no TOFU), `TestOfferedAlgorithms` (exactly `ssh-ed25519`) |
| 8 relay | `TestRelayCloseCodes` (table), `TestRelayProtocolErrors` (first frame, short frame, len mismatch), `TestRelay4004Refresh`, `TestUnknownTagIgnored` |
| 9 auth propagation | `TestAuthPropagationRetry`, `TestAuthRefusedForBudget` |
| 10 injected clock | every retry test uses it; `TestSecondAttemptFits` (a first attempt that burns 15 s dial and 15 s handshake still leaves a second attempt) |
| 11 delete | `TestDeleteAfterFailure`, `TestDeleteFailureIsWarning`, `TestDeleteSurvivesCancel` (independent 10 s context), `TestImportMatchByKeyBlob` (response key string differs by comment or newline), `TestOSLoginNoPrimaryAccount` |
| 12 no leak | `TestNoSecretInOutput` (invariant 1), `TestPanicNoLeak`, `TestOAuthErrorBodyNoLeak`, `TestTruncatedKeyJSONNoLeak` |
| 13 no files | `TestNoFilesWritten` |
| 14 shell | `tests/run.sh` group: `gcp-ssh usage`, `gcp-ssh names variable`, `gcp-ssh under dilu-env` |
| 15 build | the Dockerfile RUNs, `make check-size` |
| 16 smoke | step in `release.yml` |
| 17 hardening | `TestRedirectNotFollowed` (a 302 to a second fake: zero requests), `TestTokenURIIgnored` (key with `token_uri` at a fake: zero requests), `TestCAFileMissingFailsClosed`, `TestNoProxyUsed` (set `HTTPS_PROXY` to a fake; zero requests), `TestSourceRules` |

Also `TestSignalBeforeStart` (130, delete ran), `TestSignalAfterStart` (206), `TestRemoteExitsEarlyWithStdinPending`, `TestExecRejected`, `TestStdinReadError`, `TestPanicExit207`, `TestInternalError`, `TestKeepaliveTimeout`.

### `TestSourceRules` (`source_test.go`, one `go/parser` test replacing the text scans)

Parses every non-test `.go` file of the package (and checks file headers for build constraints) and fails on:

- selector calls or references: `http.DefaultClient`, `http.DefaultTransport`, `http.Get`, `http.Post`, `http.ProxyFromEnvironment`, `InsecureSkipVerify` (field), `ssh.InsecureIgnoreHostKey`, `os.Environ`, `syscall.Getenv`, `os.ExpandEnv`, `os.Expand`, `os.Setenv`, `os.Unsetenv`, `os.Create`, `os.WriteFile`, `os.OpenFile`;
- imports of `os/exec`, `plugin`, `net/http/pprof`;
- a `//go:build` or `// +build` line in a non-test file;
- `os.Getenv` or `os.LookupEnv` with an argument other than the literals `GCP_SA_KEY`, `GCP_PROJECT_ID`, `GCP_ZONE`, `GCP_VM_NAME`;
- an `endpoints{...}` composite literal outside `prodEndpoints`;
- a `prodEndpoints` URL not starting with `https://` or `wss://`.

It also reads `../../Dockerfile` and fails if any `go build` or `go test` line passes `-tags`.

### Shell group (`tests/run.sh`)

Follow the existing `run_env` helper. Bare `dilu-gcp-ssh` gives 200 and an `error[usage]` line naming `--command`. With `--command x` and the other three set to dummies, `GCP_SA_KEY` unset gives 200, names `GCP_SA_KEY`, and prints none of the dummy values. `dilu-env` around `dilu-gcp-ssh` (fake `bws` with the `GCP_*` keys) passes exit 200 through. Read `tests/fake/bws` first; add keys only if it does not serve arbitrary ones.

### Release smoke

In the `smoke` job after "Load Bitwarden secrets through dilu-env", a step with `shell: bash --noprofile --norc -euo pipefail {0}` running `set +e; out=$(dilu-gcp-ssh 2>&1); code=$?`, requiring `code == 200` and `error[usage]` in `out`. This proves the pushed binary starts as uid 1001 on the runner kernel (criterion 14's shell group covers the same in the built image).

## Ordered steps and briefs

Order: 1; then 2, 3, 4 in parallel; then 5; 6 and 7a after 1 (7a's shell cases need the final binary only for the built image, which step 1's stub already provides); 7b any time after 1; 8 after 5, 6, 7a, 7b; 8b after 8 and the owner's merge decision; 9 after 8b; 10a and 10b after 9. One dilu branch `gcp-ssh`, one PR, several commits; steps 2 to 4 edit disjoint files, and none edits `go.mod`, `go.sum`, `retry.go` or `errors.go` (step 1 owns them).

CI is the only place Go runs. The first push of step 1 opens a draft PR so `release.yml` (it runs on `pull_request`) compiles and tests every later push. Read failures from the `Build` step's `gotest` RUN output.

### Step 1: scaffold, shared types, hardening, Dockerfile, go.sum (engineer, first)

- Goal: the module compiles in CI; shared types, hardening and the hardened client exist; steps 2 to 4 touch only their own files.
- Files: `cmd/dilu-gcp-ssh/go.mod`, `go.sum`, `main.go`, `errors.go`, `config.go`, `httpclient.go`, `retry.go`, `source_test.go`, `config_test.go`, `errors_test.go`, `httpclient_test.go`, `retry_test.go`; `Dockerfile`.
- Do:
  1. Pins first, with no Go or Docker. Module versions: `curl -s https://proxy.golang.org/<module-path-lowercased-with-!-for-capitals>/@v/list` for `golang.org/x/crypto`, `golang.org/x/oauth2`, `github.com/coder/websocket` and `golang.org/x/vuln` (plus `.../@v/<ver>.info` for the date); choose the newest stable and record the three versions and the govulncheck version in the PR. Golang digest: `curl -s "https://hub.docker.com/v2/repositories/library/golang/tags/1.26-alpine3.25"` (the top-level `digest` is the index digest) and compare with `sha256:4d2cf55d41880773be5cf6ad35fbdd53d3555d44e476a7892594482eac973bbe` (devops confirmed it on 2026-12-26; use a newer one only if the tag moved, and say so). CI's `docker build` is the final proof; a wrong pin fails there.
  2. Write the code: `class`, `toolErr`, `scrub` and the single scrubbed writer, `endpoints`, `prodEndpoints`, `app` (fields: `ep`, `cfg`, `api`, `ws *http.Client`, `now func() time.Time`, `sleep func(context.Context, time.Duration) error`, `newTicker`, `stdin io.Reader`, `stdout`, `stderr io.Writer`, and the `dialIAP` signature as a field so step 5 can wire it), `loadConfig`, `newHTTPClients`, `retry(ctx, a, fn)`, `main` (hardening first, flag parsing with `flag.ContinueOnError` output captured, signal context, `recover` to 207), and an `execute` stub returning `exitUsage` after `loadConfig`.
  3. Stub files `google.go`, `iap.go`, `session.go`, `run.go` that import the three modules (blank use) and declare the function signatures steps 2 to 4 fill, so `go mod tidy` keeps all three.
  4. `go.sum`: with no Go locally, push a throwaway branch `gcp-ssh-gosum` with a workflow `.github/workflows/gosum.yml` (`on: push`) that runs `docker run --rm -v "$PWD/cmd/dilu-gcp-ssh:/src" -w /src golang:1.26-alpine3.25@sha256:<digest> sh -c 'go mod tidy && cat go.mod go.sum'`, read the log with `gh run view --log`, commit `go.mod` and `go.sum` to `gcp-ssh`, and delete the branch and workflow before the PR leaves draft. Review the `go.sum` additions in the PR.
  5. The Dockerfile stages from the Dockerfile section.
- Acceptance: `TestConfigErrors`, `TestKeyTypeRejected` (config half), `TestCAFileMissingFailsClosed`, `TestRedirectNotFollowed`, `TestNoProxyUsed`, `TestSourceRules`, retry tests on the injected clock (`TestSecondAttemptFits` on a stub operation); CI green on the draft PR; `go mod tidy` leaves no diff (CI step in the gosum workflow or the final `go.sum` review).
- Constraints: one `package main`; no globals except constants; no modules beyond the three; comments only where the code cannot say why (64 KiB cap, why `Proxy: nil`, why no client timeout on `ws`).
- Verify: no local Go. Push; read the CI `Build` step.

### Step 2: Google REST client and fakes (engineer, parallel)

- Goal: token, host keys, OS Login import and delete against `fakeGoogle`.
- Files: `google.go`, `google_test.go`, `fakes_google_test.go`.
- Acceptance: `TestKeyTypeRejected`, `TestTokenFailure`, `TestImport403NoRetry`, `TestTransient503ThenOK`, `TestHostKeys*`, `TestHostKeyEmptyValue`, `TestHostKeyNonEd25519Skipped`, `TestImportExpiryFiveMinutes`, `TestImportMatchByKeyBlob`, `TestOSLoginNoPrimaryAccount`, `TestTokenURIIgnored`, `TestOAuthErrorBodyNoLeak`, 3xx and body-size cases. Class and transient flags follow Contracts exactly.
- Constraints: `google.JWTConfigFromJSON` only; force `TokenURL`; all calls through the `app` clients; `url.PathEscape` on every dynamic segment; never format the key, token, raw body or `*oauth2.RetrieveError` text; errors go through `scrub`.
- Verify: push, read CI.

### Step 3: IAP relay conn and fake relay (engineer, parallel)

- Goal: `dialIAP(ctx, a, tokenFn) (net.Conn, error)` and `tunnelConn`.
- Files: `iap.go`, `iap_test.go`, `fakes_iap_test.go`.
- Acceptance: `TestFrameLimitsAndAcks`, `TestRelayAcceptsLargeData`, `TestRelayCloseCodes`, `TestRelayProtocolErrors`, `TestRelay4004Refresh`, `TestUnknownTagIgnored`; the dial waits for the SID frame and is capped at 15 s; `tunnelConn` records transport closure for step 4's 206 rule.
- Constraints: `coder/websocket` message API, never `websocket.NetConn`; dial with the `ws` client and `newWebsocket=True` always; read limit 64 KiB; server ACKs never fail the run; cross-check cedws/iapc and gcloud `iap_tunnel_websocket_utils.py`; keep the MIT notice if code is copied.
- Verify: push, read CI.

### Step 4: SSH session and fake sshd (engineer, parallel)

- Goal: `runSession` over any `net.Conn`, plus the pinned host key callback.
- Files: `session.go`, `session_test.go`, `fakes_ssh_test.go`.
- Acceptance: `TestStdinRoundTrip5MiB`, `TestExit*` (including `TestExitStatus256`, `TestExitStatusHuge`, `TestDropMidRunIs206`), `TestHostKeyMismatch`, `TestStaleHostKeysAfterRebuild`, `TestOfferedAlgorithms`, `TestAuthPropagationRetry`, `TestRemoteExitsEarlyWithStdinPending`, `TestExecRejected`, `TestKeepaliveTimeout`.
- Constraints: no PTY, no `Setenv`, no agent or X11; stdout and stderr separate; the stdin goroutine is not waited for; the handshake timer closes the conn (15 s), not `ClientConfig.Timeout`; exit 0 only when `Wait() == nil`; map per the Contracts table.
- Verify: push, read CI.

### Step 5: orchestration, end to end, property tests (engineer, after 2 to 4)

- Goal: `execute` per Orchestration; `main` wired.
- Files: `run.go`, `run_test.go`, `property_test.go`; remove the stub.
- Acceptance: `TestHappyPath` (all three fakes together), `TestDeleteAfterFailure`, `TestDeleteFailureIsWarning`, `TestDeleteSurvivesCancel`, `TestNoSecretInOutput`, `TestPanicNoLeak`, `TestPanicExit207`, `TestTruncatedKeyJSONNoLeak`, `TestNoFilesWritten`, `TestSignalBeforeStart`, `TestSignalAfterStart`, `TestInternalError`, the invariants below. `go mod tidy` leaves no diff.
- Constraints: delete runs once per successful import on every path; no retry once `Start` is called; tool error lines print after the remote streams close; the last-resort scrub runs on the shared writer.
- Verify: push, read CI; run the suite a second time (re-run the job) to check for flakes.

### Step 6: CI hygiene (engineer, after step 1)

- Goal: automated bumps and scheduled scanning.
- Files: `.github/dependabot.yml`, `.github/workflows/release.yml`.
- Do: Dependabot with `gomod` at `/cmd/dilu-gcp-ssh` (grouped), `docker` at `/` and `github-actions`, weekly. In `release.yml`, add `schedule: - cron: "0 5 * * 1"` and `id: build` on the Build step; the push, login and tag steps are already gated on `github.event_name == 'push'`, so a scheduled run builds and scans only. Keep third-party actions SHA-pinned; no new action.
- Acceptance: YAML parses (`bash`-free check: `python3 -I -c 'import yaml,sys;yaml.safe_load(open(sys.argv[1]))' <file>` if available, otherwise CI's run on the PR); the `build` job still runs on the PR; no gate removed.
- Constraints: smallest change; do not touch the push, tag or smoke conditions.

### Step 7a: shell tests and smoke step (engineer, after step 1)

- Goal: criteria 14 and 16.
- Files: `tests/run.sh`, `tests/fake/bws` only if needed, `.github/workflows/release.yml` (smoke job only; step 6 owns the rest of that file, so rebase before editing).
- Acceptance: the shell group and the smoke step as specified above; `bash -n tests/run.sh`; `make test` and the smoke job green in CI.
- Constraints: follow the `run_env` helper; no new action.

### Step 7b: README and constitution (engineer, after step 1)

- Goal: user docs and the amendment.
- Files: `README.md`, `.specify/memory/constitution.md`.
- Acceptance: the amendment text above, version 2.2.0. README: (a) the image-contents paragraph names the binary; (b) a "Running a command on a GCP VM" section with the YAML of the spec's Announcement (`sudo timeout -k 10 840 bash -c "$(cat)"`) and the shell form `dilu-env -- dilu-gcp-ssh --command '...' < script`; the four variables; the exit-code table; prerequisites (OS Login, guest attributes and a reboot after enabling them, the two custom permissions, firewall range); (c) Limits: no reconnect and what 206 means; stdin must reach EOF; proxies ignored; success is exit 0 alone, and 200 to 207, 64 to 78 and 255 are ambiguous because a remote script can exit with them; remote output and status are as trustworthy as the VM (a compromised VM can print a fake `error[...]` or `ok` line); remote lines beginning `::` are runner commands, so the script should print only its own prefixed lines to the CI log; `GCP_SA_KEY` sits in `/proc/<pid>/environ` of the step's bash and of `dilu-env`'s run-mode bash and reaches every process of the step, so the step holds only the `dilu-gcp-ssh` line; under `dilu-env` the cancel signal may not reach the tool, so the 5-minute key expiry is the backstop; `dilu-env` masks the four values as substrings (a zone or VM name in remote output prints `***`; values under 4 characters are not masked); the SA email, `client_id` and `private_key_id` are not masked (the tool scrubs its own lines); store `GCP_SA_KEY` on one line (`tr -d '\n'`); with Loki shipping on, the tool's error lines go to Loki and the console shows the pointer line; (d) maintenance note next to `CURL_VERSION`: the golang digest, the three modules and the govulncheck version are bumped by hand or via Dependabot, Trivy does not scan the golang image, and a red Go test fails the `Build` step (read the `gotest` RUN output).
- Constraints: stop-slop applies; no em dashes; placeholders only (`my-project-123`, `us-central1-a`, `my-vm`); no real emails or IDs.
- Verify: `bash -n` on touched shell; read the README section once for placeholders.

### Step 8: PR and CI (engineer, after 5, 6, 7a, 7b)

- Goal: green CI on the PR.
- Do: `git pull --rebase`, push `gcp-ssh`, mark the PR ready. Do not merge; the owner does.
- Acceptance: `release` `build` job green: Lint, Build (Go stages), Test, Size budget, Static curl, TLS, Trivy. Record the new image size from the `Size budget` line in the PR text, with the three module versions, the govulncheck version and the golang digest.
- Verify: `gh pr checks <n> -R sudtanj/dilu --watch`.

### Step 8b: live run before tagging (owner runs; engineer prepares the text)

- Goal: settle every live-only unknown before a version tag exists. Version tags are immutable, so a fix found after tagging costs a release and an infra re-pin.
- Precondition: the PR is merged and the `main` run is green, so `sha-<merge-commit>` exists on Docker Hub (`docker buildx imagetools inspect docker.io/sudtanj/dilu-runner:sha-<merge-commit>`). If the owner wants to test before merge, the PR's own `sha-<commit>` image is only pushed on `main`, so merge first.
- Owner, in Cloud Shell (placeholders; values come from the real secrets):

```
docker pull docker.io/sudtanj/dilu-runner:sha-<merge-commit>
read -rs GCP_SA_KEY && export GCP_SA_KEY        # paste the key JSON on one line
export GCP_PROJECT_ID=<project-id> GCP_ZONE=<zone> GCP_VM_NAME=<vm-name>
docker run --rm -e GCP_SA_KEY -e GCP_PROJECT_ID -e GCP_ZONE -e GCP_VM_NAME \
  --entrypoint /usr/local/bin/dilu-gcp-ssh \
  docker.io/sudtanj/dilu-runner:sha-<merge-commit> \
  --command 'id -un && sudo -n true && echo ok' </dev/null
echo "exit=$?"
unset GCP_SA_KEY
```

- Before the run, check host keys exist: `gcloud compute instances get-guest-attributes <vm-name> --zone <zone> --query-path=hostkeys/`. Empty means reboot the VM once and re-check (unknown 3).
- Pass: exit 0 and the output ends in `ok`. Then run it a second time with `--command 'sleep 90; echo done'` to see the keepalive hold a quiet session (unknown 7).
- If it fails, the first line starting `dilu-gcp-ssh:` names the unknown (table below). Fix in a new PR, merge, repeat with the new `sha-` image. Do not tag until a run passes.
- Acceptance: one green run recorded in the PR or an issue (exit code and the `ok` line, nothing else). The success metric is "tagged after one green live run".

### Step 9: release (engineer, after 8b passes)

- Version: no tags exist (devops confirmed `0.1.0` is free); propose `v0.1.0`, first checking `docker buildx imagetools inspect docker.io/sudtanj/dilu-runner:0.1.0` reports not found.
- Do: confirm `docker buildx imagetools inspect docker.io/sudtanj/dilu-runner:sha-<merge-commit> --format '{{.Manifest.Digest}}'` prints a digest (the image tested in 8b), then `git tag v0.1.0 <merge-commit>` and `git push origin v0.1.0`. The tag job tags the existing `sha-` digest.
- Acceptance: the digest of `:0.1.0` equals the `sha-` digest; smoke is green; record the digest for step 10.
- Verify: `gh run list -R sudtanj/dilu --branch v0.1.0`; `gh run view <id> -R sudtanj/dilu`.

### Step 10a: infra workflow, tests and bootstrap (engineer, repo `/home/paseo/workspace/sudtanj-infrastructure`, after step 9; one PR)

- Goal: `vm-setup` runs in `dilu-runner` through `dilu-gcp-ssh`, every infra test passes, least privilege applied.
- Files and changes:
  - `.github/workflows/ci.yml`: every job moves to the new digest (`tests/repo.sh` requires one digest). `vm-setup`: `container: image: docker.io/sudtanj/dilu-runner@sha256:<new>`, `environment: vm`, `needs: test`, `if: github.event_name != 'pull_request' && github.ref == 'refs/heads/main'`, `concurrency` group `vm-setup` with `cancel-in-progress: false`, `timeout-minutes: 20`, `permissions: contents: read`; steps: SHA-pinned checkout, then one step `shell: dilu-env bash --noprofile --norc -euo pipefail {0}`, `env: BWS_ACCESS_TOKEN: ${{ secrets.BWS_ACCESS_TOKEN }}` and `DILU_KEYS: "GCP_SA_KEY GCP_PROJECT_ID GCP_ZONE GCP_VM_NAME"`, `run: dilu-gcp-ssh --command 'sudo timeout -k 10 840 bash -c "$(cat)"' < scripts/vm/setup.sh`. No retry loop, no `&`, no `vm-setup: ok` check (the remote status is the step result). No `pull_request_target` anywhere.
  - `test` job preflight step, no secrets, every PR: `dilu-gcp-ssh 2>&1 | head -1; [[ ${PIPESTATUS[0]} == 200 ]]` (a pin to a digest without the binary fails on the PR, not live).
  - `tests/vm-setup.sh`: rewrite `check_job` and its `good_job` fixture (and the `job_bad` mutants near line 641) for the new job: shell is `dilu-env bash --noprofile --norc -euo pipefail {0}`; `DILU_KEYS` names exactly the four keys; the command is exactly the line above with the stdin redirect from `scripts/vm/setup.sh`; no retry loop and no `&`; no `gcloud`. Delete the gcloud-era rules (`--tunnel-through-iap`, `--strict-host-key-checking`, `--ssh-key-expire-after`, `tee`, `vm-setup: ok`, the 3-attempt loop, `start`/`busy`). Keep the remote `840` pin.
  - `tests/repo.sh`: remove the gcloud-image rules (`re_gcloud`, `gcloud-pin`, `vm-image`, `gcloud-job`, `gcloud-once`, `gimg` fixtures and their `mutate` and `must_fail` cases). `vm-token`: `BWS_ACCESS_TOKEN` appears once in `vm-setup`, as an `env:` entry of the step whose `shell:` starts with `dilu-env`. `vm-timeout`: widen to 1-20 with fixtures. Rules for `vm-setup`: environment `vm`, the `if` guard, `needs: test`, `permissions: contents: read`, no `pull_request_target`. Rerun the `vm-token`, `vm-run-expr` and `vm-quote` mutation cases against the new `shell: dilu-env` form (the `vm-quote` regex was written for `${...}` Bitwarden values). Say in the PR: these rules guard against mistakes in the merged file, not against a malicious PR that edits the tests.
  - `tests/bootstrap.sh` around line 705: replace the fixture that names `gcloud compute ssh`.
  - `scripts/gcp/bootstrap.sh`: (S1) replace `roles/compute.viewer` on the VM with a custom role holding only `compute.instances.get` and `compute.instances.getGuestAttributes`; drop the `ciDeployProjectGet` project role; keep `iam.serviceAccountUser` only on the VM's own service account and never use `--allow-broad-vm-sa`; add a `destination.ip` or resource condition to the IAP binding if IAP conditions allow it, else note why not. Add a check that `get-guest-attributes --query-path=hostkeys/` returns items and, when empty, print that the VM must be rebooted once. Update `tests/bootstrap.sh` for these.
- Acceptance: `tests/repo.sh`, `tests/public.sh`, `tests/vm-setup.sh`, `tests/bootstrap.sh` pass in the infra `test` job; the preflight passes; no non-dilu image remains; no project ID, VM name, email or key in the diff.
- Constraints: smallest change per file; keep each remaining mutation test meaningful (list the ones touched in the PR).
- Verify: the infra `test` job; `gh pr checks`; `bash -n` on touched scripts.

### Step 10b: infra docs (engineer, same repo, after 10a; separate commit or PR)

- Files: `README.md` (the `bitwarden/sm-action` line), `specs/001-ci-vm-iap/{plan,spec,research,tasks}.md`, the infra constitution.
- Do: record the changed decision (D3 and the job image, the `sm-action` and `google-github-actions/auth` steps retired, T019 redefined). Edit only lines that are now false; add a dated note at the top of `plan.md`. If the 1.1.0 amendment (gcloud-image exception, no-`dilu-env` allowance) landed, revert those bullets in a MINOR bump; if not, change nothing.
- Acceptance: infra tests pass; no real IDs or emails.

### Owner tasks (not engineer; before the first live `vm-setup`)

1. Environment `vm` in the infra repo: deployment branches limited to the single branch `main` through a custom branch policy (not "protected branches"); `BWS_ACCESS_TOKEN` as an Environment secret only, with no repo-level or org-level copy. The agent token cannot create it (403).
2. Ruleset on `main`: require a PR, block force-push and deletion, require status checks; 2FA or a passkey on the owner account.
3. Repo setting: require approval for fork PR workflows from all outside contributors; leave "send secrets to fork PRs" off.
4. Bitwarden machine account scoped to the one project holding `GCP_SA_KEY`, `GCP_PROJECT_ID`, `GCP_ZONE` and `GCP_VM_NAME` (`bws` fetches every secret it can read; `DILU_KEYS` limits only what the step sees). Each key exists once; `GCP_SA_KEY` on one line.
5. Rotate the service account key every 90 days and delete old keys; optional alert on `importSshPublicKey` by `ci-deploy` outside run times.
6. Record Workload Identity Federation (OIDC, attribute condition on repo, `main` and environment) as the v2 replacement for the long-lived key.
7. Verify the Environment rule with a `workflow_dispatch` run from a non-main branch: `vm-setup` is skipped or refused and the token is not released.

## Live-only unknowns

Settled in step 8b, before any tag. The first failing run prints one of these.

| # | Unknown | What the run shows | Fix |
|---|---|---|---|
| 1 | OS Login import needs `projectId`; `osAdminLogin` may not allow importing the service account's own key | `error[auth]: OS Login import: HTTP 403 PERMISSION_DENIED: <message naming the permission>` (201, no retry). A 400 or 404 is a plain failure: no second user form is tried. | Add the named permission in infra `bootstrap.sh`; if the user form is wrong, change it in a patch PR. |
| 2 | The custom role may lack a permission for guest attributes | `error[auth]: guest attributes: HTTP 403 ...` (201, before any import) | Add the permission to the custom role in `bootstrap.sh`. |
| 3 | Guest attributes empty until the VM reboots after `enable-guest-attributes=TRUE` | `error[hostkey]: no host keys in guest attributes (is enable-guest-attributes TRUE, and has the VM restarted since?)` (202) | Reboot once; `bootstrap.sh` now says so. |
| 4 | `newWebsocket=True` and the IAP scope | `error[tunnel]: relay handshake: HTTP 400 ...` (203; also bad project, zone or VM) or `error[auth]: relay handshake: HTTP 403 ...` (201; IAP binding or firewall) | Read Google's message; change the constant in a patch PR. |
| 5 | Close codes 4033 and 4047 come from non-Google sources | `error[auth]: relay closed 4033` or `relay closed N` (class `tunnel`; retried only for 1006, 4003, 4077) | Add the code after reading it. |
| 6 | Frame layouts and ACK cadence from mirrors only | `error[tunnel]: relay protocol: <rule>` | Fix `iap.go` against the printed rule. |
| 7 | Whether the 30 s keepalive holds a long quiet session | `error[lost]: connection lost after the command started; remote state unknown` (206) | Shorten the keepalive or add reconnect (v2). |

## Failure modes

| Step | What can fail | Detection | Behaviour | Test |
|---|---|---|---|---|
| Startup | rlimit or prctl fails; CA file missing or empty | error return | 207, no fallback to the system pool | `TestCAFileMissingFailsClosed` |
| Config | variable missing, malformed, oversized, bad email | `loadConfig` | 200 naming the variable | `TestConfigErrors` |
| Token | bad key, skew, 5xx | HTTP status, `RetrieveError` fields | 400 or 401: 201 at once; 5xx or network: retried | `TestTokenFailure`, `TestTransient503ThenOK` |
| Host keys | 403, 404, empty, empty value, stale after rebuild | status or parse | 403: 201; others: 202; never connects | `TestHostKeys*`, `TestStaleHostKeysAfterRebuild` |
| Import | 403, 5xx, no POSIX account, key not in response | status or field | 403: 201 no retry; 5xx retried | `TestImport403NoRetry`, `TestOSLoginNoPrimaryAccount`, `TestImportMatchByKeyBlob` |
| Import succeeds, run fails | key left in OS Login | failure path | delete in `defer`; 5-minute expiry is the backstop | `TestDeleteAfterFailure` |
| Relay dial | HTTP error, close code, protocol error, redirect | status or code | Contracts table | `TestRelayCloseCodes`, `TestRelayProtocolErrors`, `TestRedirectNotFollowed` |
| SSH handshake | timeout, host key mismatch, auth refused | error type | timeout: 204 retried; mismatch: 202 final; auth refused: retried to budget, then 204 | `TestAuthPropagationRetry`, `TestHostKeyMismatch` |
| Exec | server rejects it | `Start` error | 204, no retry | `TestExecRejected` |
| Run | status 0..255, above 255, missing, drop | `Wait` result and transport flag | pass through, 205, 205, 206 | `TestExitStatus*`, `TestExitMissing`, `TestDropMidRunIs206` |
| Run | keepalive timeout, relay drop | transport error | 206, delete runs | `TestRelayDropAfterStart`, `TestKeepaliveTimeout` |
| Run | stdin read error | copy goroutine | closes the connection at once, exit 206 (a truncated script must not exit 0) | `TestStdinReadError` |
| Run | cancel signal | signal context | before start: `128+N`; after: 206; delete runs | `TestSignalBeforeStart`, `TestSignalAfterStart` |
| Cleanup | delete fails, times out, run context cancelled | status or deadline | one warning, exit code unchanged | `TestDeleteFailureIsWarning`, `TestDeleteSurvivesCancel` |
| Panic | any bug | `recover` | fixed line, exit 207 after cleanup, no panic text | `TestPanicExit207`, `TestPanicNoLeak` |
| Build | module, digest or tool disappears; advisory found | `go mod download`, `govulncheck` | `docker build` fails | CI |
| Image | binary not runnable as nonroot | smoke, `tests/run.sh` | CI fails | smoke |
| Infra | digest lacks the binary | preflight in `test` job | PR red, live job untouched | preflight |

## Pre-mortem

Assume it shipped and the infra job broke. Five likeliest causes:

1. **A relay detail is wrong (SID parsing, ACK cadence, subprotocol, `newWebsocket`).** The fake only proves our reading. Prevented by step 8b (a live run from the exact CI image before any tag), receive-side leniency (64 KiB read limit, server ACKs ignored), and protocol errors that name the violated rule.
2. **An IAM permission is missing (custom role, OS Login import).** Prevented by 8b, Google's message in the error, the host-key call coming before any import, and the unknowns table naming the `bootstrap.sh` line. Least-privilege changes (S1) are the likeliest to miss a permission; 8b runs against the narrowed role.
3. **A secret leaks to the public log.** Prevented by one scrubbed writer, OAuth errors reduced to two fields, a fixed panic line, canaries for panic, truncated JSON and echoed-assertion 4xx, core dumps disabled, `dilu-env` masking on top. The log is public; the Environment branch rule keeps the key off other branches.
4. **A long `setup.sh` dies mid-way, or the job is cancelled and cleanup does not run.** No reconnect; exit 206 says state is unknown; `setup.sh` is idempotent with a lock; the key expires in 5 minutes; the README states the cancel limit under `dilu-env`.
5. **Infra CI goes red or the build breaks.** Prevented by the 10a test rewrites in the same PR, the `test` preflight, pins verified by curl and confirmed by CI, `govulncheck` and Trivy at the build, Dependabot for bumps, and the dilu digest pin as a one-line rollback.

## Invariants for property tests (`property_test.go`)

1. For every failure scenario in the fake matrix (every fault knob, every class, panic, truncated key JSON, a 4xx echoing the assertion), combined stdout and stderr contain none of: the SA key JSON, the PEM, its base64 lines, the access token, the generated private key, the JWT assertion, `private_key_id`, `client_id`, the OS Login POSIX username.
2. Exit 0 only when the remote sent an explicit `exit-status 0`. Exit 200 to 207 comes with exactly one `dilu-gcp-ssh: error[...]` line whose class matches. A status above 255 is 205; a transport drop before the channel closed is 206.
3. Exactly one `Session.Start` per run, and no dial, token, import or host-key request after it.
4. Every successful import is followed by exactly one delete with that import's fingerprint, on every path including panics and signals.
5. The bytes the remote receives on stdin equal the bytes read locally, for random lengths 0 to 5 MiB and random chunking.
6. No SSH connection completes unless the server key is byte-equal to a pinned key; a random key never passes.
7. DATA frames the client writes never exceed 16384 payload bytes and their payloads concatenate to the SSH bytes written.
8. Every request the fakes see goes to an expected host and path; none to a `token_uri`, redirect target or proxy.

## Edge-case checklist (feiyi-edge-cases)

| Group | Answer |
|---|---|
| Inputs: empty, one, max, over | `TestConfigErrors` (empty, whitespace, 64 KiB cap, repeated flag, bad email). Stdin 0 bytes and 5 MiB: `TestStdinRoundTrip5MiB`, invariant 5. Empty guest attribute value: `TestHostKeyEmptyValue`. |
| Inputs: duplicates | Repeated `--command` rejected. Duplicate host keys harmless. A fresh key each run, so no fingerprint collision. |
| Inputs: Unicode, NUL, newlines | Command and stdin are bytes; argv has no NUL; stdin may. Variables must match their patterns. Remote output is not interpreted by the tool (README warns about leading `::`). |
| Inputs: malformed or truncated | Bad JSON key, wrong `type`, short or mismatched frames, truncated Google JSON, non-base64 host key: tests in the map. |
| State: first run, migration | No stored state. The only server state is the OS Login key, 5-minute expiry. |
| State: crash mid-operation | A crash or SIGKILL after import leaves a key that expires in 5 minutes and is useless without the private key. |
| State: partial failure, retry idempotence | Failure table; delete after any post-import failure; retries only before `Start`; import runs once per run, a job rerun gets a new key. |
| Time: concurrent callers | Own key and relay session per run; the VM's `flock` serialises work (75 passes through). Infra `concurrency` queues runs. |
| Time: timeouts | 15 s per REST call, 15 s dial plus SID, 15 s handshake, 60 s pre-start budget (at least two attempts), 10 s delete, keepalive 30 s plus 15 s. No timeout on the remote command (infra's `timeout 840`; job `timeout-minutes: 20`). |
| Time: clock skew, expiry | Skew shows as `invalid_grant`. The 5-minute window covers the 60 s budget plus skew. A run that outlives the expiry is fine: the key matters only at login. |
| Time: ordering | Per-stream output ordering only; tool error lines print after the remote streams close. |
| Resources: disk, core | Writes nothing (`TestNoFilesWritten`); core dumps disabled. |
| Resources: large input, slow or garbage dependency | Streaming with 16 KiB frames; error bodies capped at 4 KiB; timeouts and retries bounded; garbage becomes a scrubbed error. |
| Resources: smallest machine | RSS expected under 30 MB; not measured. |
| Permissions: caller | The step that loads the four keys; IAM least privilege (S1). |
| Permissions: what the caller must not see | Invariant 1; the key remains in the step's environment (README). |
| Permissions: trusted values | Username from OS Login, host keys from the Compute API, `token_uri`, proxy and CA variables ignored, no response URL followed. |
| UI | N/A: CLI. States are the one-line messages and exit codes. |

## Rollout and rollback

Rollout: PR, CI green, owner merges, owner runs step 8b, tag `v0.1.0`, record the digest, infra PR pins it (10a, 10b), owner completes the owner tasks, owner triggers `vm-setup` from `main`. Order for infra: dilu PR, `main` run green, live run, tag, digest, infra PR, owner tasks, first live job.

Rollback: Docker Hub version tags are immutable, so a bad release is superseded (`v0.1.1`), not deleted. Infra: re-pin `ci.yml` to the previous digest `docker.io/sudtanj/dilu-runner@sha256:4bc37e89e50ca00421a237505a4ed80f41f77680df615f162e6981149af56d45` (`sha-338d3fc`, the current infra pin; one digest across all jobs). That image has no binary, so revert the `vm-setup` job in the same commit, or leave it out until the next release. Never use `:latest`. Dilu: revert the PR; the next `main` push publishes an image without the binary. The image change is additive, so `dilu-env` and `bws` paths are untouched.

## Infrastructure assessment (devops)

Recorded as handed over by the lead. Its required changes are folded into steps 1, 6, 8b, 9 and 10a.

Checked on 2026-12-26 with reads, `gh`, `wget` and the Docker Hub API. Nothing was built or run, so the timing and size figures below are estimates.

**Confirmed**
- The pinned `golang:1.26-alpine3.25@sha256:4d2cf55d…` is the current top-level (index) digest on Docker Hub. The tag was last updated 2026-12-17.
- The current image is 47,166,555 bytes. The `Size budget` line in `main` run 51887803080 shows it, so the plan's 47.2 MB is right. That leaves 19.0 MiB under the 67,108,864-byte cap. Docker Hub's 20.4 MB is the compressed size and is a different number.
- Docker Hub has 9 tags, all `sha-<commit>`. There is no `0.1.0` and no git tag, so `v0.1.0` is free.
- Recent `release` runs take 3 to 4.5 minutes against `timeout-minutes: 30`.
- Neither repo has a `dependabot.yml` or Renovate config.
- The infra repo pins one digest, `sha256:4bc37e89…`. That is `sha-338d3fc`, the current `main` image.
- Infra `ci.yml` has only the `test` job. There is no `vm-setup` job and no `workflow_dispatch` yet.

### Blockers

1. **Step 10 misses `tests/vm-setup.sh`.**
   - **Problem:** The test reads the `vm-setup` job text in `ci.yml` and requires gcloud-era content. That includes `--tunnel-through-iap`, `--strict-host-key-checking=yes`, `--ssh-key-expire-after`, `tee`, a `vm-setup: ok` check, a 3-attempt retry loop on 255 or 4xxx, and `vm-setup: start` / `busy` handling (lines 372-387, and the `job_bad` fixtures near line 641). A job that calls `dilu-gcp-ssh` once fails every one of these, so the infra `test` job goes red.
   - **Change:** Add `tests/vm-setup.sh` to step 10's file list. Replace the gcloud rules with these:
     - the step uses `shell: dilu-env bash --noprofile --norc -euo pipefail {0}`;
     - `DILU_KEYS` names exactly the four keys;
     - the command is `dilu-gcp-ssh --command 'sudo timeout -k 10 840 bash -c "$(cat)"' < scripts/vm/setup.sh`;
     - there is no retry loop and no `&`;
     - the remote exit code is the step result.

     Decide whether the `vm-setup: ok` check survives. The tool passes the remote status through, so `set -e` already covers it. If the check stays, it needs a capture. Console output is empty when Loki shipping is on, so drop the check.
   - **Also check:** `tests/repo.sh` mutation cases that touch `vm-token`, `vm-run-expr` and `vm-quote` still pass against the new `shell: dilu-env` form. The `vm-quote` regex was written for `${...}` Bitwarden values, so rerun them.

2. **No infra check that the pinned digest contains the binary.**
   - **Problem:** Infra CI only runs on `main` and pull requests, and `vm-setup` is guarded to `main` (`if` guard plus `needs: test`). A pin to a digest without `/usr/local/bin/dilu-gcp-ssh` first fails after merge, on the live job.
   - **Change:** Add a preflight step to the infra `test` job. It needs no secrets and runs on every PR:
     ```
     dilu-gcp-ssh 2>&1 | head -1; [[ ${PIPESTATUS[0]} == 200 ]]
     ```
     The tool exits 200 (usage error) with no configuration, the same contract as `make check-gcp-ssh`. The default `bash -eo pipefail` makes the pipe fail on a missing binary.

### Should-fix

3. **Timeout arithmetic is over budget.**
   - **Problem:** The remote command runs under `timeout -k 10 840` (14 min). On top of that come up to 60 s of pre-start retries, the 10 s key delete, and checkout plus image pull. That can exceed `timeout-minutes: 15`. GitHub then kills the job before the OS Login key delete runs. The key still expires after 10 minutes, so this is not a secret leak.
   - **Change:** Set `timeout-minutes: 20` on `vm-setup` and widen the `vm-timeout` rule in `tests/repo.sh` (and its fixtures) from 1-15 to 1-20. Leave the remote `840` alone, because `tests/vm-setup.sh` pins it.
   - The `build` job's 30-minute limit is fine. The Go stage should add about 2 to 4 minutes cold (estimate): compiling crypto/ssh, websocket, oauth2 and net/http, then vet and test. It is cached when the Go sources and `go.sum` are unchanged.

4. **Add Dependabot, because the plan has no automated bump path.**
   - **Problem:** The plan lists "Dependabot is not configured" as an open risk. The golang digest and three modules need bumps. A Go stdlib CRITICAL with a fix fails every Trivy gate until the digest moves.
   - **Change:** Add `/home/paseo/workspace/dilu/.github/dependabot.yml` with three ecosystems and weekly schedules:
     - `gomod` at `/cmd/dilu-gcp-ssh`;
     - `docker` at `/`, which covers the golang, alpine and distroless digests;
     - `github-actions`.

     Group the gomod updates. Merge and tag by hand, because a merge to `main` does not change what infra pins. Do the same for infra's actions if wanted, but infra pins a digest by hand, so that is a separate decision.

5. **Run Trivy on a schedule.**
   - **Problem:** `release.yml` runs only on push and pull request. A new CRITICAL in a module or in Go's stdlib is found only on the next unrelated push.
   - **Change:** Add `schedule: cron "0 5 * * 1"`. The push, login and tag steps are already gated by `github.event_name == 'push'`, so a scheduled run builds and scans only. The cache write is `cache-to` on push only, so it stays unchanged.
   - Add a README maintenance note next to `CURL_VERSION`: the golang digest is not scanned by Trivy (build stage), so bump it on Go security releases.

6. **Make the in-build `go test` failure readable.**
   - **Expected:** `build-push-action` runs BuildKit with plain progress in Actions, and a failing `RUN` prints its output plus `did not complete successfully: exit code`. The failing test name should be visible.
   - **Changes:**
     - Add `-v` only if the plain log is too terse on the first red run; the default prints just the failures.
     - Add the `Build` step id and a one-line README note: "a red Go test fails the Build step; read the `gobuild` RUN output".
     - Make the `gofmt` failure print the file list (already in the plan).
   - Keep `-count=1`. It does not defeat the layer cache, because that is keyed on the inputs, which is correct here.
   - **Do not split tests into a separate workflow step.** Tests inside the build keep `make image` and CI identical, and they cost no extra action pin. The price is that a cache hit skips re-running tests. This is safe only while tests stay deterministic and offline, as Principle VI requires.

7. **Tests run as root with only loopback in the Go stage.**
   - **Problem:** BuildKit's default network mode has loopback up (`lo`). The stage runs as root, while the final stage runs as `nonroot`.
   - **Change:** Test fakes must bind `127.0.0.1`, not `::1`. No test may depend on running as a non-root user or on a writable `$HOME`. `check-gcp-ssh` and the smoke step already cover the real user.

8. **Step 9 must tag the exact merge commit.**
   - **Problem:** The `sha-<commit>` image must already exist. If the merge is not a squash or merge commit with a `main` run, the tag run's `build` job pushes it itself, but the tag job then tags that new digest.
   - **Change:** In step 9, add to the Verify line: `docker buildx imagetools inspect docker.io/sudtanj/dilu-runner:sha-<merge-commit> --format '{{.Manifest.Digest}}'` before pushing the tag. Record the digest from `:0.1.0` and confirm it equals the `sha-` digest.

9. **GHA cache growth.**
   - **Problem:** `mode=max` now also exports the golang stage, roughly 100 MB compressed (estimate), against the repo's 10 GB cache cap (shared, least-recently-used eviction).
   - **Change:** None needed now. If PR builds go cold, check `gh cache list -R sudtanj/dilu`. Cold PR builds are only slower, not red.

### Notes

- **Infra rollout, in order:**
  1. Merge the dilu PR, wait for the `main` run to go green, then tag `v0.1.0`.
  2. Read the digest of `:0.1.0`.
  3. Open one infra PR that changes the digest in `ci.yml`, with the `repo.sh` and `vm-setup.sh` changes above.
  4. Do the owner tasks before the first live run.

  `tests/repo.sh` requires one digest across all workflow jobs, so the single bump moves `test` and `vm-setup` together. Nothing else in infra uses the new binary.
- **Rollback.** Re-pin infra `ci.yml` to the previous digest, `docker.io/sudtanj/dilu-runner@sha256:4bc37e89e50ca00421a237505a4ed80f41f77680df615f162e6981149af56d45` (`sha-338d3fc`, the current infra pin). Name the digest. Never say "set it back" or use `:latest`. With that pin, `vm-setup` has no binary, so also revert the `vm-setup` job in the same commit, or leave it out until the next release. Version tags are immutable, so a bad `0.1.0` is superseded by `0.1.1`, not deleted. On the dilu side, revert the PR; the next `main` push publishes an image without the binary.
- **Environment `vm`** (owner task):
  - Add a deployment-branch rule limited to `main`.
  - Add `BWS_ACCESS_TOKEN` as an environment secret only.
  - The agent PAT cannot create it (403 on Actions settings), so the owner does it.
  - Verify with a `workflow_dispatch` run from a non-main branch. The `vm-setup` job should be skipped or refused, and the token never released.
- **Concurrency.** Keep group `vm-setup` with `cancel-in-progress: false`, which `repo.sh` already enforces. A queued older run may show as cancelled. The VM-side `flock` (exit 75) covers an overlap with a script that is still running.
- **How a `vm-setup` failure surfaces.**
  - **Status:** The step exit code is the tool's, 200-206 or the remote status unchanged. The job goes red, and with `needs: test` a green `test` plus red `vm-setup` is the signal. There is no commit status for pull requests, since the job runs on `main` only.
  - **Log content:** The machine account sees only the four GCP keys, so no `DILU_LOKI_*` keys. Shipping is therefore off, and the tool's `dilu-gcp-ssh: error[class]: ...` line is on the console. `dilu-env` masks the four values (a zone or VM name inside an error prints as `***`). This is a public repo and public log; keep Loki keys out of that Bitwarden project, or the error line goes to Loki only and the console shows just the status line.
  - **Alerting:** No other alerting exists. Missing data is unknown, so a `vm-setup` that never ran is not healthy. Check `gh run list -R sudtanj/sudtanj-infrastructure --workflow ci` after each merge, or add a failure notification later if wanted.
- **Trivy.** It reads the module list from the Go build info, which `-ldflags "-s -w"` does not strip. CRITICAL fixed CVEs in `x/crypto`, `x/oauth2` or `coder/websocket`, or in Go's stdlib, will fail the `release` build. That is intended, and the Dependabot digest bump from item 4 is the fix path.
- **Cost.** About 330 MB of golang image is pulled in CI only, and the image grows about 6 to 8 MB (estimate). No new action, runner or paid service. Record the real size from the PR's `Size budget` line.

## Security assessment

Trust boundaries:
- The runner step holds `BWS_ACCESS_TOKEN`, then (after `dilu-env`) the four `GCP_*` values.
- The tool opens no listener, so there is no unauthenticated inbound surface.
- Outbound, it reaches four Google hosts over TLS.
- Inside the SSH session it is root on the VM (osAdminLogin plus passwordless sudo).

Three attack paths matter:
1. **Merge to infra `main`.** Anyone who can merge to `main` gets the key and root on the VM, because the merged `ci.yml` and `setup.sh` run with the secrets. The GitHub settings are the only control on this path.
2. **Compromised dependency or base image in `dilu-runner`.** A static binary that holds the key can send it anywhere.
3. **An earlier step in the same job writes `GITHUB_ENV`.** It can set proxy, CA or Go runtime variables and capture the token. `dilu-env` does not mask the OAuth token, because the token is not a Bitwarden secret.

I traced fork PRs in the infra repo. `ci.yml` uses `pull_request`, not `pull_request_target`. Fork runs get no secrets. A PR run has the ref `refs/pull/N/merge`, which the Environment branch rule (`main` only) refuses. The `vm-setup` job also carries its `if` guard. No lower-privileged actor reaches the key or the VM, provided the settings in B1 exist.

### Blockers (add to the plan before building)

**B1. Step 10 drops the GitHub controls the infra design relied on.**
The owner tasks list only "create Environment `vm`, add secret". The controls to add:
- Environment `vm`: deployment branches set to the single branch `main` (a custom branch policy, not "protected branches"). The token is an Environment secret, and no repo-level or org-level `BWS_ACCESS_TOKEN` exists.
- A ruleset on `main`: require a PR, block force-push and deletion, require status checks. The owner uses 2FA or a passkey.
- Repo setting: require approval for fork PR workflows from all outside contributors. Do not enable "send secrets to fork PRs".
- Keep `if: github.event_name != 'pull_request' && github.ref == 'refs/heads/main'`, `environment: vm`, `needs: test`, `timeout-minutes` and `permissions: contents: read` on `vm-setup`, with no `pull_request_target` anywhere.
- Keep the `tests/repo.sh` rules for these. They guard against mistakes in the merged file, not against a malicious PR, because a PR can edit the tests too. Say so in the plan.
- Keep the Bitwarden machine account scoped to the one project holding the four secrets. `DILU_KEYS` limits only what the step sees, because `bws` still fetches every secret the account can read.

**B2. One hardened HTTP and TLS client for all egress, including the websocket dial and the oauth2 call.**
Do not rely on `os.Unsetenv("SSL_CERT_FILE")`. Specify the following:
- A single `http.Transport` with `Proxy: nil`, `TLSClientConfig{MinVersion: TLS12, RootCAs: <pool built from /etc/ssl/certs/ca-certificates.crt>}`, no redirects (`CheckRedirect` returns `http.ErrUseLastResponse`) and `DisableKeepAlives`.
- If the CA file is missing or empty, fail closed. Do not fall back to the system pool.
- Pass this client to `websocket.DialOptions.HTTPClient` and, through `context.WithValue(ctx, oauth2.HTTPClient, c)`, to the JWT token source.
- coder/websocket with a nil client uses `http.DefaultClient`, which honours `HTTPS_PROXY`.
- Add an AST test that bans `http.DefaultClient`, `http.DefaultTransport`, `http.Get/Post`, `ProxyFromEnvironment`, `InsecureSkipVerify` and `ssh.InsecureIgnoreHostKey` in non-test files.
- Add `TestRedirectNotFollowed` (a 302 to a second fake server sees zero requests).
- Add `TestTokenURIIgnored`: a key whose `token_uri` points at a fake server causes zero requests to it.
- Proxy steering alone only exposes hostnames, because TLS stays end to end. A planted CA plus a proxy exposes the JWT and token, and B2 closes that.

**B3. Error, panic and log hygiene.**
`dilu-env` masks only each secret's whole value. It never masks the OAuth token, the PEM body, or sub-strings of the one-line JSON. So the tool must do its own scrubbing:
- Never print `err.Error()` of an `*oauth2.RetrieveError`. Its text includes `Response: <full body>`. Use `errors.As` and take only `ErrorCode` and `ErrorDescription`.
- Never print a `*url.Error` or websocket dial error as is. Reduce them to a status code or a fixed phrase.
- The `recover` path prints a fixed string such as `error[internal]: unexpected failure`. It never prints the panic value or a stack.
- `scrub` covers: the whole key JSON, the `private_key` in both forms (the JSON-escaped one with literal `\n` and the real PEM), its base64 body lines, the access token, `private_key_id`, `client_id`, `client_email` and the OS Login POSIX username.
- Install the scrub on the writer that carries the tool's own lines, not just on selected call sites.
- Strip control characters, newlines and a leading `::` from Google's `message` field. Print tool error lines only after the remote streams have closed. Start a fresh line if the last remote byte was not `\n`.
- Add invariant-1 canaries for panic, truncated JSON and a 4xx whose body echoes the assertion.

**B4. Process hardening, as the first statements of `main`.**
`dilu-env` hands the job's soft core limit back to the command, so a crash of this binary can write the key to disk. The tool must do the following:
- `syscall.Setrlimit(RLIMIT_CORE, {0,0})` (hard limit too, so it cannot be raised).
- `prctl(PR_SET_DUMPABLE, 0)` through `syscall.RawSyscall`. This stops same-uid ptrace, `/proc/<pid>/mem` and `/proc/<pid>/environ` reads of this process.
- Import no `os/exec` and start no child process.
- Never call `Session.Setenv`, and never set up agent or X11 forwarding. SSH `exec` sends no local environment, so the remote command never sees `GCP_SA_KEY`.
- State in the README that the key sits in `/proc/<pid>/environ` of the step's bash and of `dilu-env`'s run-mode bash. It reaches every process of the step, so the step must contain only the `dilu-gcp-ssh` line.
- Amend Principle II: "no file" includes core dumps.

**B5. Exit-code integrity.**
- Remote `exit-status` is a server-sent uint32. `ExitStatus()` of 256 passes to `os.Exit(256)` and becomes exit 0 (success) on Linux. Map any status outside 0..255 to 205.
- `Wait` returns `ExitMissingError` when the transport drops mid-run, not only when the server omits the status. Track "conn closed before the channel closed" and return 206 in that case. Otherwise 205 and 206 swap.
- Exit 0 only for an explicit `exit-status 0` (`Wait() == nil`). Add `TestExitStatus256`, `TestExitStatusHuge` and `TestDropMidRunIs206`.
- The spec says sysexits 64 to 78 are "clear" of the remote range, which is false. `dilu-env` uses 64, 65, 69, 70 and a remote script can exit with any of them. Rewrite that sentence. The README must say a consumer decides success by exit 0 alone, and treats 200 to 207, 64 to 78 and 255 as ambiguous.
- Remote output is trusted no more than the remote exit status. A compromised VM can print a fake `dilu-gcp-ssh: error[...]` line or `vm-setup: ok`. Infra's two-signal gate (exit 0 plus an `ok` line) is therefore not stronger than the exit code against a compromised VM.

**B6. Verify the digest and module pins; do not trust the plan's literals.**
The golang digest (`sha256:4d2cf55d...`) and the module versions (x/crypto v0.62.0, x/oauth2 v0.38.0, coder/websocket v1.8.17) were written without a tool that could fetch them. In the PR, the engineer does the following and records the result:
- Confirm the digest with `docker buildx imagetools inspect golang:1.26-alpine3.25`, and compare it with the Docker official-images record.
- Confirm each module version resolves on proxy.golang.org with `go list -m -versions`.
- Add `GOPROXY=https://proxy.golang.org` (no `,direct`) and keep `GOSUMDB` at its default. Never set `GONOSUMDB`, `GOFLAGS=-insecure` or `GOPRIVATE`. Keep `-mod=readonly`.
- Make `go mod tidy` leave no diff. Review the `go.sum` additions in the PR.

### Should-fix

**S1. Least privilege of `ci-deploy`.** Changes go in `scripts/gcp/bootstrap.sh` in the infra repo, and step 10 should list them.
- Replace `roles/compute.viewer` on the VM with a custom role holding only `compute.instances.get` and `compute.instances.getGuestAttributes`. `compute.viewer` also reads the serial console and metadata. Verify these two permissions are enough.
- Drop the `ciDeployProjectGet` project role. Only `gcloud compute ssh` needed `compute.projects.get`.
- `iam.serviceAccountUser` stays only on the VM's own service account (`vm-runner`, logging-write). Never run with `--allow-broad-vm-sa`. Root on the VM would otherwise become that account's access.
- The IAP binding is project-wide with the condition `destination.port == 22`. It reaches port 22 on any VM in the project. OS Login limits login to one VM, so this is low. Add a `destination.ip` or resource condition if IAP conditions allow it.
- Note that osAdminLogin makes the key holder root. A leaked key gives root from anywhere on the internet, because IAP does not check the caller's network.

**S2. Key lifecycle.**
Set a rotation interval (90 days) and delete old keys as `bootstrap.sh` already suggests. Add a Cloud Audit Logs alert on `importSshPublicKey` by `ci-deploy` outside GitHub run times. Record Workload Identity Federation (OIDC with an attribute condition on repo, `main` and environment) as the v2 replacement. It removes the long-lived key.

**S3. OS Login key window.**
Shorten the expiry from 10 minutes to 5 minutes. The login happens inside the 60 s budget plus skew. The delete context is independent, with a 10 s timeout. SIGKILL or a runner loss skips the delete, and the expiry is the backstop. Check the delete's fingerprint against the one in the import response, and run the delete once.

**S4. `client_email` and path hygiene.**
Validate `client_email` against `^[a-z][a-z0-9-]{4,28}[a-z0-9]@[a-z][-a-z0-9]{4,28}[a-z0-9]\.iam\.gserviceaccount\.com$` before use in `users/{email}`. Apply `url.PathEscape` to every dynamic segment, including the fingerprint from the response. Never follow any URL taken from a response body.

**S5. Host key parsing.**
- `strings.Fields(value)[0]` panics on an empty value. Check the length and treat it as unparsable.
- Require at least one parsed key.
- `HostKeyAlgorithms` must be exactly the algorithms of the pinned keys. Do not add the RSA SHA-1 algorithm.
- Ignore certificates in guest attributes.
- Add `TestStaleHostKeysAfterRebuild` (a mismatch exits 202, with no TOFU fallback and no flag).

**S6. Strengthen `TestEnvReads` and the hook guards.**
The text scan misses `os.Environ`, `syscall.Getenv`, `os.ExpandEnv`, `os.Expand`, and `//go:build` constraints in non-test files. Parse the code with `go/parser` instead. Also assert:
- `endpoints{...}` literals appear only inside `prodEndpoints`.
- `main` rejects non-`https`/`wss` endpoint URLs.
- The Dockerfile passes no `-tags`.
- The package imports no `os/exec`, `plugin` or `net/http/pprof`.
- There are no `os.Create`, `os.WriteFile` or `os.OpenFile` calls in non-test files.

The test-hook design itself is sound. The unexported struct fields set from `_test.go` cannot be reached from the environment, a flag or a file. The binary built after `go test` contains no test code.

**S7. Dependency vulnerability gate.**
The current Trivy gate fails only on CRITICAL findings with a fix. x/crypto/ssh and websocket bugs are usually HIGH. Gate the Go modules at HIGH, or add `govulncheck` at a pinned version in the `gobuild` stage. Consider `go mod vendor` with `-mod=vendor`, so dependency code is reviewable in the PR and the build needs no module network. Add the golang digest and the module versions to the README maintenance note.

**S8. Output as a CI command channel.**
Remote stdout goes unmodified into a public log. Lines starting with `::` (`::stop-commands::`, `::add-mask::`, `::error::`) are interpreted by the runner, which can hide or forge log content. Pick one fix:
- Neutralise a line-leading `::` from remote output when `GITHUB_ACTIONS=true`. This breaks "unmodified" and adds an env read, so update `TestEnvReads` if you do it.
- Or document that `setup.sh` prints only its own `vm-setup:` lines to the CI channel, which infra already does.

I recommend the documentation fix, and I list the residual under "Accepted".

**S9. Masking interplay, to put in the README.**
- `dilu-env` masks the four values as substrings anywhere. A VM name or zone appearing in remote output prints as `***`. Values under 4 characters are not masked.
- The SA email, `client_id` and `private_key_id` are not masked, and B3 scrubs them in the tool's own lines.
- Store `GCP_SA_KEY` on one line. A pretty-printed key is masked line by line, which mangles output.
- Keep `bootstrap.sh`'s `tr -d '\n'` instruction.
- With Loki shipping on, the tool's error lines go to Loki only, and the console shows the pointer line. Mention this so an owner knows where to look.

### Accepted risks (owner signs off; each has a compensating control)

1. **Key in the step's environment.** `GCP_SA_KEY` is visible through `/proc` to same-uid processes and the parent bashes. The control is B4, a one-line step, a scoped service account and rotation (S2).
2. **Root on the VM for whoever holds the key or the Bitwarden token.** This is infra's recorded trade-off. The controls are B1 and S1.
3. **Host key trust root is the VM's own guest attributes.** Anything on the VM that can reach the metadata server can write them. That matters only if the VM is already compromised. Google as the relay cannot MITM, because the pinned keys are checked and there is no TOFU path.
4. **An earlier step with `GITHUB_ENV` write access** can set `GODEBUG`, `GOTRACEBACK`, `LOCALDOMAIN` or `BWS_SERVER_URL`. The first two are read by the Go runtime before `main` and cannot be cleared from inside. That step could already repoint `bws` and take `BWS_ACCESS_TOKEN`. The only checkout action is SHA-pinned. Keep untrusted steps out of this job.
5. **`cloud-platform` token scope.** IAM limits `ci-deploy`. The token lives about an hour and only in memory, so there is no revoke call.
6. **Remote output and status are as trusted as the VM**, including forged tool-looking lines (S8, B5).
7. **No reconnect.** A drop mid-run exits 206 with unknown remote state. `setup.sh` is idempotent and takes a lock.

### How the plan answers the security review

| Item | Where | Decision |
|---|---|---|
| B1 | Owner tasks 1 to 4; step 10a `repo.sh` rules | Accepted. The rules guard a bad merge, not a malicious PR. |
| B2 | Contracts "One hardened client"; `TestSourceRules`, `TestRedirectNotFollowed`, `TestTokenURIIgnored`, `TestNoProxyUsed`, `TestCAFileMissingFailsClosed` | Accepted. The two text scans are replaced by the single `go/parser` test. |
| B3 | Contracts "Error, panic and log hygiene"; invariant 1; `TestPanicNoLeak`, `TestOAuthErrorBodyNoLeak`, `TestTruncatedKeyJSONNoLeak` | Accepted. |
| B4 | Contracts "Process hardening"; constitution Principle II clause; README | Accepted. |
| B5 | Contracts exit mapping; `TestExitStatus256`, `TestExitStatusHuge`, `TestDropMidRunIs206`; spec exit-code text; README | Accepted. |
| B6 | Step 1 item 1; Dockerfile `GOPROXY`; CI is the final proof | Accepted. With no local Go or Docker, the engineer queries `proxy.golang.org/.../@v/list` and the Docker Hub registry API with curl. |
| S1 | Step 10a `bootstrap.sh` | Accepted. |
| S2 | Owner tasks 5 and 6 | Accepted. WIF recorded as v2. |
| S3 | Orchestration; `TestImportExpiryFiveMinutes`, `TestDeleteSurvivesCancel` | Accepted: 5-minute expiry, independent 10 s delete, fingerprint from the import response, run once. |
| S4 | `config.go` email pattern; `url.PathEscape`; no response URL followed | Accepted. |
| S5 | Host-key row in Contracts; ed25519 only; `TestHostKeyEmptyValue`, `TestStaleHostKeysAfterRebuild` | Accepted. |
| S6 | `TestSourceRules` | Accepted. The check that `main` rejects non-https endpoints is a source-test assertion on `prodEndpoints`, because `main` only ever passes `prodEndpoints()`. |
| S7 | `govulncheck` at a pinned version in the `gotest` stage; Dependabot | Accepted. No vendoring in v1. Trivy stays at CRITICAL. |
| S8 | README (script prints only its own prefixed lines) | Documentation fix; the tool does not rewrite output. The residual stays under accepted risk 6. |
| S9 | README step 7b | Accepted. |

Accepted risks 1 to 7 above stand; the owner signs them off by merging.

## Open risks

1. Relay framing and close codes come from mirrors and third-party code; step 8b decides (unknowns 4 to 6).
2. IAM details for OS Login import and guest attributes, including the narrowed custom role, are unverified until 8b (unknowns 1 and 2).
3. No reconnect: a mid-run drop is exit 206 with unknown remote state.
4. The 1 h IAP idle limit and the 30 s keepalive are untested until 8b (unknown 7).
5. The Go stage adds things to keep current (golang digest, three modules, govulncheck). Dependabot (step 6) and the weekly Trivy run cover them; the owner merges and tags by hand, because a merge to `main` does not change what infra pins.
6. The infra change moves every infra job to a new dilu digest at once.
7. Version number is a proposal (`v0.1.0`).
8. Image size after the build is an estimate until CI reports it.
9. `govulncheck` reaches the vulnerability database at build time; an outage or a new advisory turns every image build red, including bash-only changes.
10. `go.sum` is generated by a throwaway CI workflow because no engineer machine has Go; a reviewer must read the `go.sum` additions.
11. Cancel-time cleanup under `dilu-env` is not verified; the 5-minute expiry is the only backstop.
12. A merge to infra `main` runs code with the key; the GitHub settings in the owner tasks are the only control, and the repo tests cannot enforce them.
