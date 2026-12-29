//go:build linux

package supervise

import (
	"errors"
	"os"
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/state"
)

// Under systemd, a state directory whose name leads to a link by the time the
// service is stopped is refused with nothing changed on either side of it,
// and one whose name does so as the enrollment is staged, or once it is, is
// refused before the service is started, with the enrollment in the directory
// that was held.
func TestRealSystemdInstallLooksAtTheStateDirectoryAgain(t *testing.T) {
	for name, when := range map[string]struct{ staging, staged bool }{
		"as the service is stopped": {},
		"as it is staged":           {staging: true, staged: true},
		"once it is staged":         {staged: true},
	} {
		t.Run(name, func(t *testing.T) {
			staged := when.staged
			m := machine(t).served(t, false)
			e := elsewhere(t, m.dir, true)
			t.Cleanup(func() {
				os.Remove(m.dir)
				os.Rename(e.was, m.dir)
				os.RemoveAll(e.other)
			})
			node, err := (&state.Store{Dir: e.other}).LoadNode()
			if err != nil {
				t.Fatal(err)
			}
			chowns := 0
			runner := &between{before: func(line string) error {
				if strings.HasPrefix(line, "chown ") {
					chowns++
				}
				if (!staged && line == m.c.stop) || (staged && !when.staging && chowns == 2) {
					e.swap(t)
				}
				return nil
			}}
			if when.staging {
				beforeStaging = func() { e.swap(t) }
				t.Cleanup(func() { beforeStaging = nil })
			}
			err = m.install(t, runner)
			want, last, active := state.ErrLinkedDir, m.c.resume, "active"
			if staged {
				want, last, active = state.ErrReplaced, "chown -R root:root "+m.dir+" "+installLogs, "inactive"
			}
			if when.staging {
				last = m.c.stop
			}
			if !e.done || !errors.Is(err, want) {
				t.Fatalf("Install = %v (name changed: %t), want %v", err, e.done, want)
			}
			plainFailure(t, err)
			if got := runner.lines[len(runner.lines)-1]; got != last {
				t.Errorf("the last command was %q, want %q", got, last)
			}
			// The stand-in for the daemon starts on a link, where the daemon
			// does not.
			if got := is(t, active); got != active {
				t.Errorf("the service is %s, want %s: %s", got, active, systemdSays(t))
			}
			whole(t, e.other, node)
			if _, err := (&state.Store{Dir: e.other}).LoadEnrollment(); !state.IsNoEnrollment(err) {
				t.Errorf("an enrollment where the link leads: %v", err)
			}
			if staged {
				loadEnrollment(t, e.was)
			} else {
				whole(t, e.was, m.node)
			}
		})
	}
}
