package main

import (
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"regexp"
	"strings"
)

// A service account key is about 2.4 KiB; the cap only stops absurd input.
const maxKeyBytes = 64 * 1024

var (
	projectPattern = regexp.MustCompile(`^[a-z][-a-z0-9]{4,28}[a-z0-9]$`)
	zonePattern    = regexp.MustCompile(`^[a-z]+-[a-z]+[0-9]+-[a-z]$`)
	vmPattern      = regexp.MustCompile(`^[a-z]([-a-z0-9]{0,61}[a-z0-9])?$`)
	emailPattern   = regexp.MustCompile(`^[a-z][a-z0-9-]{4,28}[a-z0-9]@[a-z][-a-z0-9]{4,28}[a-z0-9]\.iam\.gserviceaccount\.com$`)
)

type config struct {
	saKey   []byte
	saEmail string
	project string
	zone    string
	vm      string
	command string
}

type commandFlag struct {
	value string
	set   bool
}

func (c *commandFlag) String() string { return c.value }

func (c *commandFlag) Set(v string) error {
	if c.set {
		return errors.New("repeated")
	}
	c.set, c.value = true, v
	return nil
}

// loadConfig is the only reader of the environment. Errors name the variable and never its value.
func loadConfig(getenv func(string) string, args []string) (config, error) {
	var cmd commandFlag
	fs := flag.NewFlagSet("dilu-gcp-ssh", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	fs.Var(&cmd, "command", "")
	if err := fs.Parse(args); err != nil || fs.NArg() > 0 || cmd.value == "" {
		return config{}, newErr(classUsage, false, "usage: dilu-gcp-ssh --command CMD (one non-empty --command, no other arguments)")
	}

	cfg := config{command: cmd.value}
	var err error
	if cfg.saKey, cfg.saEmail, err = loadKey(getenv("GCP_SA_KEY")); err != nil {
		return config{}, err
	}
	for _, p := range []struct {
		name    string
		value   string
		pattern *regexp.Regexp
		dst     *string
	}{
		{"GCP_PROJECT_ID", getenv("GCP_PROJECT_ID"), projectPattern, &cfg.project},
		{"GCP_ZONE", getenv("GCP_ZONE"), zonePattern, &cfg.zone},
		{"GCP_VM_NAME", getenv("GCP_VM_NAME"), vmPattern, &cfg.vm},
	} {
		v := strings.TrimSpace(p.value)
		if v == "" {
			return config{}, newErr(classUsage, false, "%s is not set", p.name)
		}
		if !p.pattern.MatchString(v) {
			return config{}, newErr(classUsage, false, "%s is malformed", p.name)
		}
		*p.dst = v
	}
	return cfg, nil
}

func loadKey(raw string) ([]byte, string, error) {
	if raw == "" {
		return nil, "", newErr(classUsage, false, "GCP_SA_KEY is not set")
	}
	if len(raw) > maxKeyBytes {
		return nil, "", newErr(classUsage, false, "GCP_SA_KEY is larger than 64 KiB")
	}
	var k struct {
		Type        string `json:"type"`
		PrivateKey  string `json:"private_key"`
		ClientEmail string `json:"client_email"`
	}
	if err := json.Unmarshal([]byte(raw), &k); err != nil {
		return nil, "", newErr(classUsage, false, "GCP_SA_KEY is not a JSON object (%d bytes, %s)", len(raw), jsonProblem(raw, err))
	}
	switch {
	case k.Type != "service_account":
		return nil, "", newErr(classUsage, false, "GCP_SA_KEY is not a service_account key")
	case k.PrivateKey == "":
		return nil, "", newErr(classUsage, false, "GCP_SA_KEY has no private_key")
	case !emailPattern.MatchString(k.ClientEmail):
		return nil, "", newErr(classUsage, false, "GCP_SA_KEY has no valid client_email")
	}
	return []byte(raw), k.ClientEmail, nil
}

// jsonProblem says why the key failed to parse using only lengths, offsets and JSON types, never a
// byte of the value, so a misstored secret can be diagnosed from the log.
func jsonProblem(raw string, err error) string {
	var syn *json.SyntaxError
	var typ *json.UnmarshalTypeError
	switch {
	case strings.HasPrefix(raw, "\uFEFF"):
		return "starts with a byte order mark"
	case errors.As(err, &typ) && typ.Field != "":
		return "field " + typ.Field + " is a JSON " + typ.Value
	case errors.As(err, &typ):
		return "a JSON " + typ.Value + " instead"
	case errors.As(err, &syn):
		return fmt.Sprintf("syntax error at byte %d", syn.Offset)
	}
	return "unparseable"
}
