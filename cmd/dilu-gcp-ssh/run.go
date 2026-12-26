package main

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/json"
	"errors"
	"strings"
	"time"

	"golang.org/x/crypto/ssh"
)

const deleteTimeout = 10 * time.Second

// execute runs the whole flow and returns the exit code. It never panics: a panic prints a fixed line
// (never the panic value) and exits 207, after the deferred key delete has run.
func execute(ctx context.Context, a *app) (code int) {
	out := newToolOut(a.stderr)
	defer func() {
		if recover() != nil {
			out.printf("error[internal]: unexpected failure")
			code = exitInternal
		}
	}()
	ctx, abort := context.WithCancelCause(ctx)
	defer abort(nil)
	a.abort = abort
	a.budgetEnd = a.now().Add(retryBudget)
	out.addSecrets(keySecrets(a.cfg.saKey)...)

	// Every token the run takes is scrubbed from the tool's lines, not only the first.
	fetch := func(c context.Context) (string, error) {
		tok, err := a.fetchToken(c)
		if err == nil {
			out.addSecrets(tok)
		}
		return tok, err
	}
	var token string
	err := retry(ctx, a, func(c context.Context) (err error) {
		token, err = fetch(c)
		return err
	})
	if err != nil {
		return failEarly(ctx, out, err)
	}

	var hostKeys []ssh.PublicKey
	err = retry(ctx, a, func(c context.Context) (err error) {
		hostKeys, err = a.hostKeys(c, token)
		return err
	})
	if err != nil {
		return failEarly(ctx, out, err)
	}

	_, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		return failEarly(ctx, out, newErr(classInternal, false, "key generation failed"))
	}
	signer, err := ssh.NewSignerFromKey(priv)
	if err != nil {
		return failEarly(ctx, out, newErr(classInternal, false, "key generation failed"))
	}

	var login loginInfo
	err = retry(ctx, a, func(c context.Context) (err error) {
		login, err = a.importKey(c, token, signer.PublicKey())
		return err
	})
	if login.fingerprint != "" {
		// Own context: a cancelled run must still remove the key. The 5-minute expiry backs this up.
		defer func() {
			dctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), deleteTimeout)
			defer cancel()
			if err := a.deleteKey(dctx, token, login.fingerprint); err != nil {
				out.printf("warning: could not delete the OS Login key: %s", err)
			}
		}()
	}
	if err != nil {
		return failEarly(ctx, out, err)
	}
	out.addSecrets(login.username)

	var conn *tunnelConn
	var client *ssh.Client
	err = retry(ctx, a, func(c context.Context) error {
		tc, err := a.dialIAP(c, a, fetch)
		if err != nil {
			return err
		}
		cl, err := handshake(c, a, tc, login.username, signer, hostKeys)
		if err != nil {
			return err
		}
		conn, client = tc, cl
		return nil
	})
	if err != nil {
		return failEarly(ctx, out, err)
	}
	defer client.Close()

	status, started, err := runCommand(ctx, a, client, conn, out)
	switch {
	case err != nil && !started:
		return failEarly(ctx, out, err)
	case err != nil || panicked(ctx):
		return report(ctx, out, err)
	}
	return status
}

func panicked(ctx context.Context) bool { return context.Cause(ctx) == errPanic }

// failEarly reports an error from before the command started. An interrupt that arrived by then exits
// 128+N; after the start it is exit 206 like any other lost run.
func failEarly(ctx context.Context, out *toolOut, err error) int {
	if sig, ok := context.Cause(ctx).(signalCause); ok {
		out.printf("interrupted")
		return 128 + int(sig)
	}
	return report(ctx, out, err)
}

// report prints the one error line for err and returns its exit code. A panic in any goroutine
// wins: it prints the fixed internal line and exits 207.
func report(ctx context.Context, out *toolOut, err error) int {
	var te *toolErr
	if panicked(ctx) || !errors.As(err, &te) {
		te = newErr(classInternal, false, "unexpected failure")
	}
	out.printf("error[%s]: %s", te.class, te.msg)
	return te.class.exit()
}

// keySecrets lists every form of the service account key that must never be printed.
func keySecrets(saKey []byte) []string {
	secrets := []string{string(saKey)}
	var k struct {
		PrivateKeyID string `json:"private_key_id"`
		PrivateKey   string `json:"private_key"`
		ClientID     string `json:"client_id"`
		ClientEmail  string `json:"client_email"`
	}
	if json.Unmarshal(saKey, &k) != nil {
		return secrets
	}
	secrets = append(secrets, k.PrivateKey, strings.ReplaceAll(strings.TrimSpace(k.PrivateKey), "\n", `\n`),
		k.PrivateKeyID, k.ClientID, k.ClientEmail)
	for _, line := range strings.Split(k.PrivateKey, "\n") {
		if !strings.HasPrefix(line, "-----") {
			secrets = append(secrets, line)
		}
	}
	return secrets
}
