// Test-first suite for docs/plans/dilu-ssh. Each test calls testFirst; remove that line as the test passes.
//
// Names the tests use beyond the plan's Interfaces block, copied from dilu-gcp-ssh:
//   toolErr{class class; msg string}, class.exit() int, classUsage, classAuth, classHostKey, classTunnel,
//   classSSH, classStatus, classLost, classInternal, exitUsage ... exitInternal (200 to 207),
//   type signalCause syscall.Signal (the cancel cause of a signal)
// Chosen here because the plan names no identifier:
//   const defaultConnectBudget, defaultSetupTimeout time.Duration
// The app must work with all its duration fields zero, and execute must not need abort to be set.
package main

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"net"
	"net/netip"
	"strings"
	"sync"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
)

func testFirst(t *testing.T) {
	t.Helper()
	t.Skip("test-first")
}

const (
	testUser     = "marker-user-7f3a"
	testPassword = "marker-password-9c41 $x é"
)

type syncBuf struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (s *syncBuf) Write(p []byte) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.Write(p)
}

func (s *syncBuf) Bytes() []byte {
	s.mu.Lock()
	defer s.mu.Unlock()
	return append([]byte(nil), s.b.Bytes()...)
}

func (s *syncBuf) String() string { return string(s.Bytes()) }

// fakeSleep records the durations asked for and returns after a millisecond.
type fakeSleep struct {
	mu    sync.Mutex
	asked []time.Duration
}

func (f *fakeSleep) Sleep(ctx context.Context, d time.Duration) error {
	f.mu.Lock()
	f.asked = append(f.asked, d)
	f.mu.Unlock()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-time.After(time.Millisecond):
		return nil
	}
}

func (f *fakeSleep) slept() []time.Duration {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]time.Duration(nil), f.asked...)
}

// sleepFor makes every injected sleep last d of real time, whatever was asked.
func sleepFor(d time.Duration) func(context.Context, time.Duration) error {
	return func(ctx context.Context, _ time.Duration) error {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(d):
			return nil
		}
	}
}

// fakeTickers hands out tickers that only fire when the test says so.
type fakeTickers struct {
	mu   sync.Mutex
	made map[time.Duration]chan time.Time
}

func (f *fakeTickers) New(d time.Duration) (<-chan time.Time, func()) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.made == nil {
		f.made = map[time.Duration]chan time.Time{}
	}
	ch := make(chan time.Time, 1)
	f.made[d] = ch
	return ch, func() {}
}

// fire waits for a ticker of period d to exist, then ticks it once.
func (f *fakeTickers) fire(t *testing.T, d time.Duration) {
	t.Helper()
	var ch chan time.Time
	eventually(t, "ticker "+d.String()+" created", func() bool {
		f.mu.Lock()
		defer f.mu.Unlock()
		ch = f.made[d]
		return ch != nil
	})
	ch <- time.Now()
}

// eventually polls cond until it holds. The 10 s limit is a hang guard, never a timing assumption.
func eventually(t *testing.T, what string, cond func() bool) {
	t.Helper()
	deadline := time.Now().Add(10 * time.Second)
	for !cond() {
		if time.Now().After(deadline) {
			t.Fatalf("timed out waiting for: %s", what)
		}
		time.Sleep(time.Millisecond)
	}
}

// fakeDialer records every dial and can fail, block or panic before the real one.
type fakeDialer struct {
	mu        sync.Mutex
	addrs     []string
	limits    []time.Duration // time left on each dial's context
	deadlines []time.Time     // every SetDeadline on a dialed connection
	fail      int
	block     bool
	boom      string
}

func (d *fakeDialer) Dial(network, addr string) (net.Conn, error) {
	return d.DialContext(context.Background(), network, addr)
}

