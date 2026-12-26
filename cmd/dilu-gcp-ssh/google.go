package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"

	"golang.org/x/crypto/ssh"
	"golang.org/x/oauth2"
	"golang.org/x/oauth2/google"
)

const (
	tokenScope      = "https://www.googleapis.com/auth/cloud-platform"
	keyLifetime     = 5 * time.Minute
	maxResponseBody = 1 << 20
	maxErrorBody    = 4096
)

type tokenFunc func(context.Context) (string, error)

// loginInfo is what the OS Login import tells us: who to log in as and which key to delete later.
type loginInfo struct {
	username    string
	fingerprint string
}

// fetchToken exchanges the service account key for an access token. It builds the config from the key
// but takes the token URL from the endpoints, so the key cannot choose where its signed JWT goes.
func (a *app) fetchToken(ctx context.Context) (string, error) {
	jc, err := google.JWTConfigFromJSON(a.cfg.saKey, tokenScope)
	if err != nil {
		return "", newErr(classUsage, false, "GCP_SA_KEY is not a usable service account key")
	}
	jc.TokenURL = a.ep.tokenURL
	tok, err := jc.TokenSource(context.WithValue(ctx, oauth2.HTTPClient, a.api)).Token()
	var re *oauth2.RetrieveError
	var ue *url.Error
	switch {
	case err == nil:
		return tok.AccessToken, nil
	case errors.As(err, &re):
		// RetrieveError.Error embeds the whole response body, so only two parsed fields are used.
		var body struct {
			Error       string `json:"error"`
			Description string `json:"error_description"`
		}
		_ = json.Unmarshal(re.Body, &body)
		msg := fmt.Sprintf("token exchange: HTTP %d", re.Response.StatusCode)
		if body.Error != "" {
			msg += " " + clean(body.Error, 60)
		}
		if body.Description != "" {
			msg += ": " + clean(body.Description, 200)
		}
		return "", &toolErr{class: classAuth, msg: msg, transient: retryableStatus(re.Response.StatusCode)}
	case errors.As(err, &ue) || strings.HasPrefix(err.Error(), "oauth2: cannot fetch token"):
		return "", newErr(classTunnel, true, "token exchange: network error")
	}
	return "", newErr(classUsage, false, "GCP_SA_KEY could not sign a token request")
}

func retryableStatus(status int) bool { return status == http.StatusTooManyRequests || status >= 500 }

// call sends one authenticated request and decodes a 2xx JSON body into out (when out is not nil).
// A failure is a *toolErr: 401, 403 and 3xx are auth errors, 429 and 5xx are transient, anything else
// gets class other. Only the status and Google's error status and message reach the text.
func (a *app) call(ctx context.Context, what string, other class, method, target, token string, body []byte, out any) error {
	req, err := http.NewRequestWithContext(ctx, method, target, bytes.NewReader(body))
	if err != nil {
		return newErr(classInternal, false, "%s: bad request", what)
	}
	req.Header.Set("Authorization", "Bearer "+token)
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := a.api.Do(req)
	if err != nil {
		return newErr(classTunnel, true, "%s: network error", what)
	}
	defer resp.Body.Close()

	if resp.StatusCode/100 == 2 {
		if out == nil {
			return nil
		}
		data, err := io.ReadAll(io.LimitReader(resp.Body, maxResponseBody))
		if err != nil {
			return newErr(classTunnel, true, "%s: network error", what)
		}
		if json.Unmarshal(data, out) != nil {
			return newErr(other, false, "%s: unreadable response", what)
		}
		return nil
	}

	data, _ := io.ReadAll(io.LimitReader(resp.Body, maxErrorBody))
	var e struct {
		Error struct {
			Status  string `json:"status"`
			Message string `json:"message"`
		} `json:"error"`
	}
	_ = json.Unmarshal(data, &e)
	msg := fmt.Sprintf("%s: HTTP %d", what, resp.StatusCode)
	if s := clean(e.Error.Status, 40); s != "" {
		msg += " " + s
	}
	if m := clean(e.Error.Message, 200); m != "" {
		msg += ": " + m
	}
	c := other
	if resp.StatusCode == http.StatusUnauthorized || resp.StatusCode == http.StatusForbidden || resp.StatusCode/100 == 3 {
		c = classAuth
	}
	return &toolErr{class: c, msg: msg, transient: retryableStatus(resp.StatusCode)}
}

