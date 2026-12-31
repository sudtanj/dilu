package main

import (
	"crypto/rand"
	"errors"
	"net/netip"
	"strings"
	"testing"

	"golang.org/x/crypto/ssh"
)

const (
	cfgHost    = "192.0.2.77"
	cfgCommand = "uptime-marker"
)

func pinOf(t *testing.T, keyType string) string {
	t.Helper()
	return string(ssh.MarshalAuthorizedKey(newSigner(t, keyType).PublicKey()))
}

func validEnv(t *testing.T) map[string]string {
	t.Helper()
	return map[string]string{
		"DILU_SSH_PASSWORD": testPassword,
		"DILU_SSH_HOST_KEY": pinOf(t, "ed25519"),
	}
}

func validArgs() []string {
	return []string{"--host", cfgHost, "--user", testUser, "--command", cfgCommand}
}

// argsWith is validArgs with one flag's value replaced, or the flag appended.
func argsWith(flag, value string) []string {
	args := validArgs()
	for i := 0; i < len(args); i += 2 {
		if args[i] == flag {
			args[i+1] = value
			return args
		}
	}
	return append(args, flag, value)
}

func argsWithout(flag string) []string {
	var out []string
	args := validArgs()
	for i := 0; i < len(args); i += 2 {
		if args[i] != flag {
			out = append(out, args[i], args[i+1])
		}
	}
	return out
}

func getenvOf(m map[string]string) func(string) string {
	return func(k string) string { return m[k] }
}

// wantUsage asserts a one-line usage error that names name and holds none of values.
func wantUsage(t *testing.T, err error, name string, values ...string) {
	t.Helper()
	var te *toolErr
	if !errors.As(err, &te) {
		t.Fatalf("want *toolErr, got %v", err)
	}
	if te.class != classUsage || te.class.exit() != 200 {
		t.Errorf("class %v exit %d, want usage 200", te.class, te.class.exit())
	}
	if !strings.Contains(te.msg, name) {
		t.Errorf("message %q does not name %s", te.msg, name)
	}
	if strings.ContainsAny(te.msg, "\r\n") {
		t.Errorf("message must be one line: %q", te.msg)
	}
	for _, v := range append(values, testPassword, testUser, cfgHost, cfgCommand) {
		if v != "" && strings.Contains(te.msg, v) {
			t.Errorf("message %q contains the value %q", te.msg, v)
		}
	}
}

// AC 3
func TestConfigValid(t *testing.T) {
	env := validEnv(t)
	cfg, err := loadConfig(getenvOf(env), validArgs())
	if err != nil {
		t.Fatal(err)
	}
	if cfg.host != netip.MustParseAddr(cfgHost) || cfg.port != 22 || cfg.user != testUser ||
		cfg.command != cfgCommand || cfg.password != testPassword || cfg.proxy != "" {
		t.Errorf("unexpected config: host %v port %d proxy %q", cfg.host, cfg.port, cfg.proxy)
	}
	if cfg.hostKey == nil || string(ssh.MarshalAuthorizedKey(cfg.hostKey)) != env["DILU_SSH_HOST_KEY"] {
		t.Error("host key is not the pin")
	}
}

// AC 3
func TestConfigAccepted(t *testing.T) {
	cases := []struct {
		flag, value, wantHost string
		wantPort              uint16
	}{
		{"--host", " 192.0.2.9 \n", "192.0.2.9", 22},
		{"--host", "2001:db8::1", "2001:db8::1", 22},
		{"--port", "1", cfgHost, 1},
		{"--port", "65535", cfgHost, 65535},
		{"--port", " 2222\n", cfgHost, 2222},
	}
	for _, c := range cases {
		cfg, err := loadConfig(getenvOf(validEnv(t)), argsWith(c.flag, c.value))
		if err != nil {
			t.Errorf("%s %q: %v", c.flag, c.value, err)
			continue
		}
		if cfg.host != netip.MustParseAddr(c.wantHost) || cfg.port != c.wantPort {
			t.Errorf("%s %q: host %v port %d", c.flag, c.value, cfg.host, cfg.port)
		}
	}
	for _, raw := range []string{" spaced  user ", "ünïcode-user"} {
		cfg, err := loadConfig(getenvOf(validEnv(t)), argsWith("--user", raw))
		if err != nil || cfg.user != raw {
			t.Errorf("user %q: got %q, %v", raw, cfg.user, err)
		}
	}
	for _, raw := range []string{"  ", "  printf 'a\nb'\r\n", "echo \xff\xfe"} {
		cfg, err := loadConfig(getenvOf(validEnv(t)), argsWith("--command", raw))
		if err != nil || cfg.command != raw {
			t.Errorf("command %q: got %q, %v", raw, cfg.command, err)
		}
	}
	for _, raw := range []string{"  ", " padded ", "trailing\n", "p$a\"s's\\ é漢", strings.Repeat("x", 4096)} {
		env := validEnv(t)
		env["DILU_SSH_PASSWORD"] = raw
		cfg, err := loadConfig(getenvOf(env), validArgs())
		if err != nil || cfg.password != raw {
			t.Errorf("password %q was changed or refused: %v", raw, err)
		}
	}
}

