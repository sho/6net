package main

import (
	"bytes"
	"context"
	"errors"
	"os"
	"os/signal"
	"path/filepath"
	"slices"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/sixnet"
)

// asked counts the questions this package's tests put to the machine they
// run on about its installed service.
var asked struct{ installed, supervises, takeable, uninstall, owner, cleanup atomic.Int64 }

// realMachine, realInstall and realHost are what TestMain put a machine of
// nobody's in the place of. They are for a test on a machine that is thrown away,
// one that ends before the machine is asked anything, and one that has the unit in
// a directory of its own.
var (
	realMachine = thisMachine
	realInstall = installService
	realHost    = host
)

// daemonHolds is a file beside a state directory that has this program, as its daemon,
// take the directory.
const daemonHolds = "the-daemon-holds-it"

// TestMain runs this package's tests on a machine that has no service
// installed, whatever the machine they run on has.
//
// A command that is handed no service to ask (accountDeps with nothing in
// it, which most tests here pass, and defaultAccountDeps) asks the machine: on Linux it reads
// /etc/systemd/system/6net-connector.service, on macOS the property list in
// /Library/LaunchDaemons. On a machine with a 6net service installed, a
// first `join` in a test was then refused with "6net already installed",
// and a `logout` or `leave` went on to ask what that service runs. Nothing
// in a test is about the machine's own service, and no test may uninstall
// it: a test that needs a service hands the command one (machine).
//
// It sets the umask for the same reason: a temporary directory is made by the
// umask of whoever runs the tests, and a state directory its group may write
// in is refused (state.ErrOpenDir).
func TestMain(m *testing.M) {
	syscall.Umask(0o022)
	// This program as a daemon that systemd starts, for the tests that
	// install a service on a machine that is nobody's: `<path> serve
	// --state-dir <dir>`, as the unit says. It takes no lock, as a daemon
	// by the ways a program runs a device took none at client/v0.3.3, unless
	// there is a file daemonHolds beside the directory, and waits to be
	// stopped. As `cleanup` it has nothing to clean.
	if len(os.Args) > 1 && (os.Args[1] == "serve" || os.Args[1] == "cleanup") {
		if os.Args[1] == "serve" {
			if at := slices.Index(os.Args, "--state-dir") + 1; at > 0 && at < len(os.Args) {
				if _, err := os.Stat(filepath.Join(filepath.Dir(os.Args[at]), daemonHolds)); err == nil {
					if _, err := state.Occupy(os.Args[at]); err != nil {
						panic(err)
					}
				}
			}
			stop := make(chan os.Signal, 1)
			signal.Notify(stop, syscall.SIGTERM)
			select {
			case <-stop:
			case <-time.After(10 * time.Minute):
			}
		}
		return
	}
	thisMachine.installed = func(sixnet.Service) bool {
		asked.installed.Add(1)
		return false
	}
	thisMachine.supervises = func(sixnet.Service) (bool, error) {
		asked.supervises.Add(1)
		return false, nil
	}
	thisMachine.takeable = func(context.Context, sixnet.Service) error {
		asked.takeable.Add(1)
		return errors.New("a test reached the machine's own lock table")
	}
	thisMachine.uninstall = func(context.Context, sixnet.Service) error {
		asked.uninstall.Add(1)
		return errors.New("a test reached the machine's own service to uninstall it")
	}
	thisMachine.owner = func(sixnet.Service) error {
		asked.owner.Add(1)
		return nil
	}
	thisMachine.cleanup = func(sixnet.Service) error {
		asked.cleanup.Add(1)
		return errors.New("a test reached the machine's own resolver to put it back")
	}
	installService = func(context.Context, sixnet.Service, string) error {
		return errors.New("a test reached the machine itself to install on it")
	}
	host = updateHost{self: func() (string, error) { return "", errors.New("a test reached the machine itself to update it") }}
	os.Exit(m.Run())
}

// A command as a person runs it asks the machine in one place, thisMachine, and
// so in a test it asks the one TestMain put there.
func TestACommandAsksTheMachineInOnePlace(t *testing.T) {
	was := runClient
	t.Cleanup(func() { runClient = was })
	runClient = func(context.Context, sixnet.Client) error { return nil }
	putBackTheEnvironment(t) // A start in interface mode settles it.

	owner, cleanup := asked.owner.Load(), asked.cleanup.Load()
	var out bytes.Buffer
	if code := run(t.Context(), []string{"serve", "--state-dir", filepath.Join(t.TempDir(), "state")}, nil, &out, &out); code != 0 || asked.owner.Load() != owner+1 {
		t.Errorf("serve = exit %d, and it asked whose the host is %d times: %s", code, asked.owner.Load()-owner, &out)
	}
	if code := run(t.Context(), []string{"cleanup", "--interface", "--state-dir", t.TempDir()}, nil, &out, &out); code != 1 || asked.cleanup.Load() != cleanup+1 {
		t.Errorf("cleanup = exit %d, and it was asked to clean up %d times: %s", code, asked.cleanup.Load()-cleanup, &out)
	}
	if deps := defaultAccountDeps(&out); deps.ServiceInstalled != nil || deps.ServiceSupervises != nil || deps.ServiceTakeable != nil || deps.UninstallService != nil {
		t.Error("a person's command is handed a service, and does not ask thisMachine")
	}
}