// hostKeys returns the ssh-ed25519 host keys the VM published in its guest attributes.
func (a *app) hostKeys(ctx context.Context, token string) ([]ssh.PublicKey, error) {
	target := fmt.Sprintf("%s/projects/%s/zones/%s/instances/%s/getGuestAttributes?%s",
		a.ep.computeBase, url.PathEscape(a.cfg.project), url.PathEscape(a.cfg.zone), url.PathEscape(a.cfg.vm),
		url.Values{"queryPath": {"hostkeys/"}}.Encode())
	var resp struct {
		QueryValue struct {
			Items []struct {
				Key   string `json:"key"`
				Value string `json:"value"`
			} `json:"items"`
		} `json:"queryValue"`
	}
	if err := a.call(ctx, "guest attributes", classHostKey, http.MethodGet, target, token, nil, &resp); err != nil {
		return nil, err
	}
	var keys []ssh.PublicKey
	for _, item := range resp.QueryValue.Items {
		fields := strings.Fields(item.Value)
		if item.Key != ssh.KeyAlgoED25519 || len(fields) == 0 {
			continue
		}
		pub, _, _, _, err := ssh.ParseAuthorizedKey([]byte(item.Key + " " + fields[0]))
		if err == nil && pub.Type() == ssh.KeyAlgoED25519 {
			keys = append(keys, pub)
		}
	}
	if len(keys) == 0 {
		return nil, newErr(classHostKey, false, "no ssh-ed25519 host key in guest attributes (is enable-guest-attributes TRUE, and has the VM restarted since?)")
	}
	return keys, nil
}

// importKey registers pub for the service account with a short expiry and returns the POSIX user and
// the fingerprint of our key. The user comes from the response, never from the email.
func (a *app) importKey(ctx context.Context, token string, pub ssh.PublicKey) (loginInfo, error) {
	body, err := json.Marshal(map[string]string{
		"key":                strings.TrimSpace(string(ssh.MarshalAuthorizedKey(pub))),
		"expirationTimeUsec": strconv.FormatInt(a.now().Add(keyLifetime).UnixMicro(), 10),
	})
	if err != nil {
		return loginInfo{}, newErr(classInternal, false, "OS Login import: bad request")
	}
	target := fmt.Sprintf("%s/users/%s:importSshPublicKey?%s",
		a.ep.osLoginBase, url.PathEscape(a.cfg.saEmail), url.Values{"projectId": {a.cfg.project}}.Encode())
	var resp struct {
		LoginProfile struct {
			PosixAccounts []struct {
				Username string `json:"username"`
				Primary  bool   `json:"primary"`
			} `json:"posixAccounts"`
			SSHPublicKeys map[string]struct {
				Key         string `json:"key"`
				Fingerprint string `json:"fingerprint"`
			} `json:"sshPublicKeys"`
		} `json:"loginProfile"`
	}
	if err := a.call(ctx, "OS Login import", classAuth, http.MethodPost, target, token, body, &resp); err != nil {
		return loginInfo{}, err
	}
	// The key exists in OS Login now. If the response turns out unusable we can still delete it: the
	// fingerprint is the hex SHA-256 of the key blob.
	sum := sha256.Sum256(pub.Marshal())
	info := loginInfo{fingerprint: hex.EncodeToString(sum[:])}
	for _, acct := range resp.LoginProfile.PosixAccounts {
		if acct.Primary && acct.Username != "" {
			info.username = acct.Username
			break
		}
	}
	if info.username == "" {
		return info, newErr(classAuth, false, "OS Login returned no primary POSIX account")
	}
	// Compare key blobs: Google may add a comment or newline to the key string.
	for name, k := range resp.LoginProfile.SSHPublicKeys {
		listed, _, _, _, err := ssh.ParseAuthorizedKey([]byte(k.Key))
		if err == nil && bytes.Equal(listed.Marshal(), pub.Marshal()) {
			info.fingerprint = k.Fingerprint
			if info.fingerprint == "" {
				info.fingerprint = name
			}
			return info, nil
		}
	}
	return info, newErr(classAuth, false, "OS Login response does not list the imported key")
}

func (a *app) deleteKey(ctx context.Context, token, fingerprint string) error {
	target := fmt.Sprintf("%s/users/%s/sshPublicKeys/%s", a.ep.osLoginBase, url.PathEscape(a.cfg.saEmail), url.PathEscape(fingerprint))
	return a.call(ctx, "OS Login delete", classAuth, http.MethodDelete, target, token, nil, nil)
}
