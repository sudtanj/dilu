package main

import (
	"context"
	"errors"
	"os"
	"strings"
	"syscall"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
)

func TestHappyPath(t *testing.T) {
	e := newEnv(t)
	e.a.cfg.command = "sudo timeout -k 10 840 bash -c \"$(cat)\""
	e.sshd.behavior = writeBoth("remote out\n", "remote err\n", 0)
	if code := e.run(); code != 0 {
		t.Fatalf("exit %d\n%s", code, e.errb.String())
	}
	if e.out.String() != "remote out\n" || e.errb.String() != "remote err\n" {
		t.Errorf("stdout %q stderr %q: no tool line is expected on success", e.out.String(), e.errb.String())
	}

	var order []string
	for _, r := range e.g.seen() {
		switch {
		case r.path == "/token":
			order = append(order, "token")
		case strings.HasSuffix(r.path, "/getGuestAttributes"):
			order = append(order, "attrs")
		case strings.HasSuffix(r.path, ":importSshPublicKey"):
			order = append(order, "import")
		case r.method == "DELETE":
			order = append(order, "delete")
		}
	}

	if len(order) == 0 || order[len(order)-1] != "delete" {
		t.Fatalf("request order %v", order)
	}
	if n := strings.Count(strings.Join(order, " "), "import"); n != 1 {
		t.Errorf("%d imports, want 1: %v", n, order)
	}
	if n := strings.Count(strings.Join(order, " "), "attrs"); n != 1 {
		t.Errorf("%d guest attribute reads, want 1: %v", n, order)
	}
	if n := strings.Count(strings.Join(order, " "), "delete"); n != 1 {
		t.Errorf("%d deletes, want 1: %v", n, order)
	}
	if n := e.relay.handshakeCount(); n != 1 {
		t.Errorf("%d relay dials, want 1", n)
	}
	users, cmds, execs := e.sshd.snapshot()
	if execs != 1 || len(users) != 1 || users[0] != canary.username || cmds[0] != e.a.cfg.command {
		t.Errorf("logins %v commands %q execs %d", users, cmds, execs)
	}
	_, fp := e.g.importedKey()
	if d := e.g.deletes(); len(d) != 1 || d[0] != fp {
		t.Errorf("deletes %v, want [%s]", d, fp)
	}
	e.noSecretsIn(e.allOutput())
}

func TestRunsAreIndependent(t *testing.T) {
	a := newEnv(t)
	b := newEnv(t)
	if a.run() != 0 || b.run() != 0 {
		t.Fatal("both runs must succeed")
	}
	ka, _ := a.g.importedKey()
	kb, _ := b.g.importedKey()
	if string(ka.Marshal()) == string(kb.Marshal()) {
		t.Error("two runs used the same key pair")
	}
}

func TestDeleteAfterFailure(t *testing.T) {
	cases := []struct {
		name  string
		setup func(e *env)
		want  int
	}{
		{"relay 4047", func(e *env) { e.relay.script(rep(relayStep{closeCode: 4047}, 40)...) }, 203},
		{"relay 4033", func(e *env) { e.relay.script(rep(relayStep{closeCode: 4033}, 40)...) }, 201},
		{"relay protocol error", func(e *env) { e.relay.script(rep(relayStep{wrongFirst: true}, 40)...) }, 203},
		{"host key mismatch", func(e *env) { e.g.hostKeys = []ssh.PublicKey{unrelatedKey(t)} }, 202},
		{"auth refused", func(e *env) { e.sshd.refuse.Store(1000) }, 204},
		{"exec rejected", func(e *env) { e.sshd.rejectExec = true }, 204},
		{"connection dropped", func(e *env) { e.sshd.behavior = dropConnection() }, 206},
		{"no exit status", func(e *env) { e.sshd.behavior = exitMissing() }, 205},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			e := newEnv(t)
			c.setup(e)
			e.wantTool(e.run(), c.want)
			_, fp := e.g.importedKey()
			if d := e.g.deletes(); len(d) != 1 || d[0] != fp {
				t.Errorf("deletes %v, want exactly [%s]", d, fp)
			}
		})
	}
}

func TestNoDeleteBeforeImport(t *testing.T) {
	for name, setup := range map[string]func(*env){
		"token":    func(e *env) { e.g.script("token", 401, -1) },
		"hostkeys": func(e *env) { e.g.attrs = []map[string]string{} },
		"import":   func(e *env) { e.g.script("import", 403, -1) },
	} {
		t.Run(name, func(t *testing.T) {
			e := newEnv(t)
			setup(e)
			if code := e.run(); code < 200 {
				t.Fatalf("exit %d", code)
			}
			if d := e.g.deletes(); len(d) != 0 {
				t.Errorf("deleted %v though nothing was imported", d)
			}
		})
	}
}

