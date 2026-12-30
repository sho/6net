//go:build linux

package supervise

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/state"
)

// What an install reads once it holds the state directory it reads in the
// directory it holds, with the lock a real daemon let go of. It refuses with
// nothing there changed, and the service runs again on that directory.
func TestRealSystemdInstallReadsTheDirectoryItHolds(t *testing.T) {
	for name, tc := range readOnceHeld {
		t.Run(name, func(t *testing.T) {
			m := machine(t).served(t, false)
			// The daemon runs, and has not joined.
			if err := (&state.Store{Dir: m.dir}).ClearNode(); err != nil {
				t.Fatal(err)
			}
			if err := os.RemoveAll(filepath.Join(m.dir, state.TSNetDir)); err != nil {
				t.Fatal(err)
			}
			ctx, stopped, back := ledAway(t, &m.opts, time.Now)
			before := ""
			runner := &between{Exec: Exec{Stderr: m.said}, before: func(line string) error {
				if line == m.c.stop {
					tc.did(t, m.dir)
					before = everything(t, m.dir)
				} else {
					back()
				}
				return nil
			}, after: func(line string) {
				if line == m.c.stop {
					stopped()
				}
			}}
			err := Install(ctx, m.opts, runner)
			back()
			t.Logf("install ran:\n\t%s\nand answered: %v", strings.Join(runner.lines, "\n\t"), err)
			if !tc.want(err) {
				t.Fatalf("Install = %v", err)
			}
			plainFailure(t, err)
			if last := runner.lines[len(runner.lines)-1]; last != m.c.resume {
				t.Errorf("the last command was %q, want %q", last, m.c.resume)
			}
			m.record(t, 3)
			if state := is(t, "active"); state != "active" {
				t.Errorf("the service is %s: %s", state, systemdSays(t))
			}
			// The witness is what the daemon that was started wrote.
			witness := "\n" + m.dir + "/witness"
			if got := strings.Replace(everything(t, m.dir), witness, "", 1); got != strings.Replace(before, witness, "", 1) {
				t.Errorf("the state directory changed:\n%s\nwas:\n%s", got, before)
			}
		})
	}
}
