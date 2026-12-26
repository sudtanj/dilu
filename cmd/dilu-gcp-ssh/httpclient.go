package main

import (
	"crypto/tls"
	"crypto/x509"
	"net"
	"net/http"
	"os"
	"time"
)

const caBundle = "/etc/ssl/certs/ca-certificates.crt"

// newHTTPClients builds the one client configuration used for all egress. Roots come only from caFile:
// a missing or empty bundle is an error, never a fallback to other roots. No proxy and no redirects, so
// neither the environment nor a response can steer a request that carries a token.
func newHTTPClients(caFile string) (api, ws *http.Client, err error) {
	pem, err := os.ReadFile(caFile)
	pool := x509.NewCertPool()
	if err != nil || !pool.AppendCertsFromPEM(pem) {
		return nil, nil, newErr(classInternal, false, "no CA bundle")
	}
	client := func(timeout time.Duration) *http.Client {
		return &http.Client{
			Timeout: timeout,
			Transport: &http.Transport{
				Proxy:               nil,
				DialContext:         (&net.Dialer{Timeout: 15 * time.Second}).DialContext,
				TLSClientConfig:     &tls.Config{MinVersion: tls.VersionTLS12, RootCAs: pool},
				TLSHandshakeTimeout: 15 * time.Second,
				DisableKeepAlives:   true,
				ForceAttemptHTTP2:   false,
			},
			CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
		}
	}
	// The websocket dial rejects a client timeout; context deadlines bound it instead.
	return client(15 * time.Second), client(0), nil
}
