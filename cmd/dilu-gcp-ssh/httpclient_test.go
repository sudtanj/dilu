package main

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"
)

// otherTLSServer serves a certificate that is not httptest's built-in one, which every httptest TLS
// server shares, so a second server is no proof of a certificate outside the bundle.
func otherTLSServer(t *testing.T) *httptest.Server {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	tmpl := &x509.Certificate{
		SerialNumber: big.NewInt(2),
		Subject:      pkix.Name{CommonName: "other"},
		NotBefore:    time.Now().Add(-time.Hour),
		NotAfter:     time.Now().Add(time.Hour),
		KeyUsage:     x509.KeyUsageDigitalSignature,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		IPAddresses:  []net.IP{net.IPv4(127, 0, 0, 1)},
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	srv := httptest.NewUnstartedServer(http.NotFoundHandler())
	srv.TLS = &tls.Config{Certificates: []tls.Certificate{{Certificate: [][]byte{der}, PrivateKey: key}}}
	srv.StartTLS()
	return srv
}

func writeCA(t *testing.T, srv *httptest.Server) string {
	t.Helper()
	p := filepath.Join(t.TempDir(), "ca.crt")
	b := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: srv.Certificate().Raw})
	if err := os.WriteFile(p, b, 0o600); err != nil {
		t.Fatal(err)
	}
	return p
}

func TestCAFileMissingFailsClosed(t *testing.T) {
	dir := t.TempDir()
	empty := filepath.Join(dir, "empty.crt")
	garbage := filepath.Join(dir, "garbage.crt")
	if err := os.WriteFile(empty, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(garbage, []byte("not a certificate\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	// A usable system or environment bundle must not rescue a bad file.
	srv := httptest.NewTLSServer(http.NotFoundHandler())
	defer srv.Close()
	t.Setenv("SSL_CERT_FILE", writeCA(t, srv))
	t.Setenv("SSL_CERT_DIR", dir)

	for name, path := range map[string]string{
		"missing": filepath.Join(dir, "absent.crt"),
		"empty":   empty,
		"garbage": garbage,
		"dir":     dir,
	} {
		t.Run(name, func(t *testing.T) {
			api, ws, err := newHTTPClients(path)
			if err == nil || api != nil || ws != nil {
				t.Fatalf("want an error and no clients, got %v %v %v", api, ws, err)
			}
		})
	}
}

func TestClientConfiguration(t *testing.T) {
	srv := httptest.NewTLSServer(http.NotFoundHandler())
	defer srv.Close()
	api, ws, err := newHTTPClients(writeCA(t, srv))
	if err != nil {
		t.Fatal(err)
	}
	if api.Timeout != 15*time.Second {
		t.Errorf("api timeout %v, want 15s", api.Timeout)
	}
	if ws.Timeout != 0 {
		t.Errorf("ws client must have no timeout, got %v", ws.Timeout)
	}
	for name, c := range map[string]*http.Client{"api": api, "ws": ws} {
		tr, ok := c.Transport.(*http.Transport)
		if !ok {
			t.Fatalf("%s: transport is %T", name, c.Transport)
		}
		if tr.Proxy != nil {
			t.Errorf("%s: proxy function set", name)
		}
		if !tr.DisableKeepAlives || tr.ForceAttemptHTTP2 {
			t.Errorf("%s: keep-alives %v, http2 %v", name, !tr.DisableKeepAlives, tr.ForceAttemptHTTP2)
		}
		if tr.TLSClientConfig == nil || tr.TLSClientConfig.MinVersion != tls.VersionTLS12 || tr.TLSClientConfig.InsecureSkipVerify {
			t.Errorf("%s: bad TLS config %+v", name, tr.TLSClientConfig)
		}
		if c.CheckRedirect == nil {
			t.Errorf("%s: redirects not disabled", name)
		}
	}
}

func TestRedirectNotFollowed(t *testing.T) {
	var hits atomic.Int32
	target := httptest.NewTLSServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) { hits.Add(1) }))
	defer target.Close()
	first := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, target.URL+"/stolen", http.StatusFound)
	}))
	defer first.Close()
	// One bundle holding both certificates, so only the redirect policy can stop the follow-up.
	p := filepath.Join(t.TempDir(), "ca.crt")
	var b []byte
	for _, s := range []*httptest.Server{first, target} {
		b = append(b, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: s.Certificate().Raw})...)
	}
	if err := os.WriteFile(p, b, 0o600); err != nil {
		t.Fatal(err)
	}
	api, ws, err := newHTTPClients(p)
	if err != nil {
		t.Fatal(err)
	}
	for name, c := range map[string]*http.Client{"api": api, "ws": ws} {
		req, _ := http.NewRequest(http.MethodGet, first.URL, nil)
		req.Header.Set("Authorization", "Bearer canary")
		resp, err := c.Do(req)
		if err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		resp.Body.Close()
		if resp.StatusCode != http.StatusFound {
			t.Errorf("%s: status %d, want the 302 itself", name, resp.StatusCode)
		}
	}
	if n := hits.Load(); n != 0 {
		t.Errorf("redirect target saw %d requests", n)
	}
}

func TestNoProxyUsed(t *testing.T) {
	var viaProxy atomic.Int32
	proxy := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) { viaProxy.Add(1) }))
	defer proxy.Close()
	for _, k := range []string{"HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy", "ALL_PROXY", "all_proxy"} {
		t.Setenv(k, proxy.URL)
	}
	t.Setenv("NO_PROXY", "")
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(http.StatusNoContent) }))
	defer srv.Close()
	api, ws, err := newHTTPClients(writeCA(t, srv))
	if err != nil {
		t.Fatal(err)
	}
	for name, c := range map[string]*http.Client{"api": api, "ws": ws} {
		resp, err := c.Get(srv.URL)
		if err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		resp.Body.Close()
	}
	if n := viaProxy.Load(); n != 0 {
		t.Errorf("proxy saw %d requests", n)
	}
}

func TestOnlyBundleRootsTrusted(t *testing.T) {
	trusted := httptest.NewTLSServer(http.NotFoundHandler())
	defer trusted.Close()
	other := otherTLSServer(t)
	defer other.Close()
	api, ws, err := newHTTPClients(writeCA(t, trusted))
	if err != nil {
		t.Fatal(err)
	}
	for name, c := range map[string]*http.Client{"api": api, "ws": ws} {
		if resp, err := c.Get(other.URL); err == nil {
			resp.Body.Close()
			t.Errorf("%s: a certificate outside the bundle was accepted", name)
		}
		resp, err := c.Get(trusted.URL)
		if err != nil {
			t.Errorf("%s: %v", name, err)
			continue
		}
		resp.Body.Close()
	}
}
