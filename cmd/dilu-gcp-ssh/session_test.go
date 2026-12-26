package main

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"errors"
	"io"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
)

func randomBytes(n int) []byte {
	b := make([]byte, n)
	if _, err := rand.Read(b); err != nil {
		panic(err)
	}
	return b
}

func TestStdinRoundTrip5MiB(t *testing.T) {
	e := newEnv(t)
	payload := randomBytes(5 << 20)
	e.setStdin(bytes.NewReader(payload))
	e.sshd.behavior = e.sshd.echoStdin()
	if code := e.run(); code != 0 {
		t.Fatalf("exit %d\n%s", code, e.errb.String())
	}
	if !bytes.Equal(e.sshd.receivedStdin(), payload) {
		t.Error("remote stdin differs from the local bytes")
	}
	if !bytes.Equal(e.out.Bytes(), payload) {
		t.Errorf("echoed stdout differs: %d bytes back, %d sent", len(e.out.Bytes()), len(payload))
	}
}

func TestStdinEmptyAndNul(t *testing.T) {
	for name, in := range map[string][]byte{"empty": nil, "nul bytes": {0, 0, 'a', 0, '\n', 0xff}} {
		t.Run(name, func(t *testing.T) {
			e := newEnv(t)
			e.setStdin(bytes.NewReader(in))
			e.sshd.behavior = e.sshd.echoStdin()
			if code := e.run(); code != 0 {
				t.Fatalf("exit %d", code)
			}
			if !bytes.Equal(e.out.Bytes(), in) {
				t.Errorf("got %q, want %q", e.out.Bytes(), in)
			}
		})
	}
}

func TestExitStatusPassThrough(t *testing.T) {
	for _, n := range []uint32{0, 1, 7, 64, 127, 199, 200, 203, 207, 255} {
		t.Run(strconv.Itoa(int(n)), func(t *testing.T) {
			e := newEnv(t)
			e.sshd.behavior = exitWith(n)
			if code := e.run(); code != int(n) {
				t.Fatalf("exit %d, want %d", code, n)
			}
			if len(e.errorLines()) != 0 {
				t.Errorf("a remote status is not a tool error: %q", e.errorLines())
			}
			wantLine := n != 0
			hasLine := strings.Contains(e.errb.String(), "dilu-gcp-ssh: remote exit "+strconv.Itoa(int(n)))
			if wantLine != hasLine {
				t.Errorf("remote exit line present=%v, want %v", hasLine, wantLine)
			}
		})
	}
}

func TestExitSignal(t *testing.T) {
	for sig, want := range map[string]int{"TERM": 143, "KILL": 137, "INT": 130} {
		t.Run(sig, func(t *testing.T) {
			e := newEnv(t)
			e.sshd.behavior = exitSignal(sig)
			if code := e.run(); code != want {
				t.Fatalf("exit %d, want %d", code, want)
			}
		})
	}
}

func TestExitMissing(t *testing.T) {
	e := newEnv(t)
	e.sshd.behavior = exitMissing()
	e.wantTool(e.run(), 205)
}

func TestExitStatus256(t *testing.T) {
	e := newEnv(t)
	e.sshd.behavior = exitWith(256)
	e.wantTool(e.run(), 205)
}

func TestExitStatusHuge(t *testing.T) {
	for _, n := range []uint32{257, 1 << 16, 0xFFFFFFFF} {
		t.Run(strconv.FormatUint(uint64(n), 10), func(t *testing.T) {
			e := newEnv(t)
			e.sshd.behavior = exitWith(n)
			e.wantTool(e.run(), 205)
		})
	}
}

func TestDropMidRunIs206(t *testing.T) {
	cases := map[string]execBehavior{
		"after output": func(s *sshdSession) {
			_, _ = io.WriteString(s.ch, "partial")
			s.raw.Close()
		},
		"no status ever": dropConnection(),
	}
	for name, b := range cases {
		t.Run(name, func(t *testing.T) {
			e := newEnv(t)
			e.sshd.behavior = b
			e.wantTool(e.run(), 206)
			if _, _, execs := e.sshd.snapshot(); execs != 1 {
				t.Errorf("%d exec requests: nothing may be retried after start", execs)
			}
			if len(e.g.deletes()) != 1 {
				t.Errorf("deletes %v, want one", e.g.deletes())
			}
		})
	}
}

