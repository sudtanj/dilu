package main

import (
	"bytes"
	"fmt"
	"io"
	mrand "math/rand"
	"net/netip"
	"strings"
	"testing"

	"golang.org/x/crypto/ssh"
)

// Invariants are numbered as in plan.md. The generators are seeded, so a failure reproduces.

func randomString(rng *mrand.Rand, alphabet []rune, n int) string {
	out := make([]rune, n)
	for i := range out {
		out[i] = alphabet[rng.Intn(len(alphabet))]
	}
	return string(out)
}

var secretRunes = []rune("abcXYZ019 $'\"\\%{}\n\r\té漢:=")

type fault struct {
	pin, password, dial, sshd, remote int
	status                            uint32
	stdin                             int
}

func TestPropertyFaultMatrix(t *testing.T) {
	testFirst(t)
	rng := mrand.New(mrand.NewSource(20261230))
	statuses := []uint32{0, 0, 1, 7, 64, 127, 199, 200, 207, 255, 256}
	for i := 0; i < 80; i++ {
		f := fault{
			pin: rng.Intn(5), password: rng.Intn(4), dial: rng.Intn(3), sshd: rng.Intn(6), remote: rng.Intn(5),
			status: statuses[rng.Intn(len(statuses))], stdin: rng.Intn(100000),
		}
		password := "pw" + randomString(rng, secretRunes, 10+rng.Intn(30))
		payload := make([]byte, f.stdin)
		rng.Read(payload)
		t.Run(fmt.Sprintf("%d %+v", i, f), func(t *testing.T) {
			e := newEnv(t)
			e.a.cfg.password, e.sshd.password = password, password
			e.setStdin(bytes.NewReader(payload))
			switch f.pin {
			case 3:
				e.a.cfg.hostKey = newSigner(t, "ed25519").PublicKey()
			case 4:
				e.a.cfg.hostKey = newSigner(t, "ecdsa").PublicKey()
			}
			if f.password == 3 {
				e.sshd.password = "other"
			}
			if f.dial == 2 {
				e.dial.fail = 2
			}
			e.sshd.rejectExec = f.sshd == 4
			e.sshd.kbdOnly = f.sshd == 5
			switch f.remote {
			case 0, 1:
				e.sshd.behavior = e.sshd.echoStdin(f.status)
			case 2:
				e.sshd.behavior = exitMissing()
			case 3:
				e.sshd.behavior = dropConnection()
			case 4:
				e.sshd.behavior = e.sshd.dropAfter(int64(f.stdin / 2))
			}
			code := e.run()
			all := e.out.String() + e.errb.String()

			// 1: the password is in no output.
			if strings.Contains(all, password) {
				t.Errorf("password printed: %q", all)
			}

			// 2: a sent remote status of 0 to 199, or 200 to 207 with one matching line.
			ran := len(e.sshd.execs())
			sent := ran == 1 && f.remote <= 1 && f.status < 200 && code == int(f.status)
			lines := e.errorLines()
			switch {
			case code >= 200 && code <= 207:
				if len(lines) != 1 || !strings.HasPrefix(lines[0], "dilu-ssh: error["+classOfCode[code]+"]: ") {
					t.Errorf("exit %d with error lines %q", code, lines)
				}
			case !sent || len(lines) != 0:
				t.Errorf("exit %d with %d execs and error lines %q", code, ran, lines)
			}
			if ran > 1 {
				t.Errorf("%d exec requests", ran)
			}

			// 4 and 5.
			attempts := len(e.sshd.attempts())
			if f.pin >= 3 && (attempts != 0 || ran != 0 || code != 202) {
				t.Errorf("unpinned host: %d attempts, %d execs, exit %d", attempts, ran, code)
			}
			if attempts > 1 {
				t.Errorf("%d authentication attempts", attempts)
			}

			// 6: what the server got is a prefix of the input, and all of it on a clean 0.
			got := e.sshd.receivedStdin()
			if !bytes.HasPrefix(payload, got) {
				t.Errorf("stdin is not a prefix of the input: %d bytes", len(got))
			}
			if code == 0 && f.remote <= 1 && !bytes.Equal(got, payload) {
				t.Errorf("exit 0 with %d of %d stdin bytes", len(got), len(payload))
			}
		})
	}
}

type chunkReader struct {
	r   io.Reader
	rng *mrand.Rand
}

