package main

import (
	"bytes"
	"crypto"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/rsa"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"strconv"
	"sync"
	"sync/atomic"
	"testing"

	"golang.org/x/crypto/ssh"
)

// execBehavior runs on the server side of an accepted exec request.
type execBehavior func(s *sshdSession)

type sshdSession struct {
	ch  ssh.Channel
	raw net.Conn
}

type fakeSSHD struct {
	ln      net.Listener
	hostKey ssh.Signer
	serving sync.Once

	password      string
	banner        string
	kbdOnly       bool
	partial       bool // answer a right password with partial success, asking for it again
	maxTries      int
	behavior      execBehavior
	rejectExec    bool
	hangOpen      bool // never answer a channel-open request
	hangExec      bool // never answer an exec request
	openSeen      atomic.Int32
	muteKeepalive atomic.Bool
	keepalives    atomic.Int32

	mu         sync.Mutex
	users      []string
	passwords  []string // every password attempt, right or wrong
	commands   []string
	stdinSeen  []byte
	clientHdr  []byte // plaintext start of the client's stream: version line and KEXINIT
	handshakes int
	conns      []net.Conn
	otherReqs  []string
}

func newKey(t *testing.T, keyType string) crypto.Signer {
	t.Helper()
	var key crypto.Signer
	var err error
	switch keyType {
	case "rsa":
		key, err = rsa.GenerateKey(rand.Reader, 2048)
	case "ecdsa":
		key, err = ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	default:
		_, key, err = ed25519.GenerateKey(rand.Reader)
	}
	if err != nil {
		t.Fatal(err)
	}
	return key
}

func newSigner(t *testing.T, keyType string) ssh.Signer {
	t.Helper()
	s, err := ssh.NewSignerFromKey(newKey(t, keyType))
	if err != nil {
		t.Fatal(err)
	}
	return s
}

func newFakeSSHD(t *testing.T, keyType string) *fakeSSHD {
	t.Helper()
	signer := newSigner(t, keyType)
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	s := &fakeSSHD{ln: ln, hostKey: signer, password: testPassword, behavior: exitWith(0)}
	t.Cleanup(func() {
		ln.Close()
		s.mu.Lock()
		defer s.mu.Unlock()
		for _, c := range s.conns {
			c.Close()
		}
	})
	return s
}

func (s *fakeSSHD) addr() string { return s.ln.Addr().String() }

// start begins accepting. It is separate from newFakeSSHD so that a test can set the fields first
// without a data race; the listener queues an early connection.
func (s *fakeSSHD) start() { s.serving.Do(func() { go s.accept() }) }

func (s *fakeSSHD) accept() {
	for {
		c, err := s.ln.Accept()
		if err != nil {
			return
		}
		s.mu.Lock()
		s.conns = append(s.conns, c)
		s.mu.Unlock()
		go s.serve(c)
	}
}

// headerConn records the first bytes the client sends; the KEXINIT name lists are plaintext.
type headerConn struct {
	net.Conn
	s *fakeSSHD
}

func (h headerConn) Read(p []byte) (int, error) {
	n, err := h.Conn.Read(p)
	h.s.mu.Lock()
	if len(h.s.clientHdr) < 4096 {
		h.s.clientHdr = append(h.s.clientHdr, p[:n]...)
	}
	h.s.mu.Unlock()
	return n, err
}

