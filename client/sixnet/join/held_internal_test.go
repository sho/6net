package join

import (
	"context"
	"errors"
	"net/netip"
	"os"
	"path/filepath"
	"testing"

	"github.com/sho/6net/client/internal/enroll"
	internal "github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
	"github.com/sho/6net/client/sixnet/exitcodes"
	"github.com/sho/6net/client/sixnet/state"
)

// reaching stands in for bringing the node up, and says what a command
// that wants the directory is told at that moment.
func reaching(t *testing.T) (reached error, calls *int, held *error) {
	t.Helper()
	join := joinOverlay
	t.Cleanup(func() { joinOverlay = join })
	reached, calls, held = errors.New("reached the overlay"), new(int), new(error)
	joinOverlay = func(_ context.Context, env enroll.Env, _ func(string, ...any), _ func(string, ...any)) (*tsnode.Node, []netip.Addr, error) {
		*calls++
		dir, err := filepath.Abs(env.StateDir)
		if err != nil {
			t.Fatal(err)
		}
		if dir, err = filepath.EvalSymlinks(dir); err != nil {
			t.Fatal(err)
		}
		*held = internal.Exclusive(dir, func(*internal.Store) error { return nil })
		return nil, nil, reached
	}
	return reached, calls, held
}

// Run holds its state directory from before it brings the node up until it
// returns: a command that wants the directory meanwhile is told it is busy.
func TestRunHoldsItsStateDirectoryWhileItsNodeIsUp(t *testing.T) {
	reached, _, held := reaching(t)
	dir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	if err := Run(t.Context(), Options{Env: Env{StateDir: dir, Hostname: "box"}}); !errors.Is(err, reached) {
		t.Fatalf("Run = %v", err)
	}
	if !errors.Is(*held, state.ErrBusy) {
		t.Errorf("as the node was brought up the directory was free to take: %v, want state.ErrBusy", *held)
	}
	if err := internal.Exclusive(dir, func(*internal.Store) error { return nil }); err != nil {
		t.Errorf("after Run returned the directory is still held: %v", err)
	}
}

// Run on a directory something else holds ends busy, with the code a
// supervisor starts again on, before any node is brought up.
func TestRunOnAHeldStateDirectoryEndsBusyBeforeItBringsANodeUp(t *testing.T) {
	_, calls, _ := reaching(t)
	dir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	release, err := internal.Occupy(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer release()

	err = Run(t.Context(), Options{Env: Env{StateDir: dir, Hostname: "box"}})
	if !errors.Is(err, state.ErrBusy) {
		t.Fatalf("Run = %v, want state.ErrBusy", err)
	}
	if code, typed := exitcodes.Of(err); !typed || code != 75 || exitcodes.Temporary != 75 {
		t.Errorf("the exit code is %d (typed %v), want 75", code, typed)
	}
	if *calls != 0 {
		t.Error("a node was brought up in a directory that is held")
	}
}

// The lock is the lock alone: a directory a command would refuse for what
// it is (named by a relative path, through a link, writable by its group)
// is one Run starts in as it always did, and holds.
func TestRunStartsInADirectoryACommandWouldRefuse(t *testing.T) {
	for name, given := range map[string]func(t *testing.T, base, dir string) string{
		"a relative path": func(t *testing.T, base, _ string) string {
			was, err := os.Getwd()
			if err != nil {
				t.Fatal(err)
			}
			if err := os.Chdir(base); err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { _ = os.Chdir(was) })
			return "state"
		},
		"a link": func(t *testing.T, base, dir string) string {
			link := filepath.Join(base, "link")
			if err := os.Symlink(dir, link); err != nil {
				t.Fatal(err)
			}
			return link
		},
		"a directory its group may write in": func(t *testing.T, _, dir string) string {
			if err := os.Chmod(dir, 0o770); err != nil {
				t.Fatal(err)
			}
			return dir
		},
		"a directory that is not there": func(_ *testing.T, base, _ string) string {
			return filepath.Join(base, "new", "state")
		},
	} {
		t.Run(name, func(t *testing.T) {
			reached, calls, _ := reaching(t)
			base, err := filepath.EvalSymlinks(t.TempDir())
			if err != nil {
				t.Fatal(err)
			}
			dir := filepath.Join(base, "state")
			if err := os.Mkdir(dir, 0o700); err != nil {
				t.Fatal(err)
			}
			stateDir := given(t, base, dir)
			if err := Run(t.Context(), Options{Env: Env{StateDir: stateDir, Hostname: "box"}}); !errors.Is(err, reached) {
				t.Fatalf("Run on %q = %v, want it to start as it did before there was a lock", stateDir, err)
			}
			// And a second, beside one that holds it, is busy.
			release, err := internal.Occupy(stateDir)
			if err != nil {
				t.Fatal(err)
			}
			defer release()
			*calls = 0
			if err := Run(t.Context(), Options{Env: Env{StateDir: stateDir, Hostname: "box"}}); !errors.Is(err, state.ErrBusy) || *calls != 0 {
				t.Errorf("a second Run on %q = %v, bringing a node up %d times, want state.ErrBusy and none", stateDir, err, *calls)
			}
		})
	}
}

// Run keeps its state directory until its node's engine is down, also when it
// returns before that.
func TestRunHoldsItsStateDirectoryUntilItsEngineIsDown(t *testing.T) {
	dir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	join, toControl := joinOverlay, reach
	t.Cleanup(func() { joinOverlay, reach = join, toControl })
	tsnodetest.HeldWhileClosing(t, dir, func(node *tsnode.Node) {
		unreached := errors.New("6net was not reached")
		joinOverlay = func(context.Context, enroll.Env, func(string, ...any), func(string, ...any)) (*tsnode.Node, []netip.Addr, error) {
			return node, nil, nil
		}
		reach = func(context.Context, enroll.Env, *internal.Store, *tsnode.Node, []netip.Addr) (internal.Node, string, *enroll.Hop, error) {
			return internal.Node{}, "", nil, unreached
		}
		if err := Run(t.Context(), Options{Env: Env{StateDir: dir, Hostname: "box"}}); !errors.Is(err, unreached) {
			t.Fatalf("Run = %v", err)
		}
	})
}

// So it does where its node did not come up.
func TestRunHoldsItsStateDirectoryUntilTheEngineOfAFailedJoinIsDown(t *testing.T) {
	dir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	join := joinOverlay
	t.Cleanup(func() { joinOverlay = join })
	unjoined := errors.New("the node did not come up")
	tsnodetest.HeldAfterFailing(t, dir, unjoined, func(failed error) {
		joinOverlay = func(context.Context, enroll.Env, func(string, ...any), func(string, ...any)) (*tsnode.Node, []netip.Addr, error) {
			return nil, nil, failed
		}
		if err := Run(t.Context(), Options{Env: Env{StateDir: dir, Hostname: "box"}}); !errors.Is(err, unjoined) {
			t.Fatalf("Run = %v", err)
		}
	})
}

// So it does where the join panics, for a program that recovers and goes on.
func TestRunHoldsItsStateDirectoryUntilTheEngineOfAJoinThatPanickedIsDown(t *testing.T) {
	dir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	join := joinOverlay
	t.Cleanup(func() { joinOverlay = join })
	tsnodetest.HeldAfterPanicking(t, dir, "in the join", func(panics func()) {
		joinOverlay = func(context.Context, enroll.Env, func(string, ...any), func(string, ...any)) (*tsnode.Node, []netip.Addr, error) {
			panics()
			return nil, nil, nil
		}
		Run(t.Context(), Options{Env: Env{StateDir: dir, Hostname: "box"}})
	})
}
