package main

import (
	"encoding/base64"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
)

func TestTokenFailure(t *testing.T) {
	for _, status := range []int{400, 401} {
		t.Run(strconv.Itoa(status), func(t *testing.T) {
			e := newEnv(t)
			e.g.script("token", status, -1)
			e.wantTool(e.run(), 201)
			if n := e.g.tokenRequests; n != 1 {
				t.Errorf("%d token requests, want 1 (no retry)", n)
			}
			if len(e.g.imports()) != 0 || e.relay.handshakeCount() != 0 {
				t.Error("nothing may run after a failed token exchange")
			}
		})
	}
}

func TestImport403NoRetry(t *testing.T) {
	e := newEnv(t)
	e.g.script("import", 403, -1)
	e.wantTool(e.run(), 201)
	if n := len(e.g.imports()); n != 1 {
		t.Errorf("%d import requests, want 1", n)
	}
	if e.relay.handshakeCount() != 0 || len(e.clk.slept()) != 0 {
		t.Error("no relay dial and no sleep after a 403")
	}
	if len(e.g.deletes()) != 0 {
		t.Error("nothing was imported, so nothing is deleted")
	}
}

func TestImport3xxIsAuthError(t *testing.T) {
	e := newEnv(t)
	e.g.script("import", 302, -1)
	e.wantTool(e.run(), 201)
	if !strings.Contains(e.errorLines()[0], "302") {
		t.Errorf("want the status named: %q", e.errorLines()[0])
	}
	if n := len(e.g.imports()); n != 1 {
		t.Errorf("redirect followed or retried: %d import requests", n)
	}
}

func TestTransient503ThenOK(t *testing.T) {
	for _, stage := range []string{"token", "attrs", "import"} {
		for _, status := range []int{503, 429} {
			t.Run(stage+"-"+strconv.Itoa(status), func(t *testing.T) {
				e := newEnv(t)
				e.g.script(stage, status, 2)
				if code := e.run(); code != 0 {
					t.Fatalf("exit %d\n%s", code, e.errb.String())
				}
				if got := e.clk.slept(); len(got) != 2 {
					t.Errorf("sleeps %v, want two", got)
				}
			})
		}
	}
}

func TestTransientForeverFailsWithinBudget(t *testing.T) {
	e := newEnv(t)
	e.g.script("attrs", 503, -1)
	code := e.run()
	if code == 0 || code < 200 {
		t.Fatalf("exit %d, want a tool failure", code)
	}
	if total := sum(e.clk.slept()); total > 60*time.Second {
		t.Errorf("slept %v, over the 60s budget", total)
	}
	if len(e.g.imports()) != 0 {
		t.Error("no import before host keys")
	}
}

func hostKeyItem(key, value string) map[string]string {
	return map[string]string{"namespace": "hostkeys", "key": key, "value": value}
}

func b64(k ssh.PublicKey) string { return base64.StdEncoding.EncodeToString(k.Marshal()) }

func TestHostKeysUnusable(t *testing.T) {
	e0 := newEnv(t)
	good := b64(e0.sshd.hostKey.PublicKey())
	cases := []struct {
		name  string
		setup func(g *fakeGoogle)
		want  int
	}{
		{"empty", func(g *fakeGoogle) { g.attrs = []map[string]string{} }, 202},
		{"404", func(g *fakeGoogle) { g.script("attrs", 404, -1) }, 202},
		{"403", func(g *fakeGoogle) { g.script("attrs", 403, -1) }, 201},
		{"unparsable", func(g *fakeGoogle) { g.attrs = []map[string]string{hostKeyItem("ssh-ed25519", "!!not-base64!!")} }, 202},
		{"truncated blob", func(g *fakeGoogle) { g.attrs = []map[string]string{hostKeyItem("ssh-ed25519", good[:20])} }, 202},
		{"empty value", func(g *fakeGoogle) { g.attrs = []map[string]string{hostKeyItem("ssh-ed25519", "")} }, 202},
		{"blank value", func(g *fakeGoogle) { g.attrs = []map[string]string{hostKeyItem("ssh-ed25519", " \t ")} }, 202},
		{"rsa only", func(g *fakeGoogle) { g.attrs = []map[string]string{hostKeyItem("ssh-rsa", good)} }, 202},
		{"ecdsa only", func(g *fakeGoogle) { g.attrs = []map[string]string{hostKeyItem("ecdsa-sha2-nistp256", good)} }, 202},
		{"certificate only", func(g *fakeGoogle) {
			g.attrs = []map[string]string{hostKeyItem("ssh-ed25519-cert-v01@openssh.com", good)}
		}, 202},
		{"no queryValue", func(g *fakeGoogle) { g.attrsBody = `{}` }, 202},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			e := newEnv(t)
			c.setup(e.g)
			e.wantTool(e.run(), c.want)
			if len(e.g.imports()) != 0 {
				t.Error("a key was imported before host keys were usable")
			}
			if e.relay.handshakeCount() != 0 {
				t.Error("relay dialled without host keys")
			}
		})
	}
}

func TestHostKeyEmptyValue(t *testing.T) {
	e := newEnv(t)
	e.g.attrs = []map[string]string{hostKeyItem("ssh-ed25519", ""), hostKeyItem("ssh-ed25519", "   ")}
	e.wantTool(e.run(), 202)
}