func TestOutputStreamsStaySeparate(t *testing.T) {
	e := newEnv(t)
	e.sshd.behavior = writeBoth("to-stdout\x00\xff\n", "to-stderr", 0)
	if code := e.run(); code != 0 {
		t.Fatalf("exit %d", code)
	}
	if e.out.String() != "to-stdout\x00\xff\n" {
		t.Errorf("stdout %q", e.out.String())
	}
	if !strings.HasPrefix(e.errb.String(), "to-stderr") || strings.Contains(e.out.String(), "to-stderr") {
		t.Errorf("stderr %q", e.errb.String())
	}
}

func TestCommandArrivesUnchanged(t *testing.T) {
	for _, cmd := range []string{"echo hi", "printf 'a\nb'; echo \xff\xfe", "  spaced  ", "sudo timeout -k 10 840 bash -c \"$(cat)\""} {
		e := newEnv(t)
		e.a.cfg.command = cmd
		if code := e.run(); code != 0 {
			t.Fatalf("exit %d", code)
		}
		if _, cmds, _ := e.sshd.snapshot(); len(cmds) != 1 || cmds[0] != cmd {
			t.Errorf("remote got %q, want %q", cmds, cmd)
		}
	}
}

func TestOnlyExecIsRequested(t *testing.T) {
	e := newEnv(t)
	if code := e.run(); code != 0 {
		t.Fatalf("exit %d", code)
	}
	if got := e.sshd.sessionRequests(); len(got) != 0 {
		t.Errorf("session requests besides exec (no pty, env, agent, x11, shell): %v", got)
	}
}

func TestExecRejected(t *testing.T) {
	e := newEnv(t)
	e.sshd.rejectExec = true
	e.wantTool(e.run(), 204)
	if len(e.g.deletes()) != 1 {
		t.Errorf("deletes %v, want one", e.g.deletes())
	}
}

func unrelatedKey(t *testing.T) ssh.PublicKey {
	t.Helper()
	pub, _, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	k, err := ssh.NewPublicKey(pub)
	if err != nil {
		t.Fatal(err)
	}
	return k
}

func TestHostKeyMismatch(t *testing.T) {
	e := newEnv(t)
	e.g.hostKeys = []ssh.PublicKey{unrelatedKey(t)}
	e.wantTool(e.run(), 202)
	if _, _, execs := e.sshd.snapshot(); execs != 0 {
		t.Error("a command ran on an unpinned host")
	}
	if n := e.relay.handshakeCount(); n != 1 {
		t.Errorf("%d relay dials: a mismatch is final", n)
	}
	if len(e.g.deletes()) != 1 {
		t.Errorf("deletes %v, want one", e.g.deletes())
	}
}

// After a VM rebuild the guest-attribute list can name the old keys only. No fallback, no flag.
func TestStaleHostKeysAfterRebuild(t *testing.T) {
	e := newEnv(t)
	e.g.hostKeys = []ssh.PublicKey{unrelatedKey(t), unrelatedKey(t), unrelatedKey(t)}
	e.wantTool(e.run(), 202)
	if users, _, execs := e.sshd.snapshot(); execs != 0 || len(users) != 0 {
		t.Errorf("logged in %v and ran %d commands against an unpinned key", users, execs)
	}
}

func TestAnyPinnedKeyMatches(t *testing.T) {
	e := newEnv(t)
	e.g.hostKeys = []ssh.PublicKey{unrelatedKey(t), e.sshd.hostKey.PublicKey(), unrelatedKey(t)}
	if code := e.run(); code != 0 {
		t.Fatalf("exit %d\n%s", code, e.errb.String())
	}
}

func TestOfferedAlgorithms(t *testing.T) {
	e := newEnv(t)
	if code := e.run(); code != 0 {
		t.Fatalf("exit %d", code)
	}
	hdr := e.sshd.header()
	if !bytes.Contains(hdr, []byte("SSH-2.0-")) || !bytes.Contains(hdr, []byte("ssh-ed25519")) {
		t.Fatalf("client key exchange start not captured or lacks ssh-ed25519: %q", hdr)
	}
	for _, banned := range []string{"ssh-rsa", "rsa-sha2", "ecdsa-sha2", "ssh-dss", "-cert-v01"} {
		if bytes.Contains(hdr, []byte(banned)) {
			t.Errorf("client offered %s as a host key algorithm", banned)
		}
	}
}

