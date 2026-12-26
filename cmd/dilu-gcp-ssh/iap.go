package main

import (
	"context"
	"encoding/binary"
	"errors"
	"net"
	"net/http"
	"net/url"
	"sync/atomic"
	"time"

	"github.com/coder/websocket"
)

// The relay framing, as gcloud and the Google SDKs speak it.
const (
	relayProtocol = "relay.tunnel.cloudproxy.app"
	frameSID      = 0x0001
	frameData     = 0x0004
	frameAck      = 0x0007

	dialTimeout    = 15 * time.Second
	readLimit      = 64 * 1024
	maxDataPayload = 16384
	ackThreshold   = 32768
	idleAckEvery   = 2 * time.Second
	closeTokenDead = 4004
)

// errTokenExpired means the relay closed with 4004: refresh the token and dial once more.
var errTokenExpired = errors.New("relay token expired")

// tunnelConn is the relay seen as a net.Conn: SSH bytes in DATA frames, ACKs for what we received.
type tunnelConn struct {
	ws     *websocket.Conn
	ctx    context.Context
	cancel context.CancelFunc

	ackNow   chan struct{}
	leftover []byte
	received atomic.Uint64
	acked    atomic.Uint64
	closed   atomic.Bool
}

func dialIAP(ctx context.Context, a *app, token tokenFunc) (*tunnelConn, error) {
	tc, err := dialRelay(ctx, a, token)
	if errors.Is(err, errTokenExpired) {
		tc, err = dialRelay(ctx, a, token)
	}
	if errors.Is(err, errTokenExpired) {
		return nil, newErr(classTunnel, true, "relay closed 4004 twice")
	}
	if err != nil {
		return nil, err
	}
	tick, stop := a.newTicker(idleAckEvery)
	go func() {
		defer stop()
		defer func() { a.catch(recover()) }()
		for {
			select {
			case <-tc.ctx.Done():
				return
			case <-tick:
				if tc.received.Load() > tc.acked.Load() {
					_ = tc.sendAck()
				}
			case <-tc.ackNow:
				_ = tc.sendAck()
			}
		}
	}()
	return tc, nil
}

// dialRelay opens the websocket with a fresh token and waits for the session ID frame.
func dialRelay(ctx context.Context, a *app, token tokenFunc) (*tunnelConn, error) {
	tok, err := token(ctx)
	if err != nil {
		return nil, err
	}
	u, err := url.Parse(a.ep.iapURL)
	if err != nil {
		return nil, newErr(classInternal, false, "relay URL is malformed")
	}
	u.RawQuery = url.Values{
		"project":      {a.cfg.project},
		"port":         {"22"},
		"zone":         {a.cfg.zone},
		"instance":     {a.cfg.vm},
		"interface":    {"nic0"},
		"newWebsocket": {"True"},
	}.Encode()

	dctx, cancel := context.WithTimeout(ctx, dialTimeout)
	defer cancel()
	ws, resp, err := websocket.Dial(dctx, u.String(), &websocket.DialOptions{
		HTTPClient:      a.ws,
		HTTPHeader:      http.Header{"Authorization": {"Bearer " + tok}, "Origin": {"bot:iap-tunneler"}},
		Subprotocols:    []string{relayProtocol},
		CompressionMode: websocket.CompressionDisabled,
	})
	if err != nil {
		if resp == nil {
			return nil, newErr(classTunnel, true, "relay dial: network error")
		}
		return nil, handshakeErr(resp.StatusCode)
	}
	ws.SetReadLimit(readLimit)

	_, first, err := ws.Read(dctx)
	if err != nil {
		_ = ws.CloseNow()
		return nil, closeErr(websocket.CloseStatus(err))
	}
	if err := checkFrame(first, frameSID); err != nil {
		_ = ws.CloseNow()
		return nil, err
	}

	cctx, ccancel := context.WithCancel(context.WithoutCancel(ctx))
	return &tunnelConn{ws: ws, ctx: cctx, cancel: ccancel, ackNow: make(chan struct{}, 1)}, nil
}

