package main

import (
	"bytes"
	"context"
	"net"
	"net/netip"
	"strings"
	"syscall"
	"testing"
	"time"
)

// AC 6
func TestPinMatch(t *testing.T) {
	cases := []struct {
		keyType string
		offers  string
		never   []string
	}{
		{"ed25519", "ssh-ed25519", []string{"ssh-rsa", "rsa-sha2", "ecdsa-sha2"}},
		{"rsa", "rsa-sha2-512,rsa-sha2-256", []string{"ssh-rsa", "ssh-ed25519", "ecdsa-sha2"}},
		{"ecdsa", "ecdsa-sha2-nistp256", []string{"ssh-rsa", "rsa-sha2", "ssh-ed25519"}},
	}
	for _, c := range cases {
		t.Run(c.keyType, func(t *testing.T) {
			e := newEnvKey(t, c.keyType)
			if code := e.run(); code != 0 {
				t.Fatalf("exit %d\n%s", code, e.errb.String())
			}
			hdr := e.sshd.header()
			if !bytes.Contains(hdr, []byte(c.offers)) {
				t.Fatalf("client did not offer %s: %q", c.offers, hdr)
			}
			for _, banned := range c.never {
				if bytes.Contains(hdr, []byte(banned)) {
					t.Errorf("client offered %s for a %s pin", banned, c.keyType)
				}
			}
		})
	}
}

// AC 6
func TestPinMismatchSendsNoPassword(t *testing.T) {
	for _, c := range []struct{ name, server, pin string }{
		{"another ed25519 key", "ed25519", "ed25519"},
		{"another rsa key", "rsa", "rsa"},
		{"server has only rsa", "rsa", "ed25519"},
		{"server has only ed25519", "ed25519", "ecdsa"},
	} {
		t.Run(c.name, func(t *testing.T) {
			e := newEnvKey(t, c.server)
			e.a.cfg.hostKey = newSigner(t, c.pin).PublicKey()
			e.wantTool(e.run(), 202)
			if got := e.sshd.attempts(); len(got) != 0 {
				t.Errorf("%d password attempts reached the server", len(got))
			}
			if len(e.sshd.execs()) != 0 {
				t.Error("a command ran")
			}
			if n := len(e.dial.dials()); n != 1 {
				t.Errorf("%d dials: a mismatch is final", n)
			}
		})
	}
}

// AC 3 and the spec's edge case: the password and user are the exact bytes.
func TestPasswordBytesExact(t *testing.T) {
	for _, pw := range []string{"pa ss $HOME 'q' \"d\" é漢\n", "  padded  ", "\r\n\ttabs"} {
		e := newEnv(t)
		e.a.cfg.password, e.sshd.password = pw, pw
		e.a.cfg.user = "ünï user"
		if code := e.run(); code != 0 {
			t.Fatalf("%q: exit %d\n%s", pw, code, e.errb.String())
		}
		if got := e.sshd.attempts(); len(got) != 1 || got[0] != pw {
			t.Errorf("server received %q, want %q once", got, pw)
		}
		if got := e.sshd.loginUsers(); len(got) != 1 || got[0] != "ünï user" {
			t.Errorf("server saw user %q", got)
		}
	}
}

// AC 8
func TestWrongPassword(t *testing.T) {
	e := newEnv(t)
	e.sshd.password = "something else"
	e.wantTool(e.run(), 201)
	if n := len(e.sshd.attempts()); n != 1 {
		t.Errorf("%d password attempts, want 1", n)
	}
	if n := len(e.dial.dials()); n != 1 {
		t.Errorf("%d dials, want 1", n)
	}
}

// AC 8
func TestKeyboardInteractiveOnly(t *testing.T) {
	e := newEnv(t)
	e.sshd.kbdOnly = true
	e.wantTool(e.run(), 201)
	if n := e.sshd.handshakeCount(); n != 1 {
		t.Errorf("%d handshakes, want 1", n)
	}
}

// AC 8: a partial success does not get the password a second time.
func TestPartialSuccessSendsPasswordOnce(t *testing.T) {
	e := newEnv(t)
	e.sshd.partial = true
	e.wantTool(e.run(), 201)
	if n := len(e.sshd.attempts()); n != 1 {
		t.Errorf("%d password attempts, want 1", n)
	}
}

