//go:build linux

package supervise

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/state"
)

// Where an install would be refused because another program has the state directory, so
// is who asks, as busy and by the same names, and nothing stops the service. An install
// that stops nothing is not refused for it, and is answered as ever.
func TestThePlanBesideAnothersLock(t *testing.T) {
	was := startWait
	startWait = 200 * time.Millisecond // No daemon comes up here.
	t.Cleanup(func() { startWait = was })
	nothing := func(t *testing.T, m *changing) {
		belongs(m.to, append(strings.Split(everything(t, m.opts.StateDir), "\n"), m.opts.StateDir)...)
		writeUnit(t, m.opts, unitOf(m.opts))
		m.opts.Process = startedWith(unitOf(m.opts).args()...)
		m.from = m.to // So is the lock file.
	}
	otherUnit := func(t *testing.T, m *changing) {
		nothing(t, m)
		must(t, os.WriteFile(m.unit, []byte(read(t, m.unit)+"\n"), 0o644))
	}
	for name, c := range map[string]struct {
		how  func(*testing.T) *changing
		as   func(*testing.T, *changing)
		want InstallPlan
	}{
		"for the service user":                     {changesBack, func(*testing.T, *changing) {}, InstallPlan{InstallStops, ServiceUp, []InstallReason{ReasonAccount, ReasonUnit}}},
		"for the service user, with an enrollment": {changesBack, func(t *testing.T, m *changing) { m.stages(t) }, InstallPlan{InstallStops, ServiceUp, []InstallReason{ReasonEnrollment, ReasonAccount, ReasonUnit}}},
		"for root, with an enrollment": {changes, func(t *testing.T, m *changing) {
			nothing(t, m)
			m.stages(t)
		}, InstallPlan{InstallStops, ServiceUp, []InstallReason{ReasonEnrollment}}},
		"for root, the same":          {changes, nothing, InstallPlan{InstallLeaves, ServiceUp, nil}},
		"for root, with another unit": {changes, otherUnit, InstallPlan{InstallRestarts, ServiceUp, []InstallReason{ReasonUnit}}},
	} {
		t.Run(name, func(t *testing.T) {
			m := c.how(t)
			c.as(t, m)
			other := m.beside(t, false)
			s := startsOf(t, m.opts, m.runner)
			plan, err := s.asked(t)
			if c.want.Way != InstallStops {
				if err != nil || !samePlan(plan, c.want) {
					t.Fatalf("PlanInstall = %+v, %v, want %+v", plan, err, c.want)
				}
				must(t, Install(t.Context(), s.opts, s.runner))
				s.did(t, plan, 0)
				return
			}
			installed := Install(t.Context(), s.opts, s.runner)
			if !errors.Is(installed, state.ErrBusy) || wasRun(m.runner, m.c.stop) {
				t.Fatalf("Install = %v, after %q: the test set up something else", installed, m.runner.argv())
			}
			if code, _ := exitcodes.Of(err); !errors.Is(err, state.ErrBusy) || code != exitcodes.Temporary {
				t.Fatalf("PlanInstall = %v (%d), want busy and %d", err, code, exitcodes.Temporary)
			}
			if want := strings.ReplaceAll(installed.Error(), nothingInstalled, "Nothing was written, and nothing was stopped"); err.Error() != want {
				t.Errorf("PlanInstall = %v\nwant what Install answers, %v", err, want)
			}

			// Without the other the install stops the service, and that is the plan.
			other.Kill()
			s.opts.look.locked = func(string) ([]state.LockHolder, error) {
				return []state.LockHolder{{PID: daemonPID}}, nil
			}
			ran := len(s.runner.argv())
			if plan, err = s.asked(t); err != nil || !samePlan(plan, c.want) {
				t.Fatalf("with the other gone PlanInstall = %+v, %v, want %+v", plan, err, c.want)
			}
			must(t, Install(t.Context(), s.opts, s.runner))
			s.did(t, plan, ran)
		})
	}
}

