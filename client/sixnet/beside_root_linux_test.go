//go:build linux && directories_root

package sixnet

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/serve"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/state/statetest"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
	"github.com/sho/6net/client/sixnet/embedded"
	"github.com/sho/6net/client/sixnet/join"
)

// A daemon that passed the directory's own lock over runs, and says so once. It says
// once more that it has the lock. Where an older 6net has taken it instead, or the lock
// file is no longer the daemon's, it ends to be started again, says which, and writes
// nothing in the directory after that.
func TestRootStartsBesideAnothersLock(t *testing.T) {
	if os.Geteuid() != 0 {
		t.Fatal("this test takes root")
	}
	const user = 52311
	const goes, older, replaced = "the other goes", "an older one comes", "the lock file is removed"
	for _, then := range []string{goes, older, replaced} {
		t.Run(then, func(t *testing.T) {
			c := aDevice(t)
			if err := os.Chmod(c.Dir, 0o700); err != nil {
				t.Fatal(err)
			}
			if err := state.Exclusive(c.Dir, func(*state.Store) error { return nil }); err != nil {
				t.Fatal(err) // The lock file is there from here.
			}
			handle, err := os.Open(c.Dir)
			if err != nil {
				t.Fatal(err)
			}
			other := statetest.Start(t, statetest.Other{UID: user, Files: []*os.File{handle}, By: statetest.Once})
			handle.Close()
			other.Has(t, 0)

			var lock sync.Mutex
			var lines []string
			had := make(chan struct{}, 1)
			c.Log = func(format string, args ...any) {
				lock.Lock()
				defer lock.Unlock()
				line := fmt.Sprintf(format, args...)
				if strings.Contains(line, "lock on the state directory") {
					lines = append(lines, line)
				}
				if strings.HasSuffix(line, "This daemon has it.") {
					had <- struct{}{}
				}
			}
			up, ended := make(chan struct{}), make(chan error, 1)
			ctx, stop := context.WithCancel(t.Context())
			defer stop()
			go func() {
				ended <- c.run(ctx, attending(t, func(ctx context.Context, store *state.Store) error {
					if err := store.SaveStatus(aSnapshot(time.Now())); err != nil {
						t.Error(err)
					}
					if err := store.SaveIngress(state.IngressStatus{WrittenAt: time.Now(), Installed: true}); err != nil {
						t.Error(err)
					}
					close(up)
					<-ctx.Done()
					return ctx.Err()
				}))
			}()
			wait := func(what string, on <-chan struct{}) {
				t.Helper()
				select {
				case <-on:
				case err := <-ended:
					t.Fatalf("%s: the daemon ended: %v", what, err)
				case <-time.After(20 * time.Second):
					t.Fatalf("%s: nothing in twenty seconds", what)
				}
			}
			wait("its start", up)
			first := fmt.Sprintf("process %d (exe), of uid %d, has a lock on the state directory. This daemon holds the directory's lock file, which decides, and runs.", other.PID, user)

			if then == goes {
				other.Kill()
				wait("the directory's lock", had)
				stop()
				if err := <-ended; err != nil {
					t.Errorf("the daemon ended with %v", err)
				}
				if want := []string{first, "nothing else has a lock on the state directory now. This daemon has it."}; strings.Join(lines, "\n") != strings.Join(want, "\n") {
					t.Errorf("it said\n%s\nwant\n%s", strings.Join(lines, "\n"), strings.Join(want, "\n"))
				}
				if _, err := c.store().LoadIngress(); !errors.Is(err, state.ErrNoIngress) {
					t.Errorf("once it was stopped the filter's status is there: %v", err)
				}
				return
			}
			holds := func() string {
				t.Helper()
				text := ""
				entries, err := os.ReadDir(c.Dir)
				if err != nil {
					t.Fatal(err)
				}
				for _, e := range entries {
					data, _ := os.ReadFile(filepath.Join(c.Dir, e.Name()))
					text += fmt.Sprintf("%s: %q\n", e.Name(), data)
				}
				return text
			}
			// The process that has the directory's lock as the daemon ends, and what it ends with.
			by, says := other, "is not the one that this daemon holds"
			if then == older {
				by, says = statetest.Start(t, statetest.Other{Path: c.Dir, By: statetest.Waits}), "is locked while its lock file"
				time.Sleep(200 * time.Millisecond) // It waits for the lock by now, so it is the next to have it.
			} else if err := os.Remove(filepath.Join(c.Dir, ".lock")); err != nil {
				t.Fatal(err)
			}
			before := holds()
			if then == older {
				other.Kill()
				by.Has(t, 0)
			}
			select {
			case err = <-ended:
			case <-time.After(20 * time.Second):
				t.Fatal("the daemon runs on")
			}
			var held *state.HeldDirError
			code, _ := exitcodes.Of(err)
			if !errors.Is(err, state.ErrBusy) || !errors.As(err, &held) || held.PID != by.PID || code != exitcodes.Temporary || !strings.Contains(err.Error(), says) {
				t.Errorf("the daemon ended with %v (%d), want state.ErrBusy, a HeldDirError that names process %d, and %d", err, code, by.PID, exitcodes.Temporary)
			}
			if got := holds(); got != before {
				t.Errorf("there is\n%s\nand was\n%s", got, before)
			}
			if got := strings.Join(lines, "\n"); got != first {
				t.Errorf("it said\n%s\nwant\n%s", got, first)
			}
		})
	}
}

