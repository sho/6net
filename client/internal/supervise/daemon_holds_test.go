package supervise

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"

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
	// The system's lock table names nobody as holding anything.
	o.Holds = func() []state.HeldDirectory { return nil }
	return o, dir
}

func active() (string, error)   { return "MainPID=4242\nActiveState=active\n", nil }
func inactive() (string, error) { return "MainPID=0\nActiveState=inactive\n", nil }

// A daemon that holds the lock on a state directory holds it for as long as
// it runs. A service that is running, on the directory in hand by every
// name, while the system's lock table names a process of that service as
// holding another directory, has its daemon on that one: one that was
// renamed away, copied over or mounted over after it started. It is not the
// service of the directory in hand, and it is not stopped.
//
// A directory that is free under a daemon is not that. `6net serve` holds
// its directory; a daemon by the other ways a program runs a device took no
// lock at client/v0.3.3, and a `leave` or a `logout` of its directory
// waited three seconds and refused it as running on another. With nothing
// that shows another directory, the service is the directory's by its
// names, as it was before the lock was asked at all.
func TestARunningServiceWhoseDaemonHoldsAnotherDirectoryIsNotItsService(t *testing.T) {
	other := func(t *testing.T) (string, os.FileInfo) {
		t.Helper()
		dir := filepath.Join(t.TempDir(), "moved", "6net")
		if err := os.MkdirAll(dir, 0o700); err != nil {
			t.Fatal(err)
		}
		info, err := os.Stat(dir)
		if err != nil {
			t.Fatal(err)
		}
		return dir, info
	}
	theDaemon := struct {
		parent int
		group  string
	}{1, serviceGroup}

	t.Run("something holds the directory", func(t *testing.T) {
		o, _ := heldUnit(t, "linux", active)
		var asked atomic.Int32
		o.Free = func() (bool, error) { asked.Add(1); return false, nil }
		o.Holds = func() []state.HeldDirectory {
			t.Error("the table was asked what the service holds, and the directory in hand is held")
			return nil
		}
		if runs, err := RunsStateDir(o); err != nil || !runs {
			t.Fatalf("RunsStateDir = %t, %v, want the unit's directory", runs, err)
		}
		if asked.Load() != 1 {
			t.Errorf("the lock was asked about %d times, want once", asked.Load())
		}
	})

	t.Run("nothing holds the directory, and the daemon holds no lock", func(t *testing.T) {
		elsewhere, info := other(t)
		for name, tc := range map[string]struct {
			holds []state.HeldDirectory
			kin   processes
		}{
			"the table names nobody":                     {},
			"the table names another program's":          {holds: []state.HeldDirectory{{PID: 999, Path: elsewhere, Info: info}}, kin: processes{4242: theDaemon, 999: {1, loginGroup}}},
			"the table names a process it cannot read":   {holds: []state.HeldDirectory{{PID: 999, Path: elsewhere, Info: info}}, kin: processes{4242: theDaemon}},
			"the daemon's own group cannot be read":      {holds: []state.HeldDirectory{{PID: 999, Path: elsewhere, Info: info}}, kin: processes{999: {1, loginGroup}}},
			"the daemon holds the directory in hand too": {holds: []state.HeldDirectory{{PID: 4242, Path: elsewhere, Info: info}, {PID: 4242, Path: "in hand"}}},
		} {
			t.Run(name, func(t *testing.T) {
				var looks, asked atomic.Int32
				o, _ := heldUnit(t, "linux", func() (string, error) { looks.Add(1); return active() })
				o.Free = func() (bool, error) { asked.Add(1); return true, nil }
				holds := tc.holds
				for i := range holds {
					if holds[i].Info == nil {
						holds[i].Info = o.Held
					}
				}
				o.Holds = func() []state.HeldDirectory { return holds }
				o.Kin = tc.kin.kin
				// What systemd is asked with no lock to ask about at all.
				plain := o
				plain.Free = nil
				if runs, err := RunsStateDir(plain); err != nil || !runs {
					t.Fatalf("with no lock to ask about: %t, %v", runs, err)
				}
				before := looks.Load()
				runs, err := RunsStateDir(o)
				if err != nil || !runs {
					t.Fatalf("RunsStateDir = %t, %v, want the unit's directory: nothing shows its daemon on another", runs, err)
				}
				// Asked once, and nothing waited for.
				if asked.Load() != 1 {
					t.Errorf("the lock was asked about %d times, want once", asked.Load())
				}
				if got := looks.Load() - before; got != before {
					t.Errorf("systemd was asked for the service's process %d times, and %d times with no lock to ask about", got, before)
				}
			})
		}
	})

	t.Run("nothing holds the directory, and the daemon holds another", func(t *testing.T) {
		elsewhere, info := other(t)
		for name, tc := range map[string]struct {
			holder int
			kin    processes
		}{
			"the main process":                {holder: 4242},
			"a process the main one started":  {holder: 5000, kin: processes{4242: theDaemon, 5000: {4242, loginGroup}}},
			"one in the unit's control group": {holder: 6000, kin: processes{4242: theDaemon, 6000: {1, serviceGroup}}},
		} {
			t.Run(name, func(t *testing.T) {
				o, dir := heldUnit(t, "linux", active)
				var asked atomic.Int32
				o.Free = func() (bool, error) { asked.Add(1); return true, nil }
				o.Holds = func() []state.HeldDirectory {
					return []state.HeldDirectory{{PID: tc.holder, Path: elsewhere, Info: info}}
				}
				o.Kin = tc.kin.kin
				runs, err := RunsStateDir(o)
				if runs || !errors.Is(err, ErrDaemonElsewhere) {
					t.Fatalf("RunsStateDir = %t, %v, want ErrDaemonElsewhere", runs, err)
				}
				for _, said := range []string{"process 4242", dir, fmt.Sprintf("names process %d, which is that service's, as holding %s", tc.holder, elsewhere), "Nothing was stopped", "run this again"} {
					if !strings.Contains(err.Error(), said) {
						t.Errorf("the refusal does not say %q: %v", said, err)
					}
				}
				if asked.Load() != 1 {
					t.Errorf("the lock was asked about %d times, want once", asked.Load())
				}
			})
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

	t.Run("a command that holds no lock to ask about asks nothing", func(t *testing.T) {
		o, _ := heldUnit(t, "linux", active)
		o.Holds = func() []state.HeldDirectory {
			t.Error("the table was asked, and the command has no lock to ask about")
			return nil
		}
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
}

// The same with the lock itself and the system's own table: the directory a
// command holds open, with a daemon that holds it, one that holds nothing,
// and one that holds another directory. This process stands in for the
// service's daemon, so what the table says of it is what is read.
func TestTheLockOnTheHeldDirectoryIsWhatSaysTheDaemonIsOnIt(t *testing.T) {
	self := func() (string, error) { return fmt.Sprintf("MainPID=%d\nActiveState=active\n", os.Getpid()), nil }
	o, dir := heldUnit(t, "linux", self)
	o.Holds = nil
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
	// A daemon that holds nothing: the names are all there is.
	release()
	if runs, err := RunsStateDir(o); err != nil || !runs {
		t.Fatalf("with a daemon that holds nothing: %t, %v, want the unit's directory", runs, err)
	}
	// Asking took nothing: the directory is still free to take.
	if err := state.Exclusive(dir, func(*state.Store) error { return nil }); err != nil {
		t.Errorf("the directory after it was asked about: %v", err)
	}

	// The daemon, on a directory that was renamed away, with another by the
	// same name where it was: every name agrees, and the table does not.
	moved := filepath.Join(filepath.Dir(filepath.Dir(dir)), "moved")
	if err := os.Mkdir(moved, 0o700); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(moved) })
	release, err = state.Occupy(moved)
	if err != nil {
		t.Fatal(err)
	}
	defer release()
	named := false
	for _, holds := range state.HeldDirectories() {
		named = named || holds.PID == os.Getpid()
	}
	runs, err := RunsStateDir(o)
	if !named {
		// No table here, or one that does not name this process for the
		// directory: the names decide, as they do for a daemon that holds
		// nothing.
		if err != nil || !runs {
			t.Fatalf("where the lock table names nobody: %t, %v, want the unit's directory", runs, err)
		}
		t.Skip("the system's lock table does not name this process as holding a directory here")
	}
	if runs || !errors.Is(err, ErrDaemonElsewhere) {
		t.Fatalf("with the daemon holding another directory: %t, %v, want ErrDaemonElsewhere", runs, err)
	}
	if !strings.Contains(err.Error(), moved) {
		t.Errorf("the refusal does not name the directory the daemon holds, %s: %v", moved, err)
	}
}

// The directory in hand is the one the command holds open, and not whatever
// its name leads to by the time the lock table is read. Both ways round: a
// service whose daemon holds the directory that has the name now is not the
// held directory's, and one whose daemon came for the held directory is,
// whatever has its name.
func TestTheDirectoryInHandIsTheOneThatIsHeldAndNotTheOneByItsName(t *testing.T) {
	for name, tc := range map[string]struct {
		// onHeld has the daemon hold the directory that is held open, and
		// otherwise it holds the one put in its place.
		onHeld bool
	}{
		"the daemon holds the one that has its name now": {false},
		"the daemon holds the one that is held":          {true},
	} {
		t.Run(name, func(t *testing.T) {
			o, dir := heldUnit(t, "linux", active)
			moved := dir + "-moved"
			var inPlace os.FileInfo
			// The name comes to lead elsewhere once the names were compared.
			o.Free = func() (bool, error) {
				if err := os.Rename(dir, moved); err != nil {
					t.Fatal(err)
				}
				if err := os.Mkdir(dir, 0o700); err != nil {
					t.Fatal(err)
				}
				var err error
				if inPlace, err = os.Stat(dir); err != nil {
					t.Fatal(err)
				}
				return true, nil
			}
			o.Holds = func() []state.HeldDirectory {
				if tc.onHeld {
					return []state.HeldDirectory{{PID: 4242, Path: moved, Info: o.Held}}
				}
				return []state.HeldDirectory{{PID: 4242, Path: dir, Info: inPlace}}
			}
			_, err := RunsStateDir(o)
			if inPlace == nil {
				t.Fatalf("the lock was not asked about: %v", err)
			}
			if got := errors.Is(err, ErrDaemonElsewhere); got == tc.onHeld {
				t.Errorf("ErrDaemonElsewhere is %t, and the daemon holds the directory in hand is %t: %v", got, tc.onHeld, err)
			}
		})
	}
}