// With no process of the service's, what has the directory is another program.
func TestThePlanOfAStoppedServiceBesideAnothersLock(t *testing.T) {
	for _, active := range []string{"inactive", "activating"} {
		m := changesBack(t)
		m.runner.letGo()
		m.lockFileOf(t)
		asked := 0
		m.opts.Show, m.opts.Holders = saysRunning(active, "0", &asked), nil
		anothersLock(t, m.opts.StateDir)
		s := startsOf(t, m.opts, m.runner)
		_, err := s.asked(t)
		installed := Install(t.Context(), s.opts, s.runner)
		if !errors.Is(installed, state.ErrBusy) || !errors.Is(err, state.ErrBusy) {
			t.Fatalf("%s: Install = %v, and PlanInstall = %v, want both busy", active, installed, err)
		}
		if want := strings.ReplaceAll(installed.Error(), nothingInstalled, "Nothing was written, and nothing was stopped"); err.Error() != want {
			t.Errorf("%s: PlanInstall = %v\nwant what Install answers, %v", active, err, want)
		}
	}
}

// So it is where no service is installed yet.
func TestThePlanOfAFirstInstallBesideAnothersLock(t *testing.T) {
	s := firstInstall(t, "linux", false).root()
	// Trying the lock makes its file, and the directory is asked about after.
	must(t, os.WriteFile(filepath.Join(s.opts.StateDir, state.LockFile), nil, 0o600))
	belongs(0, filepath.Join(s.opts.StateDir, state.LockFile))
	anothersLock(t, s.opts.StateDir)
	_, err := s.asked(t)
	installed := Install(t.Context(), s.opts, s.runner)
	if !errors.Is(installed, state.ErrBusy) || !errors.Is(err, state.ErrBusy) {
		t.Fatalf("Install = %v, and PlanInstall = %v, want both busy", installed, err)
	}
	if want := strings.ReplaceAll(installed.Error(), nothingInstalled, onlyAsked); err.Error() != want {
		t.Errorf("PlanInstall = %v\nwant what Install answers, %v", err, want)
	}
}

// A shared lock keeps no install from stopping the service, and so none from being told
// that it would.
func TestThePlanBesideASharedLock(t *testing.T) {
	m := changesBack(t)
	m.runner.letGo()
	m.lockFileOf(t)
	asked := 0
	m.opts.Show, m.opts.Holders = saysRunning("activating", "0", &asked), nil
	d, err := os.Open(m.opts.StateDir)
	must(t, err)
	defer d.Close()
	must(t, unix.Flock(int(d.Fd()), unix.LOCK_SH|unix.LOCK_NB))
	s := startsOf(t, m.opts, m.runner)
	plan, err := s.asked(t)
	if want := (InstallPlan{InstallStops, ServiceUp, []InstallReason{ReasonAccount, ReasonUnit}}); err != nil || !samePlan(plan, want) {
		t.Errorf("PlanInstall = %+v, %v, want %+v", plan, err, want)
	}
	if err := Install(t.Context(), s.opts, s.runner); !wasRun(m.runner, m.c.stop) {
		t.Errorf("Install = %v, and the service was not stopped: %q", err, m.runner.argv())
	}
}

// Who asks opens nothing for writing, and not the lock file at all: a lease on it, which
// any open would end, is there after. One on a file that is read is not waited for, and
// what could not be read leaves no plan.
func TestThePlanWaitsForNoLease(t *testing.T) {
	patience(t, 300*time.Millisecond)
	m := changes(t)
	must(t, os.WriteFile(filepath.Join(m.opts.StateDir, state.LockFile), nil, 0o600))
	belongs(serviceUID, filepath.Join(m.opts.StateDir, state.LockFile))
	has := func(f *os.File) bool {
		is, err := unix.FcntlInt(f.Fd(), unix.F_GETLEASE, 0)
		must(t, err)
		return is == unix.F_WRLCK
	}
	s := startsOf(t, m.opts, m.runner)
	lock := lease(t, filepath.Join(m.opts.StateDir, state.LockFile))
	plan, err := PlanInstall(t.Context(), s.opts, s.runner)
	if err != nil || plan.Way != InstallStops {
		t.Errorf("PlanInstall = %+v, %v, want %q", plan, err, InstallStops)
	}
	if !has(lock) {
		t.Error("the lock file was opened")
	}
	node := lease(t, filepath.Join(m.opts.StateDir, "node.json"))
	plan, err = PlanInstall(t.Context(), s.opts, s.runner)
	if err == nil || !samePlan(plan, InstallPlan{}) {
		t.Errorf("with a lease on the identity PlanInstall = %+v, %v, want no plan and an error", plan, err)
	}
	if has(node) {
		t.Error("the identity was not opened: the test set up something else")
	}
}
