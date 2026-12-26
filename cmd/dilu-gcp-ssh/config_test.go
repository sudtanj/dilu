package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"testing"
)

func validEnv() map[string]string {
	return map[string]string{
		"GCP_SA_KEY":     string(canary.saKeyJSON),
		"GCP_PROJECT_ID": testProject,
		"GCP_ZONE":       testZone,
		"GCP_VM_NAME":    testVM,
	}
}

func getenvOf(m map[string]string) func(string) string {
	return func(k string) string { return m[k] }
}

func keyWith(t *testing.T, edit func(map[string]any)) string {
	t.Helper()
	var m map[string]any
	if err := json.Unmarshal(canary.saKeyJSON, &m); err != nil {
		t.Fatal(err)
	}
	edit(m)
	b, err := json.Marshal(m)
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}

func wantUsage(t *testing.T, err error, name string, values ...string) {
	t.Helper()
	var te *toolErr
	if !errors.As(err, &te) {
		t.Fatalf("want *toolErr, got %v", err)
	}
	if te.class != classUsage {
		t.Errorf("class %v, want usage", te.class)
	}
	if name != "" && !strings.Contains(te.msg, name) {
		t.Errorf("message %q does not name %s", te.msg, name)
	}
	if strings.ContainsAny(te.msg, "\r\n") {
		t.Errorf("message must be one line: %q", te.msg)
	}
	for _, v := range values {
		if v != "" && strings.Contains(te.msg, v) {
			t.Errorf("message %q contains the value %q", te.msg, v)
		}
	}
}

func TestConfigErrors(t *testing.T) {
	long := strings.Repeat("a", 64*1024+1)
	bigKey := keyWith(t, func(m map[string]any) { m["padding"] = long })
	cases := []struct {
		name, variable, value string
	}{
		{"project missing", "GCP_PROJECT_ID", ""},
		{"project uppercase", "GCP_PROJECT_ID", "BAD_Project_Value"},
		{"project too short", "GCP_PROJECT_ID", "abc"},
		{"project leading digit", "GCP_PROJECT_ID", "1placeholder-project"},
		{"project trailing dash", "GCP_PROJECT_ID", "placeholder-project-"},
		{"project whitespace only", "GCP_PROJECT_ID", " \t\n"},
		{"project inner space", "GCP_PROJECT_ID", "place holder-project"},
		{"zone missing", "GCP_ZONE", ""},
		{"zone malformed", "GCP_ZONE", "BAD-zone-value"},
		{"zone is a region", "GCP_ZONE", "us-central1"},
		{"vm missing", "GCP_VM_NAME", ""},
		{"vm uppercase", "GCP_VM_NAME", "Bad_Vm_Value"},
		{"vm leading digit", "GCP_VM_NAME", "9vm"},
		{"vm trailing dash", "GCP_VM_NAME", "vm-"},
		{"vm too long", "GCP_VM_NAME", "a" + strings.Repeat("b", 63)},
		{"key missing", "GCP_SA_KEY", ""},
		{"key whitespace only", "GCP_SA_KEY", "   "},
		{"key not json", "GCP_SA_KEY", "not-json-canary-value"},
		{"key is an array", "GCP_SA_KEY", "[]"},
		{"key truncated", "GCP_SA_KEY", string(canary.saKeyJSON[:len(canary.saKeyJSON)/2])},
		{"key without private_key", "GCP_SA_KEY", keyWith(t, func(m map[string]any) { delete(m, "private_key") })},
		{"key with empty private_key", "GCP_SA_KEY", keyWith(t, func(m map[string]any) { m["private_key"] = "" })},
		{"key without type", "GCP_SA_KEY", keyWith(t, func(m map[string]any) { delete(m, "type") })},
		{"key without client_email", "GCP_SA_KEY", keyWith(t, func(m map[string]any) { delete(m, "client_email") })},
		{"email uppercase", "GCP_SA_KEY", keyWith(t, func(m map[string]any) { m["client_email"] = "Ci-Deploy@placeholder-project.iam.gserviceaccount.com" })},
		{"email other domain", "GCP_SA_KEY", keyWith(t, func(m map[string]any) { m["client_email"] = "ci-deploy@example.com" })},
		{"email short local part", "GCP_SA_KEY", keyWith(t, func(m map[string]any) { m["client_email"] = "ci@placeholder-project.iam.gserviceaccount.com" })},
		{"email path injection", "GCP_SA_KEY", keyWith(t, func(m map[string]any) {
			m["client_email"] = "ci-deploy@placeholder-project.iam.gserviceaccount.com/../x"
		})},
		{"key over 64 KiB", "GCP_SA_KEY", bigKey},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			env := validEnv()
			env[c.variable] = c.value
			_, err := loadConfig(getenvOf(env), []string{"--command", "x"})
			if err == nil {
				t.Fatal("want an error")
			}
			wantUsage(t, err, c.variable, strings.TrimSpace(c.value))
		})
	}
}