// AC 3, AC 10
func TestConfigFlagErrors(t *testing.T) {
	cases := []struct {
		name string
		args []string
		flag string
	}{
		{"no arguments", nil, "--host"},
		{"host missing", argsWithout("--host"), "--host"},
		{"host empty", argsWith("--host", ""), "--host"},
		{"host blank", argsWith("--host", " \n"), "--host"},
		{"host name", argsWith("--host", "host.invalid"), "--host"},
		{"host zone", argsWith("--host", "fe80::1%eth0"), "--host"},
		{"host with port", argsWith("--host", "192.0.2.1:22"), "--host"},
		{"host bracketed", argsWith("--host", "[2001:db8::1]"), "--host"},
		{"host out of range", argsWith("--host", "192.0.2.256"), "--host"},
		{"host prefix", argsWith("--host", "192.0.2.1/32"), "--host"},
		{"port empty", argsWith("--port", ""), "--port"},
		{"port zero", argsWith("--port", "0"), "--port"},
		{"port too big", argsWith("--port", "65536"), "--port"},
		{"port negative", argsWith("--port", "-1"), "--port"},
		{"port signed", argsWith("--port", "+22"), "--port"},
		{"port hex", argsWith("--port", "0x16"), "--port"},
		{"port name", argsWith("--port", "ssh-marker"), "--port"},
		{"user missing", argsWithout("--user"), "--user"},
		{"user empty", argsWith("--user", ""), "--user"},
		{"user newline", argsWith("--user", "a-marker\nb"), "--user"},
		{"user return", argsWith("--user", "a-marker\rb"), "--user"},
		{"user trailing newline", argsWith("--user", "a-marker\n"), "--user"},
		{"command missing", argsWithout("--command"), "--command"},
		{"command empty", argsWith("--command", ""), "--command"},
		{"host twice", append(validArgs(), "--host", cfgHost), "--host"},
		{"port twice", append(validArgs(), "--port", "22", "--port", "22"), "--port"},
		{"user twice", append(validArgs(), "--user", testUser), "--user"},
		{"command twice", append(validArgs(), "--command", cfgCommand), "--command"},
		{"positional", append(validArgs(), "extra-marker"), ""},
		{"unknown flag", append(validArgs(), "--unknown-marker"), ""},
		{"flag without value", append(validArgs(), "--port"), ""},
		{"help", []string{"-h"}, ""},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			_, err := loadConfig(getenvOf(validEnv(t)), c.args)
			wantUsage(t, err, c.flag, "host.invalid", "ssh-marker", "a-marker", "extra-marker", "unknown-marker", "fe80")
		})
	}
}

// AC 4: there is no password flag, and a try at one is not echoed.
func TestNoPasswordFlag(t *testing.T) {
	secret := "argv-secret-" + rand.Text()
	for _, args := range [][]string{
		append(validArgs(), "--password", secret),
		append(validArgs(), "--password="+secret),
	} {
		_, err := loadConfig(getenvOf(validEnv(t)), args)
		wantUsage(t, err, "", secret)
	}
}

// AC 3
func TestConfigPasswordRequired(t *testing.T) {
	env := validEnv(t)
	delete(env, "DILU_SSH_PASSWORD")
	_, err := loadConfig(getenvOf(env), validArgs())
	wantUsage(t, err, "DILU_SSH_PASSWORD")
}

