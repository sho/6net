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
)

// unitFor writes the unit an install makes for dir under root, as the
// renderers write it, and returns its path.
func unitFor(t *testing.T, goos, root, dir string) string {
	t.Helper()
	p := DefaultProduct()
	unit := supervise.Unit{Product: p, BinaryPath: "/usr/local/bin/6net", StateDir: dir, Label: p.Label, LogDir: "/var/log/6net", Interface: true}
	var text, path string
	var err error
	switch goos {
	case "linux":
		text, err = supervise.RenderSystemd(unit)
		path = filepath.Join(root, "etc/systemd/system/6net-connector.service")
	case "darwin":
		text, err = supervise.RenderLaunchd(unit)
		path = filepath.Join(root, "Library/LaunchDaemons", p.Label+".plist")
	}
	if err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(text), 0o644); err != nil {
		t.Fatal(err)
	}
	return path
}

func serviceOn(dir string) Service {
	p := DefaultProduct()
	p.StateDir = dir
	return Service{Product: p}
}

// The installed service is a state directory's only when its unit starts the
// daemon on that directory, on both supervisors.
func TestSupervisesOnlyTheDirectoryTheUnitNames(t *testing.T) {
	for _, goos := range []string{"linux", "darwin"} {
		t.Run(goos, func(t *testing.T) {
			root := t.TempDir()
			const theirs = "/var/lib/6net & co"

			if got, err := serviceOn(theirs).supervises(goos, root); got || err != nil {
				t.Fatalf("with no unit installed: %t, %v", got, err)
			}

			path := unitFor(t, goos, root, theirs)
			for dir, want := range map[string]bool{
				theirs:       true,
				theirs + "/": true,
				// `..` is the system's to read, and nothing is there to read.
				"/var/lib/../lib/6net & co":      false,
				"/var/lib/6net":                  false,
				"/var/lib/6net & co/second":      false,
				"/tmp/6net-stack.abc/dev/j2":     false,
				"/var/lib/6net & company":        false,
				"/private" + theirs:              false,
				strings.ToUpper(theirs):          false,
				"/var/lib/6net &amp; co":         false,
				`/var/lib/"6net & co"`:           false,
				"/var/lib/6net & co --interface": false,
			} {
				got, err := serviceOn(dir).supervises(goos, root)
				if err != nil || got != want {
					t.Errorf("a service installed on %q, asked about %q: %t, %v; want %t", theirs, dir, got, err, want)
				}
			}

			// The same directory by another path: a link to it.
			real := filepath.Join(t.TempDir(), "state")
			link := filepath.Join(t.TempDir(), "link")
			if err := os.Mkdir(real, 0o700); err != nil {
				t.Fatal(err)
			}
			if err := os.Symlink(real, link); err != nil {
				t.Fatal(err)
			}
			aliased := t.TempDir()
			unitFor(t, goos, aliased, real)
			for _, dir := range []string{real, link, link + "/", filepath.Dir(real) + "/state/../state", link + "/../state"} {
				if got, err := serviceOn(dir).supervises(goos, aliased); !got || err != nil {
					t.Errorf("a service installed on %q, asked about %q: %t, %v; want true", real, dir, got, err)
				}
			}
			if got, err := serviceOn(t.TempDir()).supervises(goos, aliased); got || err != nil {
				t.Errorf("a service installed on %q, asked about another directory that is there: %t, %v", real, got, err)
			}

			// There, and not to be read: a directory in the unit's place.
			if err := os.Remove(path); err != nil {
				t.Fatal(err)
			}
			if err := os.Mkdir(path, 0o755); err != nil {
				t.Fatal(err)
			}
			if got, err := serviceOn(theirs).supervises(goos, root); got || err == nil {
				t.Fatalf("with a unit that cannot be read: %t, %v", got, err)
			} else if !strings.Contains(err.Error(), "cannot be read") || !strings.Contains(err.Error(), path) {
				t.Fatalf("the error does not say why, or does not name the unit: %v", err)
			}

			// There, and not one of ours.
			if err := os.Remove(path); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(path, []byte("[Service]\nExecStart=/usr/bin/6net serve --state-dir '"+theirs+"'\n"), 0o644); err != nil {
				t.Fatal(err)
			}
			if got, err := serviceOn(theirs).supervises(goos, root); got || err == nil || !strings.Contains(err.Error(), path) {
				t.Fatalf("with a unit this program did not write: %t, %v", got, err)
			}
		})
	}
}