func warnings(e *env) []string {
	var out []string
	for _, l := range e.toolLines() {
		if strings.HasPrefix(l, "dilu-gcp-ssh: warning:") {
			out = append(out, l)
		}
	}
	return out
}

func TestDeleteFailureIsWarning(t *testing.T) {
	for _, remote := range []uint32{0, 7} {
		e := newEnv(t)
		e.g.script("delete", 500, -1)
		e.sshd.behavior = exitWith(remote)
		if code := e.run(); code != int(remote) {
			t.Fatalf("remote %d: exit %d, a failed delete must not change it", remote, code)
		}
		if n := len(e.g.deletes()); n != 1 {
			t.Errorf("%d delete attempts, want 1 (never retried)", n)
		}
		if w := warnings(e); len(w) != 1 {
			t.Errorf("%d warnings, want 1: %q", len(w), w)
		}
		if len(e.errorLines()) != 0 {
			t.Errorf("error lines %q", e.errorLines())
		}
	}
}

// The delete has its own context: cancelling the run must not cancel it.
func TestDeleteSurvivesCancel(t *testing.T) {
	e := newEnv(t)
	ctx, cancel := context.WithCancelCause(context.Background())
	defer cancel(nil)
	started := make(chan struct{})
	e.sshd.behavior = hang(started)
	done := make(chan int, 1)
	go func() { done <- e.runCtx(ctx) }()
	<-started
	cancel(signalCause(syscall.SIGTERM))
	<-done
	eventually(t, "delete request", func() bool { return len(e.g.deletes()) == 1 })
	if w := warnings(e); len(w) != 0 {
		t.Errorf("delete warned after a cancel: %q", w)
	}
	for _, r := range e.g.seen() {
		if r.method == "DELETE" && r.auth != "Bearer "+canary.token {
			t.Errorf("delete authorization %q", r.auth)
		}
	}
}

func TestNoSecretInOutput(t *testing.T) {
	leakyMessage := "bad credentials " + canary.token + " for " + canary.username + " " + canary.pemBody[1] + " " + canary.privateKeyID + " " + canary.clientID + " " + testEmail
	scenarios := map[string]func(e *env){
		"happy":             func(e *env) {},
		"token 400 echo":    func(e *env) { e.g.script("token", 400, -1); e.g.echoAssertion = true },
		"token 401":         func(e *env) { e.g.script("token", 401, -1) },
		"attrs 403":         func(e *env) { e.g.script("attrs", 403, -1) },
		"attrs empty":       func(e *env) { e.g.attrs = []map[string]string{} },
		"import 403 leaky":  func(e *env) { e.g.script("import", 403, -1); e.g.importMessage = leakyMessage },
		"import 500 leaky":  func(e *env) { e.g.script("import", 500, -1); e.g.importMessage = leakyMessage },
		"no posix":          func(e *env) { e.g.noPosix = true },
		"delete 500":        func(e *env) { e.g.script("delete", 500, -1) },
		"relay 4033":        func(e *env) { e.relay.script(rep(relayStep{closeCode: 4033}, 40)...) },
		"relay 403":         func(e *env) { e.relay.script(rep(relayStep{status: 403}, 40)...) },
		"relay bad frame":   func(e *env) { e.relay.script(rep(relayStep{lenMismatch: true}, 40)...) },
		"host key mismatch": func(e *env) { e.g.hostKeys = []ssh.PublicKey{unrelatedKey(t)} },
		"auth refused":      func(e *env) { e.sshd.refuse.Store(1000) },
		"exec rejected":     func(e *env) { e.sshd.rejectExec = true },
		"drop":              func(e *env) { e.sshd.behavior = dropConnection() },
		"exit 7":            func(e *env) { e.sshd.behavior = exitWith(7) },
		"exit 256":          func(e *env) { e.sshd.behavior = exitWith(256) },
		"remote stderr":     func(e *env) { e.sshd.behavior = writeBoth("", "remote said nothing secret\n", 1) },
	}
	for name, setup := range scenarios {
		t.Run(name, func(t *testing.T) {
			e := newEnv(t)
			setup(e)
			e.run()
			e.noSecretsIn(e.allOutput())
		})
	}
}

func TestTruncatedKeyJSONNoLeak(t *testing.T) {
	for _, cut := range []int{10, len(canary.saKeyJSON) / 2, len(canary.saKeyJSON) - 3} {
		e := newEnv(t)
		e.a.cfg.saKey = canary.saKeyJSON[:cut]
		if code := e.run(); code < 200 || code > 207 {
			t.Errorf("cut %d: exit %d, want a tool failure", cut, code)
		}
		e.noSecretsIn(e.allOutput())
		if n := e.relay.handshakeCount(); n != 0 {
			t.Errorf("cut %d: relay dialled with a broken key", cut)
		}
	}
}

