package sixnet

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/supervise"
	"github.com/sho/6net/client/internal/supervise/systemdtest"
)

// answering is the service on a machine whose systemd has loaded the units
// under root as they are written, and says of the service's daemon what the
// test tells it to.
func (s Service) answering(root, running string, started []string) Service {
	loaded := systemdtest.AsWritten(root)
	s.show = func(unit string, properties []string) (string, error) {
		if len(properties) == 2 && properties[0] == "ActiveState" {
			return running, nil
		}
		return loaded(unit, properties)
	}
	s.process = func(int) ([]string, error) {
		if started == nil {
			return nil, errors.New("no such process")
		}
		return started, nil
	}
	// The daemon finds a directory where this program does.
	s.seen = func(_ int, dir string) (os.FileInfo, error) { return os.Stat(dir) }
	return s
}

// A device with an identity that can be withdrawn, in a directory of its own.
func joined(t *testing.T) string {
	t.Helper()
	dir := filepath.Join(t.TempDir(), "state")
	if err := os.Mkdir(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := (&state.Store{Dir: dir}).SaveNode(state.Node{Origin: "https://control.example", NodeID: "device", NodeCredential: "secret", HeadURL: "https://head.example"}); err != nil {
		t.Fatal(err)
	}
	return dir
}

// What an uninstall leaves in systemd when it removed the unit of a service
// whose daemon had failed, and did not get as far as the reload: the name
// still loaded, from the file that is gone. The next leave, logout and
// uninstall ask the same question (supervises), and none is refused for it.
func TestTheNextCommandIsNotRefusedForTheServiceTheLastOneRemoved(t *testing.T) {
	leftover := func(t *testing.T, running string) (Service, string) {
		t.Helper()
		root, dir := t.TempDir(), joined(t)
		fragment := filepath.Join(root, "etc/systemd/system/6net-connector.service")
		if err := os.MkdirAll(filepath.Join(root, "run/systemd/system"), 0o755); err != nil {
			t.Fatal(err)
		}
		service := serviceOn(dir)
		service.show = func(unit string, properties []string) (string, error) {
			if len(properties) == 2 && properties[0] == "ActiveState" {
				return running, nil
			}
			return systemdtest.Answer{Unit: unit, LoadState: "loaded", FragmentPath: fragment, Commands: [][]string{{"/usr/local/bin/6net", "serve", "--state-dir", dir, "--interface"}}}.Show(properties), nil
		}
		return service, root
	}

	t.Run("failed, as a refused device's daemon leaves it", func(t *testing.T) {
		service, root := leftover(t, "MainPID=0\nActiveState=failed\n")
		// leave and logout: no service to remove, so the withdrawal goes on.
		if got, err := service.supervises("linux", root); got || err != nil {
			t.Fatalf("supervises = %t, %v", got, err)
		}
		// uninstall: goes on as it does where there is no unit, and has
		// systemd reread, which is what drops the leftover.
		runner := &ranCommands{}
		var out strings.Builder
		service.Output = &out
		if err := service.uninstall(t.Context(), "linux", root, 0, runner); err != nil {
			t.Fatalf("uninstall = %v", err)
		}
		ran := []string{}
		for _, argv := range runner.ran {
			ran = append(ran, strings.Join(argv, " "))
		}
		// Nothing is stopped by its name with no file to say what it runs.
		// systemd reads its units again, and is told to forget the failure.
		if strings.Join(ran, "; ") != "systemctl daemon-reload; systemctl reset-failed 6net-connector" {
			t.Errorf("uninstall ran %v", ran)
		}
		if !strings.Contains(out.String(), "no service is installed, so nothing was stopped") {
			t.Errorf("uninstall does not say there was no service:\n%s", out.String())
		}
	})

	t.Run("still running", func(t *testing.T) {
		service, root := leftover(t, "MainPID=812\nActiveState=active\n")
		got, err := service.supervises("linux", root)
		if got || err == nil || !strings.Contains(err.Error(), "`systemctl stop 6net-connector.service`") || strings.Contains(err.Error(), "does not put one") {
			t.Fatalf("supervises = %t, %v", got, err)
		}
		runner := &ranCommands{}
		if err := service.uninstall(t.Context(), "linux", root, 0, runner); err == nil || len(runner.ran) != 0 {
			t.Fatalf("uninstall = %v, ran %v", err, runner.ran)
		}
	})
}

// A unit that was written again for another directory and loaded, with the
// service never restarted: the daemon that is running is the old
// directory's. Nothing is stopped or removed for either directory.
func TestAServiceRunningAnOlderUnitsDaemonIsNotTouched(t *testing.T) {
	root := t.TempDir()
	now, before := joined(t), joined(t)
	path := unitFor(t, "linux", root, now)
	unit, _ := os.ReadFile(path)
	started := []string{"/usr/local/bin/6net", "serve", "--state-dir", before, "--interface"}
	for name, dir := range map[string]string{"the directory the unit names": now, "the directory the daemon runs on": before} {
		service := serviceOn(dir).answering(root, "MainPID=812\nActiveState=active\n", started)
		got, err := service.supervises("linux", root)
		if got || err == nil {
			t.Fatalf("%s: supervises = %t, %v", name, got, err)
		}
		for _, piece := range []string{path, now, before, "was not restarted", "`systemctl restart 6net-connector`"} {
			if !strings.Contains(err.Error(), piece) {
				t.Errorf("%s: the refusal has no %q:\n%v", name, piece, err)
			}
		}
		runner := &ranCommands{}
		if err := service.uninstall(t.Context(), "linux", root, 0, runner); err == nil || len(runner.ran) != 0 {
			t.Errorf("%s: uninstall = %v, ran %v", name, err, runner.ran)
		}
		uninstalled, err := Release(t.Context(), dir, &onDisk{Service: service, goos: "linux", root: root}, nil)
		if uninstalled || err == nil || !strings.HasSuffix(err.Error(), ". Nothing was removed") {
			t.Errorf("%s: Release = %t, %v", name, uninstalled, err)
		}
		if after, readErr := os.ReadFile(path); readErr != nil || string(after) != string(unit) {
			t.Errorf("%s: the unit was changed or removed: %v", name, readErr)
		}
	}

	// Restarted, the daemon is the unit's, and the service is that
	// directory's and no other's.
	asUnit := []string{"/usr/local/bin/6net", "serve", "--state-dir", now, "--interface"}
	if got, err := serviceOn(now).answering(root, "MainPID=900\nActiveState=active\n", asUnit).supervises("linux", root); !got || err != nil {
		t.Fatalf("after a restart: supervises = %t, %v", got, err)
	}
	if got, err := serviceOn(before).answering(root, "MainPID=900\nActiveState=active\n", asUnit).supervises("linux", root); got || err != nil {
		t.Fatalf("after a restart, the other directory: supervises = %t, %v", got, err)
	}
	// And stopped, likewise, with no process to read.
	if got, err := serviceOn(now).answering(root, "MainPID=0\nActiveState=inactive\n", nil).supervises("linux", root); !got || err != nil {
		t.Fatalf("stopped: supervises = %t, %v", got, err)
	}
}

// A unit file on a machine systemd did not start. leave and logout are
// refused, in words that are so and say what to do, not systemctl's own;
// `uninstall` removes the file, since removing it stops nothing, and only the
// file of the directory it was given.
func TestAUnitWithNoSystemdRunningIsSaidPlainlyAndRemovedByUninstall(t *testing.T) {
	root, dir := t.TempDir(), joined(t)
	path := unitFor(t, "linux", root, dir)
	service := serviceOn(dir)
	service.show = func(string, []string) (string, error) {
		t.Error("systemd was asked on a machine it did not start")
		return "", errors.New("System has not been booted with systemd as init system (PID 1). Can't operate.")
	}
	check := func(t *testing.T, what string, err error) {
		t.Helper()
		if err == nil {
			t.Fatalf("%s was not refused", what)
		}
		for _, piece := range []string{"systemd is not running here", path, "Nothing was changed", "`6net uninstall --state-dir " + dir + "`, as root, removes it"} {
			if !strings.Contains(err.Error(), piece) {
				t.Errorf("%s: the refusal has no %q:\n%v", what, piece, err)
			}
		}
		if strings.Contains(err.Error(), "booted with systemd") {
			t.Errorf("%s: %v", what, err)
		}
	}
	_, err := service.supervises("linux", root)
	check(t, "supervises", err)
	uninstalled, err := Release(t.Context(), dir, &onDisk{Service: service, goos: "linux", root: root}, nil)
	check(t, "Release", err)
	if uninstalled {
		t.Error("Release says it removed a service")
	}
	if _, err := os.Stat(path); err != nil {
		t.Errorf("the unit is gone: %v", err)
	}

	// The unit of another directory is not this one's to remove.
	other := serviceOn(joined(t))
	other.show = service.show
	runner := &ranCommands{}
	if err := other.uninstall(t.Context(), "linux", root, 0, runner); err == nil || !strings.Contains(err.Error(), "different state directory") || len(runner.ran) != 0 {
		t.Errorf("uninstall for another directory = %v, ran %v", err, runner.ran)
	}
	if _, err := os.Stat(path); err != nil {
		t.Errorf("the unit is gone: %v", err)
	}
	// Nor one that does not read back.
	if err := os.WriteFile(path, []byte("[Service]\nExecStart=/bin/true\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := service.uninstall(t.Context(), "linux", root, 0, runner); err == nil || len(runner.ran) != 0 {
		t.Errorf("uninstall of a unit that does not read back = %v, ran %v", err, runner.ran)
	}
	if _, err := os.Stat(path); err != nil {
		t.Errorf("the unit is gone: %v", err)
	}
	unitFor(t, "linux", root, dir)

	// Its own: the file goes, with no command run, since there is nobody to
	// run one for, and it says why nothing was stopped.
	var out strings.Builder
	service.Output = &out
	cleaned := 0
	service.cleanup = func() error { cleaned++; return nil }
	if err := service.uninstall(t.Context(), "linux", root, 0, runner); err != nil {
		t.Fatalf("uninstall = %v", err)
	}
	if len(runner.ran) != 0 || cleaned != 1 {
		t.Errorf("uninstall ran %v, and put the resolver back %d times", runner.ran, cleaned)
	}
	if _, err := os.Stat(path); !os.IsNotExist(err) {
		t.Errorf("the unit is still there: %v", err)
	}
	if !strings.Contains(out.String(), "systemd is not running here, so there was no service to stop") {
		t.Errorf("uninstall does not say why nothing was stopped:\n%s", out.String())
	}
	if !(&state.Store{Dir: dir}).HoldsMachine() {
		t.Error("the identity is gone")
	}

	// With the file gone the commands go on: there is no service, and
	// nothing to ask.
	if got, err := service.supervises("linux", root); got || err != nil {
		t.Fatalf("with the unit removed: supervises = %t, %v", got, err)
	}
	if err := service.uninstall(t.Context(), "linux", root, 0, runner); err != nil || len(runner.ran) != 0 {
		t.Fatalf("a second uninstall = %v, ran %v", err, runner.ran)
	}
}

// printing is a runner for launchd: `launchctl print` answers as launchd
// does for a label it has loaded, or has not.
type printing struct {
	ranCommands
	loaded bool
}

func (p *printing) Run(ctx context.Context, name string, args ...string) error {
	_ = p.ranCommands.Run(ctx, name, args...)
	if name == "launchctl" && len(args) > 0 && args[0] == "print" && !p.loaded {
		return errors.New("Could not find service in domain for port")
	}
	return nil
}

// On macOS the plist is all that says which directory the job of this label
// runs. With no plist, `uninstall` boots nothing out, whatever directory it
// is given.
func TestUninstallOnMacOSWithNoPlistBootsNothingOut(t *testing.T) {
	bootedOut := func(r *printing) bool {
		for _, argv := range r.ran {
			if len(argv) > 1 && argv[1] == "bootout" {
				return true
			}
		}
		return false
	}
	for _, loaded := range []bool{false, true} {
		root := t.TempDir()
		runner := &printing{loaded: loaded}
		var out strings.Builder
		service := serviceOn(filepath.Join(t.TempDir(), "any"))
		service.Output = &out
		err := service.uninstall(t.Context(), "darwin", root, 0, runner)
		if bootedOut(runner) {
			t.Fatalf("loaded %t: booted out with no plist: %v", loaded, runner.ran)
		}
		if !strings.Contains(out.String(), "no unit at") {
			t.Errorf("loaded %t: not told there is no plist: %q", loaded, out.String())
		}
		switch {
		case !loaded && err != nil:
			t.Errorf("no plist and no job: uninstall = %v", err)
		case loaded && (err == nil || !strings.Contains(err.Error(), "`sudo launchctl bootout system/"+supervise.DefaultLabel+"`") || !strings.Contains(err.Error(), "was not stopped")):
			t.Errorf("no plist and a job loaded: uninstall = %v", err)
		}
	}
}
