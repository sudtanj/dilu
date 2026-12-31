package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"errors"
	"io"
	"strconv"
	"strings"
	"testing"
	"time"
)

func randomBytes(n int) []byte {
	b := make([]byte, n)
	_, _ = rand.Read(b)
	return b
}

// AC 2: the consumer pipes a script into `bash -s`.
func TestStdinReachesRemoteCommand(t *testing.T) {
	script := []byte(strings.Repeat("echo 'health check line' # é\x00\n", 300))
	for name, in := range map[string][]byte{
		"empty":     nil,
		"nul bytes": {0, 0, 'a', 0, '\n', 0xff},
		"script":    script,
		"5 MiB":     randomBytes(5 << 20),
	} {
		t.Run(name, func(t *testing.T) {
			e := newEnv(t)
			e.a.cfg.command = "bash -s"
			e.setStdin(bytes.NewReader(in))
			e.sshd.behavior = e.sshd.echoStdin(0)
			// The server answers only after EOF, so exit 0 proves EOF arrived.
			if code := e.run(); code != 0 {
				t.Fatalf("exit %d\n%s", code, e.errb.String())
			}
			if !bytes.Equal(e.sshd.receivedStdin(), in) {
				t.Errorf("remote stdin differs: %d bytes received, %d sent", len(e.sshd.receivedStdin()), len(in))
			}
			if !bytes.Equal(e.out.Bytes(), in) {
				t.Errorf("echoed stdout differs: %d bytes back, %d sent", len(e.out.Bytes()), len(in))
			}
		})
	}
}

// AC 2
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

// AC 9, AC 10: a read error must not look like EOF, and its text is not printed.
func TestStdinReadError(t *testing.T) {
	e := newEnv(t)
	e.setStdin(&failingReader{data: []byte("before the error"), err: errors.New("read-error-marker")})
	e.sshd.behavior = e.sshd.echoStdin(0)
	e.wantTool(e.run(), 206)
	if strings.Contains(e.errb.String(), "read-error-marker") {
		t.Errorf("Go error string printed: %s", e.errb.String())
	}
	if n := len(e.sshd.execs()); n != 1 {
		t.Errorf("%d exec requests, want 1", n)
	}
}

// AC 1
func TestExitStatusPassThrough(t *testing.T) {
	for _, n := range []uint32{0, 1, 7, 64, 127, 199} {
		t.Run(strconv.Itoa(int(n)), func(t *testing.T) {
			e := newEnv(t)
			e.sshd.behavior = exitWith(n)
			if code := e.run(); code != int(n) {
				t.Fatalf("exit %d, want %d", code, n)
			}
			var want []string
			if n != 0 {
				want = []string{"dilu-ssh: remote exit " + strconv.Itoa(int(n))}
			}
			if got := e.toolLines(); strings.Join(got, "\n") != strings.Join(want, "\n") {
				t.Errorf("tool lines %q, want %q", got, want)
			}
		})
	}
}

// AC 1, AC 9
func TestRemoteHighStatusIs205(t *testing.T) {
	for _, n := range []uint32{200, 207, 255} {
		t.Run(strconv.Itoa(int(n)), func(t *testing.T) {
			e := newEnv(t)
			e.sshd.behavior = exitWith(n)
			e.wantTool(e.run(), 205)
			lines := e.toolLines()
			if len(lines) != 2 || lines[0] != "dilu-ssh: remote exit "+strconv.Itoa(int(n)) {
				t.Errorf("tool lines %q, want the remote exit line, then the error", lines)
			}
		})
	}
}

// AC 9
func TestStatusOutOfRangeOrMissing(t *testing.T) {
	for name, b := range map[string]execBehavior{
		"256":       exitWith(256),
		"65536":     exitWith(1 << 16),
		"all ones":  exitWith(0xFFFFFFFF),
		"no status": exitMissing(),
	} {
		t.Run(name, func(t *testing.T) {
			e := newEnv(t)
			e.sshd.behavior = b
			e.wantTool(e.run(), 205)
		})
	}
}