func TestLoginUsesUsernameFromImportResponse(t *testing.T) {
	e := newEnv(t)
	if code := e.run(); code != 0 {
		t.Fatalf("exit %d", code)
	}
	if users, _, _ := e.sshd.snapshot(); len(users) != 1 || users[0] != canary.username {
		t.Errorf("logged in as %q, want the primary account from the import response", users)
	}
}

func TestAuthPropagationRetry(t *testing.T) {
	e := newEnv(t)
	e.sshd.refuse.Store(2)
	if code := e.run(); code != 0 {
		t.Fatalf("exit %d\n%s", code, e.errb.String())
	}
	if n := e.sshd.handshakeCount(); n != 3 {
		t.Errorf("%d SSH handshakes, want 3", n)
	}
	if e.g.tokenRequests < 3 {
		t.Errorf("%d token requests: each attempt takes a fresh token", e.g.tokenRequests)
	}
	if n := len(e.g.imports()); n != 1 {
		t.Errorf("%d imports: a retry must not import again", n)
	}
}

func TestAuthRefusedForBudget(t *testing.T) {
	e := newEnv(t)
	e.sshd.refuse.Store(1000)
	e.wantTool(e.run(), 204)
	if n := e.sshd.handshakeCount(); n < 2 {
		t.Errorf("%d attempts, want at least 2", n)
	}
	if total := sum(e.clk.slept()); total > 60*time.Second {
		t.Errorf("slept %v, over the 60s budget", total)
	}
	if len(e.g.deletes()) != 1 {
		t.Errorf("deletes %v, want one", e.g.deletes())
	}
}

func TestRemoteExitsEarlyWithStdinPending(t *testing.T) {
	t.Run("large unread stdin", func(t *testing.T) {
		e := newEnv(t)
		e.setStdin(bytes.NewReader(randomBytes(10 << 20)))
		e.sshd.behavior = exitWith(3)
		if code := e.run(); code != 3 {
			t.Fatalf("exit %d, want the remote's 3\n%s", code, e.errb.String())
		}
	})
	t.Run("stdin that never ends", func(t *testing.T) {
		e := newEnv(t)
		pr, pw := io.Pipe()
		t.Cleanup(func() { pw.Close() })
		e.setStdin(pr)
		e.sshd.behavior = exitWith(0)
		if code := e.run(); code != 0 {
			t.Fatalf("exit %d: the stdin copy must not be waited for\n%s", code, e.errb.String())
		}
	})
}

type failingReader struct {
	data []byte
	err  error
}

func (f *failingReader) Read(p []byte) (int, error) {
	if len(f.data) > 0 {
		n := copy(p, f.data)
		f.data = f.data[n:]
		return n, nil
	}
	return 0, f.err
}

// A stdin read error must not look like EOF: a truncated script would run and could exit 0.
func TestStdinReadError(t *testing.T) {
	e := newEnv(t)
	e.setStdin(&failingReader{data: []byte("before the error"), err: errors.New("disk on fire")})
	e.sshd.behavior = e.sshd.echoStdin()
	code := e.run()
	if code == 0 {
		t.Fatal("a stdin read error ended in exit 0")
	}
	e.wantTool(code, 206)
	if _, _, execs := e.sshd.snapshot(); execs != 1 {
		t.Errorf("%d exec requests, want 1", execs)
	}
	if len(e.g.deletes()) != 1 {
		t.Errorf("deletes %v, want one", e.g.deletes())
	}
}

// shortReplyWait lets a keepalive reply timeout of 15 s fire after 200 ms of real time: the injected
// sleep returns at once, which would close the connection before any request reaches the server.
func shortReplyWait(e *env) {
	e.a.sleep = func(ctx context.Context, _ time.Duration) error {
		select {
		case <-time.After(200 * time.Millisecond):
			return nil
		case <-ctx.Done():
			return ctx.Err()
		}
	}
}

// Three answered keepalives, each followed by a wait longer than the reply timeout: a client that
// ignored the replies would have closed the connection by then.
func TestKeepaliveAnswered(t *testing.T) {
	e := newEnv(t)
	shortReplyWait(e)
	started, release := make(chan struct{}), make(chan struct{})
	e.sshd.behavior = func(s *sshdSession) {
		close(started)
		<-release
		exitWith(0)(s)
	}
	done := make(chan int, 1)
	go func() { done <- e.run() }()
	<-started
	for n := int32(1); n <= 3; n++ {
		eventually(t, "a keepalive request", func() bool {
			e.tick.tryFire(30 * time.Second)
			return e.sshd.keepalivesSeen.Load() >= n
		})
		time.Sleep(400 * time.Millisecond)
	}
	close(release)
	if code := <-done; code != 0 {
		t.Errorf("exit %d, a quiet session with answered keepalives must survive", code)
	}
}

