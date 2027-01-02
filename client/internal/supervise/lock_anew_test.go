package supervise

import (
	"errors"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/state"
)

// lockFileOf is the lock file that is there, open.
func (m *changing) lockFileOf(t *testing.T) (*os.File, ownedFile) {
	t.Helper()
	at := filepath.Join(m.opts.StateDir, state.LockFile)
	f, err := os.OpenFile(at, os.O_CREATE|os.O_RDWR, 0o600)
	must(t, err)
	t.Cleanup(func() { f.Close() })
	belongs(m.from, at)
	return f, fileAt(at)
}

// An install that holds root's directory with the service stopped makes the lock file
// a new one before it writes anything else there, whosever the directory was. A lock
// on the old one keeps nobody out from then on.
func TestAnInstallForRootMakesTheLockFileAnew(t *testing.T) {
	for name, c := range map[string]struct {
		how    func(*testing.T) *changing
		staged bool
	}{
		"the service user's directory":                     {how: changes},
		"the service user's directory, with an enrollment": {how: changes, staged: true},
		"root's directory, with an enrollment": {staged: true, how: func(t *testing.T) *changing {
			m := changes(t)
			belongs(0, append(strings.Split(everything(t, m.opts.StateDir), "\n"), m.opts.StateDir)...)
			m.rootsUnit(t)
			m.from = 0
			return m
		}},
	} {
		t.Run(name, func(t *testing.T) {
			m := c.how(t)
			if c.staged {
				m.stages(t)
			}
			old, was := m.lockFileOf(t)
			at, looked := was.path, false
			m.runner.before = func(line string) error {
				if line == "systemctl daemon-reload" {
					looked = true
					// Nobody has the old one, and the new one is held.
					must(t, unix.Flock(int(old.Fd()), unix.LOCK_EX|unix.LOCK_NB))
					if free(t, m.opts.StateDir) {
						t.Error("the directory is not held")
					}
				}
				return nil
			}
			must(t, Install(t.Context(), m.opts, m.runner))
			m.finished(t)
			if is := fileAt(at); !looked || is == was {
				t.Errorf("the lock file is %v, and was %v; want another", is, was)
			}
			lockFileIs(t, true, m.opts.StateDir, "after the install")
			must(t, state.ExclusiveBeside(m.opts.StateDir, true, "", func(*state.Store, *state.PassedOver) (func(func()), error) { return nil, nil }))
		})
	}
}

// While a daemon of the service runs, and where the directory is not held, the lock
// file stays the one that is there: a daemon may hold it. So it does where the service
// user's daemon is to run.
func TestTheLockFileStaysWhereNoStoppedServiceIsHeld(t *testing.T) {
	notStopped := func(t *testing.T, m *changing) {
		if wasRun(m.runner, m.c.stop) {
			t.Errorf("the service was stopped: %q", m.runner.argv())
		}
	}
	for name, c := range map[string]struct {
		run func(*testing.T) (*changing, func() error)
		how func(*testing.T, *changing)
	}{
		"an install that stops nothing": {how: notStopped, run: func(t *testing.T) (*changing, func() error) {
			m := changes(t)
			belongs(0, append(strings.Split(everything(t, m.opts.StateDir), "\n"), m.opts.StateDir)...)
			m.rootsUnit(t)
			m.from = 0
			return m, func() error { return Install(t.Context(), m.opts, m.runner) }
		}},
		"what makes the directories alone": {how: notStopped, run: func(t *testing.T) (*changing, func() error) {
			m := changes(t)
			belongs(0, append(strings.Split(everything(t, m.opts.StateDir), "\n"), m.opts.StateDir)...)
			m.from = 0
			return m, func() error { return PrepareDirectories(t.Context(), m.opts, m.runner) }
		}},
		"an install for the service user": {how: func(t *testing.T, m *changing) { m.finished(t) }, run: func(t *testing.T) (*changing, func() error) {
			m := changesBack(t)
			return m, func() error { return Install(t.Context(), m.opts, m.runner) }
		}},
	} {
		t.Run(name, func(t *testing.T) {
			m, run := c.run(t)
			_, was := m.lockFileOf(t)
			must(t, run())
			c.how(t, m)
			if is := fileAt(was.path); is != was {
				t.Errorf("the lock file is %v, want the one that was there, %v", is, was)
			}
		})
	}
}

// A current daemon that is not the service's holds the directory: an install does not
// replace the lock file under it, whether the service runs or not.
func TestTheLockFileIsNotReplacedUnderAnotherDaemon(t *testing.T) {
	m := changes(t)
	_, was := m.lockFileOf(t)
	m.runner.letGo()
	heldAsADaemonHolds(t, m.opts.StateDir)
	asked := 0
	m.opts.Show = saysRunning("inactive", "0", &asked)
	if err := Install(t.Context(), m.opts, m.runner); !errors.Is(err, state.ErrBusy) {
		t.Fatalf("Install = %v, want busy", err)
	}
	m.asItWas(t)
	if is := fileAt(was.path); is != was {
		t.Errorf("the lock file is %v, want the one that daemon holds, %v", is, was)
	}
	if free(t, m.opts.StateDir) {
		t.Error("the directory is free")
	}
}