// A first `join` is refused on a machine that has the service installed,
// and it asks the service it was handed. It used to ask the machine itself,
// past whatever a test had handed it, so the answer was the machine's.
func TestAFirstJoinAsksTheServiceItWasHanded(t *testing.T) {
	join := func(t *testing.T, deps accountDeps, more ...string) (int, string, string) {
		t.Helper()
		dir := filepath.Join(t.TempDir(), "6net")
		missing := filepath.Join(t.TempDir(), "no-such-enrollment.json")
		args := append([]string{"join", "--userspace", "--origin", "https://control.example", "--state-dir", dir}, more...)
		var out, stderr bytes.Buffer
		code := runWithDeps(t.Context(), append(args, missing), nil, &out, &stderr, func(sixnet.Service) error { return nil }, deps)
		if _, err := os.Lstat(dir); !errors.Is(err, os.ErrNotExist) {
			t.Errorf("the state directory was made: %v", err)
		}
		return code, stderr.String(), dir
	}
	const refusal = "6net already installed, use status or leave"
	const goesOn = "cannot open private enrollment file"

	t.Run("a service is installed", func(t *testing.T) {
		var product string
		code, stderr, dir := join(t, accountDeps{ServiceInstalled: func(svc sixnet.Service) bool {
			product = svc.Product.StateDir
			return true
		}})
		if code != 1 || !strings.Contains(stderr, refusal) || strings.Contains(stderr, goesOn) {
			t.Errorf("join = %d, want it refused: %s", code, stderr)
		}
		if product != dir {
			t.Errorf("the service was asked about %q, and the join is into %q", product, dir)
		}
	})
	t.Run("none is installed", func(t *testing.T) {
		code, stderr, _ := join(t, accountDeps{ServiceInstalled: func(sixnet.Service) bool { return false }})
		if code == 0 || strings.Contains(stderr, refusal) || !strings.Contains(stderr, goesOn) {
			t.Errorf("join = %d, want it stopped at the enrollment file it was given: %s", code, stderr)
		}
	})
	t.Run("staging asks nothing of the service", func(t *testing.T) {
		code, stderr, _ := join(t, accountDeps{ServiceInstalled: func(sixnet.Service) bool {
			t.Error("the service was looked at")
			return true
		}}, "--stage")
		if code == 0 || strings.Contains(stderr, refusal) || !strings.Contains(stderr, goesOn) {
			t.Errorf("join --stage = %d, want it stopped at the enrollment file it was given: %s", code, stderr)
		}
	})
	// Handed no service, a command asks the machine, and in these tests
	// that is the stand-in above and not what is installed here.
	t.Run("handed nothing, it asks the machine, which here has none", func(t *testing.T) {
		before := asked.installed.Load()
		code, stderr, _ := join(t, accountDeps{})
		if code == 0 || strings.Contains(stderr, refusal) || !strings.Contains(stderr, goesOn) {
			t.Errorf("join = %d, want it stopped at the enrollment file it was given: %s", code, stderr)
		}
		if got := asked.installed.Load() - before; got != 1 {
			t.Errorf("the machine was asked %d times whether a service is installed, want once", got)
		}
	})
}

// No test may reach the machine's own service: what stands in for it says
// there is none, and refuses to uninstall.
func TestTheMachineTheseTestsRunOnHasNoService(t *testing.T) {
	svc := sixnet.Service{Product: sixnet.DefaultProduct()}
	deps := accountDeps{}
	installed, supervises, uninstall := asked.installed.Load(), asked.supervises.Load(), asked.uninstall.Load()
	if deps.serviceInstalled(svc) {
		t.Error("a command handed no service was told one is installed")
	}
	if ours, err := deps.serviceSupervises(svc); ours || err != nil {
		t.Errorf("a command handed no service was told it runs its directory: %v, %v", ours, err)
	}
	if err := deps.uninstallService(t.Context(), svc); err == nil {
		t.Error("a command handed no service uninstalled the machine's")
	}
	// Each went to what stands in for the machine, and nowhere else.
	if got := asked.installed.Load() - installed; got != 1 {
		t.Errorf("whether a service is installed was asked of the stand-in %d times, want once", got)
	}
	if got := asked.supervises.Load() - supervises; got != 1 {
		t.Errorf("what the service runs was asked of the stand-in %d times, want once", got)
	}
	if got := asked.uninstall.Load() - uninstall; got != 1 {
		t.Errorf("the uninstall went to the stand-in %d times, want once", got)
	}
}