func certPin(t *testing.T) string {
	t.Helper()
	cert := &ssh.Certificate{
		Key:             newSigner(t, "ed25519").PublicKey(),
		CertType:        ssh.HostCert,
		ValidPrincipals: []string{"cert.invalid"},
		ValidBefore:     ssh.CertTimeInfinity,
	}
	if err := cert.SignCert(rand.Reader, newSigner(t, "ed25519")); err != nil {
		t.Fatal(err)
	}
	return string(ssh.MarshalAuthorizedKey(cert))
}

// AC 5
func TestPinRequired(t *testing.T) {
	pin := strings.TrimSpace(pinOf(t, "ed25519"))
	cases := []struct{ name, value string }{
		{"unset", ""},
		{"blank", " \t\r\n"},
		{"two keys", pin + "\n" + pin},
		{"bad first line", "not-a-key-marker\n" + pin},
		{"comment first line", "# pin-marker\n" + pin},
		{"carriage return inside", pin + "\r" + pin},
		{"known_hosts line", "192.0.2.77 " + pin},
		{"options", "no-pty " + pin},
		{"cert-authority marker", "@cert-authority * " + pin},
		{"certificate", certPin(t)},
		{"garbage", "garbage-marker"},
		{"type only", "ssh-ed25519"},
		{"truncated", pin[:len(pin)-12]},
		{"private key", "-----BEGIN OPENSSH PRIVATE KEY-----\nbWFya2Vy\n-----END OPENSSH PRIVATE KEY-----\n"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			env := validEnv(t)
			env["DILU_SSH_HOST_KEY"] = c.value
			_, err := loadConfig(getenvOf(env), validArgs())
			wantUsage(t, err, "DILU_SSH_HOST_KEY", "marker", pin)
		})
	}
}

// AC 5: the line `cat ssh_host_*_key.pub` prints, with its comment and newline, is accepted.
func TestPinAccepted(t *testing.T) {
	for _, keyType := range []string{"ed25519", "rsa", "ecdsa"} {
		pin := strings.TrimSpace(pinOf(t, keyType))
		for _, raw := range []string{pin, pin + "\n", pin + " root@host-comment\r\n", "  " + pin + "  "} {
			env := validEnv(t)
			env["DILU_SSH_HOST_KEY"] = raw
			cfg, err := loadConfig(getenvOf(env), validArgs())
			if err != nil {
				t.Errorf("%s: %q: %v", keyType, raw, err)
				continue
			}
			if got := strings.TrimSpace(string(ssh.MarshalAuthorizedKey(cfg.hostKey))); got != pin {
				t.Errorf("%s: host key %q, want %q", keyType, got, pin)
			}
		}
	}
}

// AC 7
func TestConfigProxy(t *testing.T) {
	good := []struct{ value, want string }{
		{"", ""},
		{"socks5://127.0.0.1:1055", "127.0.0.1:1055"},
		{"socks5h://127.0.0.1:1055", "127.0.0.1:1055"},
		{"socks5://127.8.9.10:1", "127.8.9.10:1"},
		{"socks5://[::1]:1055", "[::1]:1055"},
	}
	for _, c := range good {
		env := validEnv(t)
		env["ALL_PROXY"] = c.value
		cfg, err := loadConfig(getenvOf(env), validArgs())
		if err != nil || cfg.proxy != c.want {
			t.Errorf("%q: proxy %q err %v, want %q", c.value, cfg.proxy, err, c.want)
		}
	}
	bad := []string{
		"http://127.0.0.1:1055",
		"https://127.0.0.1:1055",
		"socks4://127.0.0.1:1055",
		"127.0.0.1:1055",
		"socks5://",
		"socks5://127.0.0.1",
		"socks5://localhost:1055",
		"socks5://192.0.2.1:1055",
		"socks5://[2001:db8::1]:1055",
		"socks5://proxy-user:proxy-pass@127.0.0.1:1055",
		"socks5://127.0.0.1:1055/proxy-path",
		"socks5://127.0.0.1:port-marker",
		"socks5://127.0.0.1:0",
		"socks5://127.0.0.1:1055?q",
		"socks5://127.0.0.1:1055?q=1",
		"socks5://127.0.0.1:1055#f",
		" ",
	}
	for _, v := range bad {
		env := validEnv(t)
		env["ALL_PROXY"] = v
		_, err := loadConfig(getenvOf(env), validArgs())
		wantUsage(t, err, "ALL_PROXY", "proxy-user", "proxy-pass", "proxy-path", "port-marker", "192.0.2.1", "localhost")
	}
}