// Where the lock file cannot be made anew nothing else is changed: the directory goes
// back, and the service is started by the unit it had.
func TestALockFileThatCannotBeMadeAnewIsARefusal(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root writes wherever it likes")
	}
	m := changes(t)
	_, was := m.lockFileOf(t)
	give := m.opts.look.give
	m.opts.look.give = func(f *os.File, uid, gid int) error {
		if f.Name() == m.opts.StateDir && uid == 0 {
			must(t, os.Chmod(f.Name(), 0o500))
		}
		return give(f, uid, gid)
	}
	t.Cleanup(func() { os.Chmod(m.opts.StateDir, 0o700) })
	err := Install(t.Context(), m.opts, m.runner)
	if !errors.Is(err, os.ErrPermission) {
		t.Fatalf("Install = %v, want it refused the new file", err)
	}
	says(t, err, "making the lock file", "was started again by the unit it had.")
	m.asItWas(t)
	if is := fileAt(was.path); is != was || whose(t, m.opts, was.path) != m.from {
		t.Errorf("the lock file is %v, of uid %d, want the service user's that was there", is, whose(t, m.opts, was.path))
	}
}

// The lock file in root's directory says no more that it decides before anything there is
// given to the service user, by an install or by what makes the directories alone. One
// in that account's own directory is not written to: it may have put another file there.
func TestTheLockFileSaysNothingBeforeTheDirectoryIsGiven(t *testing.T) {
	prepares := func(t *testing.T) (*changing, func() error) {
		opts, _ := onLinux(t, false)
		must(t, os.RemoveAll(opts.StateDir))
		must(t, os.Mkdir(opts.StateDir, 0o700))
		m := &changing{opts: opts}
		return m, func() error { return PrepareDirectories(t.Context(), m.opts, &fakeRunner{}) }
	}
	installs := func(t *testing.T) (*changing, func() error) {
		m := changesBack(t)
		return m, func() error { return Install(t.Context(), m.opts, m.runner) }
	}
	for name, c := range map[string]struct {
		how    func(*testing.T) (*changing, func() error)
		theirs bool
	}{
		"an install": {how: installs},
		"an install that may be unenrolled": {how: func(t *testing.T) (*changing, func() error) {
			m, run := installs(t)
			unenrolled(t, &m.opts)
			return m, run
		}},
		"the directories alone":                 {how: prepares},
		"an install, in the account's own":      {how: installs, theirs: true},
		"the directories, in the account's own": {how: prepares, theirs: true},
	} {
		t.Run(name, func(t *testing.T) {
			m, run := c.how(t)
			at := filepath.Join(m.opts.StateDir, state.LockFile)
			must(t, os.WriteFile(at, []byte("it decides"), 0o600))
			if c.theirs {
				belongs(serviceUID, m.opts.StateDir)
			}
			names := gives(t, &m.opts)
			give := m.opts.look.give
			m.opts.look.give = func(f *os.File, uid, gid int) error {
				if f.Name() == m.opts.LogDir {
					return give(f, uid, gid)
				}
				if has, err := os.ReadFile(at); err != nil || (len(has) != 0) != c.theirs {
					t.Errorf("as %s is given the lock file holds %q, %v", f.Name(), has, err)
				}
				return give(f, uid, gid)
			}
			must(t, run())
			if !c.theirs && len(*names) == 0 {
				t.Error("nothing was given: the test set up something else")
			}
			lockFileIs(t, c.theirs, m.opts.StateDir, "after it")
		})
	}
}

// Where the lock file cannot be made to say nothing, the directory is not given: an
// install for the service user gives nothing, and one for root does not give it back.
func TestADirectoryWhoseLockFileStaysMarkedIsNotGiven(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root writes what a mode forbids")
	}
	t.Run("to the service user", func(t *testing.T) {
		m := changesBack(t)
		must(t, os.WriteFile(filepath.Join(m.opts.StateDir, state.LockFile), []byte("it decides"), 0o400))
		names := gives(t, &m.opts)
		err := Install(t.Context(), m.opts, m.runner)
		if !errors.Is(err, os.ErrPermission) || slices.ContainsFunc(*names, func(name string) bool { return name != "../log" }) {
			t.Errorf("Install = %v, and gave %q", err, *names)
		}
		m.asItWas(t)
		if got := ranLast(m.runner); got != m.c.resume {
			t.Errorf("the last command was %q", got)
		}
	})
	t.Run("back to the service user", func(t *testing.T) {
		m := changes(t)
		m.runner.letGo()
		held, release, err := state.OccupyNamed(m.opts.StateDir)
		must(t, err)
		defer release()
		late := errors.New("later")
		_, err = m.opts.withDefaults().take(t.Context(), m.runner, held.Directory(), func() error {
			must(t, os.Remove(filepath.Join(m.opts.StateDir, state.LockFile)))
			must(t, os.WriteFile(filepath.Join(m.opts.StateDir, state.LockFile), []byte("it decides"), 0o400))
			return late
		})
		if !errors.Is(err, late) || !strings.Contains(err.Error(), "could not be given back") {
			t.Errorf("take = %v", err)
		}
		if got := whose(t, m.opts, m.opts.StateDir); got != 0 {
			t.Errorf("the state directory is uid %d's, want root's", got)
		}
	})
}
