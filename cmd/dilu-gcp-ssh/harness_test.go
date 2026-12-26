package main

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"net/http"
	"strings"
	"sync"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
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

// fakeClock replaces time: sleeping advances it and returns at once.
type fakeClock struct {
	mu     sync.Mutex
	t      time.Time
	sleeps []time.Duration
}

func newFakeClock() *fakeClock { return &fakeClock{t: time.Date(2030, 1, 2, 3, 4, 5, 0, time.UTC)} }

func (c *fakeClock) Now() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.t
}

func (c *fakeClock) Advance(d time.Duration) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.t = c.t.Add(d)
}

func (c *fakeClock) Sleep(ctx context.Context, d time.Duration) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	c.t = c.t.Add(d)
	c.sleeps = append(c.sleeps, d)
	return nil
}

func (c *fakeClock) slept() []time.Duration {
	c.mu.Lock()
	defer c.mu.Unlock()
	return append([]time.Duration(nil), c.sleeps...)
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

type env struct {
	t     *testing.T
	g     *fakeGoogle
	sshd  *fakeSSHD
	relay *fakeRelay
	clk   *fakeClock
	tick  *fakeTickers
	out   *syncBuf
	errb  *syncBuf
	a     *app
}

// newEnv wires the three fakes into an app that has everything it needs for a clean run.
func newEnv(t *testing.T) *env {
	t.Helper()
	e := &env{t: t, clk: newFakeClock(), tick: &fakeTickers{}, out: &syncBuf{}, errb: &syncBuf{}}
	e.g = newFakeGoogle(t)
	e.sshd = newFakeSSHD(t)
	e.relay = newFakeRelay(t, e.sshd.addr())
	e.g.mu.Lock()
	e.g.hostKeys = append(e.g.hostKeys, e.sshd.hostKey.PublicKey())
	e.g.mu.Unlock()
	e.sshd.authorize = func(user string, key ssh.PublicKey) bool {
		imp, _ := e.g.importedKey()
		return imp != nil && user == canary.username && bytes.Equal(key.Marshal(), imp.Marshal())
	}
	plain := func(timeout time.Duration) *http.Client {
		return &http.Client{
			Timeout:       timeout,
			Transport:     &http.Transport{Proxy: nil, DisableKeepAlives: true},
			CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
		}
	}
	e.a = &app{
		ep: endpoints{
			tokenURL:    e.g.tokenURL(),
			osLoginBase: e.g.srv.URL + "/oslogin/v1",
			computeBase: e.g.srv.URL + "/compute/v1",
			iapURL:      e.relay.wsURL(),
		},
		cfg: config{
			saKey:   canary.saKeyJSON,
			saEmail: testEmail,
			project: testProject,
			zone:    testZone,
			vm:      testVM,
			command: "echo hi",
		},
		api:       plain(15 * time.Second),
		ws:        plain(0),
		now:       e.clk.Now,
		sleep:     e.clk.Sleep,
		newTicker: e.tick.New,
		stdin:     strings.NewReader(""),
		stdout:    e.out,
		stderr:    e.errb,
		dialIAP:   dialIAP,
	}
	return e
}

func (e *env) run() int { return e.runCtx(context.Background()) }

func (e *env) runCtx(ctx context.Context) int {
	e.t.Helper()
	ctx, cancel := context.WithTimeout(ctx, 60*time.Second)
	defer cancel()
	return execute(ctx, e.a)
}

func (e *env) setStdin(r io.Reader) { e.a.stdin = r }

func (e *env) allOutput() string { return e.out.String() + e.errb.String() }

var classOfCode = map[int]string{
	200: "usage", 201: "auth", 202: "hostkey", 203: "tunnel",
	204: "ssh", 205: "status", 206: "lost", 207: "internal",
}

// toolLines returns the lines the tool printed itself.
func (e *env) toolLines() []string {
	var out []string
	for _, l := range strings.Split(e.errb.String(), "\n") {
		if strings.HasPrefix(l, "dilu-gcp-ssh:") {
			out = append(out, l)
		}
	}
	return out
}

func (e *env) errorLines() []string {
	var out []string
	for _, l := range e.toolLines() {
		if strings.HasPrefix(l, "dilu-gcp-ssh: error[") {
			out = append(out, l)
		}
	}
	return out
}

// wantTool asserts the exit code and that exactly one error line of the matching class was printed.
func (e *env) wantTool(code, want int) {
	e.t.Helper()
	if code != want {
		e.t.Fatalf("exit %d, want %d\nstderr: %s", code, want, e.errb.String())
	}
	lines := e.errorLines()
	if len(lines) != 1 || !strings.HasPrefix(lines[0], "dilu-gcp-ssh: error["+classOfCode[want]+"]: ") {
		e.t.Fatalf("want one error[%s] line, got %q", classOfCode[want], lines)
	}
}

// secrets lists every string that must never reach the tool's output.
func secrets(g *fakeGoogle) map[string]string {
	m := map[string]string{}
	m["key json"] = string(canary.saKeyJSON)
	m["pem"] = canary.pem
	m["pem json-escaped"] = strings.ReplaceAll(strings.TrimSpace(canary.pem), "\n", `\n`)
	m["private_key_id"] = canary.privateKeyID
	m["client_id"] = canary.clientID
	m["token"] = canary.token
	m["username"] = canary.username
	m["email"] = testEmail
	m["private key marker"] = "PRIVATE KEY"
	for i, l := range canary.pemBody {
		m[fmt.Sprintf("pem line %d", i)] = l
	}
	g.mu.Lock()
	if g.lastAssertion != "" {
		m["jwt assertion"] = g.lastAssertion
	}
	g.mu.Unlock()
	return m
}

func (e *env) noSecretsIn(text string) {
	e.t.Helper()
	for name, s := range secrets(e.g) {
		if s != "" && strings.Contains(text, s) {
			e.t.Errorf("output contains %s", name)
		}
	}
}

// tryFire ticks a ticker of period d if it exists and has no tick pending.
func (f *fakeTickers) tryFire(d time.Duration) {
	f.mu.Lock()
	ch := f.made[d]
	f.mu.Unlock()
	if ch == nil {
		return
	}
	select {
	case ch <- time.Now():
	default:
	}
}
