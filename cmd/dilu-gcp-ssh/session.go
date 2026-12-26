package main

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"strings"
	"sync/atomic"
	"time"

	"golang.org/x/crypto/ssh"
)

const (
	handshakeTimeout  = 15 * time.Second
	keepaliveEvery    = 30 * time.Second
	keepaliveDeadline = 15 * time.Second
)

// handshake logs in over conn as user, accepting only the pinned host keys. It closes conn on failure.
func handshake(ctx context.Context, conn *tunnelConn, user string, signer ssh.Signer, pinned []ssh.PublicKey) (*ssh.Client, error) {
	var mismatch atomic.Bool
	cfg := &ssh.ClientConfig{
		User:              user,
		Auth:              []ssh.AuthMethod{ssh.PublicKeys(signer)},
		HostKeyAlgorithms: []string{ssh.KeyAlgoED25519},
		HostKeyCallback: func(_ string, _ net.Addr, key ssh.PublicKey) error {
			for _, p := range pinned {
				if bytes.Equal(key.Marshal(), p.Marshal()) {
					return nil
				}
			}
			mismatch.Store(true)
			return fmt.Errorf("host key %s is not pinned", ssh.FingerprintSHA256(key))
		},
	}

	type result struct {
		cl  *ssh.Client
		err error
	}
	done := make(chan result, 1)
	go func() {
		c, chans, reqs, err := ssh.NewClientConn(conn, "iap-relay", cfg)
		if err != nil {
			done <- result{err: err}
			return
		}
		done <- result{cl: ssh.NewClient(c, chans, reqs)}
	}()

	// A timer, not ClientConfig.Timeout: that only covers the TCP dial, and ours is a websocket.
	hctx, cancel := context.WithTimeout(ctx, handshakeTimeout)
	defer cancel()
	var res result
	select {
	case res = <-done:
	case <-hctx.Done():
		_ = conn.Close()
		res = <-done
	}
	switch {
	case res.err == nil:
		return res.cl, nil
	case mismatch.Load():
		_ = conn.Close()
		return nil, newErr(classHostKey, false, "the server host key is not among the guest-attribute keys")
	}
	_ = conn.Close()
	if strings.Contains(res.err.Error(), "unable to authenticate") {
		return nil, newErr(classSSH, true, "ssh authentication refused")
	}
	return nil, newErr(classSSH, true, "ssh handshake failed")
}

// runCommand starts the command and waits for it. From Start on there is no retry: the return value is
// the remote status, or a *toolErr when the status is unknown or the command never started.
func runCommand(ctx context.Context, a *app, cl *ssh.Client, conn *tunnelConn, out *toolOut) (int, error) {
	sess, err := cl.NewSession()
	if err != nil {
		return 0, newErr(classSSH, false, "ssh session could not be opened")
	}
	sess.Stdout = out.track(a.stdout)
	sess.Stderr = out.track(a.stderr)
	stdin, err := sess.StdinPipe()
	if err != nil {
		return 0, newErr(classSSH, false, "ssh session could not be opened")
	}
	if err := sess.Start(a.cfg.command); err != nil {
		if conn.closed.Load() {
			// The exec request may have been delivered before the transport dropped.
			return 0, newErr(classLost, false, "connection lost while starting the command; remote state unknown")
		}
		return 0, newErr(classSSH, false, "the server refused to run the command")
	}

	// Never waited for: a stdin that does not end must not hold the run after the remote is done.
	stdinErr := make(chan error, 1)
	go func() {
		src := &errCapture{r: a.stdin}
		_, _ = io.Copy(stdin, src)
		if src.err != nil {
			stdinErr <- src.err
		}
		_ = stdin.Close()
	}()

	kctx, stopKeepalive := context.WithCancel(ctx)
	defer stopKeepalive()
	go keepalive(kctx, a, cl, conn)

	waited := make(chan error, 1)
	go func() { waited <- sess.Wait() }()
	var werr error
	select {
	case werr = <-waited:
	case <-ctx.Done():
		_ = conn.Close()
		<-waited
		return 0, newErr(classLost, false, "interrupted after the command started; remote state unknown")
	}

	select {
	case err := <-stdinErr:
		out.printf("warning: reading stdin failed (%s); the remote stdin was closed early", clean(err.Error(), 100))
	default:
	}

	var exit *ssh.ExitError
	var missing *ssh.ExitMissingError
	switch {
	case werr == nil:
		return 0, nil
	case errors.As(werr, &exit):
		if st := exit.ExitStatus(); st >= 0 && st <= 255 {
			out.printf("remote exit %d", st)
			return st, nil
		}
		return 0, newErr(classStatus, false, "the remote command reported an exit status above 255")
	case conn.closed.Load():
		return 0, newErr(classLost, false, "connection lost after the command started; remote state unknown")
	case errors.As(werr, &missing):
		return 0, newErr(classStatus, false, "the remote command ended without an exit status")
	}
	return 0, newErr(classStatus, false, "the remote command ended without an exit status")
}

// keepalive asks the server for a reply every 30 s so the relay does not drop an idle session. No reply
// within 15 s closes the connection, which ends the run as lost.
func keepalive(ctx context.Context, a *app, cl *ssh.Client, conn *tunnelConn) {
	tick, stop := a.newTicker(keepaliveEvery)
	defer stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-tick:
		}
		replied := make(chan struct{})
		go func() {
			_, _, _ = cl.SendRequest("keepalive@openssh.com", true, nil)
			close(replied)
		}()
		wctx, cancel := context.WithCancel(ctx)
		late := make(chan struct{})
		go func() {
			if a.sleep(wctx, keepaliveDeadline) == nil {
				close(late)
			}
		}()
		select {
		case <-replied:
			cancel()
		case <-late:
			cancel()
			_ = conn.Close()
			return
		case <-ctx.Done():
			cancel()
			return
		}
	}
}

// errCapture remembers a read error other than EOF, which io.Copy would otherwise swallow.
type errCapture struct {
	r   io.Reader
	err error
}

func (c *errCapture) Read(p []byte) (int, error) {
	n, err := c.r.Read(p)
	if err != nil && err != io.EOF {
		c.err = err
	}
	return n, err
}
