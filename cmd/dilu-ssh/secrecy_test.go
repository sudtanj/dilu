package main

import (
	"context"
	"crypto/rand"
	"encoding/base64"
	"errors"
	"net/netip"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"
)

// AC 4, AC 10: every failure class and success, with random markers.
func TestPasswordNeverPrinted(t *testing.T) {
	testFirst(t)
	silent := newSilentServer(t)
	started := make(chan struct{})
	scenarios := []struct {
		name string
		want int
		set  func(*env)
	}{
		{"success", 0, func(*env) {}},
		{"remote failure", 1, func(e *env) { e.sshd.behavior = exitWith(1) }},
		{"wrong password", 201, func(e *env) { e.sshd.password = "other" }},
		{"keyboard-interactive only", 201, func(e *env) { e.sshd.kbdOnly = true }},
		{"disconnect", 204, func(e *env) { e.sshd.password, e.sshd.maxTries = "other", 1 }},
		{"host key", 202, func(e *env) { e.a.cfg.hostKey = newSigner(e.t, "ed25519").PublicKey() }},
		{"host key type", 202, func(e *env) { e.a.cfg.hostKey = newSigner(e.t, "rsa").PublicKey() }},
		{"dial error", 203, func(e *env) { shortConnect(e); e.dial.fail = 1 << 30 }},
		{"dial timeout", 203, func(e *env) { shortConnect(e); e.dial.block = true }},
		{"silent server", 204, func(e *env) {
			e.a.cfg.port = netip.MustParseAddrPort(silent.ln.Addr().String()).Port()
			e.a.handshakeTimeout = 200 * time.Millisecond
		}},
		{"channel open hangs", 204, func(e *env) { e.sshd.hangOpen, e.a.sessionSetup = true, 200*time.Millisecond }},
		{"exec rejected", 204, func(e *env) { e.sshd.rejectExec = true }},
		{"high status", 205, func(e *env) { e.sshd.behavior = exitWith(203) }},
		{"no status", 205, func(e *env) { e.sshd.behavior = exitMissing() }},
		{"dropped", 206, func(e *env) { e.sshd.behavior = dropConnection() }},
		{"stdin error", 206, func(e *env) {
			e.setStdin(&failingReader{err: errors.New("error-text " + e.a.cfg.password)})
			e.sshd.behavior = e.sshd.echoStdin(0)
		}},
		{"panic", 207, func(e *env) { e.dial.boom = "boom " + e.a.cfg.password }},
		{"interrupted", 143, func(e *env) { e.sshd.behavior = hang(started) }},
	}
	for _, s := range scenarios {
		t.Run(s.name, func(t *testing.T) {
			password, user := "pw-"+rand.Text(), "user-"+rand.Text()
			e := newEnv(t)
			e.a.cfg.password, e.sshd.password, e.a.cfg.user = password, password, user
			s.set(e)
			var code int
			if s.name == "interrupted" {
				// Cancelled before the start, so 128+N.
				ctx, cancel := context.WithCancelCause(context.Background())
				cancel(signalCause(syscall.SIGTERM))
				code = e.runCtx(ctx)
			} else {
				code = e.run()
			}
			if code != s.want {
				t.Errorf("exit %d, want %d\n%s", code, s.want, e.errb.String())
			}
			all := e.out.String() + e.errb.String()
			if strings.Contains(all, password) {
				t.Errorf("the password was printed: %s", all)
			}
			pin := base64.StdEncoding.EncodeToString(e.a.cfg.hostKey.Marshal())
			port := strconv.Itoa(int(e.a.cfg.port))
			for _, line := range e.toolLines() {
				for _, v := range []string{user, e.a.cfg.host.String(), ":" + port, pin, "refused by the fake", "error-text", "boom", "ssh: "} {
					if strings.Contains(strings.TrimPrefix(line, "dilu-ssh: "), v) {
						t.Errorf("tool line %q holds %q", line, v)
					}
				}
			}
		})
	}
}

// The password must not leave through an error value either.
func TestConfigErrorsHoldNoSecret(t *testing.T) {
	testFirst(t)
	password := "pw-" + rand.Text()
	for _, breakIt := range []func(map[string]string){
		func(m map[string]string) { m["DILU_SSH_HOST_KEY"] = password },
		func(m map[string]string) { m["ALL_PROXY"] = "socks5://u:" + password + "@127.0.0.1:1" },
		func(m map[string]string) { m["ALL_PROXY"] = password },
	} {
		env := validEnv(t)
		env["DILU_SSH_PASSWORD"] = password
		breakIt(env)
		_, err := loadConfig(getenvOf(env), validArgs())
		if err == nil || strings.Contains(err.Error(), password) {
			t.Errorf("want an error without the password, got %v", err)
		}
	}
	_, err := loadConfig(getenvOf(validEnv(t)), append(validArgs(), "--port", password))
	if err == nil || strings.Contains(err.Error(), password) {
		t.Errorf("want an error without the flag value, got %v", err)
	}
}
