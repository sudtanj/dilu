package main

import (
	"bytes"
	"fmt"
	"io"
	"math/rand"
	"strings"
	"testing"

	"golang.org/x/crypto/ssh"
)

// fault describes one random combination of failures. The generator is seeded, so a failing
// iteration reproduces from its printed description.
type fault struct {
	token, attrs, imp, relay, sshd, remote int
	remoteStatus                           uint32
}

func (f fault) String() string {
	return fmt.Sprintf("token=%d attrs=%d import=%d relay=%d sshd=%d remote=%d status=%d",
		f.token, f.attrs, f.imp, f.relay, f.sshd, f.remote, f.remoteStatus)
}

func (f fault) apply(t *testing.T, e *env) (started *int) {
	switch f.token {
	case 1:
		e.g.script("token", 400, -1)
		e.g.echoAssertion = true
	case 2:
		e.g.script("token", 503, 2)
	}
	switch f.attrs {
	case 1:
		e.g.script("attrs", 403, -1)
	case 2:
		e.g.attrs = []map[string]string{}
	case 3:
		e.g.script("attrs", 503, 1)
	}
	switch f.imp {
	case 1:
		e.g.script("import", 403, -1)
		e.g.importMessage = "denied " + canary.token + " " + canary.pemBody[0]
	case 2:
		e.g.script("import", 503, 1)
	case 3:
		e.g.noPosix = true
	}
	switch f.relay {
	case 1:
		e.relay.script(rep(relayStep{closeCode: 4033}, 40)...)
	case 2:
		e.relay.script(rep(relayStep{closeCode: 4047}, 40)...)
	case 3:
		e.relay.script(rep(relayStep{closeCode: 4003}, 2)...)
	case 4:
		e.relay.script(rep(relayStep{wrongFirst: true}, 40)...)
	case 5:
		e.relay.script(relayStep{status: 503})
	}
	switch f.sshd {
	case 1:
		e.sshd.refuse.Store(2)
	case 2:
		e.sshd.refuse.Store(1000)
	case 3:
		e.sshd.rejectExec = true
	case 4:
		e.g.hostKeys = []ssh.PublicKey{unrelatedKey(t)}
	}
	var inner execBehavior
	switch f.remote {
	case 0:
		inner = exitWith(f.remoteStatus)
	case 1:
		inner = exitSignal("TERM")
	case 2:
		inner = exitMissing()
	case 3:
		inner = dropConnection()
	case 4:
		inner = exitWith(256)
	}
	marks := new(int)
	*marks = -1
	e.sshd.behavior = func(s *sshdSession) {
		*marks = len(e.g.seen())
		inner(s)
	}
	return marks
}