func TestKeepaliveTimeout(t *testing.T) {
	e := newEnv(t)
	shortReplyWait(e)
	e.sshd.muteKeepalive.Store(true)
	started := make(chan struct{})
	e.sshd.behavior = hang(started)
	done := make(chan int, 1)
	go func() { done <- e.run() }()
	<-started
	e.tick.fire(t, 30*time.Second)
	code := <-done
	e.wantTool(code, 206)
	if e.sshd.keepalivesSeen.Load() < 1 {
		t.Error("no keepalive reached the server")
	}
}

func TestSignalBeforeStart(t *testing.T) {
	e := newEnv(t)
	ctx, cancel := context.WithCancelCause(context.Background())
	defer cancel(nil)
	e.relay.script(relayStep{status: 503})
	e.a.sleep = func(context.Context, time.Duration) error {
		cancel(signalCause(syscall.SIGINT))
		return context.Canceled
	}
	if code := e.runCtx(ctx); code != 130 {
		t.Fatalf("exit %d, want 128+SIGINT\n%s", code, e.errb.String())
	}
	if _, _, execs := e.sshd.snapshot(); execs != 0 {
		t.Error("command ran after an interrupt before start")
	}
	if len(e.g.imports()) != 1 || len(e.g.deletes()) != 1 {
		t.Errorf("imports %d deletes %v, want 1 and 1", len(e.g.imports()), e.g.deletes())
	}
}

func TestSignalAfterStart(t *testing.T) {
	e := newEnv(t)
	ctx, cancel := context.WithCancelCause(context.Background())
	defer cancel(nil)
	started := make(chan struct{})
	e.sshd.behavior = hang(started)
	done := make(chan int, 1)
	go func() { done <- e.runCtx(ctx) }()
	<-started
	cancel(signalCause(syscall.SIGTERM))
	code := <-done
	e.wantTool(code, 206)
	eventually(t, "key deleted", func() bool { return len(e.g.deletes()) == 1 })
}

// A relay that goes silent after the SSH handshake must not hang the tool: opening the session and the
// exec request are bounded.
func TestSessionSetupTimeout(t *testing.T) {
	// A silent exec request may have run the command, so it is 206; an unopened channel is 204.
	want := map[string]int{"channel open never answered": 204, "exec never answered": 206}
	for name, set := range map[string]func(*fakeSSHD){
		"channel open never answered": func(s *fakeSSHD) { s.hangOpen = true },
		"exec never answered":         func(s *fakeSSHD) { s.hangExec = true },
	} {
		t.Run(name, func(t *testing.T) {
			e := newEnv(t)
			e.a.sessionSetup = 200 * time.Millisecond
			set(e.sshd)
			begin := time.Now()
			e.wantTool(e.run(), want[name])
			if d := time.Since(begin); d > 10*time.Second {
				t.Errorf("took %v, the bound is 200 ms", d)
			}
			if n := len(e.g.deletes()); n != 1 {
				t.Errorf("deletes %v, want one", e.g.deletes())
			}
		})
	}
}

// A cancel while the session is being opened exits at once (128+N: the command never started) and
// still deletes the key.
func TestSignalDuringSessionSetup(t *testing.T) {
	e := newEnv(t)
	e.sshd.hangOpen = true
	ctx, cancel := context.WithCancelCause(context.Background())
	defer cancel(nil)
	done := make(chan int, 1)
	begin := time.Now()
	go func() { done <- e.runCtx(ctx) }()
	eventually(t, "channel open request", func() bool { return e.sshd.openSeen.Load() >= 1 })
	cancel(signalCause(syscall.SIGTERM))
	if code := <-done; code != 143 {
		t.Fatalf("exit %d, want 143\n%s", code, e.errb.String())
	}
	if d := time.Since(begin); d > 10*time.Second {
		t.Errorf("took %v: the cancel must not wait for the 15 s bound", d)
	}
	eventually(t, "key deleted", func() bool { return len(e.g.deletes()) == 1 })
}