// A daemon that ends for an older 6net keeps the lock file until its engine is down,
// also where that one has let the directory go by then.
func TestRootStartsNoOtherUntilItsEngineIsDown(t *testing.T) {
	if os.Geteuid() != 0 {
		t.Fatal("this test takes root")
	}
	dir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	c := aDevice(t)
	if err := os.Rename(c.Dir, filepath.Join(dir, "state")); err != nil {
		t.Fatal(err)
	}
	c.Dir = filepath.Join(dir, "state")
	if err := os.Chmod(c.Dir, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := state.Exclusive(c.Dir, func(*state.Store) error { return nil }); err != nil {
		t.Fatal(err)
	}
	handle, err := os.Open(c.Dir)
	if err != nil {
		t.Fatal(err)
	}
	other := statetest.Start(t, statetest.Other{UID: 52311, Files: []*os.File{handle}, By: statetest.Once})
	handle.Close()
	other.Has(t, 0)
	older := statetest.Start(t, statetest.Other{Path: c.Dir, By: statetest.Waits})
	time.Sleep(200 * time.Millisecond) // It waits for the lock by now, so it is the next to have it.
	tsnodetest.HeldWhileClosing(t, c.Dir, func(node *tsnode.Node) {
		deps := attending(t, func(ctx context.Context, _ *state.Store) error {
			other.Kill()
			<-ctx.Done()
			return ctx.Err()
		})
		deps.Join = func(context.Context, enroll.Env, func(context.Context) bool) (serve.Session, error) {
			return serve.Session{Node: node, Close: node.Close}, nil
		}
		ctx, stop := context.WithTimeout(t.Context(), 20*time.Second)
		defer stop()
		if err := c.run(ctx, deps); !errors.Is(err, state.ErrBusy) {
			t.Fatalf("the daemon ended with %v", err)
		}
		older.Kill()
	})
}

// What embeds the client without the daemon (Client.Run) needs both locks: it does not
// start beside another's, where the daemon does.
func TestRootStartsNothingButTheDaemonBesideAnothersLock(t *testing.T) {
	if os.Geteuid() != 0 {
		t.Fatal("this test takes root")
	}
	c := aDevice(t)
	if err := os.Chmod(c.Dir, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := state.Exclusive(c.Dir, func(*state.Store) error { return nil }); err != nil {
		t.Fatal(err) // The lock file is there from here, and decides.
	}
	handle, err := os.Open(c.Dir)
	if err != nil {
		t.Fatal(err)
	}
	other := statetest.Start(t, statetest.Other{UID: 52311, Files: []*os.File{handle}, By: statetest.Once})
	handle.Close()
	other.Has(t, 0)
	for name, run := range map[string]func(context.Context) error{
		"join.Run": func(ctx context.Context) error {
			return join.Run(ctx, join.Options{Env: join.Env{StateDir: c.Dir, Hostname: "box"}})
		},
		"embedded.Rejoin": func(ctx context.Context) error {
			node, _, err := embedded.Rejoin(ctx, embedded.Options{StateDir: c.Dir})
			if node != nil {
				node.Close()
			}
			return err
		},
	} {
		t.Run(name, func(t *testing.T) {
			ctx, stop := context.WithTimeout(t.Context(), 5*time.Second)
			defer stop()
			var held *state.HeldDirError
			if err := run(ctx); !errors.Is(err, state.ErrBusy) || !errors.As(err, &held) || held.PID != other.PID {
				t.Errorf("%s = %v, want it busy, naming process %d", name, err, other.PID)
			}
		})
	}
	ran := false
	if err := c.run(t.Context(), attending(t, func(context.Context, *state.Store) error { ran = true; return nil })); err != nil || !ran {
		t.Errorf("the daemon ended with %v, and ran: %t", err, ran)
	}
}