func (d *fakeDialer) DialContext(ctx context.Context, network, addr string) (net.Conn, error) {
	d.mu.Lock()
	d.addrs = append(d.addrs, addr)
	if dl, ok := ctx.Deadline(); ok {
		d.limits = append(d.limits, time.Until(dl))
	}
	fail := d.fail > 0
	d.fail--
	block, boom := d.block, d.boom
	d.mu.Unlock()
	switch {
	case boom != "":
		panic(boom)
	case block:
		<-ctx.Done()
		return nil, ctx.Err()
	case fail:
		return nil, fmt.Errorf("dial %s %s: refused by the fake", network, addr)
	}
	var nd net.Dialer
	c, err := nd.DialContext(ctx, network, addr)
	if err != nil {
		return nil, err
	}
	return deadlineConn{c, d}, nil
}

func (d *fakeDialer) dials() []string {
	d.mu.Lock()
	defer d.mu.Unlock()
	return append([]string(nil), d.addrs...)
}

type deadlineConn struct {
	net.Conn
	d *fakeDialer
}

func (c deadlineConn) SetDeadline(t time.Time) error {
	c.d.mu.Lock()
	c.d.deadlines = append(c.d.deadlines, t)
	c.d.mu.Unlock()
	return c.Conn.SetDeadline(t)
}

type env struct {
	t     *testing.T
	sshd  *fakeSSHD
	dial  *fakeDialer
	sleep *fakeSleep
	tick  *fakeTickers
	out   *syncBuf
	errb  *syncBuf
	a     *app
}

// newEnv wires a fake server into an app that has everything it needs for a clean run.
func newEnv(t *testing.T) *env {
	t.Helper()
	return newEnvKey(t, "ed25519")
}

func newEnvKey(t *testing.T, keyType string) *env {
	t.Helper()
	e := &env{t: t, sleep: &fakeSleep{}, dial: &fakeDialer{}, tick: &fakeTickers{}, out: &syncBuf{}, errb: &syncBuf{}}
	e.sshd = newFakeSSHD(t, keyType)
	ap := netip.MustParseAddrPort(e.sshd.addr())
	e.a = &app{
		cfg: config{
			host:     ap.Addr(),
			port:     ap.Port(),
			user:     testUser,
			command:  "echo hi",
			password: testPassword,
			hostKey:  e.sshd.hostKey.PublicKey(),
		},
		dialer:    e.dial,
		stdin:     strings.NewReader(""),
		stdout:    e.out,
		stderr:    e.errb,
		sleep:     e.sleep.Sleep,
		newTicker: e.tick.New,
	}
	return e
}

func (e *env) run() int { return e.runCtx(context.Background()) }

func (e *env) runCtx(ctx context.Context) int {
	ctx, cancel := context.WithTimeout(ctx, 60*time.Second)
	defer cancel()
	return execute(ctx, e.a)
}

func (e *env) setStdin(r io.Reader) { e.a.stdin = r }

var classOfCode = map[int]string{
	200: "usage", 201: "auth", 202: "hostkey", 203: "tunnel",
	204: "ssh", 205: "status", 206: "lost", 207: "internal",
}

// linesWith returns the lines of text that start with prefix.
func linesWith(text, prefix string) []string {
	var out []string
	for _, l := range strings.Split(text, "\n") {
		if strings.HasPrefix(l, prefix) {
			out = append(out, l)
		}
	}
	return out
}

func (e *env) toolLines() []string { return linesWith(e.errb.String(), "dilu-ssh:") }

func (e *env) errorLines() []string { return linesWith(e.errb.String(), "dilu-ssh: error[") }

// wantTool asserts the exit code and that exactly one error line of the matching class was printed.
func (e *env) wantTool(code, want int) {
	e.t.Helper()
	if code != want {
		e.t.Fatalf("exit %d, want %d\nstderr: %s", code, want, e.errb.String())
	}
	lines := e.errorLines()
	if len(lines) != 1 || !strings.HasPrefix(lines[0], "dilu-ssh: error["+classOfCode[want]+"]: ") {
		e.t.Fatalf("want one error[%s] line, got %q", classOfCode[want], lines)
	}
}

// pinLine is the line `cat ssh_host_*_key.pub` prints for key, without its newline.
func pinLine(key ssh.PublicKey) string {
	return strings.TrimSpace(string(ssh.MarshalAuthorizedKey(key)))
}
