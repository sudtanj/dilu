package main

import (
	"bytes"
	"context"
	"errors"
	"io"
	"net"
	"os"
	"os/exec"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
	"time"
)

// TestMain lets a test start this test binary as dilu-ssh itself, so main() runs with a real argv,
// environment, pipes and signals.
func TestMain(m *testing.M) {
	if os.Getenv("DILU_SSH_TEST_MAIN") == "1" {
		main()
		os.Exit(99)
	}
	os.Exit(m.Run())
}

type process struct {
	cmd    *exec.Cmd
	stdout *syncBuf
	stderr *syncBuf
}

// start launches dilu-ssh with exactly env, nothing inherited.
func start(t *testing.T, env []string, stdin io.Reader, args ...string) *process {
	t.Helper()
	return startTo(t, nil, env, stdin, args...)
}

// startTo is start with stdout going to w, or to p.stdout when w is nil.
func startTo(t *testing.T, w *os.File, env []string, stdin io.Reader, args ...string) *process {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	t.Cleanup(cancel)
	p := &process{cmd: exec.CommandContext(ctx, os.Args[0], args...), stdout: &syncBuf{}, stderr: &syncBuf{}}
	p.cmd.Env = append([]string{"DILU_SSH_TEST_MAIN=1"}, env...)
	p.cmd.Stdin, p.cmd.Stdout, p.cmd.Stderr = stdin, p.stdout, p.stderr
	if w != nil {
		p.cmd.Stdout = w
	}
	p.cmd.WaitDelay = time.Second
	if err := p.cmd.Start(); err != nil {
		t.Fatal(err)
	}
	return p
}

func (p *process) wait(t *testing.T) int {
	t.Helper()
	err := p.cmd.Wait()
	var exit *exec.ExitError
	switch {
	case err == nil:
		return 0
	case errors.As(err, &exit):
		return exit.ExitCode()
	}
	t.Fatal(err)
	return -1
}

// stepEnv is what the spec's workflow step hands dilu-ssh: the two DILU_SSH_ variables and, in proxy
// mode (proxy non-empty), every variable dilu-env exports for the tailnet.
func stepEnv(pin, proxy string) []string {
	env := []string{"DILU_SSH_PASSWORD=" + testPassword, "DILU_SSH_HOST_KEY=" + pin, "HOST_SSH_PASSWORD=" + testPassword}
	if proxy == "" {
		return env
	}
	socks, web := "socks5://"+proxy, "http://"+proxy
	return append(env,
		"ALL_PROXY="+socks, "all_proxy="+socks,
		"HTTP_PROXY="+web, "http_proxy="+web, "HTTPS_PROXY="+web, "https_proxy="+web,
		"NO_PROXY=localhost,127.0.0.1,::1", "no_proxy=localhost,127.0.0.1,::1")
}

func stepArgs(t *testing.T, addr string) []string {
	t.Helper()
	host, port, err := net.SplitHostPort(addr)
	if err != nil {
		t.Fatal(err)
	}
	return []string{"--host", host, "--port", port, "--user", testUser, "--command", "bash -s"}
}

// pinFor also starts s: call it after the fields are set.
func pinFor(s *fakeSSHD) string {
	s.start()
	return pinLine(s.hostKey.PublicKey())
}

