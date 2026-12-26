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
func handshake(ctx context.Context, a *app, conn *tunnelConn, user string, signer ssh.Signer, pinned []ssh.PublicKey) (*ssh.Client, error) {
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
		defer func() {
			if a.catch(recover()) {
				done <- result{err: errors.New("panic")}
			}
		}()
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

// runCommand opens the session and runs the command. started reports whether the exec request was
// accepted; from then on there is no retry and err is the remote's fate: the status is the return value,
// and a *toolErr means it is unknown. Before that, a failure is a plain ssh error.
func runCommand(ctx context.Context, a *app, cl *ssh.Client, conn *tunnelConn, out *toolOut) (status int, started bool, err error) {
	// Closing the connection is how a cancel or a silent relay unblocks NewSession, Start and Wait.
	watching := make(chan struct{})
	defer close(watching)
	go func() {
		defer func() { a.catch(recover()) }()
		select {
		case <-ctx.Done():
			_ = conn.Close()
		case <-watching:
		}
	}()
	var timedOut atomic.Bool
	setup := time.AfterFunc(a.setupTimeout(), func() {
		timedOut.Store(true)
		_ = conn.Close()
	})
	defer setup.Stop()

	sess, err := cl.NewSession()
	if err != nil {
		return 0, false, setupErr(&timedOut, "ssh session could not be opened")
	}
	sess.Stdout = out.track(a.stdout)
	sess.Stderr = out.track(a.stderr)
	stdin, err := sess.StdinPipe()
	if err != nil {
		return 0, false, setupErr(&timedOut, "ssh session could not be opened")
	}
	if err := sess.Start(a.cfg.command); err != nil {
		if timedOut.Load() {
			return 0, true, newErr(classLost, false, "no answer to the exec request; remote state unknown")
		}
		if conn.closed.Load() || ctx.Err() != nil {
			// The exec request was sent; a drop or a cancel may have come after the server ran it.
			return 0, true, newErr(classLost, false, "connection lost while starting the command; remote state unknown")
		}
		return 0, false, newErr(classSSH, false, "the server rejected the command")
	}
	setup.Stop()

	// Never waited for: a stdin that does not end must not hold the run after the remote is done. A read
	// error closes the connection at once, so a truncated script cannot run to a clean exit.
	stdinErr := make(chan error, 1)
	go func() {
		defer func() { a.catch(recover()) }()
		src := &errCapture{r: a.stdin}
		_, _ = io.Copy(stdin, src)
		if src.err != nil {
			stdinErr <- src.err
			_ = conn.Close()
			return
		}
		_ = stdin.Close()
	}()
	kctx, stopKeepalive := context.WithCancel(ctx)
	defer stopKeepalive()
	go keepalive(kctx, a, cl, conn)

	werr := sess.Wait()

	select {
	case err := <-stdinErr:
		return 0, true, newErr(classLost, false, "reading stdin failed (%s); the connection was closed, remote state unknown", clean(err.Error(), 100))
	default:
	}

	var exit *ssh.ExitError
	switch {
	case werr == nil:
		return 0, true, nil
	case errors.As(werr, &exit):
		if st := exit.ExitStatus(); st >= 0 && st <= 255 {
			out.printf("remote exit %d", st)
			return st, true, nil
		}
		return 0, true, newErr(classStatus, false, "the remote command reported an exit status outside 0-255")
	case conn.closed.Load():
		return 0, true, newErr(classLost, false, "connection lost after the command started; remote state unknown")
	}
	return 0, true, newErr(classStatus, false, "the remote command ended without an exit status")
}

func setupErr(timedOut *atomic.Bool, what string) error {
	if timedOut.Load() {
		return newErr(classSSH, false, "%s: no answer from the server in time", what)
	}
	return newErr(classSSH, false, "%s", what)
}

// keepalive asks the server for a reply every 30 s so the relay does not drop an idle session. No reply
// within 15 s closes the connection, which ends the run as lost.
func keepalive(ctx context.Context, a *app, cl *ssh.Client, conn *tunnelConn) {
	defer func() { a.catch(recover()) }()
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
			defer func() { a.catch(recover()) }()
			_, _, _ = cl.SendRequest("keepalive@openssh.com", true, nil)
			close(replied)
		}()
		wctx, cancel := context.WithCancel(ctx)
		late := make(chan struct{})
		go func() {
			defer func() { a.catch(recover()) }()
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