// AC 3, AC 5: only the three documented variables are read.
func TestConfigReadsOnlyItsVariables(t *testing.T) {
	env := validEnv(t)
	read := map[string]bool{}
	_, err := loadConfig(func(k string) string {
		read[k] = true
		return env[k]
	}, validArgs())
	if err != nil {
		t.Fatal(err)
	}
	for k := range read {
		if k != "DILU_SSH_PASSWORD" && k != "DILU_SSH_HOST_KEY" && k != "ALL_PROXY" {
			t.Errorf("read %s", k)
		}
	}
}

const noPinRefused = "DILU_SSH_HOST_KEY is not set and --host is not a Tailscale address via tailscale0"

// fakeTailnet stands in for tailscale0 with addrs; with none, the interface is absent or down.
func fakeTailnet(t *testing.T, addrs ...string) {
	t.Helper()
	old := tailnetAddrs
	t.Cleanup(func() { tailnetAddrs = old })
	tailnetAddrs = func() []netip.Addr {
		var out []netip.Addr
		for _, a := range addrs {
			out = append(out, netip.MustParseAddr(a))
		}
		return out
	}
}

// AC 13
func TestConfigWithoutPin(t *testing.T) {
	const proxy = "socks5://127.0.0.1:1055"
	cases := []struct {
		name, host, pin, proxy string
		tun, ok                bool
	}{
		{"IPv4 peer", "100.64.0.1", "", "", true, true},
		{"top of the IPv4 range", "100.127.255.254", "", "", true, true},
		{"under the service range", "100.100.99.255", "", "", true, true},
		{"over the service range", "100.100.101.0", "", "", true, true},
		{"bottom of the service range", "100.100.100.0", "", "", true, false},
		{"top of the service range", "100.100.100.255", "", "", true, false},
		{"end of the IPv6 range", "fd7a:115c:a1e0:ffff:ffff:ffff:ffff:ffff", "", "", true, true},
		{"IPv6 peer", "fd7a:115c:a1e0::1", "", "", true, true},
		{"blank pin", "100.64.0.1", " \n", "", true, true},
		{"below the range", "100.63.255.255", "", "", true, false},
		{"above the range", "100.128.0.0", "", "", true, false},
		{"LAN address", "192.0.2.77", "", "", true, false},
		{"other ULA", "fd7a:115c:a1e1::1", "", "", true, false},
		{"IPv4-mapped", "::ffff:100.64.0.1", "", "", true, false},
		{"service address", "100.100.100.100", "", "", true, false},
		{"service range", "100.100.100.1", "", "", true, false},
		{"no tailscale0", "100.64.0.1", "", "", false, false},
		{"proxy mode", "100.64.0.1", "", proxy, false, false},
		{"proxy beside tailscale0", "100.64.0.1", "", proxy, true, false},
		{"blank pin and proxy", "100.64.0.1", " \t\r\n", proxy, true, false},
		{"blank pin, no tailscale0", "100.64.0.1", " ", "", false, false},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			if c.tun {
				fakeTailnet(t, "100.64.0.2")
			} else {
				fakeTailnet(t)
			}
			env := validEnv(t)
			env["DILU_SSH_HOST_KEY"], env["ALL_PROXY"] = c.pin, c.proxy
			cfg, err := loadConfig(getenvOf(env), argsWith("--host", c.host))
			if !c.ok {
				wantUsage(t, err, noPinRefused, c.host)
				return
			}
			if err != nil || cfg.hostKey != nil {
				t.Fatalf("host key %v, err %v", cfg.hostKey, err)
			}
		})
	}
}

// AC 13: a variable that is not set at all reads as blank.
func TestConfigPinUnset(t *testing.T) {
	fakeTailnet(t, "100.64.0.2")
	env := validEnv(t)
	delete(env, "DILU_SSH_HOST_KEY")
	cfg, err := loadConfig(getenvOf(env), argsWith("--host", "100.64.0.1"))
	if err != nil || cfg.hostKey != nil {
		t.Fatalf("host key %v, err %v", cfg.hostKey, err)
	}
}
