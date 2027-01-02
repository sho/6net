//go:build linux

package supervise

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/state/statetest"
)

// soon fails where f does not end by itself.
func soon(t *testing.T, what string, f func()) {
	t.Helper()
	done := make(chan struct{})
	go func() { defer close(done); f() }()
	select {
	case <-done:
	case <-time.After(20 * time.Second):
		t.Fatalf("%s waits for a lease to be let go", what)
	}
}

// A program that has a lease on one of the service's files is asked to let go of it, and
// is not waited for: the install ends before it writes or stops anything, and the next
// one goes on once the file is let go.
func TestAnInstallWaitsForNoLeaseOnTheServicesFiles(t *testing.T) {
	for name, at := range map[string]func(*testing.T, *changing) string{
		"the unit's file": func(_ *testing.T, m *changing) string { return m.unit },
		"a drop-in": func(t *testing.T, m *changing) string {
			const at = "/etc/systemd/system/6net-connector.service.d/override.conf"
			return file{at: at, text: "[Service]\nNice=5\n"}.put(t, m.opts.Root)
		},
	} {
		t.Run(name, func(t *testing.T) {
			m := changes(t)
			held := lease(t, at(t, m))
			before := everything(t, m.opts.StateDir)
			soon(t, "PlanInstall", func() {
				_, err := PlanInstall(t.Context(), m.opts, m.runner)
				says(t, err, "another program has a lease on it, and has been asked to let go of it. Try again in a moment")
			})
			soon(t, "Install", func() {
				err := Install(t.Context(), m.opts, m.runner)
				says(t, err, held.Name(), "another program has a lease on it, and has been asked to let go of it. Try again in a moment")
			})
			must(t, held.Close())
			m.asItWas(t)
			if everything(t, m.opts.StateDir) != before || wasRun(m.runner, m.c.stop) {
				t.Errorf("something was done: %q", m.runner.argv())
			}
			must(t, Install(t.Context(), m.opts, m.runner))
		})
	}
}

// So it is with the binary in place, which is read before anything is placed or stopped.
func TestAnInstallWaitsForNoLeaseOnTheBinaryInPlace(t *testing.T) {
	// Only root could own what it places for root, so it is another account's.
	opts := placing(t, options(t, "darwin"), "the one placed")
	exchanged(t, opts.StateDir)
	at := filepath.Join(opts.Root, opts.PlaceBinary)
	must(t, os.MkdirAll(filepath.Dir(at), 0o755))
	must(t, os.WriteFile(at, []byte("the one before"), 0o755))
	held, runner := lease(t, at), &fakeRunner{}
	soon(t, "Install", func() {
		err := Install(t.Context(), opts, runner)
		says(t, err, at, "another program has a lease on it, and has been asked to let go of it. Try again in a moment")
	})
	must(t, held.Close())
	if read(t, at) != "the one before" || len(runner.calls) != 0 {
		t.Errorf("something was done: %v", runner.calls)
	}
	must(t, Install(t.Context(), opts, runner))
	if read(t, at) != "the one placed" {
		t.Error("the binary was not placed")
	}
}

// The unit is written beside what is there and renamed over it, which waits for no lease
// on it: one that is taken after the file was read keeps no service down.
func TestTheUnitThatIsWrittenWaitsForNoLease(t *testing.T) {
	m := changes(t)
	m.runner.before = func(line string) error {
		if line == m.give {
			lease(t, m.unit)
		}
		return nil
	}
	soon(t, "Install", func() {
		if err := Install(t.Context(), m.opts, m.runner); err != nil {
			t.Errorf("Install = %v", err)
		}
	})
	if !wasRun(m.runner, m.give) {
		t.Errorf("no lease was taken: %q", m.runner.argv())
	}
	m.finished(t)
}

// A program that waits for the state directory has it as soon as the service lets go. So
// an install that would stop the service for it is refused while one waits, and nothing
// is stopped. One of the service's own that waits ends with it.
func TestAnInstallStopsNoDaemonWhoseDirectoryAnotherWaitsFor(t *testing.T) {
	for name, c := range map[string]struct {
		parent int
		want   bool
	}{"another's": {1, true}, "the daemon's own": {daemonPID, false}} {
		t.Run(name, func(t *testing.T) {
			m := changes(t)
			handle, err := os.Open(m.opts.StateDir)
			must(t, err)
			defer handle.Close()
			other := statetest.Start(t, statetest.Other{Files: []*os.File{handle}, By: statetest.Waits})
			m.opts.Holders = nil
			m.opts.look.locked = func(dir string) ([]state.LockHolder, error) {
				all, err := state.LocksOn(dir)
				for i := range all {
					if all[i].PID == os.Getpid() {
						all[i].PID = daemonPID
					}
				}
				return all, err
			}
			m.opts.Kin = processes{daemonPID: {1, serviceGroup}, other.PID: {c.parent, loginGroup}}.kin
			waits := func() bool {
				all, err := state.LocksOn(m.opts.StateDir)
				must(t, err)
				for _, h := range all {
					if h.Waits && h.PID == other.PID {
						return true
					}
				}
				return false
			}
			for deadline := time.Now().Add(20 * time.Second); !waits(); time.Sleep(5 * time.Millisecond) {
				if time.Now().After(deadline) {
					t.Fatal("the other program does not wait")
				}
			}
			if all, err := state.LockedBy(m.opts.StateDir); err != nil || len(all) != 1 || all[0].PID != os.Getpid() {
				t.Fatalf("LockedBy = %+v, %v, want this process alone", all, err)
			}
			if !c.want {
				if err := m.opts.anothersBeside(keptOutUnit, daemonPID, "Nothing"); err != nil {
					t.Errorf("a process of the service's that waits is in the way: %v", err)
				}
				return
			}
			before := everything(t, m.opts.StateDir)
			_, asked := PlanInstall(t.Context(), m.opts, m.runner)
			err = Install(t.Context(), m.opts, m.runner)
			notForIt(t, m, err, before, other)
			says(t, err, "as waiting for its lock", "Stop what waits for the directory, and run install again")
			if !errors.Is(asked, state.ErrBusy) || !strings.Contains(asked.Error(), "as waiting for its lock") {
				t.Errorf("PlanInstall = %v, want it busy", asked)
			}
			if wasRun(m.runner, m.c.stop) {
				t.Errorf("the service was stopped: %q", m.runner.argv())
			}
			if err := CheckTakeable(t.Context(), m.opts); !errors.Is(err, state.ErrBusy) || !strings.Contains(err.Error(), "as waiting for a lock on it") {
				t.Errorf("CheckTakeable = %v, want it busy", err)
			}
		})
	}
}