type fakeService struct {
	installed, supervises bool
	unreadable            error
	uninstall             error
	uninstalled           int
}

func (f *fakeService) Installed() bool { return f.installed }
func (f *fakeService) Supervises() (bool, error) {
	return f.supervises, f.unreadable
}
func (f *fakeService) Uninstall(context.Context) error {
	f.uninstalled++
	return f.uninstall
}

func TestReleaseUninstallsOnlyTheServiceOfTheDirectoryInHand(t *testing.T) {
	failed := errors.New("systemctl said no")
	unreadable := errors.New("permission denied")
	for name, tc := range map[string]struct {
		service     fakeService
		uninstalled int
		said        string
		err         error
	}{
		"no service installed":                   {fakeService{}, 0, "", nil},
		"a service on this directory":            {fakeService{installed: true, supervises: true}, 1, "", nil},
		"a service on another directory":         {fakeService{installed: true}, 0, "another state directory", nil},
		"a unit that cannot be read":             {fakeService{installed: true, unreadable: unreadable}, 0, "", unreadable},
		"a service on this one, not uninstalled": {fakeService{installed: true, supervises: true, uninstall: failed}, 1, "", failed},
	} {
		t.Run(name, func(t *testing.T) {
			var out strings.Builder
			service := tc.service
			uninstalled, err := Release(t.Context(), t.TempDir(), &service, &out)
			if !errors.Is(err, tc.err) {
				t.Fatalf("Release = %v, want %v", err, tc.err)
			}
			// Said to have been uninstalled only when it was.
			if want := tc.uninstalled == 1 && tc.err == nil; uninstalled != want {
				t.Fatalf("Release says the service was uninstalled: %t, want %t", uninstalled, want)
			}
			if service.uninstalled != tc.uninstalled {
				t.Fatalf("uninstalled %d times, want %d", service.uninstalled, tc.uninstalled)
			}
			if (tc.said == "") != (out.Len() == 0) || !strings.Contains(out.String(), tc.said) {
				t.Fatalf("said %q, want it to hold %q", out.String(), tc.said)
			}
			if tc.err == unreadable && !strings.Contains(err.Error(), "Nothing was removed") {
				t.Fatalf("the refusal does not say that nothing was removed: %v", err)
			}
		})
	}
}

// The device is withdrawn by writing in its state directory, and nothing is
// written through one that is a symbolic link. So a service is not removed
// for such a directory either: the machine would be left with a device and no
// service to run it. A link earlier in the path is another matter, and the
// service's directory is still known by it.
func TestReleaseRefusesALinkedDirectoryBeforeTheServiceIsTouched(t *testing.T) {
	real := filepath.Join(t.TempDir(), "state")
	if err := os.Mkdir(real, 0o700); err != nil {
		t.Fatal(err)
	}
	link := filepath.Join(t.TempDir(), "link")
	if err := os.Symlink(real, link); err != nil {
		t.Fatal(err)
	}

	for _, service := range []fakeService{
		{installed: true, supervises: true},
		{installed: true},
		{installed: true, unreadable: errors.New("permission denied")},
		{},
	} {
		var out strings.Builder
		_, err := Release(t.Context(), link, &service, &out)
		if !errors.Is(err, state.ErrLinkedDir) || !strings.Contains(err.Error(), "Nothing was removed") {
			t.Fatalf("Release of a linked directory, with %+v: %v", service, err)
		}
		if service.uninstalled != 0 || out.Len() != 0 {
			t.Fatalf("a linked directory was refused, and the service was touched: uninstalled %d, said %q", service.uninstalled, out.String())
		}
	}

	// A link on the way to the directory, and the directory itself none.
	parent := filepath.Join(t.TempDir(), "parent")
	if err := os.Symlink(filepath.Dir(real), parent); err != nil {
		t.Fatal(err)
	}
	service := fakeService{installed: true, supervises: true}
	if _, err := Release(t.Context(), filepath.Join(parent, "state"), &service, nil); err != nil || service.uninstalled != 1 {
		t.Fatalf("Release by a path with a link earlier in it: %v, uninstalled %d", err, service.uninstalled)
	}

	// A directory that is not there is not a link, and is the withdrawal's to
	// speak of.
	service = fakeService{}
	if _, err := Release(t.Context(), filepath.Join(t.TempDir(), "absent"), &service, nil); err != nil {
		t.Fatalf("Release of a directory that is not there: %v", err)
	}
}