func TestHostKeyNonEd25519Skipped(t *testing.T) {
	e := newEnv(t)
	good := b64(e.sshd.hostKey.PublicKey())
	e.g.attrs = []map[string]string{
		hostKeyItem("ssh-rsa", "AAAAB3NzaC1yc2E"),
		hostKeyItem("ecdsa-sha2-nistp256", "AAAA"),
		hostKeyItem("ssh-ed25519-cert-v01@openssh.com", "AAAA"),
		hostKeyItem("ssh-ed25519", good+" trailing-comment"),
	}
	if code := e.run(); code != 0 {
		t.Fatalf("exit %d\n%s", code, e.errb.String())
	}
}

func TestHostKeyValueMayHaveTrailingFields(t *testing.T) {
	e := newEnv(t)
	e.g.attrs = []map[string]string{hostKeyItem("ssh-ed25519", b64(e.sshd.hostKey.PublicKey())+"\n")}
	if code := e.run(); code != 0 {
		t.Fatalf("exit %d\n%s", code, e.errb.String())
	}
}

func TestImportExpiryFiveMinutes(t *testing.T) {
	e := newEnv(t)
	start := e.clk.Now()
	if code := e.run(); code != 0 {
		t.Fatalf("exit %d\n%s", code, e.errb.String())
	}
	imps := e.g.imports()
	if len(imps) != 1 {
		t.Fatalf("%d imports", len(imps))
	}
	var body struct {
		Key                string `json:"key"`
		ExpirationTimeUsec string `json:"expirationTimeUsec"`
	}
	if err := json.Unmarshal(imps[0].body, &body); err != nil {
		t.Fatalf("body %q: %v", imps[0].body, err)
	}
	usec, err := strconv.ParseInt(body.ExpirationTimeUsec, 10, 64)
	if err != nil {
		t.Fatalf("expirationTimeUsec must be a decimal string: %q", body.ExpirationTimeUsec)
	}
	ahead := time.UnixMicro(usec).Sub(start)
	if ahead < 4*time.Minute || ahead > 6*time.Minute {
		t.Errorf("expiry %v ahead, want 4 to 6 minutes", ahead)
	}
	if !strings.HasPrefix(body.Key, "ssh-ed25519 ") {
		t.Errorf("key %q is not an ssh-ed25519 line", body.Key)
	}
	if !strings.Contains(imps[0].rawQuery, "projectId="+testProject) {
		t.Errorf("query %q lacks projectId", imps[0].rawQuery)
	}
	if imps[0].auth != "Bearer "+canary.token {
		t.Errorf("authorization %q", imps[0].auth)
	}
}

func TestImportMatchByKeyBlob(t *testing.T) {
	e := newEnv(t)
	e.g.keyEcho = " comment-added-by-google\n"
	if code := e.run(); code != 0 {
		t.Fatalf("exit %d\n%s", code, e.errb.String())
	}
	_, fp := e.g.importedKey()
	if d := e.g.deletes(); len(d) != 1 || d[0] != fp {
		t.Errorf("deleted %v, want exactly our fingerprint %s (not the decoy)", d, fp)
	}
}

func TestImportResponseWithoutOurKey(t *testing.T) {
	e := newEnv(t)
	e.g.dropOurKey = true
	e.wantTool(e.run(), 201)
	if e.relay.handshakeCount() != 0 {
		t.Error("relay dialled without a confirmed key")
	}
}

func TestOSLoginNoPrimaryAccount(t *testing.T) {
	for name, set := range map[string]func(*fakeGoogle){
		"no posix accounts": func(g *fakeGoogle) { g.noPosix = true },
		"none primary":      func(g *fakeGoogle) { g.noPrimary = true },
	} {
		t.Run(name, func(t *testing.T) {
			e := newEnv(t)
			set(e.g)
			e.wantTool(e.run(), 201)
			if e.relay.handshakeCount() != 0 {
				t.Error("relay dialled without a username")
			}
		})
	}
}

func TestTokenURIIgnored(t *testing.T) {
	var hits atomic.Int32
	other := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) { hits.Add(1) }))
	defer other.Close()
	e := newEnv(t)
	e.a.cfg.saKey = saKeyJSON(testEmail, other.URL+"/token")
	if code := e.run(); code != 0 {
		t.Fatalf("exit %d\n%s", code, e.errb.String())
	}
	if n := hits.Load(); n != 0 {
		t.Errorf("the key's token_uri received %d requests", n)
	}
}

func TestOAuthErrorBodyNoLeak(t *testing.T) {
	e := newEnv(t)
	e.g.script("token", 400, -1)
	e.g.echoAssertion = true
	e.wantTool(e.run(), 201)
	e.noSecretsIn(e.allOutput())
	if !strings.Contains(e.errorLines()[0], "invalid_grant") {
		t.Errorf("want the OAuth error code in %q", e.errorLines()[0])
	}
	if strings.Contains(e.errorLines()[0], "Response:") {
		t.Error("raw RetrieveError text printed")
	}
}

func TestGoogleRequestsCarryBearerToken(t *testing.T) {
	e := newEnv(t)
	if code := e.run(); code != 0 {
		t.Fatalf("exit %d", code)
	}
	for _, r := range e.g.seen() {
		if r.path != "/token" && r.auth != "Bearer "+canary.token {
			t.Errorf("%s %s sent authorization %q", r.method, r.path, r.auth)
		}
	}
}
