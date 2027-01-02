//go:build linux && directories_root

package sixnet

import (
	"context"
	"errors"
	"fmt"
	"os"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/state/statetest"
)

// A daemon that passed the directory's own lock over runs, and says so once. It says
// once more that it has the lock, and where an older 6net has taken it instead, it ends
// to be started again, names that one, and leaves the status as it was.
func TestRootStartsBesideAnothersLock(t *testing.T) {
	if os.Geteuid() != 0 {
		t.Fatal("this test takes root")
	}
	const user = 52311
	for _, older := range []bool{false, true} {
		t.Run(fmt.Sprintf("an older one comes %t", older), func(t *testing.T) {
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

			if !older {
				other.Kill()
				wait("the directory's lock", had)
				stop()
				if err := <-ended; err != nil {
					t.Errorf("the daemon ended with %v", err)
				}
				if want := []string{first, "nothing else has a lock on the state directory now. This daemon has it."}; strings.Join(lines, "\n") != strings.Join(want, "\n") {
					t.Errorf("it said\n%s\nwant\n%s", strings.Join(lines, "\n"), strings.Join(want, "\n"))
				}
				return
			}
			before := statusBytes(t, c)
			next := statetest.Start(t, statetest.Other{Path: c.Dir, By: statetest.Waits})
			time.Sleep(200 * time.Millisecond) // It waits for the lock by now, so it is the next to have it.
			other.Kill()
			next.Has(t, 0)
			select {
			case err = <-ended:
			case <-time.After(20 * time.Second):
				t.Fatal("the daemon runs on beside an older one")
			}
			var held *state.HeldDirError
			code, _ := exitcodes.Of(err)
			if !errors.As(err, &held) || held.PID != next.PID || held.UID != 0 || code != exitcodes.Temporary {
				t.Errorf("the daemon ended with %v (%d), want a HeldDirError that names process %d, and %d", err, code, next.PID, exitcodes.Temporary)
			}
			if got := statusBytes(t, c); string(got) != string(before) {
				t.Errorf("the status was written:\n%s", got)
			}
			if got := strings.Join(lines, "\n"); got != first {
				t.Errorf("it said\n%s\nwant\n%s", got, first)
			}
		})
	}
}
