package sixnet

import (
	"bytes"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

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
	svc.freeWait = 100 * time.Millisecond
	return svc
}

// A leave and a logout ask the service for one thing more than names: the
// lock a daemon holds on its directory. A service that is running, on the
// directory in hand by every name, while nothing holds that directory, is
// running on another, and is neither that directory's service nor stopped
// for it.
func TestAServiceWhoseDaemonDoesNotHoldTheOpenDirectoryIsNotStoppedForIt(t *testing.T) {
	base, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	dir := filepath.Join(base, "6net")
	if err := os.Mkdir(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	root := t.TempDir()
	svc := runningOn(t, root, dir)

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
			// Nothing holds the directory, and the service has a daemon.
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
		for _, said := range []string{"process 77", "Nothing was stopped", "Nothing was removed"} {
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