// `..` after a symbolic link is the directory above the one the link leads
// to. A unit on /var/lib/x/../6net, where x is a link to /data/sub, runs
// /data/6net, and leaving /var/lib/6net is not leaving the service's
// directory.
func TestTheServiceOfADirectoryReachedThroughALinkIsNotTheOneBesideTheLink(t *testing.T) {
	for _, goos := range []string{"linux", "darwin"} {
		base := t.TempDir()
		beside := filepath.Join(base, "var", "6net")
		reached := filepath.Join(base, "data", "6net")
		for _, dir := range []string{beside, reached, filepath.Join(base, "data", "sub")} {
			if err := os.MkdirAll(dir, 0o700); err != nil {
				t.Fatal(err)
			}
		}
		link := filepath.Join(base, "var", "x")
		if err := os.Symlink(filepath.Join(base, "data", "sub"), link); err != nil {
			t.Fatal(err)
		}
		root := t.TempDir()
		unitFor(t, goos, root, link+"/../6net")

		if got, err := serviceOn(beside).supervises(goos, root); got || err != nil {
			t.Errorf("%s: the directory beside the link is taken for the service's: %t, %v", goos, got, err)
		}
		if got, err := serviceOn(reached).supervises(goos, root); !got || err != nil {
			t.Errorf("%s: the directory the unit's path leads to is not taken for the service's: %t, %v", goos, got, err)
		}
		// Leaving the one beside the link leaves the service where it is.
		var out strings.Builder
		service := onDisk{Service: serviceOn(beside), goos: goos, root: root}
		uninstalled, err := Release(t.Context(), beside, &service, &out)
		if err != nil || uninstalled || service.uninstalled != 0 || !strings.Contains(out.String(), "another state directory") {
			t.Errorf("%s: Release of the directory beside the link: %v, uninstalled %t (%d), said %q", goos, err, uninstalled, service.uninstalled, out.String())
		}
		service = onDisk{Service: serviceOn(reached), goos: goos, root: root}
		if uninstalled, err := Release(t.Context(), reached, &service, nil); err != nil || !uninstalled || service.uninstalled != 1 {
			t.Errorf("%s: Release of the service's own directory: %v, uninstalled %t (%d)", goos, err, uninstalled, service.uninstalled)
		}
	}
}

// onDisk is a service whose unit is a file under root, read by the code that
// reads the machine's, and that counts an uninstall and does none.
type onDisk struct {
	Service
	goos, root  string
	uninstalled int
}

func (s *onDisk) Installed() bool {
	return supervise.UnitInstalled(s.goos, s.root, s.Product.Resolve().Label)
}
func (s *onDisk) Supervises() (bool, error)       { return s.supervises(s.goos, s.root) }
func (s *onDisk) Uninstall(context.Context) error { s.uninstalled++; return nil }