// AC 10: a signal exit maps to 128+N as in dilu-gcp-ssh, and the server's message is not printed.
func TestExitSignal(t *testing.T) {
	for sig, want := range map[string]int{"TERM": 143, "KILL": 137} {
		e := newEnv(t)
		e.sshd.behavior = exitSignal(sig, "exit-message-marker")
		if code := e.run(); code != want {
			t.Errorf("%s: exit %d, want %d", sig, code, want)
		}
		if strings.Contains(e.errb.String(), "exit-message-marker") {
			t.Errorf("%s: exit message printed: %s", sig, e.errb.String())
		}
	}
}

// AC 9
func TestDropMidRunIs206(t *testing.T) {
	for name, b := range map[string]execBehavior{
		"after output": func(s *sshdSession) {
			_, _ = io.WriteString(s.ch, "partial")
			s.raw.Close()
		},
		"no status ever": dropConnection(),
	} {
		t.Run(name, func(t *testing.T) {
			e := newEnv(t)
			e.sshd.behavior = b
			e.wantTool(e.run(), 206)
			if n := len(e.sshd.execs()); n != 1 {
				t.Errorf("%d exec requests: nothing may be retried after start", n)
			}
		})
	}
}

// failingWriter accepts room bytes and then fails.
type failingWriter struct{ room int }

func (w *failingWriter) Write(p []byte) (int, error) {
	n := min(len(p), w.room)
	w.room -= n
	if n < len(p) {
		return n, errors.New("write-error-marker")
	}
	return n, nil
}

// AC 9: a failed local write ends the run as lost instead of leaving the remote blocked on the window.
func TestOutputWriteErrorIs206(t *testing.T) {
	// Far more than the 2 MiB channel window.
	const flood = 8 << 20
	floodOut := func(s *sshdSession) {
		_, _ = s.ch.Write(make([]byte, flood))
		exitWith(0)(s)
	}
	floodErr := func(s *sshdSession) {
		_, _ = s.ch.Stderr().Write(make([]byte, flood))
		exitWith(0)(s)
	}
	for name, c := range map[string]struct {
		behavior execBehavior
		stderr   bool // break stderr, which also loses the tool's line
		room     int
	}{
		"large stdout": {behavior: floodOut, room: 100},
		"small stdout": {behavior: writeBoth("hello\n", "", 0)},
		"large stderr": {behavior: floodErr, stderr: true, room: 100},
	} {
		t.Run(name, func(t *testing.T) {
			e := newEnv(t)
			e.sshd.behavior = c.behavior
			if c.stderr {
				e.a.stderr = &failingWriter{room: c.room}
			} else {
				e.a.stdout = &failingWriter{room: c.room}
			}
			done := make(chan int, 1)
			go func() { done <- e.run() }()
			var code int
			select {
			case code = <-done:
			case <-time.After(30 * time.Second):
				t.Fatal("the run hangs after a failed write")
			}
			if c.stderr {
				if code != 206 {
					t.Fatalf("exit %d, want 206", code)
				}
				return
			}
			e.wantTool(code, 206)
			want := "dilu-ssh: error[lost]: writing output failed; the connection was closed, remote state unknown"
			if got := e.toolLines(); len(got) != 1 || got[0] != want {
				t.Errorf("tool lines %q", got)
			}
		})
	}
}

// AC 2
func TestOutputStreamsStaySeparate(t *testing.T) {
	e := newEnv(t)
	e.sshd.behavior = writeBoth("to-stdout\x00\xff\n::warning::x\n", "to-stderr", 3)
	if code := e.run(); code != 3 {
		t.Fatalf("exit %d", code)
	}
	if e.out.String() != "to-stdout\x00\xff\n::warning::x\n" {
		t.Errorf("stdout %q", e.out.String())
	}
	// The tool's own line starts on a fresh line although the remote's stderr did not end in one.
	if e.errb.String() != "to-stderr\ndilu-ssh: remote exit 3\n" {
		t.Errorf("stderr %q", e.errb.String())
	}
}