func (c chunkReader) Read(p []byte) (int, error) {
	n := 1 + c.rng.Intn(40000)
	if n < len(p) {
		p = p[:n]
	}
	return c.r.Read(p)
}

func TestPropertyStdinRoundTrip(t *testing.T) {
	testFirst(t)
	rng := mrand.New(mrand.NewSource(7))
	sizes := []int{0, 1, 16383, 16384, 16385, 32768, 32769, 1 << 20}
	for i := 0; i < 6; i++ {
		sizes = append(sizes, rng.Intn(5<<20+1))
	}
	for _, n := range sizes {
		t.Run(fmt.Sprint(n), func(t *testing.T) {
			payload := make([]byte, n)
			rng.Read(payload)
			e := newEnv(t)
			e.setStdin(chunkReader{bytes.NewReader(payload), rng})
			e.sshd.behavior = e.sshd.echoStdin(0)
			if code := e.run(); code != 0 {
				t.Fatalf("exit %d\n%s", code, e.errb.String())
			}
			if !bytes.Equal(e.sshd.receivedStdin(), payload) || !bytes.Equal(e.out.Bytes(), payload) {
				t.Error("stdin did not round-trip byte for byte")
			}
		})
	}
}

// Invariant 3: a pin that loads is one line holding exactly one plain key.
func TestPropertyPinMutations(t *testing.T) {
	testFirst(t)
	rng := mrand.New(mrand.NewSource(11))
	pin := strings.TrimSpace(pinOf(t, "ed25519"))
	extras := []string{"\n", "\r", " ", "#", "x", "=", ",", "\"", "ssh-ed25519 ", "no-pty ", "\x00", "é"}
	for i := 0; i < 3000; i++ {
		s := pin
		for range 1 + rng.Intn(3) {
			at := rng.Intn(len(s) + 1)
			switch rng.Intn(3) {
			case 0:
				s = s[:at] + extras[rng.Intn(len(extras))] + s[at:]
			case 1:
				s = s[:at] + s[min(at+1+rng.Intn(20), len(s)):]
			case 2:
				s = extras[rng.Intn(len(extras))] + "\n" + s
			}
		}
		env := validEnv(t)
		env["DILU_SSH_HOST_KEY"] = s
		cfg, err := loadConfig(getenvOf(env), validArgs())
		if err != nil {
			wantUsage(t, err, "DILU_SSH_HOST_KEY")
			continue
		}
		line := strings.TrimSpace(s)
		key, _, options, rest, perr := ssh.ParseAuthorizedKey([]byte(line))
		if strings.ContainsAny(line, "\r\n") || perr != nil || len(options) != 0 || len(rest) != 0 ||
			cfg.hostKey == nil || !bytes.Equal(cfg.hostKey.Marshal(), key.Marshal()) {
			t.Fatalf("accepted %q", s)
		}
	}
}

// Any host, port and proxy either loads within the rules or is a usage error.
func TestPropertyConfigValues(t *testing.T) {
	testFirst(t)
	rng := mrand.New(mrand.NewSource(3))
	alphabet := []rune("0123456789012345.:[]%/@-+ abcfsoh\n")
	for i := 0; i < 3000; i++ {
		env := validEnv(t)
		args := validArgs()
		value := randomString(rng, alphabet, rng.Intn(20))
		switch i % 3 {
		case 0:
			args = argsWith("--host", value)
		case 1:
			args = argsWith("--port", value)
		case 2:
			env["ALL_PROXY"] = []string{"", "socks5://", "socks5h://", "http://"}[rng.Intn(4)] + value
		}
		cfg, err := loadConfig(getenvOf(env), args)
		if err != nil {
			wantUsage(t, err, []string{"--host", "--port", "ALL_PROXY"}[i%3])
			continue
		}
		if !cfg.host.IsValid() || cfg.host.Zone() != "" || cfg.port == 0 {
			t.Fatalf("%q: host %v port %d", value, cfg.host, cfg.port)
		}
		if cfg.proxy != "" {
			ap, perr := netip.ParseAddrPort(cfg.proxy)
			if perr != nil || !ap.Addr().IsLoopback() {
				t.Fatalf("%q: proxy %q is not a loopback address", env["ALL_PROXY"], cfg.proxy)
			}
		}
	}
}
