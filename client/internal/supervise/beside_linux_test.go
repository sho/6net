//go:build linux

package supervise

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/state/statetest"
)

// anothersLock has another program lock the state directory dir on a handle of its own.
func anothersLock(t *testing.T, dir string) *statetest.Running {
	t.Helper()
	handle, err := os.Open(dir)
	must(t, err)
	defer handle.Close()
	uid := 0
	if os.Geteuid() == 0 {
		uid = 52311
	}
	other := statetest.Start(t, statetest.Other{UID: uid, Files: []*os.File{handle}, By: statetest.Once})
	other.Has(t, 0)
	return other
}

// notForIt fails unless an install was refused as busy with 75, naming other, and
// changed nothing.
func notForIt(t *testing.T, m *changing, err error, before string, other *statetest.Running) {
	t.Helper()
	if code, _ := exitcodes.Of(err); !errors.Is(err, state.ErrBusy) || code != exitcodes.Temporary {
		t.Fatalf("Install = %v (%d), want it busy and %d", err, code, exitcodes.Temporary)
	}
	says(t, err, fmt.Sprintf("process %d", other.PID))
	m.asItWas(t)
	if everything(t, m.opts.StateDir) != before {
		t.Error("the state directory changed")
	}
}

// beside has the daemon run beside another program's lock on the state directory: it has
// the lock file alone. ended has the process that took the lock be gone, and its open
// directory be another's.
func (m *changing) beside(t *testing.T, ended bool) *statetest.Running {
	t.Helper()
	m.runner.letGo()
	file, _ := m.lockFileOf(t)
	must(t, unix.Flock(int(file.Fd()), unix.LOCK_EX|unix.LOCK_NB))
	m.runner.letGo = func() { file.Close() }
	other := anothersLock(t, m.opts.StateDir)
	m.opts.Holders = nil
	m.opts.look.locked = func(dir string) ([]state.LockHolder, error) {
		all, err := state.LockedBy(dir)
		for i := range all {
			if all[i].PID == os.Getpid() {
				all[i].PID = daemonPID
			} else if ended {
				all[i].Ended, all[i].UID, all[i].Command = true, -1, ""
			}
		}
		if len(all) != 2 {
			t.Errorf("the lock table names %+v, want the daemon and the other", all)
		}
		return all, err
	}
	m.opts.Kin = processes{daemonPID: {1, "/system.slice/" + keptOutUnit}, other.PID: {1, loginGroup}}.kin
	if ended {
		m.opts.Kin = processes{daemonPID: {1, "/system.slice/" + keptOutUnit}}.kin
	}
	return other
}

// An install passes no lock on the directory over. So one that would stop root's daemon,
// which runs beside one, is refused before it stops anything.
func TestAnInstallStopsNoDaemonBesideAnothersLock(t *testing.T) {
	for name, c := range map[string]struct {
		how    func(*testing.T) *changing
		staged bool
		// ended has the process that took the lock be gone, and its open directory be
		// another's.
		ended bool
		// alter is what else is so.
		alter func(*testing.T, *changing)
	}{
		"for the service user, which may be unenrolled": {how: changesBack, alter: func(t *testing.T, m *changing) { unenrolled(t, &m.opts) }},
		"for the service user":                          {how: changesBack},
		"for the service user, and the taker gone":      {how: changesBack, ended: true},
		"for the service user, with an enrollment":      {how: changesBack, staged: true},
		"for root, with an enrollment": {staged: true, how: func(t *testing.T) *changing {
			m := changesBack(t)
			m.opts.Interface, m.to = true, 0
			return m
		}},
	} {
		t.Run(name, func(t *testing.T) {
			m := c.how(t)
			if c.staged {
				m.stages(t)
			}
			if c.alter != nil {
				c.alter(t, m)
			}
			other := m.beside(t, c.ended)
			before := everything(t, m.opts.StateDir)
			err := Install(t.Context(), m.opts, m.runner)
			notForIt(t, m, err, before, other)
			if c.ended && !strings.Contains(err.Error(), ", which has ended since,") {
				t.Errorf("the error does not say that the process has ended: %v", err)
			}
			if wasRun(m.runner, m.c.stop) {
				t.Errorf("the service was stopped: %q", m.runner.argv())
			}
		})
	}
}

