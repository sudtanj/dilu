package main

import (
	"strings"
	"testing"
)

func TestExitCodeConstants(t *testing.T) {
	got := []int{exitUsage, exitAuth, exitHostKey, exitTunnel, exitSSH, exitStatus, exitLost, exitInternal}
	for i, c := range got {
		if c != 200+i {
			t.Errorf("code %d is %d, want %d", i, c, 200+i)
		}
	}
}

// Google's message field reaches the tool line with control characters, newlines and a leading "::"
// removed, cut to 200 characters.
func TestGoogleMessageSanitised(t *testing.T) {
	cases := []struct {
		name, message string
		check         func(t *testing.T, line string)
	}{
		{"newline and control", "first\nsecond\x1b[31m\x00red", func(t *testing.T, line string) {
			if strings.ContainsAny(line, "\x1b\x00\r") {
				t.Errorf("control characters survived: %q", line)
			}
		}},
		{"format and separator characters", "a\u2028b\u2029c\u202edcba\u200bz\u2066y", func(t *testing.T, line string) {
			if strings.ContainsAny(line, "\u2028\u2029\u202e\u200b\u2066") {
				t.Errorf("bidi, zero-width or line separator characters survived: %q", line)
			}
		}},
		{"leading runner command", "::add-mask::value", func(t *testing.T, line string) {
			if strings.Contains(line, ": ::") || strings.HasPrefix(line, "::") {
				t.Errorf("leading :: survived: %q", line)
			}
		}},
		{"long", strings.Repeat("m", 5000), func(t *testing.T, line string) {
			if strings.Count(line, "m") > 200+len("error[auth]: OS Login import: HTTP 403 PERMISSION_DENIED:") {
				t.Errorf("message not cut: %d bytes", len(line))
			}
		}},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			e := newEnv(t)
			e.g.script("import", 403, -1)
			e.g.importMessage = c.message
			e.wantTool(e.run(), 201)
			c.check(t, e.errorLines()[0])
		})
	}
}

func TestErrorLineNamesStatus(t *testing.T) {
	e := newEnv(t)
	e.g.script("import", 403, -1)
	e.wantTool(e.run(), 201)
	line := e.errorLines()[0]
	if !strings.Contains(line, "403") || !strings.Contains(line, "PERMISSION_DENIED") {
		t.Errorf("want HTTP status and Google status in %q", line)
	}
}

func TestRemoteExitLine(t *testing.T) {
	e := newEnv(t)
	e.sshd.behavior = exitWith(7)
	if code := e.run(); code != 7 {
		t.Fatalf("exit %d, want 7", code)
	}
	if len(e.errorLines()) != 0 {
		t.Errorf("a remote status is not a tool error: %q", e.errorLines())
	}
	found := false
	for _, l := range e.toolLines() {
		found = found || l == "dilu-gcp-ssh: remote exit 7"
	}
	if !found {
		t.Errorf("missing remote exit line in %q", e.toolLines())
	}
}

// A tool line starts on a fresh line even when the remote's last byte was not a newline.
func TestToolLineStartsOnFreshLine(t *testing.T) {
	e := newEnv(t)
	e.sshd.behavior = writeBoth("out", "no newline at end", 7)
	e.a.stdout = e.errb // one stream, so ordering is visible
	e.run()
	s := e.errb.String()
	i := strings.Index(s, "dilu-gcp-ssh: remote exit 7")
	if i < 1 || s[i-1] != '\n' {
		t.Errorf("tool line not on a fresh line: %q", s)
	}
}
