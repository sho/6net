//go:build linux

package supervise

import (
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"runtime"
	"testing"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/state/statetest"
)

// noneOfTheServices is takeableKin with the other program as a login's.
func noneOfTheServices(other *statetest.Running) func(int) (int, string, error) {
	return func(pid int) (int, string, error) {
		if pid == other.PID {
			return 1, loginGroup, nil
		}
		return takeableKin.kin(pid)
	}
}

// The same of the system's own lock table and processes: another program's lock, of
// either kind, on the directory or on its lock file, and this process's own. Nothing is
// written, and no lock is taken.
func TestCheckTakeableReadsTheLockTable(t *testing.T) {
	asked := func(t *testing.T, by statetest.Way, name string) error {
		t.Helper()
		opts := takeableOptions(t, daemonPID, nil)
		opts.look = nil
		must(t, os.WriteFile(filepath.Join(opts.StateDir, ".lock"), nil, 0o600))
		takeableAs(t, CheckTakeable(t.Context(), opts), nil)
		other := statetest.Start(t, statetest.Other{Path: filepath.Join(opts.StateDir, name), By: by})
		other.Has(t, 0)
		before := everything(t, opts.StateDir)
		opts.Kin = noneOfTheServices(other)
		err := CheckTakeable(t.Context(), opts)
		if everything(t, opts.StateDir) != before {
			t.Error("the state directory changed")
		}
		takeableAs(t, err, state.ErrBusy, fmt.Sprintf("process %d", other.PID))
		other.Kill()
		return CheckTakeable(t.Context(), opts)
	}
	for _, by := range []statetest.Way{statetest.Once, statetest.Shares} {
		for _, name := range []string{"", ".lock"} {
			t.Run(fmt.Sprintf("%s, on %q", by, name), func(t *testing.T) { takeableAs(t, asked(t, by, name), nil) })
		}
	}
	t.Run("this process's own", func(t *testing.T) {
		opts := takeableOptions(t, daemonPID, nil)
		opts.look = nil
		release, err := state.Occupy(opts.StateDir)
		must(t, err)
		takeableAs(t, CheckTakeable(t.Context(), opts), state.ErrBusy, "which is this one")
		release()
		takeableAs(t, CheckTakeable(t.Context(), opts), nil)
	})
}

// A lock that the table names no process for, and a table that is not there, are not known.
func TestCheckTakeableOfALockThatIsNobodys(t *testing.T) {
	opts := takeableOptions(t, daemonPID, nil)
	opts.look = nil
	var at unix.Stat_t
	must(t, unix.Stat(opts.StateDir, &at))
	table := filepath.Join(t.TempDir(), "locks")
	t.Cleanup(state.LockTable(table))
	takeableAs(t, CheckTakeable(t.Context(), opts), ErrTakeableUnknown, "cannot be read")
	must(t, os.WriteFile(table, fmt.Appendf(nil, "1: FLOCK  ADVISORY  WRITE 0 %02x:%02x:%d 0 EOF\n", unix.Major(uint64(at.Dev)), unix.Minor(uint64(at.Dev)), at.Ino), 0o600))
	takeableAs(t, CheckTakeable(t.Context(), opts), ErrTakeableUnknown, "does not say whose")
	if opts.showsItHeld() {
		t.Error("an install takes a lock that is nobody's for one that is held")
	}
}

// Root asks about the service user's directory. That account has a daemon of the service
// that holds nothing, and a program of its own that has the directory: the daemon is no
// reason to take the directory for free. Another account is not let in, and is told so.
func TestRootChecksTheServiceUsersDirectory(t *testing.T) {
	if os.Geteuid() != 0 {
		t.Skip("giving a directory to another account needs root")
	}
	const user, stranger = 52311, 52312
	top, err := os.MkdirTemp("/run", "sixnet-takeable-")
	must(t, err)
	t.Cleanup(func() { os.RemoveAll(top) })
	must(t, os.Chmod(top, 0o755))
	opts := takeableOptions(t, daemonPID, nil)
	opts.look, opts.StateDir = nil, filepath.Join(top, "6net")
	must(t, os.Mkdir(opts.StateDir, 0o711))
	must(t, os.Chmod(opts.StateDir, 0o711))
	must(t, os.Chown(opts.StateDir, user, user))
	takeableAs(t, CheckTakeable(t.Context(), opts), nil)

	// What a thread of another account may open is that account's.
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	_, err = unix.SetfsuidRetUid(stranger)
	must(t, err)
	err = CheckTakeable(t.Context(), opts)
	_, back := unix.SetfsuidRetUid(0)
	must(t, back)
	takeableAs(t, err, fs.ErrPermission)

	other := statetest.Start(t, statetest.Other{UID: user, Path: opts.StateDir, By: statetest.Once})
	other.Has(t, 0)
	opts.Kin = noneOfTheServices(other)
	takeableAs(t, CheckTakeable(t.Context(), opts), state.ErrBusy, fmt.Sprintf("process %d", other.PID), fmt.Sprintf("uid %d", user))
}
