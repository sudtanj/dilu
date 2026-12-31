package main

import (
	"bytes"
	"crypto/ed25519"
	"crypto/rand"
	"errors"
	"io"
	"net"
	"sync"
	"sync/atomic"
	"testing"

	"golang.org/x/crypto/ssh"
)

// execBehavior runs on the server side of an accepted exec request.
type execBehavior func(s *sshdSession)

type sshdSession struct {
	ch      ssh.Channel
	conn    *ssh.ServerConn
	command string
	raw     net.Conn
}

type fakeSSHD struct {
	ln      net.Listener
	hostKey ssh.Signer

	// authorize decides whether a public key may log in; refuse counts down first refusals.
	authorize func(user string, key ssh.PublicKey) bool
	refuse    atomic.Int32

	behavior       execBehavior
	rejectExec     bool
	hangOpen       bool // never answer a channel-open request
	hangExec       bool // never answer an exec request
	openSeen       atomic.Int32
	muteKeepalive  atomic.Bool
	keepalivesSeen atomic.Int32

	mu         sync.Mutex
	users      []string
	commands   []string
	execCount  int
	stdinSeen  []byte
	clientHdr  []byte // plaintext start of the client's stream: version line and KEXINIT
	handshakes int
	conns      []net.Conn
	otherReqs  []string
}

func newFakeSSHD(t *testing.T) *fakeSSHD {
	_, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	signer, err := ssh.NewSignerFromKey(priv)
	if err != nil {
		t.Fatal(err)
	}
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	s := &fakeSSHD{ln: ln, hostKey: signer, behavior: exitWith(0)}
	t.Cleanup(func() {
		ln.Close()
		s.mu.Lock()
		defer s.mu.Unlock()
		for _, c := range s.conns {
			c.Close()
		}
	})
	go s.accept()
	return s
}

func (s *fakeSSHD) addr() string { return s.ln.Addr().String() }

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
	mu  *sync.Mutex
	buf *[]byte
}

func (h headerConn) Read(p []byte) (int, error) {
	n, err := h.Conn.Read(p)
	h.mu.Lock()
	if len(*h.buf) < 4096 {
		*h.buf = append(*h.buf, p[:n]...)
	}
	h.mu.Unlock()
	return n, err
}

func (s *fakeSSHD) serve(raw net.Conn) {
	cfg := &ssh.ServerConfig{
		PublicKeyCallback: func(m ssh.ConnMetadata, key ssh.PublicKey) (*ssh.Permissions, error) {
			if s.refuse.Add(-1) >= 0 {
				return nil, errors.New("refused")
			}
			if s.authorize == nil || !s.authorize(m.User(), key) {
				return nil, errors.New("unauthorized")
			}
			s.mu.Lock()
			s.users = append(s.users, m.User())
			s.mu.Unlock()
			return nil, nil
		},
	}
	cfg.AddHostKey(s.hostKey)
	s.mu.Lock()
	s.handshakes++
	s.mu.Unlock()
	sc, chans, reqs, err := ssh.NewServerConn(headerConn{raw, &s.mu, &s.clientHdr}, cfg)
	if err != nil {
		raw.Close()
		return
	}
	go func() {
		for r := range reqs {
			if r.Type == "keepalive@openssh.com" {
				s.keepalivesSeen.Add(1)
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
		go s.session(sc, raw, ch, creqs)
	}
}

func (s *fakeSSHD) session(sc *ssh.ServerConn, raw net.Conn, ch ssh.Channel, reqs <-chan *ssh.Request) {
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
		var p struct{ Command string }
		if err := ssh.Unmarshal(r.Payload, &p); err != nil {
			_ = r.Reply(false, nil)
			return
		}
		// Counted before the reply: after it the client may finish, and a test read the count, at once.
		s.mu.Lock()
		s.commands = append(s.commands, p.Command)
		s.execCount++
		s.mu.Unlock()
		_ = r.Reply(true, nil)
		s.behavior(&sshdSession{ch: ch, conn: sc, command: p.Command, raw: raw})
		return
	}
}

func (s *fakeSSHD) snapshot() (users, commands []string, execs int) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return append([]string(nil), s.users...), append([]string(nil), s.commands...), s.execCount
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

func (s *fakeSSHD) sendStatus(ch ssh.Channel, st uint32) {
	_, _ = ch.SendRequest("exit-status", false, ssh.Marshal(struct{ Status uint32 }{st}))
}

func exitWith(n uint32) execBehavior {
	return func(s *sshdSession) {
		_, _ = s.ch.SendRequest("exit-status", false, ssh.Marshal(struct{ Status uint32 }{n}))
		s.ch.Close()
	}
}

func exitSignal(name string) execBehavior {
	return func(s *sshdSession) {
		_, _ = s.ch.SendRequest("exit-signal", false, ssh.Marshal(struct {
			Signal     string
			CoreDumped bool
			Msg, Lang  string
		}{name, false, "", ""}))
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

// echoStdin copies stdin to stdout until EOF, recording what it read, then exits 0.
func (s *fakeSSHD) echoStdin() execBehavior {
	return func(ss *sshdSession) {
		var buf bytes.Buffer
		_, _ = io.Copy(io.MultiWriter(&buf, ss.ch), ss.ch)
		s.mu.Lock()
		s.stdinSeen = buf.Bytes()
		s.mu.Unlock()
		exitWith(0)(ss)
	}
}

// writeN writes n bytes of a repeating pattern to stdout, then exits 0.
func writeN(n int) execBehavior {
	return func(s *sshdSession) {
		chunk := bytes.Repeat([]byte("x"), 4096)
		for n > 0 {
			k := min(n, len(chunk))
			if _, err := s.ch.Write(chunk[:k]); err != nil {
				return
			}
			n -= k
		}
		exitWith(0)(s)
	}
}

// hang keeps the channel open without a status until the connection dies.
func hang(started chan<- struct{}) execBehavior {
	return func(s *sshdSession) {
		close(started)
		_, _ = io.Copy(io.Discard, s.ch)
	}
}

func (s *fakeSSHD) sessionRequests() []string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return append([]string(nil), s.otherReqs...)
}
