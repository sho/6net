package sixnet

import (
	"bytes"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/supervise"
)

// runningOn is the machine's service with a unit for dir and a daemon that
// is running, started as the unit says, which finds by a name what
// everybody finds by it.
func runningOn(t *testing.T, root, dir string) Service {
	t.Helper()
	unitFor(t, "linux", root, dir)
	svc := serviceOn(dir).loaded(root)
	loaded := svc.show
	svc.show = func(unit string, properties []string) (string, error) {
		if len(properties) == 2 && properties[0] == "ActiveState" {
			return "MainPID=77\nActiveState=active\n", nil
		}
		return loaded(unit, properties)
	}
	svc.process = func(int) ([]string, error) {
		return []string{"/usr/local/bin/6net", "serve", "--state-dir", dir, "--interface"}, nil
	}
	svc.seen = func(_ int, dir string) (os.FileInfo, error) { return os.Stat(dir) }
	// The system's lock table names nobody as holding anything.
	svc.holds = func() []state.HeldDirectory { return nil }
	return svc
}

// holdingAnother has the system's lock table name the service's daemon as
// holding another state directory than any a test has in hand.
func (s Service) holdingAnother(t *testing.T) (Service, string) {
	t.Helper()
	other := filepath.Join(t.TempDir(), "moved", "6net")
	if err := os.MkdirAll(other, 0o700); err != nil {
		t.Fatal(err)
	}
	info, err := os.Stat(other)
	if err != nil {
		t.Fatal(err)
	}
	// By a process the daemon started, which the system says of it.
	s.holds = func() []state.HeldDirectory { return []state.HeldDirectory{{PID: 78, Path: other, Info: info}} }
	s.kin = func(pid int) (int, string, error) {
		if pid == 78 {
			return 77, "/user.slice", nil
		}
		return 0, "", errors.New("the test's system knows no such process")
	}
	return s, other
}

