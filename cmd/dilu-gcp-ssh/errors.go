package main

import (
	"fmt"
	"io"
	"regexp"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"unicode"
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

// Remote statuses pass through as 0 to 255; the tool's own codes sit above every shell and signal code.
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

// toolErr is the only error type that reaches the user. msg is one scrubbed line.
type toolErr struct {
	class     class
	msg       string
	transient bool
}

func (e *toolErr) Error() string { return e.msg }

func newErr(c class, transient bool, format string, args ...any) *toolErr {
	return &toolErr{class: c, msg: fmt.Sprintf(format, args...), transient: transient}
}

// A JWT assertion has three long base64url parts; a failed token request can echo one back.
var jwtLike = regexp.MustCompile(`[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}`)

// OS Login names a service account user sa_ plus a unique ID; an error message can carry one back.
var osLoginUser = regexp.MustCompile(`\bsa_[A-Za-z0-9_]+`)

// clean makes text from a remote service safe for one tool line: no JWTs or OS Login user names, no
// control, format (bidi overrides, zero-width) or line-separator characters, no leading "::" (a runner
// command), at most limit characters.
func clean(s string, limit int) string {
	s = osLoginUser.ReplaceAllString(jwtLike.ReplaceAllString(s, "***"), "***")
	s = strings.Map(func(r rune) rune {
		if unicode.IsControl(r) || unicode.In(r, unicode.Cf, unicode.Zl, unicode.Zp) {
			return ' '
		}
		return r
	}, s)
	s = strings.TrimLeft(strings.TrimSpace(s), ":")
	if r := []rune(s); len(r) > limit {
		s = string(r[:limit])
	}
	return s
}

// toolOut carries every line the tool prints. It replaces known secrets with *** and starts a line on
// a fresh line when the remote's last byte was not a newline.
type toolOut struct {
	mu      sync.Mutex
	w       io.Writer
	secrets []string
	last    atomic.Uint32
}

func newToolOut(w io.Writer) *toolOut { return &toolOut{w: w} }

func (o *toolOut) addSecrets(values ...string) {
	o.mu.Lock()
	defer o.mu.Unlock()
	for _, v := range values {
		if v != "" {
			o.secrets = append(o.secrets, v)
		}
	}
	sort.Slice(o.secrets, func(i, j int) bool { return len(o.secrets[i]) > len(o.secrets[j]) })
}

func (o *toolOut) printf(format string, args ...any) {
	line := fmt.Sprintf(format, args...)
	o.mu.Lock()
	defer o.mu.Unlock()
	for _, s := range o.secrets {
		line = strings.ReplaceAll(line, s, "***")
	}
	prefix := "dilu-gcp-ssh: "
	if l := o.last.Load(); l != 0 && l != '\n' {
		prefix = "\n" + prefix
	}
	_, _ = io.WriteString(o.w, prefix+line+"\n")
	o.last.Store('\n')
}

// track wraps a stream the remote writes to, so printf knows where the cursor is.
func (o *toolOut) track(w io.Writer) io.Writer { return tracked{w: w, last: &o.last} }

type tracked struct {
	w    io.Writer
	last *atomic.Uint32
}

func (t tracked) Write(p []byte) (int, error) {
	n, err := t.w.Write(p)
	if n > 0 {
		t.last.Store(uint32(p[n-1]))
	}
	return n, err
}

// signalCause is the cancel cause of a run that a signal interrupted; syscall.Signal is not an error.
type signalCause syscall.Signal

func (s signalCause) Error() string { return "interrupted by " + syscall.Signal(s).String() }
