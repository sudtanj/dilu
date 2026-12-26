package main

import (
	"bytes"
	"context"
	"math/rand"
	"strconv"
	"strings"
	"testing"
	"time"
)

func rep(s relayStep, n int) []relayStep {
	out := make([]relayStep, n)
	for i := range out {
		out[i] = s
	}
	return out
}

func TestRelayRequestShape(t *testing.T) {
	e := newEnv(t)
	if code := e.run(); code != 0 {
		t.Fatalf("exit %d\n%s", code, e.errb.String())
	}
	q, h, proto := e.relay.requestShape()
	for k, want := range map[string]string{
		"project": testProject, "port": "22", "zone": testZone, "instance": testVM,
		"interface": "nic0", "newWebsocket": "True",
	} {
		if got := q.Get(k); got != want {
			t.Errorf("query %s=%q, want %q", k, got, want)
		}
	}
	if got := h.Get("Authorization"); got != "Bearer "+canary.token {
		t.Errorf("Authorization %q", got)
	}
	if got := h.Get("Origin"); got != "bot:iap-tunneler" {
		t.Errorf("Origin %q", got)
	}
	if proto != "relay.tunnel.cloudproxy.app" {
		t.Errorf("subprotocol %q", proto)
	}
}

func TestRelayCloseCodes(t *testing.T) {
	cases := []struct {
		name       string
		steps      []relayStep
		want       int
		handshakes int // exact count, or 0 for "at least two"
	}{
		{"4033 not authorised", rep(relayStep{closeCode: 4033}, 40), 201, 1},
		{"4047 not found", rep(relayStep{closeCode: 4047}, 40), 203, 1},
		{"4003 twice then ok", rep(relayStep{closeCode: 4003}, 2), 0, 3},
		{"4003 for the whole budget", rep(relayStep{closeCode: 4003}, 40), 203, 0},
		{"4077 for the whole budget", rep(relayStep{closeCode: 4077}, 40), 203, 0},
		{"1006 once then ok", rep(relayStep{closeCode: 1006}, 1), 0, 2},
		{"1006 for the whole budget", rep(relayStep{closeCode: 1006}, 40), 203, 0},
		{"HTTP 401", rep(relayStep{status: 401}, 40), 201, 1},
		{"HTTP 403", rep(relayStep{status: 403}, 40), 201, 1},
		{"HTTP 400", rep(relayStep{status: 400}, 40), 203, 1},
		{"HTTP 404", rep(relayStep{status: 404}, 40), 203, 1},
		{"HTTP 503 twice then ok", rep(relayStep{status: 503}, 2), 0, 3},
		{"HTTP 429 once then ok", rep(relayStep{status: 429}, 1), 0, 2},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			e := newEnv(t)
			e.relay.script(c.steps...)
			code := e.run()
			if c.want == 0 {
				if code != 0 {
					t.Fatalf("exit %d\n%s", code, e.errb.String())
				}
			} else {
				e.wantTool(code, c.want)
			}
			n := e.relay.handshakeCount()
			if c.handshakes > 0 && n != c.handshakes {
				t.Errorf("%d handshakes, want %d", n, c.handshakes)
			}
			if c.handshakes == 0 && n < 2 {
				t.Errorf("%d handshakes, a transient failure needs at least two attempts", n)
			}
			if total := sum(e.clk.slept()); total > 60*time.Second {
				t.Errorf("slept %v, over budget", total)
			}
		})
	}
}

func TestRelayProtocolErrors(t *testing.T) {
	for name, step := range map[string]relayStep{
		"first frame is not the session ID": {wrongFirst: true},
		"frame shorter than its header":     {shortFrame: true},
		"len does not match message size":   {lenMismatch: true},
	} {
		t.Run(name, func(t *testing.T) {
			e := newEnv(t)
			e.relay.script(rep(step, 40)...)
			e.wantTool(e.run(), 203)
			if n := e.relay.handshakeCount(); n != 1 {
				t.Errorf("%d handshakes, a malformed frame is not retried", n)
			}
			if _, _, execs := e.sshd.snapshot(); execs != 0 {
				t.Error("a command ran over a broken relay")
			}
		})
	}
}

func TestRelay4004Refresh(t *testing.T) {
	e := newEnv(t)
	e.relay.script(relayStep{closeCode: 4004})
	if code := e.run(); code != 0 {
		t.Fatalf("exit %d\n%s", code, e.errb.String())
	}
	if n := e.relay.handshakeCount(); n != 2 {
		t.Errorf("%d handshakes, want 2", n)
	}
	if e.g.tokenRequests < 2 {
		t.Errorf("%d token requests, 4004 must refresh the token", e.g.tokenRequests)
	}
}