// AC 8: x/crypto's server sends the disconnect instead of the failure once MaxAuthTries is reached.
func TestAuthDisconnectIs204(t *testing.T) {
	e := newEnv(t)
	e.sshd.password, e.sshd.maxTries = "something else", 1
	e.wantTool(e.run(), 204)
	if n := len(e.sshd.attempts()); n != 1 {
		t.Errorf("%d password attempts, want 1", n)
	}
}

// AC 8, AC 11
func TestConnectRetries(t *testing.T) {
	t.Run("connect is retried", func(t *testing.T) {
		e := newEnv(t)
		e.dial.fail = 2
		if code := e.run(); code != 0 {
			t.Fatalf("exit %d\n%s", code, e.errb.String())
		}
		if n := len(e.dial.dials()); n != 3 {
			t.Errorf("%d dials, want 3", n)
		}
		if got := e.sleep.slept(); len(got) != 2 || got[0] != 2*time.Second || got[1] != 2*time.Second {
			t.Errorf("pauses %v, want two of 2s", got)
		}
	})
	later := []struct {
		name string
		set  func(*env)
		want int
	}{
		{"wrong password", func(e *env) { e.sshd.password = "other" }, 201},
		{"wrong host key", func(e *env) { e.a.cfg.hostKey = newSigner(e.t, "ed25519").PublicKey() }, 202},
		{"exec rejected", func(e *env) { e.sshd.rejectExec = true }, 204},
		{"dropped run", func(e *env) { e.sshd.behavior = dropConnection() }, 206},
	}
	for _, c := range later {
		t.Run(c.name, func(t *testing.T) {
			e := newEnv(t)
			c.set(e)
			e.wantTool(e.run(), c.want)
			if n := len(e.dial.dials()); n != 1 {
				t.Errorf("%d dials: nothing after the connect is retried", n)
			}
		})
	}
}

// closedPort returns a loopback port nothing listens on.
func closedPort(t *testing.T) netip.AddrPort {
	t.Helper()
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	ln.Close()
	return netip.MustParseAddrPort(ln.Addr().String())
}

// shortConnect shrinks the connect limits and makes the pause take real time.
func shortConnect(e *env) {
	e.a.connectTimeout, e.a.connectBudget, e.a.retryPause = 50*time.Millisecond, 400*time.Millisecond, 10*time.Millisecond
	e.a.sleep = sleepFor(10 * time.Millisecond)
}

// AC 9, AC 11
func TestConnectTimeout(t *testing.T) {
	for name, set := range map[string]func(*env){
		"closed port":        func(e *env) { e.a.cfg.port = closedPort(e.t).Port() },
		"dial never returns": func(e *env) { e.dial.block = true },
	} {
		t.Run(name, func(t *testing.T) {
			e := newEnv(t)
			shortConnect(e)
			set(e)
			begin := time.Now()
			e.wantTool(e.run(), 203)
			if d := time.Since(begin); d > 10*time.Second {
				t.Errorf("took %v, the budget is 400 ms", d)
			}
			if n := len(e.dial.dials()); n < 2 {
				t.Errorf("%d dials, want a retry", n)
			}
		})
	}
}

// AC 11
func TestHandshakeTimeout(t *testing.T) {
	e := newEnv(t)
	srv := newSilentServer(t)
	e.a.cfg.port = netip.MustParseAddrPort(srv.ln.Addr().String()).Port()
	e.a.handshakeTimeout = 200 * time.Millisecond
	begin := time.Now()
	e.wantTool(e.run(), 204)
	if d := time.Since(begin); d > 10*time.Second {
		t.Errorf("took %v, the bound is 200 ms", d)
	}
	if n := len(e.dial.dials()); n != 1 {
		t.Errorf("%d dials, want 1", n)
	}
}

// The handshake deadline must not stay on the connection, or a long command would be cut off.
func TestCommandOutlivesHandshakeTimeout(t *testing.T) {
	e := newEnv(t)
	e.a.handshakeTimeout, e.a.sessionSetup = time.Second, time.Second
	e.sshd.behavior = func(s *sshdSession) {
		time.Sleep(1500 * time.Millisecond)
		exitWith(0)(s)
	}
	if code := e.run(); code != 0 {
		t.Fatalf("exit %d\n%s", code, e.errb.String())
	}
}