// Leave withdraws the device by taking its state directory, which is refused
// for one that others may write in or that is another account's, as it is
// for a link. Found after the service was removed, either would leave the
// machine with a device and no service to run it, so both are found first.
func TestReleaseRefusesADirectoryTheWithdrawalWouldRefuse(t *testing.T) {
	var other *state.OtherOwnerError
	for name, tc := range map[string]struct {
		mode    os.FileMode
		as      int
		refused func(error) bool
	}{
		"writable by its group": {0o775, os.Geteuid(), func(err error) bool { return errors.Is(err, state.ErrOpenDir) }},
		"writable by everybody": {0o707, os.Geteuid(), func(err error) bool { return errors.Is(err, state.ErrOpenDir) }},
		"another account's":     {0o700, os.Geteuid() + 1, func(err error) bool { return errors.As(err, &other) }},
	} {
		for _, service := range []fakeService{
			{installed: true, supervises: true},
			{installed: true},
			{installed: true, unreadable: errors.New("permission denied")},
			{},
		} {
			dir := filepath.Join(t.TempDir(), "state")
			if err := os.Mkdir(dir, 0o700); err != nil {
				t.Fatal(err)
			}
			if err := os.Chmod(dir, tc.mode); err != nil {
				t.Fatal(err)
			}
			back := state.As(tc.as)
			var out strings.Builder
			uninstalled, err := Release(t.Context(), dir, &service, &out)
			// What the withdrawal would have said, had it come to that.
			withdrawal := state.Exclusive(dir, func(*state.Store) error { return nil })
			back()

			if err == nil || !tc.refused(err) || !strings.Contains(err.Error(), "Nothing was removed") {
				t.Errorf("%s, with %+v: Release = %v", name, service, err)
			}
			if !tc.refused(withdrawal) {
				t.Errorf("%s: the withdrawal would not have refused it: %v", name, withdrawal)
			}
			if uninstalled || service.uninstalled != 0 || out.Len() != 0 {
				t.Errorf("%s, with %+v: refused, and the service was touched: uninstalled %t (%d), said %q", name, service, uninstalled, service.uninstalled, out.String())
			}
		}
	}
}

// A withdrawal that fails says that nothing was removed from the machine.
// After the service has been removed that is no longer so, and what is said
// is what is so: the service is gone, the identity is kept, and leave run
// again finishes.
func TestUnfinishedSaysWhatIsLeftAfterTheServiceWasRemoved(t *testing.T) {
	for _, was := range []string{
		"Couldn't confirm with the control service that this machine left the network. Nothing was removed from this machine. Check the connection and run leave again.",
		"the control service did not confirm that this machine left the network. Nothing was removed from this machine. Check the connection and run leave again.",
		"Couldn't read this machine's saved connection details. Nothing was removed. Check file permissions and run leave again.",
		"Too many devices are leaving at once, and the control service did not take this one. Nothing was removed from this machine. Run leave again in a minute",
		state.ErrBusy.Error(),
	} {
		cause := errors.New(was)
		err := Unfinished(cause)
		said := err.Error()
		if strings.Contains(said, "Nothing was removed") {
			t.Errorf("it still says that nothing was removed: %q", said)
		}
		for _, want := range []string{"service had been stopped and removed", "identity was kept", "still on 6net", "Run leave again to finish"} {
			if !strings.Contains(said, want) {
				t.Errorf("it does not say %q: %q", want, said)
			}
		}
		// Why the withdrawal failed is still said, less the one sentence.
		first, _, _ := strings.Cut(was, " Nothing was removed")
		if !strings.Contains(said, first) || !errors.Is(err, cause) {
			t.Errorf("it does not say why: %q", said)
		}
	}
}

type ranCommands struct{ ran [][]string }

func (r *ranCommands) Run(_ context.Context, name string, args ...string) error {
	r.ran = append(r.ran, append([]string{name}, args...))
	return nil
}

