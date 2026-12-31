package main

import (
	"bytes"
	"cmp"
	"context"
	"errors"
	"net"
	"net/netip"
	"slices"
	"strings"
	"sync/atomic"
	"time"

	"golang.org/x/crypto/ssh"
	"golang.org/x/net/proxy"
)

const (
	defaultConnectTimeout   = 10 * time.Second
	defaultConnectBudget    = 30 * time.Second
	defaultRetryPause       = 2 * time.Second
	defaultHandshakeTimeout = 15 * time.Second
)

// dialer is what *net.Dialer provides; it is also the proxy.Dialer the SOCKS client dials through.
type dialer interface {
	Dial(network, addr string) (net.Conn, error)
	DialContext(ctx context.Context, network, addr string) (net.Conn, error)
}

// trackedConn remembers that the connection broke or was closed, which tells a lost run from a remote
// command that ended without a status.
type trackedConn struct {
	net.Conn
	closed atomic.Bool
}

func (c *trackedConn) Read(p []byte) (int, error) {
	n, err := c.Conn.Read(p)
	if err != nil {
		c.closed.Store(true)
	}
	return n, err
}

func (c *trackedConn) Close() error {
	c.closed.Store(true)
	return c.Conn.Close()
}

// tailnetAddrs lists the addresses of tailscale0, none when it is missing or down. Tests replace it.
var tailnetAddrs = func() []netip.Addr {
	ifc, err := net.InterfaceByName("tailscale0")
	if err != nil || ifc.Flags&net.FlagUp == 0 {
		return nil
	}
	list, err := ifc.Addrs()
	if err != nil {
		return nil
	}
	var addrs []netip.Addr
	for _, a := range list {
		if p, err := netip.ParsePrefix(a.String()); err == nil {
			addrs = append(addrs, p.Addr())
		}
	}
	return addrs
}

// viaTailscale0 reports whether the kernel routed c into tailscale0, judged by the source address it
// chose. Linux tailscaled routes IPv4 peers one /32 at a time, so any other address in 100.64.0.0/10
// leaves by the default route.
func viaTailscale0(c net.Conn) bool {
	local, err := netip.ParseAddrPort(c.LocalAddr().String())
	return err == nil && slices.Contains(tailnetAddrs(), local.Addr().Unmap())
}

// connect dials the host, directly or through the proxy. Only this stage is retried: a new ephemeral
// node may not be in the peer's netmap yet, and nothing has been sent that could run twice.
func connect(ctx context.Context, a *app) (*trackedConn, error) {
	const unreachable = "could not connect to the host"
	var d proxy.ContextDialer = a.dialer
	if a.cfg.proxy != "" {
		p, err := proxy.SOCKS5("tcp", a.cfg.proxy, nil, a.dialer)
		if err != nil {
			return nil, newErr(classTunnel, unreachable)
		}
		d = p.(proxy.ContextDialer)
	}
	addr := netip.AddrPortFrom(a.cfg.host, a.cfg.port).String()

	budget, cancel := context.WithTimeout(ctx, cmp.Or(a.connectBudget, defaultConnectBudget))
	defer cancel()
	for {
		attempt, stop := context.WithTimeout(budget, cmp.Or(a.connectTimeout, defaultConnectTimeout))
		c, err := d.DialContext(attempt, "tcp", addr)
		stop()
		failed := unreachable
		if err == nil {
			if a.cfg.hostKey != nil || viaTailscale0(c) {
				return &trackedConn{Conn: c}, nil
			}
			_ = c.Close()
			failed = "the connection to the host did not go through tailscale0"
		}
		if a.sleep(budget, cmp.Or(a.retryPause, defaultRetryPause)) != nil {
			return nil, newErr(classTunnel, failed)
		}
	}
}

// handshake logs in over conn with the password, accepting only the pinned host key, or any key when
// there is no pin (connect has then checked the route). It closes conn on failure. No BannerCallback is
// set, so the server's banner is dropped.
func handshake(ctx context.Context, a *app, conn *trackedConn) (*ssh.Client, error) {
	var algorithms []string // nil means the library's defaults
	if a.cfg.hostKey != nil {
		algorithms = []string{a.cfg.hostKey.Type()}
		if algorithms[0] == ssh.KeyAlgoRSA {
			algorithms = []string{ssh.KeyAlgoRSASHA512, ssh.KeyAlgoRSASHA256}
		}
	}
	var mismatch atomic.Bool
	// x/crypto offers a password again after a partial success, up to 64 times.
	var offered, reoffered bool
	password := func() (string, error) {
		if offered {
			reoffered = true
			return "", errors.New("password already offered")
		}
		offered = true
		return a.cfg.password, nil
	}
	cfg := &ssh.ClientConfig{
		User:              a.cfg.user,
		Auth:              []ssh.AuthMethod{ssh.PasswordCallback(password)},
		HostKeyAlgorithms: algorithms,
		HostKeyCallback: func(_ string, _ net.Addr, key ssh.PublicKey) error {
			if a.cfg.hostKey == nil || bytes.Equal(key.Marshal(), a.cfg.hostKey.Marshal()) {
				return nil
			}
			mismatch.Store(true)
			return errors.New("host key is not pinned")
		},
	}

	failed := newErr(classSSH, "ssh handshake failed")
	// ClientConfig.Timeout only covers a dial, so the deadline goes on the connection.
	if err := conn.SetDeadline(time.Now().Add(cmp.Or(a.handshakeTimeout, defaultHandshakeTimeout))); err != nil {
		_ = conn.Close()
		return nil, failed
	}
	stop := context.AfterFunc(ctx, func() { _ = conn.Close() })
	defer stop()

	c, chans, reqs, err := ssh.NewClientConn(conn, "host", cfg)
	if err != nil {
		_ = conn.Close()
		var negotiation *ssh.AlgorithmNegotiationError
		switch {
		case mismatch.Load() || errors.As(err, &negotiation) && negotiation.What == "host key":
			return nil, newErr(classHostKey, "the server host key does not match the pin")
		case reoffered || strings.Contains(err.Error(), "unable to authenticate"):
			return nil, newErr(classAuth, "password authentication refused")
		}
		return nil, failed
	}
	if err := conn.SetDeadline(time.Time{}); err != nil {
		_ = conn.Close()
		return nil, failed
	}
	return ssh.NewClient(c, chans, reqs), nil
}
