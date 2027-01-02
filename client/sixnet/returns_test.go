package sixnet

import (
	"context"
	"errors"
	"go/ast"
	"go/parser"
	"go/token"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/unix"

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

// Run is state.ErrBusy where another program has the state directory, and nowhere else:
// a program that embeds the client ends for that one to be started again. Where that
// program has it itself is TestRunBesideWhatItsOwnProgramHoldsIsNotBusy. What an
// interface asks of the directory has its rows in
// TestCheckStartAnswersWhatTheDaemonsStartDoes.
func TestOnlyAHeldStateDirectoryIsBusy(t *testing.T) {
	joining := func(err error) func(*testing.T, *Client, *serve.Deps) {
		return func(_ *testing.T, _ *Client, deps *serve.Deps) {
			deps.Join = func(context.Context, enroll.Env, func(context.Context) bool) (serve.Session, error) {
				return serve.Session{}, err
			}
		}
	}
	attendingWith := func(err error) func(*testing.T, *Client, *serve.Deps) {
		return func(_ *testing.T, _ *Client, deps *serve.Deps) {
			deps.Attend = func(context.Context, serve.Options, serve.Attendance) error { return err }
		}
	}
	locked := func(name string) func(*testing.T, *Client, *serve.Deps) {
		return func(t *testing.T, c *Client, _ *serve.Deps) {
			held, err := os.OpenFile(filepath.Join(c.Dir, name), os.O_RDONLY|os.O_CREATE, 0o600)
			if err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { held.Close() })
			if err := unix.Flock(int(held.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != nil {
				t.Fatal(err)
			}
		}
	}
	// first is a device that has an enrollment, good until then, and no identity.
	first := func(t *testing.T, c *Client, until time.Time) {
		if err := os.Remove(filepath.Join(c.Dir, "node.json")); err != nil {
			t.Fatal(err)
		}
		e := fixture(t)
		e.Origin, e.ExpiresAt = "https://control.example", until.Format(time.RFC3339)
		if err := c.store().SaveEnrollment(e); err != nil {
			t.Fatal(err)
		}
	}
	for name, c := range map[string]struct {
		set  func(*testing.T, *Client, *serve.Deps)
		busy bool
		// code is what the error calls for, and -1 where it has none.
		code int
	}{
		"the lock file is held": {locked(".lock"), true, exitcodes.Temporary},
		"the directory is held": {func(t *testing.T, c *Client, _ *serve.Deps) {
			held, err := os.Open(c.Dir)
			if err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { held.Close() })
			if err := unix.Flock(int(held.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != nil {
				t.Fatal(err)
			}
		}, true, exitcodes.Temporary},
		"the interface is another daemon's": {joining(exitcodes.Wrap(exitcodes.Temporary, ErrInterfaceBusy)), false, exitcodes.Temporary},
		"an attach has its lock":            {joining(exitcodes.Wrap(exitcodes.Temporary, state.ErrAttachBusy)), false, exitcodes.Temporary},
		"revoked at the join":               {joining(exitcodes.Wrap(exitcodes.EnrollRefused, tsnode.ErrNodeRevoked)), false, exitcodes.EnrollRefused},
		"revoked while it runs":             {attendingWith(tsnode.ErrNodeRevoked), false, exitcodes.EnrollRefused},
		"too old":                           {attendingWith(exitcodes.Wrap(exitcodes.CapverTooOld, errors.New("too old"))), false, exitcodes.CapverTooOld},
		"the engine does not start":         {joining(errors.New("the engine did not start")), false, -1},
		"no identity in the engine's state": {joining(exitcodes.Wrap(exitcodes.EnrollRefused, ErrEngineState)), false, exitcodes.EnrollRefused},
		"the filter is lost":                {attendingWith(ErrIngressFilterLost), false, -1},
		"flags that do not go together": {func(_ *testing.T, c *Client, _ *serve.Deps) {
			c.ForwardShares, c.EgressPort = true, 1080
		}, false, exitcodes.Usage},
		"nothing to join with": {func(t *testing.T, c *Client, _ *serve.Deps) {
			if err := os.Remove(filepath.Join(c.Dir, "node.json")); err != nil {
				t.Fatal(err)
			}
		}, false, 0},
		"the enrollment has run out": {func(t *testing.T, c *Client, _ *serve.Deps) {
			first(t, c, time.Now().Add(-time.Minute))
		}, false, exitcodes.MaterialExpired},
		"the exchange fails": {func(t *testing.T, c *Client, deps *serve.Deps) {
			first(t, c, time.Now().Add(time.Hour))
			deps.Exchange = func(context.Context, enroll.Env, *state.Store, serve.Session) (state.Node, error) {
				return state.Node{}, errors.New("the exchange failed")
			}
		}, false, -1},
		"another account's directory": {func(t *testing.T, _ *Client, _ *serve.Deps) {
			t.Cleanup(state.As(os.Geteuid() + 1))
		}, false, -1},
		"a directory others write in": {func(t *testing.T, c *Client, _ *serve.Deps) {
			if err := os.Chmod(c.Dir, 0o770); err != nil {
				t.Fatal(err)
			}
		}, false, exitcodes.Usage},
		"a directory by a link": {func(t *testing.T, c *Client, _ *serve.Deps) {
			at := filepath.Join(t.TempDir(), "link")
			if err := os.Symlink(c.Dir, at); err != nil {
				t.Fatal(err)
			}
			c.Dir = at
		}, false, exitcodes.Usage},
		"a lock file of no use": {func(t *testing.T, c *Client, _ *serve.Deps) {
			if err := os.Mkdir(filepath.Join(c.Dir, ".lock"), 0o700); err != nil {
				t.Fatal(err)
			}
		}, false, exitcodes.Usage},
		"no locks there": {func(t *testing.T, _ *Client, _ *serve.Deps) { t.Cleanup(state.Answering(unix.ENOLCK)) }, false, exitcodes.Usage},
	} {
		t.Run(name, func(t *testing.T) {
			client, deps := aDevice(t), attending(t, func(context.Context, *state.Store) error { return nil })
			c.set(t, &client, &deps)
			err := client.run(t.Context(), deps)
			if err == nil || errors.Is(err, state.ErrBusy) != c.busy {
				t.Fatalf("Run = %v, want an error that is state.ErrBusy: %t", err, c.busy)
			}
			if errors.Is(err, state.ErrHeldHere) {
				t.Errorf("Run = %v, which is state.ErrHeldHere, and this program holds nothing", err)
			}
			if code, typed := exitcodes.Of(err); c.code > 0 && code != c.code || c.code < 0 && typed {
				t.Errorf("its code is (%d, %t), want %d", code, typed, c.code)
			}
		})
	}
}

// A program that runs two devices may stop one because the other's directory is held, and
// say so as it does (errgroup does). That is a stop like any other.
func TestAStopForAnotherDirectoryIsAStop(t *testing.T) {
	c := aDevice(t)
	ctx, stop := context.WithCancelCause(t.Context())
	err := c.run(ctx, attending(t, func(ctx context.Context, store *state.Store) error {
		if err := store.SaveIngress(state.IngressStatus{WrittenAt: time.Now(), Installed: true}); err != nil {
			t.Error(err)
		}
		stop(exitcodes.Wrap(exitcodes.Temporary, &state.HeldDirError{Dir: "/var/lib/another", PID: 4711}))
		<-ctx.Done()
		return ctx.Err()
	}))
	if err != nil {
		t.Errorf("Run = %v", err)
	}
	if in, err := c.store().LoadIngress(); !errors.Is(err, state.ErrNoIngress) {
		t.Errorf("once it was stopped the filter's status is %+v, %v", in, err)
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
