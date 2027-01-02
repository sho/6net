package egress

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

// modes are the two programs here that run a node.
func modes(t *testing.T) map[string]func(stateDir string) error {
	return map[string]func(string) error{
		"RunRelay": func(dir string) error {
			return RunRelay(t.Context(), RelayOptions{Env: Env{StateDir: dir, Hostname: "box"}})
		},
		"RunProxy": func(dir string) error {
			return RunProxy(t.Context(), ProxyOptions{Env: Env{StateDir: dir, Hostname: "box"}, ListenAddr: "127.0.0.1:18080"})
		},
	}
}

// Each mode holds its state directory from before it brings the node up
// until it returns.
func TestTheModesHoldTheirStateDirectoryWhileTheirNodeIsUp(t *testing.T) {
	for name, run := range modes(t) {
		t.Run(name, func(t *testing.T) {
			reached, _, held := reaching(t)
			dir, err := filepath.EvalSymlinks(t.TempDir())
			if err != nil {
				t.Fatal(err)
			}
			if err := run(dir); !errors.Is(err, reached) {
				t.Fatalf("%s = %v", name, err)
			}
			if !errors.Is(*held, state.ErrBusy) {
				t.Errorf("as the node was brought up the directory was free to take: %v, want state.ErrBusy", *held)
			}
			if err := internal.Exclusive(dir, func(*internal.Store) error { return nil }); err != nil {
				t.Errorf("after %s returned the directory is still held: %v", name, err)
			}
		})
	}
}

// Each mode, on a directory something else holds, ends busy with the code
// a supervisor starts again on, before any node is brought up.
func TestTheModesOnAHeldStateDirectoryEndBusyBeforeTheyBringANodeUp(t *testing.T) {
	for name, run := range modes(t) {
		t.Run(name, func(t *testing.T) {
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

			err = run(dir)
			if !errors.Is(err, state.ErrBusy) {
				t.Fatalf("%s = %v, want state.ErrBusy", name, err)
			}
			if code, typed := exitcodes.Of(err); !typed || code != 75 || exitcodes.Temporary != 75 {
				t.Errorf("the exit code is %d (typed %v), want 75", code, typed)
			}
			if *calls != 0 {
				t.Error("a node was brought up in a directory that is held")
			}
		})
	}
}

// The lock is the lock alone: each mode starts in a directory a command
// would refuse for what it is, as it did before there was a lock.
func TestTheModesStartInADirectoryACommandWouldRefuse(t *testing.T) {
	for name, run := range modes(t) {
		t.Run(name, func(t *testing.T) {
			reached, calls, _ := reaching(t)
			base, err := filepath.EvalSymlinks(t.TempDir())
			if err != nil {
				t.Fatal(err)
			}
			dir := filepath.Join(base, "state")
			if err := os.Mkdir(dir, 0o770); err != nil {
				t.Fatal(err)
			}
			if err := os.Chmod(dir, 0o770); err != nil {
				t.Fatal(err)
			}
			link := filepath.Join(base, "link")
			if err := os.Symlink(dir, link); err != nil {
				t.Fatal(err)
			}
			was, err := os.Getwd()
			if err != nil {
				t.Fatal(err)
			}
			if err := os.Chdir(base); err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { _ = os.Chdir(was) })

			// By a relative path, through a link, to a directory its group
			// may write in.
			if err := run("link"); !errors.Is(err, reached) {
				t.Fatalf("%s = %v, want it to start as it did before there was a lock", name, err)
			}
			release, err := internal.Occupy(dir)
			if err != nil {
				t.Fatal(err)
			}
			defer release()
			*calls = 0
			if err := run("link"); !errors.Is(err, state.ErrBusy) || *calls != 0 {
				t.Errorf("%s beside a holder of the same directory by another name = %v, bringing a node up %d times, want state.ErrBusy and none", name, err, *calls)
			}
		})
	}
}

// Each mode keeps its state directory until its node's engine is down, also when
// it returns before that.
func TestTheModesHoldTheirStateDirectoryUntilTheirEngineIsDown(t *testing.T) {
	for name, run := range modes(t) {
		t.Run(name, func(t *testing.T) {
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
				if err := run(dir); !errors.Is(err, unreached) {
					t.Fatalf("%s = %v", name, err)
				}
			})
		})
	}
}

// So they do where their node did not come up.
func TestTheModesHoldTheirStateDirectoryUntilTheEngineOfAFailedJoinIsDown(t *testing.T) {
	for name, run := range modes(t) {
		t.Run(name, func(t *testing.T) {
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
				if err := run(dir); !errors.Is(err, unjoined) {
					t.Fatalf("%s = %v", name, err)
				}
			})
		})
	}
}

// So they do where the join panics, for a program that recovers and goes on.
func TestTheModesHoldTheirStateDirectoryUntilTheEngineOfAJoinThatPanickedIsDown(t *testing.T) {
	for name, run := range modes(t) {
		t.Run(name, func(t *testing.T) {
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
				run(dir)
			})
		})
	}
}