func handshakeErr(status int) *toolErr {
	if status == http.StatusUnauthorized || status == http.StatusForbidden {
		return newErr(classAuth, false, "relay handshake: HTTP %d", status)
	}
	return newErr(classTunnel, retryableStatus(status), "relay handshake: HTTP %d", status)
}

func closeErr(code websocket.StatusCode) error {
	switch code {
	case 4033:
		return newErr(classAuth, false, "relay closed 4033")
	case closeTokenDead:
		return errTokenExpired
	case -1, 1006, 4003, 4077:
		return newErr(classTunnel, true, "relay closed %d", code)
	}
	return newErr(classTunnel, false, "relay closed %d", code)
}

// checkFrame validates the header of a frame that carries a length: tag, then a 4-byte length that
// must match the rest of the message.
func checkFrame(msg []byte, want uint16) error {
	if len(msg) < 6 {
		return newErr(classTunnel, false, "relay protocol: frame shorter than its header")
	}
	if tag := binary.BigEndian.Uint16(msg); tag != want {
		return newErr(classTunnel, false, "relay protocol: unexpected frame tag %#04x", tag)
	}
	if int(binary.BigEndian.Uint32(msg[2:6])) != len(msg)-6 {
		return newErr(classTunnel, false, "relay protocol: length does not match the frame")
	}
	return nil
}

func (c *tunnelConn) Read(p []byte) (int, error) {
	for len(c.leftover) == 0 {
		_, msg, err := c.ws.Read(c.ctx)
		if err != nil {
			c.closed.Store(true)
			return 0, err
		}
		// Server ACKs, tag 0x0002 and unknown tags carry nothing we need.
		if len(msg) < 2 || binary.BigEndian.Uint16(msg) != frameData {
			continue
		}
		if err := checkFrame(msg, frameData); err != nil {
			c.Close()
			return 0, err
		}
		c.leftover = msg[6:]
		if c.received.Add(uint64(len(c.leftover)))-c.acked.Load() > ackThreshold {
			select {
			case c.ackNow <- struct{}{}:
			default:
			}
		}
	}
	n := copy(p, c.leftover)
	c.leftover = c.leftover[n:]
	return n, nil
}

func (c *tunnelConn) sendAck() error {
	n := c.received.Load()
	frame := binary.BigEndian.AppendUint64(binary.BigEndian.AppendUint16(nil, frameAck), n)
	if err := c.ws.Write(c.ctx, websocket.MessageBinary, frame); err != nil {
		return err
	}
	c.acked.Store(n)
	return nil
}

func (c *tunnelConn) Write(p []byte) (int, error) {
	written := 0
	for written < len(p) {
		chunk := p[written:min(len(p), written+maxDataPayload)]
		frame := binary.BigEndian.AppendUint32(binary.BigEndian.AppendUint16(nil, frameData), uint32(len(chunk)))
		if err := c.ws.Write(c.ctx, websocket.MessageBinary, append(frame, chunk...)); err != nil {
			return written, err
		}
		written += len(chunk)
	}
	return written, nil
}

func (c *tunnelConn) Close() error {
	c.closed.Store(true)
	c.cancel()
	return c.ws.CloseNow()
}

type relayAddr struct{}

func (relayAddr) Network() string { return "iap" }
func (relayAddr) String() string  { return "iap-relay" }

func (c *tunnelConn) LocalAddr() net.Addr              { return relayAddr{} }
func (c *tunnelConn) RemoteAddr() net.Addr             { return relayAddr{} }
func (c *tunnelConn) SetDeadline(time.Time) error      { return nil }
func (c *tunnelConn) SetReadDeadline(time.Time) error  { return nil }
func (c *tunnelConn) SetWriteDeadline(time.Time) error { return nil }
