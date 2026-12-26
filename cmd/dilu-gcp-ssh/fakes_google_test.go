package main

import (
	"crypto"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"strings"
	"sync"
	"testing"

	"golang.org/x/crypto/ssh"
)

const (
	testProject = "placeholder-project"
	testZone    = "us-central1-a"
	testVM      = "placeholder-vm"
	testEmail   = "ci-deploy@placeholder-project.iam.gserviceaccount.com"
)

// canary holds the strings that must never appear in tool output. They exist only in the fakes.
var canary struct {
	saKeyJSON    []byte
	saKeyRSA     *rsa.PrivateKey
	pem          string
	pemBody      []string
	privateKeyID string
	clientID     string
	token        string
	username     string
	assertion    string
}

func TestMain(m *testing.M) {
	k, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		panic(err)
	}
	der, err := x509.MarshalPKCS8PrivateKey(k)
	if err != nil {
		panic(err)
	}
	canary.saKeyRSA = k
	canary.pem = string(pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der}))
	for _, l := range strings.Split(strings.TrimSpace(canary.pem), "\n") {
		if !strings.HasPrefix(l, "-----") {
			canary.pemBody = append(canary.pemBody, l)
		}
	}
	canary.privateKeyID = "canary-private-key-id-0123456789abcdef"
	canary.clientID = "100000000000000canaryclientid"
	canary.token = "ya29.canary-access-token-0123456789"
	canary.username = "sa_canary_posix_user_4242"
	canary.assertion = "canary-assertion"
	canary.saKeyJSON = saKeyJSON(testEmail, "https://oauth2.googleapis.com/token")
	os.Exit(m.Run())
}

func saKeyJSON(email, tokenURI string) []byte {
	b, err := json.Marshal(map[string]string{
		"type":           "service_account",
		"project_id":     testProject,
		"private_key_id": canary.privateKeyID,
		"private_key":    canary.pem,
		"client_email":   email,
		"client_id":      canary.clientID,
		"token_uri":      tokenURI,
	})
	if err != nil {
		panic(err)
	}
	return b
}

type seenReq struct {
	method, host, path, rawQuery, auth string
	body                               []byte
}

type failPlan struct{ status, n int }

type fakeGoogle struct {
	srv *httptest.Server
	mu  sync.Mutex

	reqs []seenReq
	fail map[string]*failPlan // token, import, attrs, delete: first n calls answer status (n<0: always)

	// token endpoint
	tokenBody     string // when set, sent as the 200 body
	echoAssertion bool   // failing token answers put the JWT assertion in the body

	// guest attributes
	attrs     []map[string]string // items; nil means "use hostKeys"
	attrsBody string              // raw 200 body override
	hostKeys  []ssh.PublicKey     // served as ssh-ed25519 items

	// import
	noPosix       bool
	noPrimary     bool
	keyEcho       string // appended to our key in the response, e.g. " comment\n"
	dropOurKey    bool
	imported      ssh.PublicKey
	importedLine  string
	importBody    map[string]any
	fingerprint   string
	deleted       []string
	tokenRequests int
	lastAssertion string
	importMessage string
}

func newFakeGoogle(t *testing.T) *fakeGoogle {
	g := &fakeGoogle{fail: map[string]*failPlan{}}
	g.srv = httptest.NewServer(http.HandlerFunc(g.handle))
	t.Cleanup(g.srv.Close)
	return g
}

func (g *fakeGoogle) tokenURL() string { return g.srv.URL + "/token" }

func (g *fakeGoogle) script(name string, status, n int) {
	g.mu.Lock()
	defer g.mu.Unlock()
	g.fail[name] = &failPlan{status, n}
}

func (g *fakeGoogle) failing(name string) (int, bool) {
	p := g.fail[name]
	if p == nil || p.n == 0 {
		return 0, false
	}
	if p.n > 0 {
		p.n--
	}
	return p.status, true
}

func (g *fakeGoogle) seen() []seenReq {
	g.mu.Lock()
	defer g.mu.Unlock()
	return append([]seenReq(nil), g.reqs...)
}

