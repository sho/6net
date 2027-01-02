//go:build linux && directories_root

package state

import (
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/state/statetest"
)

// These take a state directory as root while another program, of whatever account, has
// its lock, by what this system itself says of that program. The account is a number
// that no account has to have:
//
//	go test -tags directories_root -exec sudo -run '^TestRoot' ./internal/state
const outsider = 52311

// rootsDir is a state directory of root's, with a lock file that decides, and a handle
// on it.
func rootsDir(t *testing.T) (dir string, handle *os.File) {
	t.Helper()
	if os.Geteuid() != 0 {
		t.Fatal("this test takes root")
	}
	dir = t.TempDir()
	must(t, os.Chmod(dir, 0o700))
	must(t, Exclusive(dir, func(*Store) error { return nil }))
	handle, err := os.Open(dir)
	must(t, err)
	t.Cleanup(func() { handle.Close() })
	return dir, handle
}

// beside is a daemon in this process, which fn is while it runs.
func beside(dir string, fn func(*PassedOver)) error {
	return ExclusiveBeside(dir, true, "", func(_ *Store, over *PassedOver) (func(func()), error) { fn(over); return nil, nil })
}

func oneStart(dir string) error { return beside(dir, func(*PassedOver) {}) }

// Whoever has the directory's lock on a handle from before is passed over where it is
// no 6net, and a 6net that knows no lock file is not, whatever else there is.
func TestRootPassesOverWhoIsNoDaemon(t *testing.T) {
	// The lock table names a process that has ended to the machine's own root, and not
	// to a container's.
	machines := uint64(0xEFFFFFFC)
	var ns unix.Stat_t
	must(t, unix.Stat("/proc/self/ns/pid", &ns))
	for name, c := range map[string]struct {
		other  statetest.Other
		byPath bool
		passed bool
	}{
		"another account's, by a handle from before":             {other: statetest.Other{UID: outsider}, passed: true},
		"one that is root in a user namespace of its own":        {other: statetest.Other{UID: outsider, Own: true}, passed: true},
		"one of root's that has ended, and handed its handle on": {other: statetest.Other{HandsOn: true}, byPath: true, passed: ns.Ino == machines},
		"one that is another account's by now":                   {other: statetest.Other{Then: outsider}, byPath: true, passed: true},
		"an older 6net, run by root":                             {byPath: true},
	} {
		t.Run(name, func(t *testing.T) {
			dir, handle := rootsDir(t)
			c.other.By = statetest.Once
			if c.byPath {
				c.other.Path = dir
			} else {
				c.other.Files = []*os.File{handle}
			}
			other := statetest.Start(t, c.other)
			handle.Close()
			other.Has(t, 0)
			if c.other.HandsOn {
				other.Kill() // It has ended: this waits for it.
			}
			err := beside(dir, func(over *PassedOver) {
				if over == nil || over.Holder.PID != other.PID {
					t.Errorf("it passed over %+v, want process %d", over, other.PID)
				}
				if second := oneStart(dir); !errors.Is(second, ErrBusy) {
					t.Errorf("a second daemon beside it = %v, want busy", second)
				}
			})
			if c.passed {
				must(t, err)
				return
			}
			var is *HeldDirError
			if c.other.HandsOn && errors.Is(err, ErrBusy) {
				return
			}
			if !errors.As(err, &is) || is.PID != other.PID || is.UID != 0 {
				t.Errorf("Exclusive = %v, want a HeldDirError that names process %d, of uid 0", err, other.PID)
			}
		})
	}
}

// Inside a user namespace, root there is refused by whatever process of the machine's
// root has the lock: whose it is has no number there.
func TestRootOfANamespaceIsRefusedByAnAccountItHasNoNumberFor(t *testing.T) {
	const at = "STATE_NAMESPACE_DIR"
	if dir := os.Getenv(at); dir != "" {
		var is *HeldDirError
		err := oneStart(dir)
		if !errors.As(err, &is) || is.UID != 65534 || is.PID == 0 {
			t.Fatalf("the daemon = %v, want a HeldDirError that names uid 65534", err)
		}
		if is.of != notPassable {
			t.Error("the lock file does not decide here: the test set up something else")
		}
		return
	}
	dir, handle := rootsDir(t)
	for _, path := range []string{dir, filepath.Join(dir, lockFile)} {
		must(t, os.Lchown(path, outsider, outsider))
	}
	// Its directory is under ones that are root's alone.
	for up := filepath.Dir(dir); up != os.TempDir() && up != "/"; up = filepath.Dir(up) {
		must(t, os.Chmod(up, 0o711))
	}
	other := statetest.Start(t, statetest.Other{Files: []*os.File{handle}, By: statetest.Once})
	handle.Close()
	other.Has(t, 0)
	in := exec.Command("/proc/self/exe", "-test.run", "^"+t.Name()+"$", "-test.v")
	in.Env = append(os.Environ(), at+"="+dir)
	in.SysProcAttr = statetest.Namespace(outsider)
	out, err := in.CombinedOutput()
	if err != nil || !strings.Contains(string(out), "--- PASS: "+t.Name()) {
		t.Errorf("in the namespace: %v\n%s", err, out)
	}
}

// A daemon that passed the directory over has its lock once it is free, whatever way
// the other tried for it, and an older 6net is refused from then on.
func TestRootTakesWhatItPassedOver(t *testing.T) {
	was := passEvery
	passEvery = 20 * time.Millisecond
	defer func() { passEvery = was }()
	dir, handle := rootsDir(t)
	other := statetest.Start(t, statetest.Other{UID: outsider, Files: []*os.File{handle}, By: statetest.Waits})
	other.Has(t, 0)
	handle.Close()
	must(t, beside(dir, func(over *PassedOver) {
		other.Kill()
		select {
		case err := <-over.Ended:
			must(t, err)
		case <-time.After(20 * time.Second):
			t.Fatal("the directory's lock was not taken")
		}
		older, err := os.Open(dir)
		must(t, err)
		defer older.Close()
		if err := unix.Flock(int(older.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != unix.EWOULDBLOCK {
			t.Errorf("an older 6net = %v, want it refused", err)
		}
	}))
}

// An account that takes the lock and lets it go, over and over, keeps no daemon out
// for good, and lets no second one in.
func TestRootStartsBesideALockThatComesAndGoes(t *testing.T) {
	dir, handle := rootsDir(t)
	other := statetest.Start(t, statetest.Other{UID: outsider, Files: []*os.File{handle}, By: statetest.Flaps})
	other.Has(t, 0)
	handle.Close()
	started, busy := 0, 0
	for begun := time.Now(); started+busy < 200 && time.Since(begun) < 30*time.Second; {
		err := beside(dir, func(*PassedOver) {
			if second := oneStart(dir); !errors.Is(second, ErrBusy) {
				t.Errorf("a second daemon = %v, want busy", second)
			}
		})
		switch {
		case err == nil:
			started++
		case errors.Is(err, ErrBusy):
			busy++
		default:
			t.Fatal(err)
		}
	}
	t.Logf("%d starts, %d refused", started, busy)
	if started == 0 {
		t.Error("no daemon started")
	}
}
