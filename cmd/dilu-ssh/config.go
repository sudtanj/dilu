package main

import (
	"errors"
	"flag"
	"io"
	"net/netip"
	"net/url"
	"strconv"
	"strings"

	"golang.org/x/crypto/ssh"
)

const usage = "usage: dilu-ssh --host IP [--port P] --user U --command CMD (no other arguments)"

type config struct {
	host     netip.Addr
	port     uint16
	user     string
	command  string
	password string
	hostKey  ssh.PublicKey // never nil after loadConfig
	proxy    string        // "127.0.0.1:N" or ""
}

type onceFlag struct {
	value         string
	set, repeated bool
}

func (f *onceFlag) String() string { return f.value }

func (f *onceFlag) Set(v string) error {
	if f.set {
		f.repeated = true
		return errors.New("repeated")
	}
	f.set, f.value = true, v
	return nil
}

// loadConfig is the only reader of the environment. Errors name the flag or variable, never its value.
func loadConfig(getenv func(string) string, args []string) (config, error) {
	var host, port, user, command onceFlag
	flags := []struct {
		name string
		flag *onceFlag
	}{{"host", &host}, {"port", &port}, {"user", &user}, {"command", &command}}
	fs := flag.NewFlagSet("dilu-ssh", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	for _, f := range flags {
		fs.Var(f.flag, f.name, "")
	}
	err := fs.Parse(args)
	for _, f := range flags {
		if f.flag.repeated {
			return config{}, newErr(classUsage, "--"+f.name+" is given more than once")
		}
	}
	if err != nil || fs.NArg() > 0 {
		return config{}, newErr(classUsage, usage)
	}

	cfg := config{port: 22, user: user.value, command: command.value}
	cfg.host, err = netip.ParseAddr(strings.TrimSpace(host.value))
	if err != nil || cfg.host.Zone() != "" {
		return config{}, newErr(classUsage, "--host must be an IPv4 or IPv6 address without a zone")
	}
	if port.set {
		n, err := strconv.ParseUint(strings.TrimSpace(port.value), 10, 16)
		if err != nil || n == 0 {
			return config{}, newErr(classUsage, "--port must be a number from 1 to 65535")
		}
		cfg.port = uint16(n)
	}
	if cfg.user == "" || strings.ContainsAny(cfg.user, "\r\n") {
		return config{}, newErr(classUsage, "--user must be one non-empty line")
	}
	if cfg.command == "" {
		return config{}, newErr(classUsage, "--command is required")
	}
	if cfg.password = getenv("DILU_SSH_PASSWORD"); cfg.password == "" {
		return config{}, newErr(classUsage, "DILU_SSH_PASSWORD is not set")
	}
	if cfg.hostKey, err = parsePin(getenv("DILU_SSH_HOST_KEY")); err != nil {
		return config{}, err
	}
	if cfg.proxy, err = parseProxy(getenv("ALL_PROXY")); err != nil {
		return config{}, err
	}
	return cfg, nil
}

// parsePin accepts exactly one plain public key line.
func parsePin(raw string) (ssh.PublicKey, error) {
	line := strings.TrimSpace(raw)
	if line == "" {
		return nil, newErr(classUsage, "DILU_SSH_HOST_KEY is not set")
	}
	bad := newErr(classUsage, "DILU_SSH_HOST_KEY is not one public key line")
	// ParseAuthorizedKey skips lines it cannot read, so a bad first line would pass without this.
	if strings.ContainsAny(line, "\r\n") {
		return nil, bad
	}
	key, _, options, _, err := ssh.ParseAuthorizedKey([]byte(line))
	if err != nil || len(options) > 0 {
		return nil, bad
	}
	if _, cert := key.(*ssh.Certificate); cert {
		return nil, bad
	}
	return key, nil
}

// parseProxy allows only a SOCKS5 proxy on loopback, which is what dilu-env sets in proxy mode.
func parseProxy(raw string) (string, error) {
	if raw == "" {
		return "", nil
	}
	bad := newErr(classUsage, "ALL_PROXY must be socks5://LOOPBACK-IP:PORT or unset")
	u, err := url.Parse(raw)
	if err != nil || (u.Scheme != "socks5" && u.Scheme != "socks5h") || u.User != nil ||
		u.Path != "" || u.RawQuery != "" || u.Fragment != "" {
		return "", bad
	}
	ap, err := netip.ParseAddrPort(u.Host)
	if err != nil || !ap.Addr().IsLoopback() || ap.Port() == 0 {
		return "", bad
	}
	return u.Host, nil
}
