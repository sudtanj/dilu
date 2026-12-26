package main

import (
	"context"
	"encoding/binary"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"sync"
	"testing"

	"github.com/coder/websocket"
)

const (
	tagSID     = 0x0001
	tagAckSID  = 0x0002
	tagData    = 0x0004
	tagAck     = 0x0007
	tagUnknown = 0x0099
)

// relayStep scripts one websocket handshake. The zero value is a normal, working relay.
type relayStep struct {
	status      int  // HTTP status instead of upgrading
	closeCode   int  // close with this code right after upgrading (1006 drops the TCP connection)
	wrongFirst  bool // first frame is DATA, not the session ID
	shortFrame  bool // first frame is a single byte
	lenMismatch bool // session ID frame whose len field is off by one
	ignoredTags bool // after the session ID: an unknown tag, a server ACK and tag 0x0002
}

type fakeRelay struct {
	srv      *httptest.Server
	sshdAddr string

	mu         sync.Mutex
	steps      []relayStep
	handshakes int
	queries    []url.Values
	headers    []http.Header
	protocols  []string
	active     []*websocket.Conn

	clientSizes  []int    // payload size of every DATA frame the client sent
	clientAcks   []uint64 // every ACK the client sent
	clientBytes  int
	firstClient  []byte
	maxServerLen int // largest DATA payload the relay sent to the client
	serverTotal  int // DATA payload bytes the relay sent to the client
	serverRead   int // read buffer size toward the client, default 16384
}

func newFakeRelay(t *testing.T, sshdAddr string) *fakeRelay {
	r := &fakeRelay{sshdAddr: sshdAddr, serverRead: 16384}
	r.srv = httptest.NewServer(http.HandlerFunc(r.handle))
	t.Cleanup(r.srv.Close)
	return r
}

func (r *fakeRelay) wsURL() string { return "ws" + r.srv.URL[len("http"):] + "/v4/connect" }

func (r *fakeRelay) script(steps ...relayStep) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.steps = steps
}

func (r *fakeRelay) handshakeCount() int {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.handshakes
}

// dropAll closes every live relay connection the way the server would.
func (r *fakeRelay) dropAll(code int) {
	r.mu.Lock()
	conns := append([]*websocket.Conn(nil), r.active...)
	r.mu.Unlock()
	for _, c := range conns {
		if code == 1006 {
			_ = c.CloseNow()
		} else {
			_ = c.Close(websocket.StatusCode(code), "test")
		}
	}
}

func (r *fakeRelay) frameStats() (sizes []int, acks []uint64, total int, maxServer int) {
	r.mu.Lock()
	defer r.mu.Unlock()
	return append([]int(nil), r.clientSizes...), append([]uint64(nil), r.clientAcks...), r.clientBytes, r.maxServerLen
}

