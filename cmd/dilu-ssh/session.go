package main

import (
	"cmp"
	"context"
	"errors"
	"io"
	"sync/atomic"
	"time"

	"golang.org/x/crypto/ssh"
)

const (
	defaultSetupTimeout = 15 * time.Second
	keepaliveEvery      = 30 * time.Second
	keepaliveDeadline   = 15 * time.Second
)

// runCommand opens the session and runs the command. started reports whether the exec request may have
// reached the server; from then on err is the remote's fate: the status is the return value, and a
// *toolErr means it is unknown or cannot pass through. Before that, a failure is a plain ssh error.
func runCommand(ctx context.Context, a *app, cl *ssh.Client, conn *trackedConn, out *toolOut) (status int, started bool, err error) {
	// Closing the connection is how a cancel or a silent server unblocks NewSession, Start and Wait.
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
	setup := time.AfterFunc(cmp.Or(a.sessionSetup, defaultSetupTimeout), func() {
		timedOut.Store(true)
		_ = conn.Close()
	})
	defer setup.Stop()

	sess, err := cl.NewSession()
	if err != nil {
		return 0, false, setupErr(&timedOut)
	}
	var outputFailed atomic.Bool
	abandon := func() {
		outputFailed.Store(true)
		_ = conn.Close()
	}
	sess.Stdout = tracked{w: a.stdout, mid: &out.midOut, fail: abandon}
	sess.Stderr = tracked{w: a.stderr, mid: &out.midErr, fail: abandon}
	stdin, err := sess.StdinPipe()
	if err != nil {
		return 0, false, setupErr(&timedOut)
	}
	if err := sess.Start(a.cfg.command); err != nil {
		if timedOut.Load() {
			return 0, true, newErr(classLost, "no answer to the exec request; remote state unknown")
		}
		if conn.closed.Load() || ctx.Err() != nil {
			// The exec request was sent; a drop or a cancel may have come after the server ran it.
			return 0, true, newErr(classLost, "connection lost while starting the command; remote state unknown")
		}
		return 0, false, newErr(classSSH, "the server rejected the command")
	}
	setup.Stop()

	// Never waited for: a stdin that does not end must not hold the run after the remote is done. A read
	// error closes the connection at once, so a truncated script cannot run to a clean exit.
	stdinFailed := make(chan struct{})
	go func() {
		defer func() { a.catch(recover()) }()
		src := &errCapture{r: a.stdin}
		_, _ = io.Copy(stdin, src)
		if src.err != nil {
			close(stdinFailed)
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
	case <-stdinFailed:
		return 0, true, newErr(classLost, "reading stdin failed; the connection was closed, remote state unknown")
	default:
	}

	// Wait returns only after both output copies have ended.
	if outputFailed.Load() {
		return 0, true, newErr(classLost, "writing output failed; the connection was closed, remote state unknown")
	}

	var exit *ssh.ExitError
	switch {
	case werr == nil:
		return 0, true, nil
	case errors.As(werr, &exit):
		st := exit.ExitStatus()
		if st < 0 || st > 255 {
			return 0, true, newErr(classStatus, "the remote command reported an exit status outside 0-255")
		}
		out.printf("remote exit %d", st)
		if st >= exitUsage {
			return 0, true, newErr(classStatus, "the remote exit status is 200 or above, which dilu-ssh reserves")
		}
		return st, true, nil
	case conn.closed.Load():
		return 0, true, newErr(classLost, "connection lost after the command started; remote state unknown")
	}
	return 0, true, newErr(classStatus, "the remote command ended without an exit status")
}

func setupErr(timedOut *atomic.Bool) error {
	if timedOut.Load() {
		return newErr(classSSH, "ssh session could not be opened in time")
	}
	return newErr(classSSH, "ssh session could not be opened")
}

// keepalive asks the server for a reply every 30 s so an idle session is not dropped. No reply within
// 15 s closes the connection, which ends the run as lost.
func keepalive(ctx context.Context, a *app, cl *ssh.Client, conn *trackedConn) {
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