func (s *fakeSSHD) serve(raw net.Conn) {
	cfg := &ssh.ServerConfig{MaxAuthTries: s.maxTries}
	if s.kbdOnly {
		cfg.KeyboardInteractiveCallback = func(ssh.ConnMetadata, ssh.KeyboardInteractiveChallenge) (*ssh.Permissions, error) {
			return nil, errors.New("unauthorized")
		}
	} else {
		var check func(ssh.ConnMetadata, []byte) (*ssh.Permissions, error)
		check = func(m ssh.ConnMetadata, password []byte) (*ssh.Permissions, error) {
			s.mu.Lock()
			defer s.mu.Unlock()
			s.users = append(s.users, m.User())
			s.passwords = append(s.passwords, string(password))
			if string(password) != s.password {
				return nil, errors.New("unauthorized")
			}
			if s.partial {
				return nil, &ssh.PartialSuccessError{Next: ssh.ServerAuthCallbacks{PasswordCallback: check}}
			}
			return nil, nil
		}
		cfg.PasswordCallback = check
	}
	if s.banner != "" {
		cfg.BannerCallback = func(ssh.ConnMetadata) string { return s.banner }
	}
	cfg.AddHostKey(s.hostKey)
	s.mu.Lock()
	s.handshakes++
	s.mu.Unlock()
	_, chans, reqs, err := ssh.NewServerConn(headerConn{raw, s}, cfg)
	if err != nil {
		raw.Close()
		return
	}
	go func() {
		for r := range reqs {
			if r.Type == "keepalive@openssh.com" {
				s.keepalives.Add(1)
				if s.muteKeepalive.Load() {
					continue
				}
			}
			if r.WantReply {
				_ = r.Reply(false, nil)
			}
		}
	}()
	for nc := range chans {
		if s.hangOpen {
			s.openSeen.Add(1)
			continue
		}
		if nc.ChannelType() != "session" {
			_ = nc.Reject(ssh.UnknownChannelType, "no")
			continue
		}
		ch, creqs, err := nc.Accept()
		if err != nil {
			return
		}
		go s.session(raw, ch, creqs)
	}
}

func (s *fakeSSHD) session(raw net.Conn, ch ssh.Channel, reqs <-chan *ssh.Request) {
	for r := range reqs {
		if r.Type != "exec" {
			s.mu.Lock()
			s.otherReqs = append(s.otherReqs, r.Type)
			s.mu.Unlock()
			_ = r.Reply(false, nil)
			continue
		}
		if s.hangExec {
			continue
		}
		if s.rejectExec {
			_ = r.Reply(false, nil)
			ch.Close()
			return
		}
		if len(r.Payload) < 4 || int(binary.BigEndian.Uint32(r.Payload)) != len(r.Payload)-4 {
			_ = r.Reply(false, nil)
			return
		}
		s.mu.Lock()
		s.commands = append(s.commands, string(r.Payload[4:]))
		s.mu.Unlock()
		_ = r.Reply(true, nil)
		s.behavior(&sshdSession{ch: ch, raw: raw})
		return
	}
}

func (s *fakeSSHD) attempts() []string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return append([]string(nil), s.passwords...)
}

func (s *fakeSSHD) loginUsers() []string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return append([]string(nil), s.users...)
}

func (s *fakeSSHD) execs() []string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return append([]string(nil), s.commands...)
}

func (s *fakeSSHD) sessionRequests() []string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return append([]string(nil), s.otherReqs...)
}

func (s *fakeSSHD) header() []byte {
	s.mu.Lock()
	defer s.mu.Unlock()
	return append([]byte(nil), s.clientHdr...)
}

func (s *fakeSSHD) handshakeCount() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.handshakes
}

func (s *fakeSSHD) receivedStdin() []byte {
	s.mu.Lock()
	defer s.mu.Unlock()
	return append([]byte(nil), s.stdinSeen...)
}

func exitWith(n uint32) execBehavior {
	return func(s *sshdSession) {
		_, _ = s.ch.SendRequest("exit-status", false, ssh.Marshal(struct{ Status uint32 }{n}))
		s.ch.Close()
	}
}

func exitSignal(name, message string) execBehavior {
	return func(s *sshdSession) {
		_, _ = s.ch.SendRequest("exit-signal", false, ssh.Marshal(struct {
			Signal     string
			CoreDumped bool
			Msg, Lang  string
		}{name, false, message, ""}))
		s.ch.Close()
	}
}

func exitMissing() execBehavior {
	return func(s *sshdSession) { s.ch.Close() }
}

func dropConnection() execBehavior {
	return func(s *sshdSession) { s.raw.Close() }
}

// writeBoth writes marked text to stdout and stderr, then exits with n.
func writeBoth(out, errText string, n uint32) execBehavior {
	return func(s *sshdSession) {
		_, _ = io.WriteString(s.ch, out)
		_, _ = io.WriteString(s.ch.Stderr(), errText)
		exitWith(n)(s)
	}
}

