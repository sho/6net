package sixnet

import (
	"context"
	"errors"
	"go/ast"
	"go/parser"
	"go/token"
	"io/fs"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/serve"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
)

// A node that cannot start is an error that Run returns, with the code a
// command would exit with, and the program that embeds the client goes on.
func TestAStartWithNoIdentityInTheEnginesStateIsReturned(t *testing.T) {
	c := aDevice(t)
	deps := serve.Default(nil)
	deps.Join = func(context.Context, enroll.Env, func(context.Context) bool) (serve.Session, error) {
		return serve.Session{}, exitcodes.Wrap(exitcodes.EnrollRefused, ErrEngineState)
	}
	err := c.run(t.Context(), deps)
	if !errors.Is(err, ErrEngineState) || !errors.Is(err, tsnode.ErrEngineState) {
		t.Fatalf("Run = %v, want ErrEngineState", err)
	}
	if code, fatal := exitcodes.Of(err); !fatal || code != exitcodes.EnrollRefused {
		t.Errorf("its code is (%d, %t), want (%d, true)", code, fatal, exitcodes.EnrollRefused)
	}
	// The directory is let go, and the device is still in it.
	if err := c.exclusive(func(store *state.Store) error { _, err := store.LoadNode(); return err }); err != nil {
		t.Errorf("after the start: %v", err)
	}
}

// Nothing the client is made of ends the process: only a command does, in
// cmd/. A program that embeds the client has work of its own beside it.
func TestTheLibraryNeverEndsTheProcess(t *testing.T) {
	// By the package's import path: what in it does not come back.
	ends := map[string][]string{
		"os":                    {"Exit"},
		"log":                   {"Fatal", "Fatalf", "Fatalln"},
		"syscall":               {"Exit", "Exec"},
		"golang.org/x/sys/unix": {"Exit", "Exec"},
	}
	read := 0
	for _, dir := range []string{".", "../internal"} {
		err := filepath.WalkDir(dir, func(path string, d fs.DirEntry, err error) error {
			if err != nil {
				return err
			}
			if d.IsDir() && d.Name() == "testdata" {
				return filepath.SkipDir
			}
			if d.IsDir() || !strings.HasSuffix(path, ".go") || strings.HasSuffix(path, "_test.go") {
				return nil
			}
			files := token.NewFileSet()
			file, err := parser.ParseFile(files, path, nil, parser.SkipObjectResolution)
			if err != nil {
				return err
			}
			read++
			named, helper := map[string][]string{}, false
			for _, spec := range file.Imports {
				of, _ := strconv.Unquote(spec.Path.Value)
				name := filepath.Base(of)
				if spec.Name != nil {
					name = spec.Name.Name
				}
				named[name] = ends[of]
				// A helper of tests' has a Fatal that is the test's.
				helper = helper || of == "testing"
			}
			ast.Inspect(file, func(n ast.Node) bool {
				sel, ok := n.(*ast.SelectorExpr)
				if !ok {
					return true
				}
				of, _ := sel.X.(*ast.Ident)
				if of != nil {
					if ending, imported := named[of.Name]; imported {
						if slices.Contains(ending, sel.Sel.Name) {
							t.Errorf("%s: %s.%s ends the process", files.Position(n.Pos()), of.Name, sel.Sel.Name)
						}
						return true
					}
				}
				// Not a package's: a value's, and a logger's has the same names.
				if !helper && slices.Contains(ends["log"], sel.Sel.Name) {
					t.Errorf("%s: %s of a logger ends the process", files.Position(n.Pos()), sel.Sel.Name)
				}
				return true
			})
			return nil
		})
		if err != nil {
			t.Fatal(err)
		}
	}
	if read < 50 {
		t.Errorf("read %d files: the client's are not where this looks", read)
	}
}