// AC 1, 2, 4, 7: the health script of the spec, through both network modes.
func TestBinaryRunsScript(t *testing.T) {
	for _, mode := range []string{"proxy", "tun"} {
		t.Run(mode, func(t *testing.T) {
			sshd := newFakeSSHD(t, "ed25519")
			sshd.behavior = func(s *sshdSession) {
				_, _ = io.Copy(io.MultiWriter(recorder{sshd}, s.ch), s.ch)
				writeBoth("", "from-stderr\n", 42)(s)
			}
			socks := newFakeSOCKS(t)
			proxy := ""
			if mode == "proxy" {
				proxy = socks.addr()
			}
			script := "main() { uptime; }; main\n"
			p := start(t, stepEnv(pinFor(sshd), proxy), strings.NewReader(script), stepArgs(t, sshd.addr())...)
			if code := p.wait(t); code != 42 {
				t.Fatalf("exit %d\n%s", code, p.stderr.String())
			}
			if p.stdout.String() != script || string(sshd.receivedStdin()) != script {
				t.Errorf("stdout %q, server stdin %q", p.stdout.String(), sshd.receivedStdin())
			}
			if p.stderr.String() != "from-stderr\ndilu-ssh: remote exit 42\n" {
				t.Errorf("stderr %q", p.stderr.String())
			}
			if got := sshd.attempts(); len(got) != 1 || got[0] != testPassword {
				t.Errorf("server received passwords %q", got)
			}
			if got := sshd.execs(); len(got) != 1 || got[0] != "bash -s" {
				t.Errorf("server ran %q", got)
			}
			if want := map[string]int{"proxy": 1, "tun": 0}[mode]; len(socks.requested()) != want {
				t.Errorf("%d proxy requests, want %d", len(socks.requested()), want)
			}
		})
	}
}

// AC 3, 5, 7: exit 200 with nothing sent to the network.
func TestBinaryRejectsBeforeNetwork(t *testing.T) {
	sshd := newFakeSSHD(t, "ed25519")
	socks := newFakeSOCKS(t)
	good := stepEnv(pinFor(sshd), socks.addr())
	args := stepArgs(t, sshd.addr())
	// with appends entries, which win over earlier ones of the same name.
	with := func(extra ...string) []string { return append(append([]string(nil), good...), extra...) }
	cases := []struct {
		name, want string
		env, args  []string
	}{
		{"no arguments", "--host", good, nil},
		{"password flag", "", good, append(append([]string(nil), args...), "--password", "argv-marker")},
		{"empty port", "--port", good, append(append([]string(nil), args[:2]...), append([]string{"--port", ""}, args[4:]...)...)},
		{"no password", "DILU_SSH_PASSWORD", with("DILU_SSH_PASSWORD="), args},
		{"no pin", "DILU_SSH_HOST_KEY", with("DILU_SSH_HOST_KEY="), args},
		{"two-line pin", "DILU_SSH_HOST_KEY", with("DILU_SSH_HOST_KEY=bad\n" + pinFor(sshd)), args},
		{"the job's own HTTP ALL_PROXY", "ALL_PROXY", with("ALL_PROXY=http://proxy.invalid:3128"), args},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			p := start(t, c.env, nil, c.args...)
			code := p.wait(t)
			out := p.stdout.String() + p.stderr.String()
			if code != 200 || !strings.HasPrefix(out, "dilu-ssh: error[usage]: ") || strings.Count(out, "\n") != 1 {
				t.Fatalf("exit %d, output %q", code, out)
			}
			if !strings.Contains(out, c.want) {
				t.Errorf("%q does not name %s", out, c.want)
			}
			for _, v := range []string{testPassword, testUser, "argv-marker", "proxy.invalid", sshd.addr()} {
				if strings.Contains(out, v) {
					t.Errorf("output holds %q: %q", v, out)
				}
			}
		})
	}
	if n, m := socks.conns.Load(), sshd.handshakeCount(); n != 0 || m != 0 {
		t.Errorf("%d proxy connections and %d SSH handshakes, want none", n, m)
	}
}

// AC 13 through the real binary and the real interface lookup.
func TestBinaryNoPinWithoutTailscale0(t *testing.T) {
	if _, err := net.InterfaceByName("tailscale0"); err == nil {
		t.Skip("this machine has a tailscale0")
	}
	env := []string{"DILU_SSH_PASSWORD=" + testPassword}
	p := start(t, env, nil, "--host", "100.64.0.1", "--user", testUser, "--command", "bash -s")
	want := "dilu-ssh: error[usage]: " + noPinRefused + "\n"
	if code := p.wait(t); code != 200 || p.stdout.String()+p.stderr.String() != want {
		t.Errorf("exit %d, stderr %q", code, p.stderr.String())
	}
}

