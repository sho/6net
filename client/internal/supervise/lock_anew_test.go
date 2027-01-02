package supervise

import (
	"errors"
	"os"
	"path/filepath"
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
			emptyLockFile(t, m.opts.StateDir, "after the install")
			must(t, state.ExclusiveForRoot(m.opts.StateDir, "", func(*state.Store) (func(func()), error) { return nil, nil }))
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
