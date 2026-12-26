# dilu-gcp-ssh tests (written test-first)

Nothing here compiles until the engineer builds the code. AC = spec acceptance criterion, INV = plan invariant, Step = plan step that makes the test pass. Run only in CI (`docker build`, `gotest` stage).

| Test | Covers | Step |
|---|---|---|
| `TestConfigErrors`, `TestConfigValid`, `TestConfigCommandBytesPassThrough`, `TestConfigFlagErrors`, `TestConfigNamesFirstProblem`, `TestConfigReadsOnlyFourVariables` | AC4 | 1 |
| `TestKeyTypeRejected` | AC5 | 1 |
| `TestExitCodeConstants` | exit codes 200-207 | 1 |
| `TestCAFileMissingFailsClosed`, `TestClientConfiguration`, `TestOnlyBundleRootsTrusted` | AC17 | 1 |
| `TestRedirectNotFollowed`, `TestNoProxyUsed` | AC17 | 1 |
| `TestRetryTransientThenOK`, `TestRetryPermanentIsNotRetried`, `TestRetryBudgetIsSixtySeconds`, `TestSecondAttemptFits`, `TestRetryStopsOnCancel`, `TestRetryNeverRunsAfterBudget` | AC10 | 1 |
| `TestSourceRules`, `TestSourceHasProdEndpoints`, `TestDockerfileHasNoBuildTags` | AC17, AC15 | 1 (Dockerfile stages), 5 |
| `TestTokenFailure`, `TestImport403NoRetry`, `TestImport3xxIsAuthError`, `TestTransient503ThenOK`, `TestTransientForeverFailsWithinBudget` | AC6 | 2 (run via `execute`: 5) |
| `TestHostKeysUnusable`, `TestHostKeyEmptyValue`, `TestHostKeyNonEd25519Skipped`, `TestHostKeyValueMayHaveTrailingFields` | AC7 | 2 |
| `TestImportExpiryFiveMinutes`, `TestImportMatchByKeyBlob`, `TestImportResponseWithoutOurKey`, `TestOSLoginNoPrimaryAccount` | AC1, AC11 | 2 |
| `TestTokenURIIgnored`, `TestOAuthErrorBodyNoLeak`, `TestGoogleRequestsCarryBearerToken` | AC17, AC12 | 2 |
| `TestGoogleMessageSanitised`, `TestErrorLineNamesStatus`, `TestRemoteExitLine`, `TestToolLineStartsOnFreshLine` | spec "Never printed", exit-code text | 1, 5 |
| `TestRelayRequestShape`, `TestEveryDialAsksForAFreshToken` | AC1 | 3 |
| `TestRelayCloseCodes`, `TestRelayProtocolErrors`, `TestRelay4004Refresh`, `TestUnknownTagIgnored` | AC8 | 3 |
| `TestRelayAcceptsLargeData`, `TestFrameLimitsAndAcks`, `TestAckAfterIdle` | AC2, INV7 | 3 |
| `TestRelayDropAfterStart`, `TestSessionIDNeverPrinted` | AC3 | 3, 4 |
| `TestStdinRoundTrip5MiB`, `TestStdinEmptyAndNul`, `TestPropertyStdinRoundTrip` | AC2, INV5 | 4 |
| `TestExitStatusPassThrough`, `TestExitSignal`, `TestExitMissing`, `TestExitStatus256`, `TestExitStatusHuge`, `TestDropMidRunIs206` | AC3 | 4 |
| `TestOutputStreamsStaySeparate`, `TestCommandArrivesUnchanged`, `TestOnlyExecIsRequested`, `TestExecRejected` | AC1 | 4 |
| `TestHostKeyMismatch`, `TestStaleHostKeysAfterRebuild`, `TestAnyPinnedKeyMatches`, `TestOfferedAlgorithms`, `TestPropertyRandomHostKeysNeverPass` | AC7, INV6 | 4 |
| `TestLoginUsesUsernameFromImportResponse`, `TestAuthPropagationRetry`, `TestAuthRefusedForBudget` | AC9, AC1 | 4, 5 |
| `TestRemoteExitsEarlyWithStdinPending`, `TestStdinReadError` | edge cases (a read error is 206, never a clean exit) | 4 |
| `TestSessionSetupTimeout`, `TestSignalDuringSessionSetup` | a silent relay after the handshake is bounded; a cancel in that window | 4 |
| `TestGoroutinePanicExit207`, `TestLaterTokensScrubbed` | goroutine panics give 207 with the delete; every token is scrubbed | 5 |
| `TestKeepaliveAnswered`, `TestKeepaliveTimeout` | AC3 (206), keepalive | 4 |
| `TestSignalBeforeStart`, `TestSignalAfterStart` | exit-code rules for interrupts | 5 |
| `TestHappyPath`, `TestRunsAreIndependent` | AC1 | 5 |
| `TestDeleteAfterFailure`, `TestNoDeleteBeforeImport`, `TestDeleteFailureIsWarning`, `TestDeleteSurvivesCancel` | AC11, INV4 | 5 |
| `TestNoSecretInOutput`, `TestTruncatedKeyJSONNoLeak`, `TestPanicNoLeak`, `TestPanicExit207`, `TestInternalError` | AC12, INV1 | 5 |
| `TestNoFilesWritten` | AC13 | 5 |
| `TestPropertyFaultMatrix` | INV1, 2, 3, 4, 6, 8 | 5 |
| `tests/run.sh`: `gcp-ssh usage`, `gcp-ssh names variable`, `gcp-ssh under dilu-env` | AC14 | 7a (needs the step 1 binary) |

Not covered by a Go test here: AC15 (Dockerfile RUNs, `make check-size`), AC16 (release smoke job), the hardening syscalls (`RLIMIT_CORE`, `PR_SET_DUMPABLE`) and the 207 for a failed hardening call. `TestCAFileMissingFailsClosed` tests `newHTTPClients`, not the 207 exit.

## Interfaces assumed (the plan leaves them open)

The engineer may change a name; then fix the test in the same commit.

- `app` fields as listed in step 1: `ep`, `cfg`, `api`, `ws`, `now`, `sleep`, `newTicker`, `stdin`, `stdout`, `stderr`, `dialIAP`. `newTicker` is `func(time.Duration) (<-chan time.Time, func())`. `sleep` is `func(context.Context, time.Duration) error`. `cfg` is a value `config`, not reloaded by `execute`.
- `execute(ctx, a) int` recovers panics itself (the plan puts `recover` in `main`).
- `classUsage`, `classAuth`, `classTunnel` constants of type `class`; `toolErr` has `class`, `msg`, `transient`.
- `retry(ctx, a, func(context.Context) error) error` measures its 60 s budget with `a.now` and sleeps with `a.sleep`. A transient `*toolErr` is retried.
- The 15 s keepalive reply timeout waits through `a.sleep`. The 2 s idle ACK and 30 s keepalive tickers come from `a.newTicker(2*time.Second)` and `a.newTicker(30*time.Second)`.
- A signal reaches `execute` as `context.WithCancelCause` whose cause is a `signalCause` (an error type wrapping the `syscall.Signal`, because `syscall.Signal` is not an `error`; SIGINT gives 130).
- Tests import `github.com/coder/websocket` and `golang.org/x/crypto/ssh`, which step 1 adds to `go.mod`.
- No `gofmt` was available while writing: run `gofmt -w` once before the first push.