// AC 6 through the real binary.
func TestBinaryWrongHostKey(t *testing.T) {
	sshd := newFakeSSHD(t, "ed25519")
	sshd.start()
	pin := pinLine(newSigner(t, "ed25519").PublicKey())
	p := start(t, stepEnv(pin, newFakeSOCKS(t).addr()), nil, stepArgs(t, sshd.addr())...)
	if code := p.wait(t); code != 202 || len(sshd.attempts()) != 0 {
		t.Errorf("exit %d, %d password attempts\n%s", code, len(sshd.attempts()), p.stderr.String())
	}
}

// AC 9: main's own signal handling.
func TestBinarySignals(t *testing.T) {
	for _, c := range []struct {
		sig  syscall.Signal
		want int
	}{{syscall.SIGTERM, 143}, {syscall.SIGINT, 130}} {
		t.Run("before start "+c.sig.String(), func(t *testing.T) {
			sshd := newFakeSSHD(t, "ed25519")
			silent := newSilentServer(t)
			p := start(t, stepEnv(pinFor(sshd), ""), nil, stepArgs(t, silent.ln.Addr().String())...)
			eventually(t, "connection", func() bool { return silent.accepted.Load() > 0 })
			_ = p.cmd.Process.Signal(c.sig)
			if code := p.wait(t); code != c.want || p.stderr.String() != "dilu-ssh: interrupted\n" {
				t.Errorf("exit %d, stderr %q", code, p.stderr.String())
			}
		})
	}
	t.Run("after start", func(t *testing.T) {
		sshd := newFakeSSHD(t, "ed25519")
		started := make(chan struct{})
		sshd.behavior = hang(started)
		p := start(t, stepEnv(pinFor(sshd), ""), bytes.NewReader(nil), stepArgs(t, sshd.addr())...)
		select {
		case <-started:
		case <-time.After(10 * time.Second):
			t.Fatalf("the command did not start: %s", p.stderr.String())
		}
		_ = p.cmd.Process.Signal(syscall.SIGTERM)
		if code := p.wait(t); code != 206 || !strings.HasPrefix(p.stderr.String(), "dilu-ssh: error[lost]: ") {
			t.Errorf("exit %d, stderr %q", code, p.stderr.String())
		}
	})
}

// A reader that went away, as in `dilu-ssh ... | head -1`, is a lost run and not death by SIGPIPE.
func TestBinaryClosedStdoutIs206(t *testing.T) {
	sshd := newFakeSSHD(t, "ed25519")
	sshd.behavior = writeBoth("hello\n", "", 0)
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer w.Close()
	r.Close()
	p := startTo(t, w, stepEnv(pinFor(sshd), ""), nil, stepArgs(t, sshd.addr())...)
	code := p.wait(t)
	if code != 206 || !strings.HasPrefix(p.stderr.String(), "dilu-ssh: error[lost]: writing output failed") {
		t.Errorf("exit %d, stderr %q", code, p.stderr.String())
	}
}

