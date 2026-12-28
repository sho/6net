package supervise

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/state"
)

// heldUnit is a unit for a state directory that a command holds open, on a
// machine whose systemd answers running, and a daemon whose command line is
// the unit's.
func heldUnit(t *testing.T, goos string, running func() (string, error)) (o Options, dir string) {
	t.Helper()
	base, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	dir = filepath.Join(base, "6net")
	if err := os.Mkdir(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	info, err := os.Stat(dir)
	if err != nil {
		t.Fatal(err)
	}
	o = Options{GOOS: goos, Root: t.TempDir(), StateDir: dir, Interface: true, BinaryPath: "/usr/local/bin/6net", Euid: func() int { return 0 }}
	installUnit(t, o)
	if goos == "linux" {
		o = asRunning(o, running, func(int) ([]string, error) {
			return []string{"/usr/local/bin/6net", "serve", "--state-dir", dir, "--interface"}, nil
		})
	}
	o.Held = info
	o.FreeWait = 150 * time.Millisecond
	return o, dir
}

func active() (string, error)   { return "MainPID=4242\nActiveState=active\n", nil }
func inactive() (string, error) { return "MainPID=0\nActiveState=inactive\n", nil }

// A daemon holds the lock on its state directory for as long as it runs. A
// service that is running, on the directory in hand by every name, while
// nothing holds that directory, has its daemon on another directory: one
// that was renamed away, copied over or mounted over after it started. It
// is not the service of the directory in hand, and it is not stopped.
func TestARunningServiceWhoseDaemonDoesNotHoldTheDirectoryIsNotItsService(t *testing.T) {
	t.Run("something holds the directory", func(t *testing.T) {
		o, _ := heldUnit(t, "linux", active)
		var asked atomic.Int32
		o.Free = func() (bool, error) { asked.Add(1); return false, nil }
		if runs, err := RunsStateDir(o); err != nil || !runs {
			t.Fatalf("RunsStateDir = %t, %v, want the unit's directory", runs, err)
		}
		if asked.Load() != 1 {
			t.Errorf("the lock was asked about %d times, want once", asked.Load())
		}
	})

	t.Run("nothing holds the directory", func(t *testing.T) {
		o, dir := heldUnit(t, "linux", active)
		o.Free = func() (bool, error) { return true, nil }
		started := time.Now()
		runs, err := RunsStateDir(o)
		if runs || !errors.Is(err, ErrDaemonElsewhere) {
			t.Fatalf("RunsStateDir = %t, %v, want ErrDaemonElsewhere", runs, err)
		}
		// As long as it was told to, and not the three seconds it waits
		// when it is told nothing.
		if elapsed := time.Since(started); elapsed < o.FreeWait || elapsed > o.FreeWait+2*time.Second {
			t.Errorf("the daemon was given %s to take its directory, want about %s", elapsed, o.FreeWait)
		}
		for _, said := range []string{"process 4242", dir, "Nothing was stopped", "run this again"} {
			if !strings.Contains(err.Error(), said) {
				t.Errorf("the refusal does not say %q: %v", said, err)
			}
		}
	})

	t.Run("a daemon that has only just started takes the directory a moment later", func(t *testing.T) {
		o, _ := heldUnit(t, "linux", active)
		var asked atomic.Int32
		o.Free = func() (bool, error) { return asked.Add(1) < 4, nil }
		if runs, err := RunsStateDir(o); err != nil || !runs {
			t.Fatalf("RunsStateDir = %t, %v, want the unit's directory once its daemon held it", runs, err)
		}
		if asked.Load() != 4 {
			t.Errorf("the lock was asked about %d times, want until it was held", asked.Load())
		}
	})

	t.Run("a daemon that is gone by the next look has nothing running anywhere", func(t *testing.T) {
		var looks atomic.Int32
		o, _ := heldUnit(t, "linux", func() (string, error) {
			// Whether the unit reads, whether the daemon is on the held
			// directory, and then the looks while the lock is free.
			if looks.Add(1) > 3 {
				return inactive()
			}
			return active()
		})
		o.Free = func() (bool, error) { return true, nil }
		if runs, err := RunsStateDir(o); err != nil || !runs {
			t.Fatalf("RunsStateDir = %t, %v, want the unit's directory: no daemon is left to be elsewhere", runs, err)
		}
	})

	t.Run("a service that is not running is not asked", func(t *testing.T) {
		o, _ := heldUnit(t, "linux", inactive)
		o.Free = func() (bool, error) {
			t.Error("the lock was asked about for a service with no daemon")
			return true, nil
		}
		if runs, err := RunsStateDir(o); err != nil || !runs {
			t.Fatalf("RunsStateDir = %t, %v", runs, err)
		}
	})

	t.Run("a lock that cannot be asked about", func(t *testing.T) {
		o, _ := heldUnit(t, "linux", active)
		o.Free = func() (bool, error) { return false, state.ErrNoLocks }
		runs, err := RunsStateDir(o)
		if runs || !errors.Is(err, state.ErrNoLocks) || errors.Is(err, ErrDaemonElsewhere) {
			t.Fatalf("RunsStateDir = %t, %v, want the lock's own error", runs, err)
		}
		if !strings.Contains(err.Error(), "Nothing was stopped") {
			t.Errorf("the refusal does not say nothing was stopped: %v", err)
		}
	})

	t.Run("systemd stops answering while the daemon is waited for", func(t *testing.T) {
		var looks atomic.Int32
		o, _ := heldUnit(t, "linux", func() (string, error) {
			if looks.Add(1) > 3 {
				return "", errors.New("Failed to connect to bus")
			}
			return active()
		})
		o.Free = func() (bool, error) { return true, nil }
		if runs, err := RunsStateDir(o); runs || err == nil || !strings.Contains(err.Error(), "Failed to connect to bus") {
			t.Fatalf("RunsStateDir = %t, %v, want systemd's error", runs, err)
		}
	})

	t.Run("a command that holds no lock to ask about asks nothing", func(t *testing.T) {
		o, _ := heldUnit(t, "linux", active)
		if runs, err := RunsStateDir(o); err != nil || !runs {
			t.Fatalf("RunsStateDir = %t, %v", runs, err)
		}
	})

	t.Run("launchd is not asked", func(t *testing.T) {
		o, _ := heldUnit(t, "darwin", nil)
		o.Free = func() (bool, error) {
			t.Error("the lock was asked about on macOS, where no daemon is found to ask it of")
			return true, nil
		}
		if runs, err := RunsStateDir(o); err != nil || !runs {
			t.Fatalf("RunsStateDir = %t, %v", runs, err)
		}
	})

	t.Run("the default wait", func(t *testing.T) {
		if DefaultFreeWait != 3*time.Second {
			t.Errorf("a daemon is given %s to take its directory, and the README says 3 seconds", DefaultFreeWait)
		}
	})
}

// The same with the lock itself: the directory a command holds open, and a
// daemon that holds it or does not.
func TestTheLockOnTheHeldDirectoryIsWhatSaysTheDaemonIsOnIt(t *testing.T) {
	o, dir := heldUnit(t, "linux", active)
	held, err := state.Hold(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer held.Close()
	o.Free = held.Free

	// The daemon, on the directory.
	release, err := state.Occupy(dir)
	if err != nil {
		t.Fatal(err)
	}
	if runs, err := RunsStateDir(o); err != nil || !runs {
		t.Fatalf("with the daemon holding the directory: %t, %v", runs, err)
	}
	// The daemon, on a directory that was renamed away, with another by the
	// same name where it was: every name agrees, and the lock does not.
	release()
	if runs, err := RunsStateDir(o); runs || !errors.Is(err, ErrDaemonElsewhere) {
		t.Fatalf("with nothing holding the directory: %t, %v, want ErrDaemonElsewhere", runs, err)
	}
	// Asking took nothing: the directory is still free to take.
	if err := state.Exclusive(dir, func(*state.Store) error { return nil }); err != nil {
		t.Errorf("the directory after it was asked about: %v", err)
	}
}