// AC 1
func TestCommandArrivesUnchanged(t *testing.T) {
	for _, cmd := range []string{"echo hi", "printf 'a\nb'; echo \xff\xfe", "  spaced  ", `bash -c "$(cat)"`} {
		e := newEnv(t)
		e.a.cfg.command = cmd
		if code := e.run(); code != 0 {
			t.Fatalf("exit %d", code)
		}
		if got := e.sshd.execs(); len(got) != 1 || got[0] != cmd {
			t.Errorf("remote got %q, want %q once", got, cmd)
		}
	}
}

// AC 1
func TestOnlyExecIsRequested(t *testing.T) {
	e := newEnv(t)
	if code := e.run(); code != 0 {
		t.Fatalf("exit %d", code)
	}
	if got := e.sshd.sessionRequests(); len(got) != 0 {
		t.Errorf("session requests besides exec (no pty, env, agent, x11, shell): %v", got)
	}
}

// AC 9
func TestExecRejected(t *testing.T) {
	e := newEnv(t)
	e.sshd.rejectExec = true
	e.wantTool(e.run(), 204)
}

// AC 11: a silent exec request may have run the command, so it is 206; an unopened channel is 204.
func TestSessionSetupTimeout(t *testing.T) {
	for _, c := range []struct {
		name           string
		open, exec     bool
		want, attempts int
	}{
		{"channel open never answered", true, false, 204, 1},
		{"exec never answered", false, true, 206, 1},
	} {
		t.Run(c.name, func(t *testing.T) {
			e := newEnv(t)
			e.a.sessionSetup = 200 * time.Millisecond
			e.sshd.hangOpen, e.sshd.hangExec = c.open, c.exec
			begin := time.Now()
			e.wantTool(e.run(), c.want)
			if d := time.Since(begin); d > 10*time.Second {
				t.Errorf("took %v, the bound is 200 ms", d)
			}
			if n := len(e.dial.dials()); n != c.attempts {
				t.Errorf("%d dials, want %d", n, c.attempts)
			}
		})
	}
}

// AC 11: three answered keepalives, each followed by a wait longer than the reply limit.
func TestKeepaliveAnswered(t *testing.T) {
	e := newEnv(t)
	e.a.sleep = sleepFor(200 * time.Millisecond)
	release := make(chan struct{})
	e.sshd.behavior = func(s *sshdSession) {
		<-release
		exitWith(0)(s)
	}
	done := make(chan int, 1)
	go func() { done <- e.run() }()
	for n := int32(1); n <= 3; n++ {
		e.tick.fire(t, 30*time.Second)
		eventually(t, "keepalive "+strconv.Itoa(int(n)), func() bool { return e.sshd.keepalives.Load() >= n })
		time.Sleep(300 * time.Millisecond)
	}
	close(release)
	if code := <-done; code != 0 {
		t.Fatalf("exit %d\n%s", code, e.errb.String())
	}
}

// AC 11
func TestKeepaliveTimeout(t *testing.T) {
	e := newEnv(t)
	e.a.sleep = sleepFor(200 * time.Millisecond)
	e.sshd.muteKeepalive.Store(true)
	started := make(chan struct{})
	e.sshd.behavior = hang(started)
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	done := make(chan int, 1)
	go func() { done <- e.runCtx(ctx) }()
	<-started
	e.tick.fire(t, 30*time.Second)
	e.wantTool(<-done, 206)
}

type panicReader struct{}

func (panicReader) Read([]byte) (int, error) { panic("panic-value-marker " + testPassword) }

// AC 9, AC 10: a panic in either goroutine exits 207 and its value is never printed.
func TestPanicExit207(t *testing.T) {
	for name, set := range map[string]func(*env){
		"in the dial": func(e *env) { e.dial.boom = "panic-value-marker " + testPassword },
		"in the stdin goroutine": func(e *env) {
			e.setStdin(panicReader{})
			e.sshd.behavior = e.sshd.echoStdin(0)
		},
	} {
		t.Run(name, func(t *testing.T) {
			e := newEnv(t)
			set(e)
			e.wantTool(e.run(), 207)
			if strings.Contains(e.errb.String(), "panic-value-marker") {
				t.Errorf("panic value printed: %s", e.errb.String())
			}
		})
	}
}