// A stdout that is never read blocks the run after the first signal; the second one ends it.
func TestBinarySecondSignalForcesExit(t *testing.T) {
	sshd := newFakeSSHD(t, "ed25519")
	var sent atomic.Int64
	dropped := make(chan struct{})
	sshd.behavior = func(s *sshdSession) {
		defer close(dropped)
		chunk := make([]byte, 32<<10)
		for {
			n, err := s.ch.Write(chunk)
			sent.Add(int64(n))
			if err != nil {
				return
			}
		}
	}
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer r.Close()
	defer w.Close()
	p := startTo(t, w, stepEnv(pinFor(sshd), ""), nil, stepArgs(t, sshd.addr())...)
	// One byte shows the output copy is running; 1 MiB is far more than the pipe holds.
	_ = r.SetReadDeadline(time.Now().Add(10 * time.Second))
	if _, err := r.Read(make([]byte, 1)); err != nil {
		t.Fatal(err)
	}
	eventually(t, "output sent", func() bool { return sent.Load() >= 1<<20 })
	_ = p.cmd.Process.Signal(syscall.SIGINT)
	select {
	case <-dropped:
	case <-time.After(10 * time.Second):
		t.Fatal("the first signal did not close the connection")
	}
	_ = p.cmd.Process.Signal(syscall.SIGTERM)
	if code := p.wait(t); code != 143 {
		t.Errorf("exit %d, stderr %q", code, p.stderr.String())
	}
}

// AC 9
func TestExitCodeConstants(t *testing.T) {
	for i, c := range []struct {
		class class
		code  int
	}{
		{classUsage, exitUsage},
		{classAuth, exitAuth},
		{classHostKey, exitHostKey},
		{classTunnel, exitTunnel},
		{classSSH, exitSSH},
		{classStatus, exitStatus},
		{classLost, exitLost},
		{classInternal, exitInternal},
	} {
		if c.code != 200+i || c.class.exit() != 200+i || string(c.class) != classOfCode[200+i] {
			t.Errorf("%s: constant %d, exit() %d, want %d", c.class, c.code, c.class.exit(), 200+i)
		}
	}
}

// AC 11: the limits of an app whose duration fields are zero.
func TestDefaultTimeouts(t *testing.T) {
	if defaultConnectBudget != 30*time.Second || defaultSetupTimeout != 15*time.Second {
		t.Errorf("connect budget %v, setup %v", defaultConnectBudget, defaultSetupTimeout)
	}
	e := newEnv(t)
	e.dial.fail = 1
	// The keepalive's reply wait must outlast the reply; the retry pause returns at once.
	e.a.sleep = func(ctx context.Context, d time.Duration) error {
		_ = e.sleep.Sleep(ctx, d)
		if d == 2*time.Second {
			return nil
		}
		return sleepFor(5*time.Second)(ctx, d)
	}
	release := make(chan struct{})
	e.sshd.behavior = func(s *sshdSession) {
		<-release
		exitWith(0)(s)
	}
	begin := time.Now()
	done := make(chan int, 1)
	go func() { done <- e.run() }()
	e.tick.fire(t, 30*time.Second)
	eventually(t, "keepalive reply limit of 15 s", func() bool {
		for _, d := range e.sleep.slept() {
			if d == 15*time.Second {
				return true
			}
		}
		return false
	})
	close(release)
	if code := <-done; code != 0 {
		t.Fatalf("exit %d\n%s", code, e.errb.String())
	}
	if got := e.sleep.slept(); got[0] != 2*time.Second {
		t.Errorf("retry pause %v, want 2s", got[0])
	}
	e.dial.mu.Lock()
	defer e.dial.mu.Unlock()
	for _, left := range e.dial.limits {
		if left <= 9*time.Second || left > 10*time.Second {
			t.Errorf("connect attempt limit %v, want 10s", left)
		}
	}
	if len(e.dial.limits) != 2 {
		t.Errorf("%d attempts had a deadline, want 2", len(e.dial.limits))
	}
	if len(e.dial.deadlines) < 2 {
		t.Fatalf("SetDeadline calls %v, want the handshake limit and its removal", e.dial.deadlines)
	}
	if d := e.dial.deadlines[0].Sub(begin); d < 15*time.Second || d > 25*time.Second {
		t.Errorf("handshake deadline %v after the start, want 15s", d)
	}
	if last := e.dial.deadlines[len(e.dial.deadlines)-1]; !last.IsZero() {
		t.Errorf("the handshake deadline was not cleared: %v", last)
	}
}