func TestEveryDialAsksForAFreshToken(t *testing.T) {
	e := newEnv(t)
	e.relay.script(relayStep{closeCode: 4003}, relayStep{closeCode: 4003})
	if code := e.run(); code != 0 {
		t.Fatalf("exit %d", code)
	}
	if e.g.tokenRequests < 3 {
		t.Errorf("%d token requests for 3 dials", e.g.tokenRequests)
	}
}

func TestUnknownTagIgnored(t *testing.T) {
	e := newEnv(t)
	e.relay.script(relayStep{ignoredTags: true})
	e.sshd.behavior = writeBoth("still works\n", "", 0)
	if code := e.run(); code != 0 {
		t.Fatalf("exit %d\n%s", code, e.errb.String())
	}
	if e.out.String() != "still works\n" {
		t.Errorf("stdout %q", e.out.String())
	}
}

// Received DATA frames up to the 64 KiB read limit are accepted; the usual size is 16384.
func TestRelayAcceptsLargeData(t *testing.T) {
	e := newEnv(t)
	e.relay.serverRead = 20000
	const n = 1 << 20
	e.sshd.behavior = writeN(n)
	if code := e.run(); code != 0 {
		t.Fatalf("exit %d\n%s", code, e.errb.String())
	}
	if got := e.out.String(); len(got) != n || strings.Trim(got, "x") != "" {
		t.Fatalf("stdout has %d bytes, want %d of x", len(got), n)
	}
	_, _, _, maxServer := e.relay.frameStats()
	t.Logf("largest DATA frame sent to the client: %d bytes", maxServer)
}

func TestFrameLimitsAndAcks(t *testing.T) {
	e := newEnv(t)
	payload := make([]byte, 300_000)
	rand.New(rand.NewSource(1)).Read(payload)
	e.setStdin(bytes.NewReader(payload))
	e.sshd.behavior = e.sshd.echoStdin()
	if code := e.run(); code != 0 {
		t.Fatalf("exit %d\n%s", code, e.errb.String())
	}
	sizes, acks, total, _ := e.relay.frameStats()
	sentSum := 0
	for _, s := range sizes {
		if s > 16384 {
			t.Fatalf("client sent a DATA frame of %d bytes, limit is 16384", s)
		}
		sentSum += s
	}
	if sentSum != total || total < len(payload) {
		t.Errorf("payload bytes %d, total %d, stdin %d", sentSum, total, len(payload))
	}
	if len(acks) == 0 {
		t.Fatal("client never acknowledged 300 KB of echoed data")
	}
	if acks[0] <= 32768 {
		t.Errorf("first ACK at %d bytes, must wait until unacked bytes exceed 32768", acks[0])
	}
	for i := 1; i < len(acks); i++ {
		if acks[i] < acks[i-1] {
			t.Fatalf("ACK went backwards: %v", acks)
		}
	}
	if last := acks[len(acks)-1]; last > uint64(e.relay.serverBytes()) {
		t.Errorf("ACK %d is past the %d bytes sent", last, e.relay.serverBytes())
	}
}

// With bytes unacknowledged and no further traffic, the 2 s ticker triggers a cumulative ACK.
func TestAckAfterIdle(t *testing.T) {
	e := newEnv(t)
	started := make(chan struct{})
	e.sshd.behavior = func(s *sshdSession) {
		_, _ = s.ch.Write([]byte("ten bytes!"))
		hang(started)(s)
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan int, 1)
	go func() { done <- e.runCtx(ctx) }()
	<-started
	eventually(t, "idle ACK equal to the bytes received", func() bool {
		e.tick.tryFire(2 * time.Second)
		_, acks, _, _ := e.relay.frameStats()
		return len(acks) > 0 && acks[len(acks)-1] == uint64(e.relay.serverBytes())
	})
	cancel()
	if code := <-done; code != 206 {
		t.Errorf("exit %d after cancel, want 206", code)
	}
}

func TestRelayDropAfterStart(t *testing.T) {
	for _, code := range []int{1006, 4003, 1000} {
		t.Run(strconv.Itoa(code), func(t *testing.T) {
			e := newEnv(t)
			e.sshd.behavior = func(s *sshdSession) {
				e.relay.dropAll(code)
				_, _ = s.ch.Read(make([]byte, 1))
			}
			e.wantTool(e.run(), 206)
			if n := e.relay.handshakeCount(); n != 1 {
				t.Errorf("%d handshakes: no reconnect, no retry after start", n)
			}
			if _, _, execs := e.sshd.snapshot(); execs != 1 {
				t.Errorf("%d exec requests, want exactly 1", execs)
			}
			if d := e.g.deletes(); len(d) != 1 {
				t.Errorf("deletes %v, want one", d)
			}
		})
	}
}

func TestSessionIDNeverPrinted(t *testing.T) {
	e := newEnv(t)
	e.sshd.behavior = dropConnection()
	e.run()
	if strings.Contains(e.allOutput(), "opaque-sid") {
		t.Error("relay session ID printed")
	}
}
