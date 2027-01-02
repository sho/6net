package sixnet

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/serve"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
	held "github.com/sho/6net/client/sixnet/state"
)

// heldByAnother has the lock file of dir locked as another program has it: nothing in
// this one knows of it.
func heldByAnother(t *testing.T, dir string) (letGo func()) {
	t.Helper()
	f, err := os.OpenFile(filepath.Join(dir, ".lock"), os.O_RDONLY|os.O_CREATE, 0o600)
	if err != nil {
		t.Fatal(err)
	}
	if err := unix.Flock(int(f.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != nil {
		t.Fatal(err)
	}
	return func() { f.Close() }
}

// unlocked takes off the lock this program has on the directory itself, as the system
// knows it, and nothing this program knows of it.
func unlocked(t *testing.T, dir string) {
	t.Helper()
	var is unix.Stat_t
	if err := unix.Stat(dir, &is); err != nil {
		t.Fatal(err)
	}
	for fd := range 1024 {
		var st unix.Stat_t
		if unix.Fstat(fd, &st) == nil && st.Dev == is.Dev && st.Ino == is.Ino {
			if err := unix.Flock(fd, unix.LOCK_UN); err != nil {
				t.Fatal(err)
			}
		}
	}
	d, err := os.Open(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer d.Close()
	if err := unix.Flock(int(d.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != nil {
		t.Fatalf("the directory has a lock still: %v", err)
	}
}

// Run called again in one process is never state.ErrBusy for what that process itself
// has of the directory, and says so with an error of its own. Once the directory is let
// go the next Run has it.
func TestRunBesideWhatItsOwnProgramHoldsIsNotBusy(t *testing.T) {
	plainDevice := func(t *testing.T) Client {
		c := aDevice(t)
		dir, err := filepath.EvalSymlinks(c.Dir)
		if err != nil {
			t.Fatal(err)
		}
		c.Dir = dir
		return c
	}
	// again is a Run beside what holds the directory of c.
	again := func(t *testing.T, c Client) {
		t.Helper()
		err := c.run(t.Context(), neverJoins(t))
		if !errors.Is(err, held.ErrHeldHere) || errors.Is(err, held.ErrBusy) {
			t.Errorf("Run = %v, want state.ErrHeldHere, and not state.ErrBusy", err)
		}
		if code, typed := exitcodes.Of(err); !typed || code != exitcodes.Temporary {
			t.Errorf("its code is (%d, %t), want %d", code, typed, exitcodes.Temporary)
		}
	}
	closing := func(t *testing.T, c Client, beside func()) {
		deps := attending(t, func(context.Context, *state.Store) error { return nil })
		tsnodetest.HeldWhileClosing(t, c.Dir, func(node *tsnode.Node) {
			deps.Join = func(context.Context, enroll.Env, func(context.Context) bool) (serve.Session, error) {
				return serve.Session{Node: node, Close: node.Close}, nil
			}
			if err := c.run(t.Context(), deps); err != nil {
				t.Fatalf("the first Run = %v", err)
			}
			beside()
			again(t, c)
		})
	}
	for name, first := range map[string]func(*testing.T, Client){
		"the engine of the last is closing": func(t *testing.T, c Client) { closing(t, c, func() {}) },
		"the engine of the last is closing, and the lock file was removed": func(t *testing.T, c Client) {
			closing(t, c, func() {
				if err := os.Remove(filepath.Join(c.Dir, ".lock")); err != nil {
					t.Fatal(err)
				}
			})
		},
		"the engine of the last is closing, and the system has no lock of it": func(t *testing.T, c Client) {
			closing(t, c, func() {
				if err := os.Remove(filepath.Join(c.Dir, ".lock")); err != nil {
					t.Fatal(err)
				}
				unlocked(t, c.Dir)
				heldByAnother(t, c.Dir)()
				if err := os.Remove(filepath.Join(c.Dir, ".lock")); err != nil {
					t.Fatal(err)
				}
			})
		},
		"the engine of a join that failed is closing": func(t *testing.T, c Client) {
			unjoined := errors.New("the node did not come up")
			deps := attending(t, func(context.Context, *state.Store) error { return nil })
			tsnodetest.HeldAfterFailing(t, c.Dir, unjoined, func(failed error) {
				deps.Join = func(context.Context, enroll.Env, func(context.Context) bool) (serve.Session, error) {
					return serve.Session{}, failed
				}
				if err := c.run(t.Context(), deps); !errors.Is(err, unjoined) {
					t.Fatalf("the first Run = %v", err)
				}
				again(t, c)
			})
		},
		"the last has not ended": func(t *testing.T, c Client) {
			up, done := make(chan struct{}), make(chan error, 1)
			ctx, stop := context.WithTimeout(t.Context(), 30*time.Second)
			defer stop()
			deps := attending(t, func(ctx context.Context, _ *state.Store) error { close(up); <-ctx.Done(); return ctx.Err() })
			go func() { done <- c.run(ctx, deps) }()
			select {
			case <-up:
			case err := <-done:
				t.Fatalf("the first Run = %v", err)
			}
			again(t, c)
			stop()
			if err := <-done; err != nil {
				t.Errorf("the first Run, stopped = %v", err)
			}
		},
		"an embedded node has it": func(t *testing.T, c Client) {
			release, err := state.Occupy(c.Dir)
			if err != nil {
				t.Fatal(err)
			}
			again(t, c)
			release()
		},
	} {
		t.Run(name, func(t *testing.T) {
			c := plainDevice(t)
			first(t, c)
			if err := c.run(t.Context(), attending(t, func(context.Context, *state.Store) error { return nil })); err != nil {
				t.Errorf("Run once the directory was let go = %v", err)
			}
		})
	}
}
