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

var bannedSelectors = []string{
	"net/http.DefaultClient",
	"net/http.DefaultTransport",
	"net/http.Get",
	"net/http.Post",
	"net/http.ProxyFromEnvironment",
	"golang.org/x/crypto/ssh.InsecureIgnoreHostKey",
	"os.Environ",
	"syscall.Getenv",
	"syscall.Environ",
	"os.ExpandEnv",
	"os.Expand",
	"os.Setenv",
	"os.Unsetenv",
	"os.Create",
	"os.WriteFile",
	"os.OpenFile",
}

func isBannedSelector(s string) bool {
	for _, b := range bannedSelectors {
		if b == s {
			return true
		}
	}
	return false
}

var bannedImports = []string{"os/exec", "plugin", "net/http/pprof"}

var allowedEnvNames = map[string]bool{
	"GCP_SA_KEY": true, "GCP_PROJECT_ID": true, "GCP_ZONE": true, "GCP_VM_NAME": true,
}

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

func TestSourceRules(t *testing.T) {
	for name, f := range sourceFiles(t) {
		pkgs := importNames(f)

		for _, p := range pkgs {
			for _, banned := range bannedImports {
				if p == banned {
					t.Errorf("%s: imports %s", name, p)
				}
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
			case *ast.SelectorExpr:
				if id, ok := x.X.(*ast.Ident); ok {
					if isBannedSelector(pkgs[id.Name] + "." + x.Sel.Name) {
						t.Errorf("%s: uses %s.%s", name, pkgs[id.Name], x.Sel.Name)
					}
				}
				if id, ok := x.X.(*ast.Ident); ok && isOSEnvRead(pkgs[id.Name], x.Sel.Name) && name != "main.go" {
					t.Errorf("%s: os.%s outside main.go", name, x.Sel.Name)
				}
				if x.Sel.Name == "InsecureSkipVerify" {
					t.Errorf("%s: InsecureSkipVerify", name)
				}
			case *ast.KeyValueExpr:
				if id, ok := x.Key.(*ast.Ident); ok && id.Name == "InsecureSkipVerify" {
					t.Errorf("%s: InsecureSkipVerify", name)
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
				id, ok := sel.X.(*ast.Ident)
				if !ok || !isOSEnvRead(pkgs[id.Name], sel.Sel.Name) {
					break
				}
				checkEnvArg(t, name, "os."+sel.Sel.Name, x)
			}
			return true
		})

		for _, d := range f.Decls {
			fn, isFunc := d.(*ast.FuncDecl)
			inProd := isFunc && fn.Name.Name == "prodEndpoints"
			ast.Inspect(d, func(n ast.Node) bool {
				lit, ok := n.(*ast.CompositeLit)
				if !ok {
					return true
				}
				if id, ok := lit.Type.(*ast.Ident); ok && id.Name == "endpoints" && !inProd {
					t.Errorf("%s: endpoints literal outside prodEndpoints", name)
				}
				return true
			})
			if inProd {
				urls := 0
				ast.Inspect(d, func(n ast.Node) bool {
					b, ok := n.(*ast.BasicLit)
					if !ok || b.Kind != token.STRING {
						return true
					}
					s, _ := strconv.Unquote(b.Value)
					if !strings.Contains(s, "://") {
						return true
					}
					urls++
					if !strings.HasPrefix(s, "https://") && !strings.HasPrefix(s, "wss://") {
						t.Errorf("%s: production endpoint %q is not https or wss", name, s)
					}
					return true
				})
				if urls != 4 {
					t.Errorf("%s: prodEndpoints holds %d URLs, want 4", name, urls)
				}
			}
		}
	}
}

func TestSourceHasProdEndpoints(t *testing.T) {
	found := false
	for _, f := range sourceFiles(t) {
		for _, d := range f.Decls {
			if fn, ok := d.(*ast.FuncDecl); ok && fn.Name.Name == "prodEndpoints" {
				found = true
			}
		}
	}
	if !found {
		t.Error("prodEndpoints is not declared")
	}
}

func TestDockerfileHasNoBuildTags(t *testing.T) {
	b, err := os.ReadFile("../../Dockerfile")
	if err != nil {
		t.Fatal(err)
	}
	text := string(b)
	for _, stage := range []string{" AS gotest", " AS gobuild"} {
		if !strings.Contains(text, stage) {
			t.Errorf("Dockerfile has no stage%s", stage)
		}
	}
	// A RUN may span lines with a trailing backslash; join them first.
	joined := strings.ReplaceAll(text, "\\\n", " ")
	// Only dilu-gcp-ssh's stages: the Tailscale stage has to select its features with build tags.
	ours := false
	for _, line := range strings.Split(joined, "\n") {
		if strings.HasPrefix(line, "FROM ") {
			ours = strings.HasSuffix(line, " AS gotest") || strings.HasSuffix(line, " AS gobuild")
		}
		if ours && (strings.Contains(line, "go build") || strings.Contains(line, "go test")) && strings.Contains(line, "-tags") {
			t.Errorf("Dockerfile passes -tags: %s", strings.TrimSpace(line))
		}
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