// Uninstall removes the service only for the state directory it runs. Asked
// with another, or with a unit it cannot read, it stops and removes nothing.
// (The units here have no interface, so that a check that was lost would
// remove a file under a directory of the test's and nothing of the
// machine's.)
func TestUninstallRefusesAServiceThatRunsAnotherDirectory(t *testing.T) {
	plain := func(t *testing.T, goos, root, dir string) string {
		t.Helper()
		path := unitFor(t, goos, root, dir)
		text, err := os.ReadFile(path)
		if err != nil {
			t.Fatal(err)
		}
		for _, arg := range []string{" --interface", "\t\t<string>--interface</string>\n"} {
			text = []byte(strings.ReplaceAll(string(text), arg, ""))
		}
		if err := os.WriteFile(path, text, 0o644); err != nil {
			t.Fatal(err)
		}
		if supervise.UnitIsInterface(goos, root, DefaultProduct().Label) {
			t.Fatal("the unit still has an interface")
		}
		return path
	}
	for _, goos := range []string{"linux", "darwin"} {
		mine := filepath.Join(t.TempDir(), "mine")
		theirs := filepath.Join(t.TempDir(), "theirs")
		for _, dir := range []string{mine, theirs} {
			if err := os.Mkdir(dir, 0o700); err != nil {
				t.Fatal(err)
			}
		}

		// The service runs another directory than the one named.
		root := t.TempDir()
		path := plain(t, goos, root, theirs)
		before, _ := os.ReadFile(path)
		runner := &ranCommands{}
		err := serviceOn(mine).uninstall(t.Context(), goos, root, 0, runner)
		if err == nil || !strings.Contains(err.Error(), "different state directory") {
			t.Errorf("%s: uninstall for another directory than the service's = %v", goos, err)
		}
		if after, readErr := os.ReadFile(path); readErr != nil || string(after) != string(before) || len(runner.ran) != 0 {
			t.Errorf("%s: refused, and the unit is %v or commands were run: %v", goos, readErr, runner.ran)
		}

		// A path that is the service's directory once `x/..` is struck from
		// it, and leads somewhere else: x is a link.
		elsewhere := filepath.Join(t.TempDir(), "sub")
		if err := os.Mkdir(elsewhere, 0o700); err != nil {
			t.Fatal(err)
		}
		link := filepath.Join(filepath.Dir(theirs), "x")
		if err := os.Symlink(elsewhere, link); err != nil {
			t.Fatal(err)
		}
		err = serviceOn(link+"/../theirs").uninstall(t.Context(), goos, root, 0, runner)
		if err == nil || !strings.Contains(err.Error(), "different state directory") || len(runner.ran) != 0 {
			t.Errorf("%s: uninstall by a path with `..` after a link = %v, ran %v", goos, err, runner.ran)
		}

		// A unit that does not read back is not known to be this directory's.
		if err := os.WriteFile(path, []byte("[Service]\nExecStart=/usr/bin/6net serve --state-dir '"+mine+"'\n"), 0o644); err != nil {
			t.Fatal(err)
		}
		err = serviceOn(mine).uninstall(t.Context(), goos, root, 0, runner)
		if err == nil || !strings.Contains(err.Error(), path) || len(runner.ran) != 0 {
			t.Errorf("%s: uninstall with a unit this program did not write = %v, ran %v", goos, err, runner.ran)
		}
		if _, statErr := os.Stat(path); statErr != nil {
			t.Errorf("%s: refused, and the unit is gone: %v", goos, statErr)
		}

		// Not root: nothing is looked at.
		if err := serviceOn(theirs).uninstall(t.Context(), goos, root, 501, runner); err == nil || !strings.Contains(err.Error(), "requires root") || len(runner.ran) != 0 {
			t.Errorf("%s: uninstall without root = %v, ran %v", goos, err, runner.ran)
		}

		// The directory the service runs, by a link to it: stopped and removed.
		root = t.TempDir()
		path = plain(t, goos, root, theirs)
		alias := filepath.Join(t.TempDir(), "alias")
		if err := os.Symlink(theirs, alias); err != nil {
			t.Fatal(err)
		}
		runner = &ranCommands{}
		if err := serviceOn(alias).uninstall(t.Context(), goos, root, 0, runner); err != nil {
			t.Errorf("%s: uninstall of the service's own directory = %v", goos, err)
		}
		if _, statErr := os.Stat(path); !errors.Is(statErr, os.ErrNotExist) || len(runner.ran) == 0 {
			t.Errorf("%s: uninstalled, and the unit is still there (%v) or nothing was run: %v", goos, statErr, runner.ran)
		}
	}
}