func (r *fakeRelay) handle(w http.ResponseWriter, req *http.Request) {
	r.mu.Lock()
	r.handshakes++
	var step relayStep
	if len(r.steps) > 0 {
		step, r.steps = r.steps[0], r.steps[1:]
	}
	r.queries = append(r.queries, req.URL.Query())
	r.headers = append(r.headers, req.Header.Clone())
	r.mu.Unlock()

	if step.status != 0 {
		http.Error(w, "relay says no", step.status)
		return
	}
	c, err := websocket.Accept(w, req, &websocket.AcceptOptions{
		Subprotocols:       []string{"relay.tunnel.cloudproxy.app"},
		InsecureSkipVerify: true,
	})
	if err != nil {
		return
	}
	c.SetReadLimit(1 << 20)
	r.mu.Lock()
	r.protocols = append(r.protocols, c.Subprotocol())
	r.active = append(r.active, c)
	r.mu.Unlock()

	ctx := req.Context()
	switch {
	case step.closeCode == 1006:
		_ = c.CloseNow()
		return
	case step.closeCode != 0:
		_ = c.Close(websocket.StatusCode(step.closeCode), "scripted")
		return
	case step.wrongFirst:
		_ = c.Write(ctx, websocket.MessageBinary, dataFrame([]byte("hello")))
		<-ctx.Done()
		return
	case step.shortFrame:
		_ = c.Write(ctx, websocket.MessageBinary, []byte{0x00})
		<-ctx.Done()
		return
	case step.lenMismatch:
		f := sidFrame([]byte("session-1"))
		binary.BigEndian.PutUint32(f[2:6], 99)
		_ = c.Write(ctx, websocket.MessageBinary, f)
		<-ctx.Done()
		return
	}
	if err := c.Write(ctx, websocket.MessageBinary, sidFrame([]byte("opaque-sid-\x00\xff"))); err != nil {
		return
	}
	if step.ignoredTags {
		_ = c.Write(ctx, websocket.MessageBinary, append(binary.BigEndian.AppendUint16(nil, tagUnknown), 0, 0, 0, 0))
		_ = c.Write(ctx, websocket.MessageBinary, ackFrame(tagAck, 0))
		_ = c.Write(ctx, websocket.MessageBinary, ackFrame(tagAckSID, 0))
	}
	r.bridge(ctx, c)
}

func (r *fakeRelay) bridge(ctx context.Context, c *websocket.Conn) {
	sshd, err := net.Dial("tcp4", r.sshdAddr)
	if err != nil {
		_ = c.Close(websocket.StatusInternalError, "no sshd")
		return
	}
	defer sshd.Close()
	go func() {
		buf := make([]byte, r.serverRead)
		for {
			n, err := sshd.Read(buf)
			if n > 0 {
				r.mu.Lock()
				r.maxServerLen = max(r.maxServerLen, n)
				r.serverTotal += n
				r.mu.Unlock()
				if c.Write(ctx, websocket.MessageBinary, dataFrame(buf[:n])) != nil {
					return
				}
			}
			if err != nil {
				_ = c.CloseNow() // the sshd side is gone: tell the client, as the real relay does
				return
			}
		}
	}()
	for {
		_, msg, err := c.Read(ctx)
		if err != nil {
			return
		}
		if len(msg) < 2 {
			continue
		}
		switch binary.BigEndian.Uint16(msg) {
		case tagData:
			n := int(binary.BigEndian.Uint32(msg[2:6]))
			payload := msg[6:]
			r.mu.Lock()
			r.clientSizes = append(r.clientSizes, len(payload))
			r.clientBytes += len(payload)
			if len(r.firstClient) < 8 {
				r.firstClient = append(r.firstClient, payload...)
			}
			r.mu.Unlock()
			if n != len(payload) {
				_ = c.Close(websocket.StatusProtocolError, "len mismatch")
				return
			}
			if _, err := sshd.Write(payload); err != nil {
				return
			}
		case tagAck:
			r.mu.Lock()
			r.clientAcks = append(r.clientAcks, binary.BigEndian.Uint64(msg[2:10]))
			r.mu.Unlock()
		}
	}
}

func sidFrame(sid []byte) []byte {
	f := binary.BigEndian.AppendUint16(nil, tagSID)
	f = binary.BigEndian.AppendUint32(f, uint32(len(sid)))
	return append(f, sid...)
}

func dataFrame(p []byte) []byte {
	f := binary.BigEndian.AppendUint16(nil, tagData)
	f = binary.BigEndian.AppendUint32(f, uint32(len(p)))
	return append(f, p...)
}

func ackFrame(tag uint16, n uint64) []byte {
	return binary.BigEndian.AppendUint64(binary.BigEndian.AppendUint16(nil, tag), n)
}

func (r *fakeRelay) serverBytes() int {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.serverTotal
}

func (r *fakeRelay) requestShape() (url.Values, http.Header, string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if len(r.queries) == 0 {
		return nil, nil, ""
	}
	return r.queries[0], r.headers[0], r.protocols[0]
}
