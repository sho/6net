package sixnet

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/supervise"
)

// askable is a fakeService that can be asked whether another program has the directory.
type askable struct {
	fakeService
	answer error
	asked  int
}

func (a *askable) CheckTakeable(context.Context) error { a.asked++; return a.answer }

// Release asks a service that runs the directory whether another program has it, and
// leaves the service as it is where one is known to. It goes on where that is not known,
// and with a supervisor that cannot be asked.
func TestReleaseStopsNoServiceBesideAnotherProgram(t *testing.T) {
	busy := exitcodes.Wrap(exitcodes.Temporary, fmt.Errorf("process 777: %w", state.ErrBusy))
	runs := fakeService{installed: true, supervises: true}
	for name, c := range map[string]struct {
		service fakeService
		answer  error
		refused bool
		asked   int
	}{
		"another has it":                      {runs, busy, true, 1},
		"nobody has it":                       {runs, nil, false, 1},
		"it is not known":                     {runs, fmt.Errorf("asking: %w", supervise.ErrTakeableUnknown), false, 1},
		"the service is of another directory": {fakeService{installed: true}, busy, false, 0},
		"no service is installed":             {fakeService{}, busy, false, 0},
	} {
		t.Run(name, func(t *testing.T) {
			service := &askable{fakeService: c.service, answer: c.answer}
			uninstalled, err := releaseOf(t, t.TempDir(), service, nil)
			goes := c.service.supervises && !c.refused
			if service.asked != c.asked || uninstalled != goes || (service.uninstalled == 1) != goes || (err != nil) != c.refused {
				t.Fatalf("Release = %t, %v, with %d uninstalls, asked %d times", uninstalled, err, service.uninstalled, service.asked)
			}
			if code, _ := exitcodes.Of(err); c.refused && (!errors.Is(err, state.ErrBusy) || code != exitcodes.Temporary || !strings.Contains(err.Error(), "process 777") || !strings.Contains(err.Error(), "Nothing was withdrawn")) {
				t.Errorf("Release = %v (%d), want it busy and by whom", err, code)
			}
		})
	}
	t.Run("a supervisor that cannot be asked", func(t *testing.T) {
		if uninstalled, err := releaseOf(t, t.TempDir(), &runs, nil); err != nil || !uninstalled {
			t.Errorf("Release = %t, %v", uninstalled, err)
		}
	})
}

// A Service asks about the directory that was opened, of the service's own unit.
func TestAServiceIsAskedWhoHasTheOpenDirectory(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "6net")
	if err := os.Mkdir(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	info, err := os.Stat(dir)
	if err != nil {
		t.Fatal(err)
	}
	p := DefaultProduct()
	p.StateDir = dir
	holders, asked := []int{77}, ""
	s := Service{Product: p,
		show: func(unit string, _ []string) (string, error) {
			asked = unit
			return "ActiveState=active\nMainPID=77\n", nil
		},
		kin: func(pid int) (int, string, error) {
			if pid == 77 {
				return 1, "/system.slice/" + asked, nil
			}
			return 1, "/user.slice/session-1.scope", nil
		},
		holders: func(at string) []int {
			if at != dir {
				t.Errorf("asked who has %s, want %s", at, dir)
			}
			return holders
		}}.On(info)
	root := t.TempDir()
	if err := s.checkTakeable(t.Context(), "linux", root); err != nil || asked != "6net-connector.service" {
		t.Errorf("with the daemon on it, CheckTakeable = %v, of %q", err, asked)
	}
	holders = []int{78}
	if err := s.checkTakeable(t.Context(), "linux", root); !errors.Is(err, state.ErrBusy) {
		t.Errorf("with another on it, CheckTakeable = %v", err)
	}
	if err := os.Rename(dir, dir+"-was"); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := s.checkTakeable(t.Context(), "linux", root); !errors.Is(err, supervise.ErrTakeableUnknown) {
		t.Errorf("with another directory by its name, CheckTakeable = %v", err)
	}
}

// As a program asks it, of the machine it runs on: a directory that the program holds
// itself is busy where the system has a table of locks, and not known where it has none.
func TestAServiceAsksThisMachineWhoHasTheDirectory(t *testing.T) {
	p := DefaultProduct()
	p.StateDir = t.TempDir()
	release, err := state.Occupy(p.StateDir)
	if err != nil {
		t.Fatal(err)
	}
	defer release()
	want := state.ErrHeldHere
	if runtime.GOOS != "linux" {
		want = errors.ErrUnsupported
	}
	if err := (Service{Product: p}).CheckTakeable(t.Context()); !errors.Is(err, want) || errors.Is(err, state.ErrBusy) != (runtime.GOOS == "linux") {
		t.Errorf("CheckTakeable = %v, want %v", err, want)
	}
}