type recorder struct{ s *fakeSSHD }

func (r recorder) Write(p []byte) (int, error) {
	r.s.mu.Lock()
	defer r.s.mu.Unlock()
	r.s.stdinSeen = append(r.s.stdinSeen, p...)
	return len(p), nil
}

// echoStdin records stdin and copies it to stdout until EOF, then exits with n.
func (s *fakeSSHD) echoStdin(n uint32) execBehavior {
	return func(ss *sshdSession) {
		_, _ = io.Copy(io.MultiWriter(recorder{s}, ss.ch), ss.ch)
		exitWith(n)(ss)
	}
}

// dropAfter records n bytes of stdin, then drops the connection.
func (s *fakeSSHD) dropAfter(n int64) execBehavior {
	return func(ss *sshdSession) {
		_, _ = io.CopyN(recorder{s}, ss.ch, n)
		ss.raw.Close()
	}
}

// hang keeps the channel open without a status until the connection dies.
func hang(started chan<- struct{}) execBehavior {
	return func(s *sshdSession) {
		close(started)
		_, _ = io.Copy(io.Discard, s.ch)
	}
}

// silentServer accepts connections and never says anything.
type silentServer struct {
	ln       net.Listener
	accepted atomic.Int32
}

func newSilentServer(t *testing.T) *silentServer {
	t.Helper()
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	s := &silentServer{ln: ln}
	t.Cleanup(func() { ln.Close() })
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			s.accepted.Add(1)
			t.Cleanup(func() { c.Close() })
		}
	}()
	return s
}

// fakeSOCKS is a SOCKS5 server without authentication, like tailscaled's userspace one.
type fakeSOCKS struct {
	ln     net.Listener
	refuse atomic.Int32 // refuse this many requests, then connect
	conns  atomic.Int32

	mu      sync.Mutex
	targets []string
}

func newFakeSOCKS(t *testing.T) *fakeSOCKS {
	t.Helper()
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	s := &fakeSOCKS{ln: ln}
	t.Cleanup(func() { ln.Close() })
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			s.conns.Add(1)
			go s.serve(c)
		}
	}()
	return s
}

func (s *fakeSOCKS) addr() string { return s.ln.Addr().String() }

func (s *fakeSOCKS) requested() []string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return append([]string(nil), s.targets...)
}

func (s *fakeSOCKS) serve(c net.Conn) {
	defer c.Close()
	read := func(n int) []byte {
		b := make([]byte, n)
		if _, err := io.ReadFull(c, b); err != nil {
			return nil
		}
		return b
	}
	hello := read(2)
	if hello == nil || hello[0] != 5 || !bytes.Contains(read(int(hello[1])), []byte{0}) {
		return
	}
	_, _ = c.Write([]byte{5, 0})
	req := read(4)
	if req == nil || req[1] != 1 {
		return
	}
	var host string
	switch req[3] {
	case 1:
		host = net.IP(read(4)).String()
	case 4:
		host = net.IP(read(16)).String()
	case 3:
		if n := read(1); n != nil {
			host = string(read(int(n[0])))
		}
	}
	p := read(2)
	if p == nil {
		return
	}
	target := net.JoinHostPort(host, strconv.Itoa(int(binary.BigEndian.Uint16(p))))
	s.mu.Lock()
	s.targets = append(s.targets, target)
	s.mu.Unlock()
	reply := []byte{5, 0, 0, 1, 0, 0, 0, 0, 0, 0}
	if s.refuse.Add(-1) >= 0 {
		reply[1] = 5
		_, _ = c.Write(reply)
		return
	}
	up, err := net.Dial("tcp", target)
	if err != nil {
		reply[1] = 5
		_, _ = c.Write(reply)
		return
	}
	defer up.Close()
	_, _ = c.Write(reply)
	done := make(chan struct{}, 2)
	go func() { _, _ = io.Copy(up, c); done <- struct{}{} }()
	go func() { _, _ = io.Copy(c, up); done <- struct{}{} }()
	<-done
}
