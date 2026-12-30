package main

import (
	"fmt"
	"io"
	"sync"
	"sync/atomic"
	"syscall"
)

type class string

const (
	classUsage    class = "usage"
	classAuth     class = "auth"
	classHostKey  class = "hostkey"
	classTunnel   class = "tunnel"
	classSSH      class = "ssh"
	classStatus   class = "status"
	classLost     class = "lost"
	classInternal class = "internal"
)

// Remote statuses 0 to 199 pass through; the tool's own codes sit above every shell and signal code.
const (
	exitUsage = 200 + iota
	exitAuth
	exitHostKey
	exitTunnel
	exitSSH
	exitStatus
	exitLost
	exitInternal
)

func (c class) exit() int {
	switch c {
	case classUsage:
		return exitUsage
	case classAuth:
		return exitAuth
	case classHostKey:
		return exitHostKey
	case classTunnel:
		return exitTunnel
	case classSSH:
		return exitSSH
	case classStatus:
		return exitStatus
	case classLost:
		return exitLost
	}
	return exitInternal
}

// toolErr is the only error type that reaches the user. msg is a constant: it never holds an argument,
// a secret, a Go error or server text.
type toolErr struct {
	class class
	msg   string
}

func (e *toolErr) Error() string { return e.msg }

func newErr(c class, msg string) *toolErr { return &toolErr{class: c, msg: msg} }

// toolOut carries every line the tool prints and starts it on a fresh line when the remote's stdout or
// stderr did not end in a newline. The two streams are copied concurrently, so each is tracked alone.
type toolOut struct {
	mu             sync.Mutex
	w              io.Writer
	midOut, midErr atomic.Bool
}

func newToolOut(w io.Writer) *toolOut { return &toolOut{w: w} }

func (o *toolOut) printf(format string, args ...any) {
	line := "dilu-ssh: " + fmt.Sprintf(format, args...) + "\n"
	o.mu.Lock()
	defer o.mu.Unlock()
	midOut, midErr := o.midOut.Swap(false), o.midErr.Swap(false)
	if midOut || midErr {
		line = "\n" + line
	}
	_, _ = io.WriteString(o.w, line)
}

// tracked wraps a stream the remote writes to, so printf knows where the cursor is. A failed write calls
// fail: x/crypto stops draining the channel, so the remote would block and the run never end.
type tracked struct {
	w    io.Writer
	mid  *atomic.Bool
	fail func()
}

func (t tracked) Write(p []byte) (int, error) {
	n, err := t.w.Write(p)
	if n > 0 {
		t.mid.Store(p[n-1] != '\n')
	}
	if err != nil {
		t.fail()
	}
	return n, err
}

// signalCause is the cancel cause of a run that a signal interrupted; syscall.Signal is not an error.
type signalCause syscall.Signal

func (s signalCause) Error() string { return "interrupted by " + syscall.Signal(s).String() }
