package main

import (
	"go/ast"
	"go/parser"
	"go/token"
	"os"
	"path"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
)

var bannedSelectors = map[string]bool{
	"golang.org/x/crypto/ssh.InsecureIgnoreHostKey": true,
	"golang.org/x/net/proxy.FromEnvironment":        true,
	"os.Environ":                                    true,
	"os.ExpandEnv":                                  true,
	"os.Expand":                                     true,
	"os.Setenv":                                     true,
	"os.Unsetenv":                                   true,
	"os.Create":                                     true,
	"os.CreateTemp":                                 true,
	"os.WriteFile":                                  true,
	"os.OpenFile":                                   true,
	"syscall.Environ":                               true,
	"syscall.Getenv":                                true,
}

var bannedImports = map[string]bool{"os/exec": true, "plugin": true, "io/ioutil": true}

var allowedEnvNames = map[string]bool{"DILU_SSH_PASSWORD": true, "DILU_SSH_HOST_KEY": true, "ALL_PROXY": true}

func sourceFiles(t *testing.T) map[string]*ast.File {
	t.Helper()
	names, err := filepath.Glob("*.go")
	if err != nil {
		t.Fatal(err)
	}
	fset := token.NewFileSet()
	files := map[string]*ast.File{}
	for _, n := range names {
		if strings.HasSuffix(n, "_test.go") {
			continue
		}
		f, err := parser.ParseFile(fset, n, nil, parser.ParseComments)
		if err != nil {
			t.Fatalf("%s: %v", n, err)
		}
		files[n] = f
	}
	if len(files) == 0 {
		t.Fatal("no non-test source files: the package is not built yet")
	}
	return files
}

// importNames maps each local package name in f to its import path.
func importNames(f *ast.File) map[string]string {
	m := map[string]string{}
	for _, s := range f.Imports {
		p, _ := strconv.Unquote(s.Path.Value)
		name := path.Base(p)
		if s.Name != nil {
			name = s.Name.Name
		}
		m[name] = p
	}
	return m
}

// AC 4, AC 6, AC 10
func TestSourceRules(t *testing.T) {
	for name, f := range sourceFiles(t) {
		pkgs := importNames(f)
		for _, p := range pkgs {
			if bannedImports[p] {
				t.Errorf("%s: imports %s", name, p)
			}
		}
		for _, cg := range f.Comments {
			for _, c := range cg.List {
				if strings.HasPrefix(c.Text, "//go:build") || strings.HasPrefix(c.Text, "// +build") {
					t.Errorf("%s: build constraint %q", name, c.Text)
				}
			}
		}
		ast.Inspect(f, func(n ast.Node) bool {
			switch x := n.(type) {
			case *ast.Ident:
				if x.Name == "BannerCallback" {
					t.Errorf("%s: BannerCallback", name)
				}
			case *ast.SelectorExpr:
				id, ok := x.X.(*ast.Ident)
				if !ok {
					break
				}
				if bannedSelectors[pkgs[id.Name]+"."+x.Sel.Name] {
					t.Errorf("%s: uses %s.%s", name, pkgs[id.Name], x.Sel.Name)
				}
				if isOSEnvRead(pkgs[id.Name], x.Sel.Name) && name != "main.go" {
					t.Errorf("%s: os.%s outside main.go", name, x.Sel.Name)
				}
			case *ast.CallExpr:
				if id, ok := x.Fun.(*ast.Ident); ok && id.Name == "getenv" {
					checkEnvArg(t, name, "getenv", x)
					break
				}
				sel, ok := x.Fun.(*ast.SelectorExpr)
				if !ok {
					break
				}
				if sel.Sel.Name == "Msg" {
					t.Errorf("%s: calls .Msg(), the server's exit message", name)
				}
				if id, ok := sel.X.(*ast.Ident); ok && isOSEnvRead(pkgs[id.Name], sel.Sel.Name) {
					checkEnvArg(t, name, "os."+sel.Sel.Name, x)
				}
			}
			return true
		})
	}
}

// AC 12
func TestDockerfileStages(t *testing.T) {
	b, err := os.ReadFile("../../Dockerfile")
	if err != nil {
		t.Fatal(err)
	}
	// A RUN may span lines with a trailing backslash; join them first.
	joined := strings.ReplaceAll(string(b), "\\\n", " ")
	stages := map[string]string{}
	stage := ""
	for _, line := range strings.Split(joined, "\n") {
		if strings.HasPrefix(line, "FROM ") {
			fields := strings.Fields(line)
			stage = fields[len(fields)-1]
		}
		stages[stage] += line + "\n"
	}
	for stage, wants := range map[string][]string{
		"sshtest":  {"WORKDIR /src/cmd/dilu-ssh", "go mod verify", "gofmt -l .", "go vet ./...", "go test "},
		"sshbuild": {"FROM sshtest AS sshbuild", "-o /out/dilu-ssh ", "CGO_ENABLED=0", "-trimpath=true"},
	} {
		for _, want := range wants {
			if !strings.Contains(stages[stage], want) {
				t.Errorf("stage %s lacks %q", stage, want)
			}
		}
		if strings.Contains(stages[stage], "-tags") {
			t.Errorf("stage %s passes -tags", stage)
		}
	}
	// Without the copy BuildKit skips both stages, and the tests with them.
	if !strings.Contains(joined, "\nCOPY --from=sshbuild --chmod=0755 /out/dilu-ssh /usr/local/bin/dilu-ssh\n") {
		t.Error("the final stage does not copy dilu-ssh from sshbuild")
	}
}

func isOSEnvRead(pkg, sel string) bool { return pkg == "os" && (sel == "Getenv" || sel == "LookupEnv") }

// checkEnvArg requires the variable name of an environment read to be a literal from the allowed set.
func checkEnvArg(t *testing.T, file, what string, call *ast.CallExpr) {
	t.Helper()
	lit, ok := call.Args[0].(*ast.BasicLit)
	if !ok {
		t.Errorf("%s: %s with a non-literal name", file, what)
		return
	}
	if v, _ := strconv.Unquote(lit.Value); !allowedEnvNames[v] {
		t.Errorf("%s: %s reads environment variable %s", file, what, lit.Value)
	}
}