// AC 10
func TestBannerNeverPrinted(t *testing.T) {
	for _, password := range []string{testPassword, "other"} {
		e := newEnv(t)
		e.sshd.banner = "banner-marker\n::error::banner-marker\n"
		e.sshd.password = password
		e.run()
		if strings.Contains(e.out.String()+e.errb.String(), "banner-marker") {
			t.Errorf("the server banner was printed: %s", e.errb.String())
		}
	}
}

// AC 7
func TestSOCKSProxy(t *testing.T) {
	t.Run("whole run goes through the proxy", func(t *testing.T) {
		e := newEnv(t)
		socks := newFakeSOCKS(t)
		e.a.cfg.proxy = socks.addr()
		e.setStdin(strings.NewReader("through the proxy"))
		e.sshd.behavior = e.sshd.echoStdin(0)
		if code := e.run(); code != 0 {
			t.Fatalf("exit %d\n%s", code, e.errb.String())
		}
		if got := e.dial.dials(); len(got) != 1 || got[0] != socks.addr() {
			t.Errorf("dialed %q, want only the proxy %s", got, socks.addr())
		}
		if got := socks.requested(); len(got) != 1 || got[0] != e.sshd.addr() {
			t.Errorf("proxy was asked for %q, want %s", got, e.sshd.addr())
		}
		if e.out.String() != "through the proxy" {
			t.Errorf("stdout %q", e.out.String())
		}
	})
	t.Run("a refused connect is retried", func(t *testing.T) {
		e := newEnv(t)
		socks := newFakeSOCKS(t)
		socks.refuse.Store(2)
		e.a.cfg.proxy = socks.addr()
		if code := e.run(); code != 0 {
			t.Fatalf("exit %d\n%s", code, e.errb.String())
		}
		if n := len(socks.requested()); n != 3 {
			t.Errorf("%d requests, want 3", n)
		}
	})
	t.Run("IPv6 target", func(t *testing.T) {
		e := newEnv(t)
		socks := newFakeSOCKS(t)
		socks.refuse.Store(1 << 30)
		shortConnect(e)
		e.a.cfg.proxy = socks.addr()
		e.a.cfg.host, e.a.cfg.port = netip.MustParseAddr("2001:db8::1"), 2222
		e.wantTool(e.run(), 203)
		if got := socks.requested(); len(got) == 0 || got[0] != "[2001:db8::1]:2222" {
			t.Errorf("proxy was asked for %q", got)
		}
	})
	t.Run("proxy down: no direct connection", func(t *testing.T) {
		e := newEnv(t)
		shortConnect(e)
		e.a.cfg.proxy = closedPort(t).String()
		e.wantTool(e.run(), 203)
		if e.sshd.handshakeCount() != 0 {
			t.Error("the server was reached without the proxy")
		}
	})
}

// cancelWhen runs e, cancels with sig once ready holds, and returns the exit code.
func cancelWhen(e *env, sig syscall.Signal, what string, ready func() bool) int {
	e.t.Helper()
	ctx, cancel := context.WithCancelCause(context.Background())
	defer cancel(nil)
	done := make(chan int, 1)
	begin := time.Now()
	go func() { done <- e.runCtx(ctx) }()
	eventually(e.t, what, ready)
	cancel(signalCause(sig))
	code := <-done
	if d := time.Since(begin); d > 10*time.Second {
		e.t.Errorf("took %v: a signal must not wait for a time limit", d)
	}
	return code
}