func TestPropertyFaultMatrix(t *testing.T) {
	seed := int64(20261226)
	rng := rand.New(rand.NewSource(seed))
	statuses := []uint32{0, 0, 1, 7, 64, 143, 255}
	for i := 0; i < 60; i++ {
		f := fault{
			token: rng.Intn(3), attrs: rng.Intn(4), imp: rng.Intn(4), relay: rng.Intn(6), sshd: rng.Intn(5),
			remote: rng.Intn(5), remoteStatus: statuses[rng.Intn(len(statuses))],
		}
		t.Run(fmt.Sprintf("%d %s", i, f), func(t *testing.T) {
			e := newEnv(t)
			mark := f.apply(t, e)
			code := e.run()
			out := e.allOutput()

			// 1: no secret in any scenario.
			e.noSecretsIn(out)

			// 2: exit 0 only for an explicit status 0; 200 to 207 come with exactly one matching line.
			_, _, execs := e.sshd.snapshot()
			if code == 0 && (execs != 1 || f.remote != 0 || f.remoteStatus != 0) {
				t.Errorf("exit 0 without an explicit remote status 0 (execs %d)", execs)
			}
			lines := e.errorLines()
			if code >= 200 && code <= 207 {
				if len(lines) != 1 || !strings.HasPrefix(lines[0], "dilu-gcp-ssh: error["+classOfCode[code]+"]: ") {
					t.Errorf("exit %d with error lines %q", code, lines)
				}
			} else if len(lines) != 0 {
				t.Errorf("exit %d with error lines %q", code, lines)
			}
			if f.remote == 4 && execs == 1 && code != 205 {
				t.Errorf("status 256 gave exit %d, want 205", code)
			}
			if f.remote == 3 && execs == 1 && code != 206 {
				t.Errorf("dropped transport gave exit %d, want 206", code)
			}

			// 3: one start at most, and after it only the delete talks to the network.
			if execs > 1 {
				t.Errorf("%d exec requests", execs)
			}
			if execs == 1 {
				for _, r := range e.g.seen()[*mark:] {
					if r.method != "DELETE" {
						t.Errorf("request after Start: %s %s", r.method, r.path)
					}
				}
			}

			// 4: a successful import is followed by exactly one delete of that fingerprint.
			imp, fp := e.g.importedKey()
			d := e.g.deletes()
			switch {
			case imp == nil && len(d) != 0:
				t.Errorf("deleted %v without an import", d)
			case imp != nil && (len(d) != 1 || d[0] != fp):
				t.Errorf("deletes %v, want exactly [%s]", d, fp)
			}

			// 6: a host key outside the pinned list never gets a command.
			if f.sshd == 4 && execs != 0 {
				t.Error("command ran against an unpinned host key")
			}

			// 8: every request went to a fake, on an expected path.
			for _, r := range e.g.seen() {
				okPath := r.path == "/token" || strings.HasPrefix(r.path, "/oslogin/v1/") || strings.HasPrefix(r.path, "/compute/v1/")
				if !okPath || r.host != strings.TrimPrefix(e.g.srv.URL, "http://") {
					t.Errorf("unexpected request %s %s%s", r.method, r.host, r.path)
				}
			}
		})
	}
}

type chunkReader struct {
	r   io.Reader
	rng *rand.Rand
}

func (c chunkReader) Read(p []byte) (int, error) {
	n := 1 + c.rng.Intn(40000)
	if n < len(p) {
		p = p[:n]
	}
	return c.r.Read(p)
}

func TestPropertyStdinRoundTrip(t *testing.T) {
	rng := rand.New(rand.NewSource(7))
	sizes := []int{0, 1, 16383, 16384, 16385, 32769, 100000, 1 << 20, 5 << 20}
	for i := 0; i < 6; i++ {
		sizes = append(sizes, rng.Intn(5<<20+1))
	}
	for _, n := range sizes {
		t.Run(fmt.Sprint(n), func(t *testing.T) {
			payload := make([]byte, n)
			rng.Read(payload)
			e := newEnv(t)
			e.setStdin(chunkReader{bytes.NewReader(payload), rng})
			e.sshd.behavior = e.sshd.echoStdin()
			if code := e.run(); code != 0 {
				t.Fatalf("exit %d\n%s", code, e.errb.String())
			}
			if !bytes.Equal(e.sshd.receivedStdin(), payload) || !bytes.Equal(e.out.Bytes(), payload) {
				t.Error("stdin did not round-trip byte for byte")
			}
			sizes, _, _, _ := e.relay.frameStats()
			for _, s := range sizes {
				if s > 16384 {
					t.Fatalf("DATA frame of %d bytes", s)
				}
			}
		})
	}
}

func TestPropertyRandomHostKeysNeverPass(t *testing.T) {
	for i := 0; i < 10; i++ {
		e := newEnv(t)
		keys := make([]ssh.PublicKey, 1+i%3)
		for j := range keys {
			keys[j] = unrelatedKey(t)
		}
		e.g.hostKeys = keys
		e.wantTool(e.run(), 202)
		if _, _, execs := e.sshd.snapshot(); execs != 0 {
			t.Fatalf("iteration %d: command ran", i)
		}
	}
}