// A process that took the directory's lock and has ended may have been the service's
// where the daemon is not seen to have the lock file alone. The install goes on then, and
// asks the lock again with the service stopped.
func TestAnEndedTakerMayBeTheServices(t *testing.T) {
	m := changesBack(t)
	m.opts.Holders = nil
	m.opts.look.locked = func(string) ([]state.LockHolder, error) {
		if wasRun(m.runner, m.c.stop) {
			return nil, nil
		}
		return []state.LockHolder{{PID: daemonPID + 1, UID: -1, Directory: true, Ended: true}}, nil
	}
	m.opts.Kin = processes{daemonPID: {1, "/system.slice/" + keptOutUnit}}.kin
	must(t, Install(t.Context(), m.opts, m.runner))
	if !wasRun(m.runner, m.c.stop) {
		t.Errorf("the service was not stopped: %q", m.runner.argv())
	}
}

// Where the other has the directory by the time the service is stopped, nothing is given
// either, and the service runs again as it did.
func TestADirectoryIsNotGivenToTheServiceUserBesideAnothersLock(t *testing.T) {
	for _, staged := range []bool{false, true} {
		t.Run(map[bool]string{false: "with nothing to stage", true: "with an enrollment"}[staged], func(t *testing.T) {
			m := changesBack(t)
			if staged {
				m.stages(t)
			}
			m.lockFileOf(t)
			t.Cleanup(state.AsRootOnLinux(m.opts.look.owner))
			must(t, os.Chmod(m.opts.StateDir, 0o700))
			letGo := m.runner.letGo
			var other *statetest.Running
			m.runner.letGo = func() {
				letGo()
				if other == nil {
					other = anothersLock(t, m.opts.StateDir)
				}
			}
			before := everything(t, m.opts.StateDir)
			err := Install(t.Context(), m.opts, m.runner)
			if other == nil {
				t.Fatal("the service was not stopped: the test set up something else")
			}
			notForIt(t, m, err, before, other)
			says(t, err, "which this install had stopped, was told to start again. Where its daemon cannot take the directory", "Nothing in "+m.opts.StateDir+" was changed")
			if got := ranLast(m.runner); got != m.c.resume {
				t.Errorf("the last command was %q", got)
			}
		})
	}
}

// A directory that root made for the service user is left to the install where another
// has its lock: PrepareDirectories gives nothing there.
func TestPrepareDirectoriesGivesNothingBesideAnothersLock(t *testing.T) {
	opts, _ := onLinux(t, false)
	must(t, os.RemoveAll(opts.StateDir))
	must(t, os.Mkdir(opts.StateDir, 0o700))
	belongs(serviceUID, opts.LogDir)
	t.Cleanup(state.AsRootOnLinux(opts.looks().owner))
	must(t, state.Exclusive(opts.StateDir, func(*state.Store) error { return nil }))
	anothersLock(t, opts.StateDir)
	out := &strings.Builder{}
	names := gives(t, &opts)
	opts.Out = out
	must(t, PrepareDirectories(t.Context(), opts, &fakeRunner{}))
	if want := "left " + opts.StateDir + " to the install: it is root's, a program has its lock"; !strings.HasPrefix(out.String(), want) {
		t.Errorf("it said %q, want %q", out, want)
	}
	if slices.ContainsFunc(*names, func(name string) bool { return !strings.HasPrefix(name, "..") }) {
		t.Errorf("it gave %q", *names)
	}
	lockFileIs(t, true, opts.StateDir, "after it")
}

// A lock file of root's own, in a directory that is root's with something of the service
// user's in it, may be held by a command of root's. It stays the one it is.
func TestAnAttachLockOfRootsOwnStays(t *testing.T) {
	m := changes(t)
	belongs(0, append(strings.Split(everything(t, m.opts.StateDir), "\n"), m.opts.StateDir)...)
	belongs(serviceUID, filepath.Join(m.opts.StateDir, state.TSNetDir, "certs/key"))
	store := &state.Store{Dir: m.opts.StateDir}
	release, err := store.LockAttach()
	must(t, err)
	defer release()
	belongs(0, filepath.Join(m.opts.StateDir, ".attach.lock"))
	must(t, Install(t.Context(), m.opts, m.runner))
	if !wasRun(m.runner, m.c.stop) {
		t.Fatal("the service was not stopped: the test set up something else")
	}
	if again, err := store.LockAttach(); !errors.Is(err, state.ErrAttachBusy) {
		if err == nil {
			again()
		}
		t.Errorf("a second command's lock beside the first = %v, want busy", err)
	}
}