func panicOnRetry(e *env, value any) {
	e.relay.script(relayStep{status: 503})
	e.a.sleep = func(context.Context, time.Duration) error { panic(value) }
}

func TestPanicExit207(t *testing.T) {
	e := newEnv(t)
	panicOnRetry(e, "boom")
	e.wantTool(e.run(), 207)
	if got := e.errorLines()[0]; got != "dilu-gcp-ssh: error[internal]: unexpected failure" {
		t.Errorf("line %q, want the fixed text", got)
	}
	_, fp := e.g.importedKey()
	if d := e.g.deletes(); len(d) != 1 || d[0] != fp {
		t.Errorf("deletes %v after a panic, want exactly [%s]", d, fp)
	}
}

func TestPanicNoLeak(t *testing.T) {
	for name, value := range map[string]any{
		"string": "panic-canary " + canary.token + " " + string(canary.saKeyJSON),
		"error":  errors.New("panic-canary " + canary.pem),
	} {
		t.Run(name, func(t *testing.T) {
			e := newEnv(t)
			panicOnRetry(e, value)
			e.wantTool(e.run(), 207)
			out := e.allOutput()
			if strings.Contains(out, "panic-canary") || strings.Contains(out, "goroutine ") || strings.Contains(out, ".go:") {
				t.Errorf("panic value or stack printed: %q", out)
			}
			e.noSecretsIn(out)
		})
	}
}

func TestInternalError(t *testing.T) {
	e := newEnv(t)
	e.a.now = func() time.Time { panic("clock broke") }
	e.wantTool(e.run(), 207)
}

func TestNoFilesWritten(t *testing.T) {
	tmp, home, cwd := t.TempDir(), t.TempDir(), t.TempDir()
	t.Setenv("TMPDIR", tmp)
	t.Setenv("HOME", home)
	t.Chdir(cwd)
	for name, setup := range map[string]func(*env){
		"success":  func(e *env) {},
		"failure":  func(e *env) { e.sshd.behavior = exitWith(1) },
		"relay":    func(e *env) { e.relay.script(rep(relayStep{closeCode: 4047}, 40)...) },
		"panic":    func(e *env) { panicOnRetry(e, "boom") },
		"hostkeys": func(e *env) { e.g.attrs = []map[string]string{} },
	} {
		e := newEnv(t)
		setup(e)
		e.run()
		for _, dir := range []string{tmp, home, cwd} {
			ents, err := os.ReadDir(dir)
			if err != nil {
				t.Fatal(err)
			}
			if len(ents) != 0 {
				t.Errorf("%s: %d entries appeared in %s", name, len(ents), dir)
			}
		}
	}
}

// A panic in a goroutine other than the main flow is recovered: the run is cancelled, the fixed
// internal line is the only error line, the key is still deleted, and nothing leaks.
func TestGoroutinePanicExit207(t *testing.T) {
	e := newEnv(t)
	started := make(chan struct{})
	e.sshd.behavior = hang(started)
	e.a.newTicker = func(d time.Duration) (<-chan time.Time, func()) {
		if d == 30*time.Second {
			panic("keepalive-canary " + canary.token)
		}
		return e.tick.New(d)
	}
	e.wantTool(e.run(), 207)
	if lines := e.errorLines(); len(lines) != 1 {
		t.Fatalf("want exactly one error line, got %q", lines)
	}
	if got := e.errorLines()[0]; got != "dilu-gcp-ssh: error[internal]: unexpected failure" {
		t.Errorf("line %q, want the fixed text", got)
	}
	if strings.Contains(e.allOutput(), "keepalive-canary") {
		t.Error("panic value printed")
	}
	_, fp := e.g.importedKey()
	eventually(t, "key deleted", func() bool { d := e.g.deletes(); return len(d) == 1 && d[0] == fp })
}

// Every token a run takes is scrubbed, not only the first one.
func TestLaterTokensScrubbed(t *testing.T) {
	e := newEnv(t)
	const second = "ya29.second-canary-token-9876543210"
	e.a.dialIAP = func(ctx context.Context, a *app, token tokenFunc) (*tunnelConn, error) {
		e.g.mu.Lock()
		e.g.tokenBody = `{"access_token":"` + second + `","token_type":"Bearer","expires_in":3600}`
		e.g.mu.Unlock()
		tok, err := token(ctx)
		if err != nil {
			return nil, err
		}
		return nil, newErr(classTunnel, false, "relay said %s", tok)
	}
	e.wantTool(e.run(), 203)
	if strings.Contains(e.allOutput(), second) {
		t.Errorf("a later token reached the output: %q", e.errorLines())
	}
}