// A leave and a logout ask the service for one thing more than names: the
// lock a daemon holds on its directory. A service that is running, on the
// directory in hand by every name, while nothing holds that directory and
// the system's lock table names the service's daemon as holding another, is
// running on that other, and is neither the directory's service nor stopped
// for it.
func TestAServiceWhoseDaemonHoldsAnotherDirectoryIsNotStoppedForTheOpenOne(t *testing.T) {
	base, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	dir := filepath.Join(base, "6net")
	if err := os.Mkdir(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	root := t.TempDir()
	svc, other := runningOn(t, root, dir).holdingAnother(t)

	departure := (Client{Dir: dir}).Depart()
	defer departure.Close()
	held, err := state.Hold(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer held.Close()
	info, err := held.Info()
	if err != nil {
		t.Fatal(err)
	}

	for name, asked := range map[string]Service{
		"leave, of its departure":             svc.Of(departure),
		"logout, on the directory it opened":  svc.On(info).Probing(held.Free),
		"asked again of a departure after On": svc.On(info).Of(departure),
	} {
		t.Run(name, func(t *testing.T) {
			if free, probes, err := asked.Unheld(); !free || !probes || err != nil {
				t.Fatalf("Unheld = %t, %t, %v, want a lock to ask about, and free", free, probes, err)
			}
			// Nothing holds the directory, and the service's daemon holds
			// another.
			runs, err := asked.supervises("linux", root)
			if runs || !errors.Is(err, supervise.ErrDaemonElsewhere) {
				t.Fatalf("supervises = %t, %v, want supervise.ErrDaemonElsewhere", runs, err)
			}
			runner := &ranCommands{}
			if err := asked.uninstall(t.Context(), "linux", root, 0, runner); !errors.Is(err, supervise.ErrDaemonElsewhere) || len(runner.ran) != 0 {
				t.Errorf("uninstall = %v, running %v, want supervise.ErrDaemonElsewhere and nothing run", err, runner.ran)
			}
			if !supervise.UnitInstalled("linux", root, DefaultProduct().Label) {
				t.Error("the unit was removed")
			}

			// The daemon holds it.
			release, err := state.Occupy(dir)
			if err != nil {
				t.Fatal(err)
			}
			defer release()
			if free, _, err := asked.Unheld(); free || err != nil {
				t.Errorf("Unheld = %t, %v with the directory held", free, err)
			}
			if runs, err := asked.supervises("linux", root); err != nil || !runs {
				t.Errorf("with its daemon holding the directory: supervises = %t, %v", runs, err)
			}
		})
	}

	t.Run("a command that holds no directory asks nothing", func(t *testing.T) {
		for name, asked := range map[string]Service{"by name": svc, "on a directory, with no lock to ask": svc.On(info)} {
			if _, probes, _ := asked.Unheld(); probes {
				t.Errorf("%s: the service has a lock to ask about", name)
			}
			if runs, err := asked.supervises("linux", root); err != nil || !runs {
				t.Errorf("%s: supervises = %t, %v", name, runs, err)
			}
		}
	})

	t.Run("Release removes nothing and says so", func(t *testing.T) {
		service := &onDisk{Service: svc, goos: "linux", root: root}
		service.of(departure)
		var out bytes.Buffer
		uninstalled, err := Release(t.Context(), departure, service, &out)
		if uninstalled || service.uninstalled != 0 || !errors.Is(err, supervise.ErrDaemonElsewhere) {
			t.Fatalf("Release = %t, %v, with %d uninstall(s), want supervise.ErrDaemonElsewhere and nothing removed", uninstalled, err, service.uninstalled)
		}
		for _, said := range []string{"process 77", "as holding " + other, "Nothing was stopped", "Nothing was removed"} {
			if !strings.Contains(err.Error(), said) {
				t.Errorf("the refusal does not say %q: %v", said, err)
			}
		}
	})

	t.Run("a departure of a directory that was not there has no lock to ask about", func(t *testing.T) {
		absent := (Client{Dir: filepath.Join(base, "none")}).Depart()
		defer absent.Close()
		if _, probes, _ := svc.Of(absent).Unheld(); probes {
			t.Error("the service has a lock to ask about, and there is no directory")
		}
	})
}

// A daemon that takes no lock is a daemon all the same: `6net serve` holds
// its state directory, and a daemon by the other ways a program runs a
// device took no lock at client/v0.3.3. A leave or a logout of such a
// daemon's directory waited three seconds for a lock that is never taken
// and refused the service as running on another directory. With nothing
// that shows another directory, the service is the directory's, by its
// names, and is stopped and removed for it.
func TestAServiceWhoseDaemonHoldsNoLockIsTheOpenDirectorysService(t *testing.T) {
	base, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"leave, of its departure", "logout, on the directory it opened"} {
		t.Run(name, func(t *testing.T) {
			dir := filepath.Join(base, strings.ReplaceAll(name, " ", "-"), "6net")
			if err := os.MkdirAll(dir, 0o700); err != nil {
				t.Fatal(err)
			}
			root := t.TempDir()
			svc := runningOn(t, root, dir)
			// The unit has an interface, and removing it runs this program
			// as `cleanup --interface`: a program of the test's stands in,
			// so that the test's own is not run again as that.
			cleanup := filepath.Join(t.TempDir(), "6net")
			if err := os.WriteFile(cleanup, []byte("#!/bin/sh\nexit 0\n"), 0o755); err != nil {
				t.Fatal(err)
			}
			svc.Executable = func() (string, error) { return cleanup, nil }
			departure := (Client{Dir: dir}).Depart()
			defer departure.Close()
			held, err := state.Hold(dir)
			if err != nil {
				t.Fatal(err)
			}
			defer held.Close()
			info, err := held.Info()
			if err != nil {
				t.Fatal(err)
			}
			asked := svc.Of(departure)
			if strings.HasPrefix(name, "logout") {
				asked = svc.On(info).Probing(held.Free)
			}

			if free, probes, err := asked.Unheld(); !free || !probes || err != nil {
				t.Fatalf("Unheld = %t, %t, %v, want a lock to ask about, and free", free, probes, err)
			}
			runs, err := asked.supervises("linux", root)
			if err != nil || !runs {
				t.Fatalf("supervises = %t, %v, want the directory's service: its daemon holds no lock, and nothing shows it on another", runs, err)
			}
			runner := &ranCommands{}
			if err := asked.uninstall(t.Context(), "linux", root, 0, runner); err != nil {
				t.Fatalf("uninstall = %v, running %v", err, runner.ran)
			}
			if supervise.UnitInstalled("linux", root, DefaultProduct().Label) {
				t.Error("the unit was left")
			}
		})
	}
}