// AC 9
func TestSignalBeforeStart(t *testing.T) {
	srv := newSilentServer(t)
	cases := []struct {
		name  string
		sig   syscall.Signal
		want  int
		set   func(*env)
		ready func(*env) bool
	}{
		{
			"during dial", syscall.SIGTERM, 143,
			func(e *env) { e.dial.block = true },
			func(e *env) bool { return len(e.dial.dials()) > 0 },
		},
		{
			"during the retry pause", syscall.SIGINT, 130,
			func(e *env) { e.dial.fail, e.a.sleep = 1<<30, sleepFor(time.Hour) },
			func(e *env) bool { return len(e.dial.dials()) > 0 },
		},
		{
			"during the handshake", syscall.SIGTERM, 143,
			func(e *env) { e.a.cfg.port = netip.MustParseAddrPort(srv.ln.Addr().String()).Port() },
			func(*env) bool { return srv.accepted.Load() > 0 },
		},
		{
			"during session setup", syscall.SIGTERM, 143,
			func(e *env) { e.sshd.hangOpen = true },
			func(e *env) bool { return e.sshd.openSeen.Load() > 0 },
		},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			e := newEnv(t)
			c.set(e)
			code := cancelWhen(e, c.sig, c.name, func() bool { return c.ready(e) })
			if code != c.want {
				t.Fatalf("exit %d, want %d\n%s", code, c.want, e.errb.String())
			}
			if len(e.errorLines()) != 0 || len(linesWith(e.errb.String(), "dilu-ssh: interrupted")) != 1 {
				t.Errorf("want one interrupted line, got %q", e.toolLines())
			}
		})
	}
}

// AC 9
func TestSignalAfterStartIs206(t *testing.T) {
	e := newEnv(t)
	started := make(chan struct{})
	e.sshd.behavior = hang(started)
	code := cancelWhen(e, syscall.SIGTERM, "command start", func() bool {
		select {
		case <-started:
			return true
		default:
			return false
		}
	})
	e.wantTool(code, 206)
}

// AC 13: without a pin any host key is accepted once the connection left from tailscale0's address.
func TestNoPinThroughTailscale(t *testing.T) {
	for _, keyType := range []string{"ed25519", "rsa", "ecdsa"} {
		t.Run(keyType, func(t *testing.T) {
			fakeTailnet(t, "127.0.0.1")
			e := newEnvKey(t, keyType)
			e.a.cfg.hostKey = nil
			if code := e.run(); code != 0 {
				t.Fatalf("exit %d\n%s", code, e.errb.String())
			}
		})
	}
}

// AC 13: a connection routed any other way is dropped before the handshake.
func TestNoPinOutsideTailscaleSendsNothing(t *testing.T) {
	fakeTailnet(t, "100.64.0.2")
	e := newEnv(t)
	sleeps := 0
	e.a.sleep = func(context.Context, time.Duration) error {
		if sleeps++; sleeps == 3 {
			return context.DeadlineExceeded
		}
		return nil
	}
	d := &closeCounter{dialer: e.dial}
	e.a.dialer = d
	e.a.cfg.hostKey = nil
	e.wantTool(e.run(), 203)
	if !strings.Contains(e.errorLines()[0], "tailscale0") {
		t.Errorf("error line %q", e.errorLines()[0])
	}
	if len(e.sshd.header()) != 0 || len(e.sshd.attempts()) != 0 {
		t.Error("the client spoke SSH")
	}
	if d.closed != 3 {
		t.Errorf("%d connections closed, want 3", d.closed)
	}
	if n := len(e.dial.dials()); n != 3 {
		t.Errorf("%d dials, want 3", n)
	}
}

// closeCounter counts the connections closed, from the one goroutine that dials.
type closeCounter struct {
	dialer
	closed int
}

func (d *closeCounter) DialContext(ctx context.Context, network, addr string) (net.Conn, error) {
	c, err := d.dialer.DialContext(ctx, network, addr)
	if err != nil {
		return nil, err
	}
	return countedConn{c, d}, nil
}

type countedConn struct {
	net.Conn
	d *closeCounter
}

func (c countedConn) Close() error {
	c.d.closed++
	return c.Conn.Close()
}

// AC 13: the retry covers a peer route that is not installed yet.
func TestNoPinRouteAppears(t *testing.T) {
	fakeTailnet(t)
	lookups := 0
	tailnetAddrs = func() []netip.Addr {
		if lookups++; lookups == 1 {
			return []netip.Addr{netip.MustParseAddr("100.64.0.2")}
		}
		return []netip.Addr{netip.MustParseAddr("127.0.0.1")}
	}
	e := newEnv(t)
	e.a.cfg.hostKey = nil
	if code := e.run(); code != 0 {
		t.Fatalf("exit %d\n%s", code, e.errb.String())
	}
	if n := len(e.dial.dials()); n != 2 {
		t.Errorf("%d dials, want 2", n)
	}
}