func (g *fakeGoogle) count(method, pathContains string) int {
	n := 0
	for _, r := range g.seen() {
		if r.method == method && strings.Contains(r.path, pathContains) {
			n++
		}
	}
	return n
}

func (g *fakeGoogle) handle(w http.ResponseWriter, r *http.Request) {
	body, _ := io.ReadAll(io.LimitReader(r.Body, 1<<20))
	g.mu.Lock()
	defer g.mu.Unlock()
	g.reqs = append(g.reqs, seenReq{r.Method, r.Host, r.URL.Path, r.URL.RawQuery, r.Header.Get("Authorization"), body})
	switch {
	case r.URL.Path == "/token":
		g.token(w, body)
	case strings.HasSuffix(r.URL.Path, "/getGuestAttributes"):
		g.guestAttrs(w, r)
	case strings.HasSuffix(r.URL.Path, ":importSshPublicKey"):
		g.importKey(w, r, body)
	case r.Method == http.MethodDelete && strings.Contains(r.URL.Path, "/sshPublicKeys/"):
		g.deleteKey(w, r)
	default:
		http.NotFound(w, r)
	}
}

func (g *fakeGoogle) token(w http.ResponseWriter, body []byte) {
	g.tokenRequests++
	form, _ := url.ParseQuery(string(body))
	assertion := form.Get("assertion")
	g.lastAssertion = assertion
	if st, ok := g.failing("token"); ok {
		msg := `{"error":"invalid_grant","error_description":"Invalid JWT"}`
		if g.echoAssertion {
			msg = fmt.Sprintf(`{"error":"invalid_grant","error_description":"bad assertion %s"}`, assertion)
		}
		http.Error(w, msg, st)
		return
	}
	if err := verifyAssertion(assertion, g.tokenURL()); err != nil {
		http.Error(w, `{"error":"invalid_grant","error_description":"`+err.Error()+`"}`, http.StatusBadRequest)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	if g.tokenBody != "" {
		_, _ = io.WriteString(w, g.tokenBody)
		return
	}
	fmt.Fprintf(w, `{"access_token":%q,"token_type":"Bearer","expires_in":3600}`, canary.token)
}

func verifyAssertion(a, aud string) error {
	parts := strings.Split(a, ".")
	if len(parts) != 3 {
		return fmt.Errorf("malformed assertion")
	}
	sig, err := base64.RawURLEncoding.DecodeString(parts[2])
	if err != nil {
		return err
	}
	sum := sha256.Sum256([]byte(parts[0] + "." + parts[1]))
	if err := rsa.VerifyPKCS1v15(&canary.saKeyRSA.PublicKey, crypto.SHA256, sum[:], sig); err != nil {
		return fmt.Errorf("bad signature")
	}
	raw, err := base64.RawURLEncoding.DecodeString(parts[1])
	if err != nil {
		return err
	}
	var c struct {
		Iss, Scope, Aud string
		Exp, Iat        int64
	}
	if err := json.Unmarshal(raw, &c); err != nil {
		return err
	}
	if c.Iss != testEmail || !strings.Contains(c.Scope, "cloud-platform") || c.Aud != aud || c.Exp <= c.Iat {
		return fmt.Errorf("bad claims")
	}
	return nil
}

func (g *fakeGoogle) guestAttrs(w http.ResponseWriter, r *http.Request) {
	want := fmt.Sprintf("/projects/%s/zones/%s/instances/%s/getGuestAttributes", testProject, testZone, testVM)
	if !strings.HasSuffix(r.URL.Path, want) || r.URL.Query().Get("queryPath") != "hostkeys/" || r.Header.Get("Authorization") != "Bearer "+canary.token {
		http.Error(w, `{"error":{"status":"INVALID_ARGUMENT","message":"bad request"}}`, http.StatusBadRequest)
		return
	}
	if st, ok := g.failing("attrs"); ok {
		http.Error(w, fmt.Sprintf(`{"error":{"status":"X%d","message":"attrs failure"}}`, st), st)
		return
	}
	if g.attrsBody != "" {
		_, _ = io.WriteString(w, g.attrsBody)
		return
	}
	items := g.attrs
	if items == nil {
		for _, k := range g.hostKeys {
			items = append(items, map[string]string{
				"namespace": "hostkeys", "key": k.Type(), "value": base64.StdEncoding.EncodeToString(k.Marshal()),
			})
		}
	}
	_ = json.NewEncoder(w).Encode(map[string]any{"queryValue": map[string]any{"items": items}})
}

func fingerprintOf(k ssh.PublicKey) string {
	sum := sha256.Sum256(k.Marshal())
	return hex.EncodeToString(sum[:])
}

func (g *fakeGoogle) importKey(w http.ResponseWriter, r *http.Request, body []byte) {
	if st, ok := g.failing("import"); ok {
		msg := "import failure"
		if g.importMessage != "" {
			msg = g.importMessage
		}
		body, _ := json.Marshal(map[string]any{"error": map[string]string{"status": "PERMISSION_DENIED", "message": msg}})
		http.Error(w, string(body), st)
		return
	}
	want := "/users/" + testEmail + ":importSshPublicKey"
	if !strings.HasSuffix(r.URL.Path, want) || r.URL.Query().Get("projectId") != testProject {
		http.Error(w, `{"error":{"status":"INVALID_ARGUMENT","message":"bad import"}}`, http.StatusBadRequest)
		return
	}
	var req struct{ Key, ExpirationTimeUsec string }
	if err := json.Unmarshal(body, &req); err != nil {
		http.Error(w, "{}", http.StatusBadRequest)
		return
	}
	pub, _, _, _, err := ssh.ParseAuthorizedKey([]byte(req.Key))
	if err != nil {
		http.Error(w, "{}", http.StatusBadRequest)
		return
	}
	g.imported, g.importedLine = pub, req.Key
	g.importBody = map[string]any{"key": req.Key, "expirationTimeUsec": req.ExpirationTimeUsec}
	g.fingerprint = fingerprintOf(pub)

	decoyPub, _, _ := ed25519.GenerateKey(rand.Reader)
	decoy, _ := ssh.NewPublicKey(decoyPub)
	keys := map[string]any{
		fingerprintOf(decoy): map[string]string{"key": string(ssh.MarshalAuthorizedKey(decoy)), "fingerprint": fingerprintOf(decoy)},
	}
	if !g.dropOurKey {
		line := strings.TrimSuffix(string(ssh.MarshalAuthorizedKey(pub)), "\n") + g.keyEcho
		keys[g.fingerprint] = map[string]string{"key": line, "fingerprint": g.fingerprint, "expirationTimeUsec": req.ExpirationTimeUsec}
	}
	profile := map[string]any{"name": "users/x", "sshPublicKeys": keys}
	switch {
	case g.noPosix:
	case g.noPrimary:
		profile["posixAccounts"] = []map[string]any{{"username": "other", "primary": false}}
	default:
		profile["posixAccounts"] = []map[string]any{
			{"username": "decoy-user", "primary": false},
			{"username": canary.username, "primary": true},
		}
	}
	_ = json.NewEncoder(w).Encode(map[string]any{"loginProfile": profile})
}

func (g *fakeGoogle) deleteKey(w http.ResponseWriter, r *http.Request) {
	i := strings.LastIndex(r.URL.Path, "/sshPublicKeys/")
	g.deleted = append(g.deleted, r.URL.Path[i+len("/sshPublicKeys/"):])
	if st, ok := g.failing("delete"); ok {
		http.Error(w, `{"error":{"status":"INTERNAL","message":"delete failure"}}`, st)
		return
	}
	_, _ = io.WriteString(w, "{}")
}

func (g *fakeGoogle) deletes() []string {
	g.mu.Lock()
	defer g.mu.Unlock()
	return append([]string(nil), g.deleted...)
}

func (g *fakeGoogle) importedKey() (ssh.PublicKey, string) {
	g.mu.Lock()
	defer g.mu.Unlock()
	return g.imported, g.fingerprint
}

func (g *fakeGoogle) imports() []seenReq {
	var out []seenReq
	for _, r := range g.seen() {
		if strings.HasSuffix(r.path, ":importSshPublicKey") {
			out = append(out, r)
		}
	}
	return out
}