func TestKeyParseProblemNamed(t *testing.T) {
	quoted, err := json.Marshal(string(canary.saKeyJSON))
	if err != nil {
		t.Fatal(err)
	}
	cases := []struct{ name, value, want string }{
		{"json string", string(quoted), fmt.Sprintf("(%d bytes, a JSON string instead)", len(quoted))},
		{"array", "[1]", "(3 bytes, a JSON array instead)"},
		{"field of the wrong type", `{"type":5}`, "(10 bytes, field type is a JSON number)"},
		{"byte order mark", "\uFEFF{}", "(5 bytes, starts with a byte order mark)"},
		{"raw newline in a string", "{\"private_key\":\"a\nb\"}", "(21 bytes, syntax error at byte 18)"},
		{"base64", "ewogICJ0eXBlIjog", "(16 bytes, syntax error at byte 1)"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			_, _, err := loadKey(c.value)
			wantUsage(t, err, "GCP_SA_KEY", c.value)
			if !strings.Contains(err.Error(), c.want) {
				t.Errorf("message %q does not contain %q", err, c.want)
			}
		})
	}
}

func TestConfigValid(t *testing.T) {
	env := validEnv()
	env["GCP_PROJECT_ID"] = "  " + testProject + "\n"
	env["GCP_ZONE"] = "\t" + testZone + " "
	env["GCP_VM_NAME"] = testVM + "\r\n"
	cfg, err := loadConfig(getenvOf(env), []string{"--command", "printf 'a\nb'"})
	if err != nil {
		t.Fatal(err)
	}
	if cfg.project != testProject || cfg.zone != testZone || cfg.vm != testVM {
		t.Errorf("plain values not trimmed: %q %q %q", cfg.project, cfg.zone, cfg.vm)
	}
	if cfg.saEmail != testEmail {
		t.Errorf("saEmail %q", cfg.saEmail)
	}
	if string(cfg.saKey) != string(canary.saKeyJSON) {
		t.Error("key must be kept byte for byte")
	}
	if cfg.command != "printf 'a\nb'" {
		t.Errorf("command changed: %q", cfg.command)
	}
}

func TestConfigCommandBytesPassThrough(t *testing.T) {
	for _, cmd := range []string{"echo \xff\xfe", "line1\nline2", "  spaced  ", "é; $(x) `y`"} {
		cfg, err := loadConfig(getenvOf(validEnv()), []string{"--command", cmd})
		if err != nil || cfg.command != cmd {
			t.Errorf("%q: got %q, %v", cmd, cfg.command, err)
		}
	}
}

func TestConfigFlagErrors(t *testing.T) {
	cases := []struct {
		name string
		args []string
	}{
		{"no arguments", nil},
		{"command missing value", []string{"--command"}},
		{"command empty", []string{"--command", ""}},
		{"command repeated", []string{"--command", "a", "--command", "b"}},
		{"unknown flag", []string{"--command", "a", "--verbose"}},
		{"positional argument", []string{"--command", "a", "extra"}},
		{"only positional", []string{"echo hi"}},
		{"version flag", []string{"--version"}},
		{"help flag", []string{"-h"}},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			_, err := loadConfig(getenvOf(validEnv()), c.args)
			if err == nil {
				t.Fatal("want an error")
			}
			wantUsage(t, err, "")
		})
	}
	_, err := loadConfig(getenvOf(validEnv()), nil)
	wantUsage(t, err, "--command")
}

// A missing variable is named, and no other value is echoed.
func TestConfigNamesFirstProblem(t *testing.T) {
	env := validEnv()
	delete(env, "GCP_SA_KEY")
	_, err := loadConfig(getenvOf(env), []string{"--command", "x"})
	wantUsage(t, err, "GCP_SA_KEY", testProject, testZone, testVM)
}

func TestKeyTypeRejected(t *testing.T) {
	for _, typ := range []string{"external_account", "authorized_user", "impersonated_service_account", "", "Service_Account"} {
		t.Run("type="+typ, func(t *testing.T) {
			env := validEnv()
			env["GCP_SA_KEY"] = keyWith(t, func(m map[string]any) { m["type"] = typ })
			_, err := loadConfig(getenvOf(env), []string{"--command", "x"})
			if err == nil {
				t.Fatal("want an error")
			}
			wantUsage(t, err, "GCP_SA_KEY", typ)
		})
	}
}

// loadConfig must read only through the getenv it is given, and only the four names.
func TestConfigReadsOnlyFourVariables(t *testing.T) {
	var asked []string
	getenv := func(k string) string {
		asked = append(asked, k)
		return validEnv()[k]
	}
	if _, err := loadConfig(getenv, []string{"--command", "x"}); err != nil {
		t.Fatal(err)
	}
	allowed := map[string]bool{"GCP_SA_KEY": true, "GCP_PROJECT_ID": true, "GCP_ZONE": true, "GCP_VM_NAME": true}
	for _, k := range asked {
		if !allowed[k] {
			t.Errorf("read %s", k)
		}
	}
}
