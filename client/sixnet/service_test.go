package sixnet

import (
	"context"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/supervise"
	"github.com/sho/6net/client/internal/supervise/systemdtest"
)

// loaded is the service on a machine whose systemd has loaded the units
// under root as they are written, which is what a unit a test wrote there
// would be to a systemd that had it.
func (s Service) loaded(root string) Service {
	s.show = systemdtest.AsWritten(root)
	s.property = func(string, string) (string, error) {
		return "", errors.New("the test's systemd prints every property, and was asked for one again")
	}
	return s
}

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

			if got, err := serviceOn(theirs).loaded(root).supervises(goos, root); got || err != nil {
				t.Fatalf("with no unit installed: %t, %v", got, err)
			}

			path := unitFor(t, goos, root, theirs)
			for dir, want := range map[string]bool{
				theirs:       true,
				theirs + "/": true,
				// The path is made plain where it is taken, as text.
				"/var/lib/../lib/6net & co":      true,
				"/var/lib//6net & co/.":          true,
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
				got, err := serviceOn(dir).loaded(root).supervises(goos, root)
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
			for _, dir := range []string{real, link, link + "/", filepath.Dir(real) + "/state/../state"} {
				if got, err := serviceOn(dir).loaded(aliased).supervises(goos, aliased); !got || err != nil {
					t.Errorf("a service installed on %q, asked about %q: %t, %v; want true", real, dir, got, err)
				}
			}
			// `..` after the link is struck from the path with the link, as
			// text: the directory beside the link, where there is none.
			if got, err := serviceOn(link+"/../state").loaded(aliased).supervises(goos, aliased); got || err != nil {
				t.Errorf("a service installed on %q, asked about %q: %t, %v; want false", real, link+"/../state", got, err)
			}
			if got, err := serviceOn(t.TempDir()).loaded(aliased).supervises(goos, aliased); got || err != nil {
				t.Errorf("a service installed on %q, asked about another directory that is there: %t, %v", real, got, err)
			}

			// There, and not to be read: a directory in the unit's place.
			if err := os.Remove(path); err != nil {
				t.Fatal(err)
			}
			if err := os.Mkdir(path, 0o755); err != nil {
				t.Fatal(err)
			}
			if got, err := serviceOn(theirs).loaded(root).supervises(goos, root); got || err == nil {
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
			if got, err := serviceOn(theirs).loaded(root).supervises(goos, root); got || err == nil || !strings.Contains(err.Error(), path) {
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
			uninstalled, err := releaseOf(t, t.TempDir(), &service, &out)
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
		_, err := releaseOf(t, link, &service, &out)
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
	if _, err := releaseOf(t, filepath.Join(parent, "state"), &service, nil); err != nil || service.uninstalled != 1 {
		t.Fatalf("Release by a path with a link earlier in it: %v, uninstalled %d", err, service.uninstalled)
	}

	// A directory that is not there is not a link, and is the withdrawal's to
	// speak of.
	service = fakeService{}
	if _, err := releaseOf(t, filepath.Join(t.TempDir(), "absent"), &service, nil); err != nil {
		t.Fatalf("Release of a directory that is not there: %v", err)
	}
}

// A state directory is its path made plain, as text, wherever the path is
// taken. /var/lib/x/../6net is /var/lib/6net whatever x is, and that is the
// directory the lock is taken on, the one the identity is kept in, and the
// one the service is asked about. The directory the system would find by
// following x, when x is a link, and going up from there is another, and
// nothing of this device's is in it.
func TestAStateDirectoryIsItsPathMadePlain(t *testing.T) {
	for _, goos := range []string{"linux", "darwin"} {
		base, err := filepath.EvalSymlinks(t.TempDir())
		if err != nil {
			t.Fatal(err)
		}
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
		given := link + "/../6net"

		// The client: its store is on the plain path, and so is its lock.
		p := DefaultProduct()
		p.StateDir = given
		for name, c := range map[string]Client{"by its product": {Product: p}, "by its own directory": {Dir: given}} {
			if got := c.store().Dir; got != beside {
				t.Fatalf("%s, %s: the client's store is on %s, want %s", goos, name, got, beside)
			}
			err := c.exclusive(func(store *state.Store) error {
				if store.Dir != beside {
					t.Errorf("%s, %s: held %s, want %s", goos, name, store.Dir, beside)
				}
				if err := state.Exclusive(beside, func(*state.Store) error { return nil }); !errors.Is(err, state.ErrBusy) {
					t.Errorf("%s, %s: the plain path is not the directory that is held: %v", goos, name, err)
				}
				if err := state.Exclusive(reached, func(*state.Store) error { return nil }); err != nil {
					t.Errorf("%s, %s: the directory the link leads above is held: %v", goos, name, err)
				}
				return nil
			})
			if err != nil {
				t.Fatalf("%s, %s: %v", goos, name, err)
			}
		}

		// The service: a unit for the plain path is this directory's, by
		// either way of writing it, and not the other directory's.
		root := t.TempDir()
		unitFor(t, goos, root, beside)
		for dir, want := range map[string]bool{given: true, beside: true, reached: false} {
			if got, err := serviceOn(dir).loaded(root).supervises(goos, root); got != want || err != nil {
				t.Errorf("%s: a service on %s, asked about %s: %t, %v; want %t", goos, beside, dir, got, err, want)
			}
		}
		// Leaving by the path as given is leaving the service's directory.
		service := onDisk{Service: serviceOn(given).loaded(root), goos: goos, root: root}
		if uninstalled, err := releaseOf(t, given, &service, nil); err != nil || !uninstalled || service.uninstalled != 1 {
			t.Errorf("%s: Release by the path as given: %v, uninstalled %t (%d)", goos, err, uninstalled, service.uninstalled)
		}
		// Leaving the directory above where the link leads is not.
		var out strings.Builder
		service = onDisk{Service: serviceOn(reached).loaded(root), goos: goos, root: root}
		uninstalled, err := releaseOf(t, reached, &service, &out)
		if err != nil || uninstalled || service.uninstalled != 0 || !strings.Contains(out.String(), "another state directory") {
			t.Errorf("%s: Release of the directory the link leads above: %v, uninstalled %t (%d), said %q", goos, err, uninstalled, service.uninstalled, out.String())
		}

		// A unit cannot be written for a path that is not plain: install
		// makes it plain first (supervise.Options).
		unit := supervise.Unit{Product: p, BinaryPath: "/usr/local/bin/6net", StateDir: given, Label: p.Label, LogDir: "/var/log/6net", Interface: true}
		for name, render := range map[string]func(supervise.Unit) (string, error){"systemd": supervise.RenderSystemd, "launchd": supervise.RenderLaunchd} {
			if text, err := render(unit); err == nil || !strings.Contains(err.Error(), "plain path") {
				t.Errorf("%s rendered a unit for %s: %v\n%s", name, given, err, text)
			}
		}
	}
}

// A slash after a link has the system follow it, so a state directory named
// that way would get past the refusal of a link. The path is made plain
// first, and what is left is the link, which is refused.
func TestALinkedDirectoryWithASlashAfterItIsStillRefused(t *testing.T) {
	real := filepath.Join(t.TempDir(), "state")
	if err := os.Mkdir(real, 0o700); err != nil {
		t.Fatal(err)
	}
	link := filepath.Join(t.TempDir(), "link")
	if err := os.Symlink(real, link); err != nil {
		t.Fatal(err)
	}
	for _, dir := range []string{link + "/", link + "//", link + "/."} {
		service := fakeService{installed: true, supervises: true}
		uninstalled, err := releaseOf(t, dir, &service, nil)
		if !errors.Is(err, state.ErrLinkedDir) || uninstalled || service.uninstalled != 0 {
			t.Errorf("Release of %s: %v, uninstalled %t (%d)", dir, err, uninstalled, service.uninstalled)
		}
		p := DefaultProduct()
		p.StateDir = dir
		ran := false
		if err := (Client{Product: p}).exclusive(func(*state.Store) error { ran = true; return nil }); !errors.Is(err, state.ErrLinkedDir) || ran {
			t.Errorf("the client took %s: %v, ran %t", dir, err, ran)
		}
	}
	if entries, err := os.ReadDir(real); err != nil || len(entries) != 0 {
		t.Fatalf("the directory behind the link holds %d file(s), %v", len(entries), err)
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
func (s *onDisk) CheckTakeable(ctx context.Context) error {
	return s.checkTakeable(ctx, s.goos, s.root)
}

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
			uninstalled, err := releaseOf(t, dir, &service, &out)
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

// ranCommands is a supervisor that does what it is told. launchd has let go of
// a label once it was told to boot it out.
type ranCommands struct{ ran [][]string }

func (r *ranCommands) Run(_ context.Context, name string, args ...string) error {
	r.ran = append(r.ran, append([]string{name}, args...))
	if name == "launchctl" && args[0] == "print" {
		for _, argv := range r.ran {
			if argv[0] == "launchctl" && argv[1] == "bootout" {
				return errors.New("Could not find service in domain for port")
			}
		}
	}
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
		err := serviceOn(mine).loaded(root).uninstall(t.Context(), goos, root, 0, runner)
		if err == nil || !strings.Contains(err.Error(), "different state directory") {
			t.Errorf("%s: uninstall for another directory than the service's = %v", goos, err)
		}
		if after, readErr := os.ReadFile(path); readErr != nil || string(after) != string(before) || len(runner.ran) != 0 {
			t.Errorf("%s: refused, and the unit is %v or commands were run: %v", goos, readErr, runner.ran)
		}

		// A unit that does not read back is not known to be this directory's.
		if err := os.WriteFile(path, []byte("[Service]\nExecStart=/usr/bin/6net serve --state-dir '"+mine+"'\n"), 0o644); err != nil {
			t.Fatal(err)
		}
		err = serviceOn(mine).loaded(root).uninstall(t.Context(), goos, root, 0, runner)
		if err == nil || !strings.Contains(err.Error(), path) || len(runner.ran) != 0 {
			t.Errorf("%s: uninstall with a unit this program did not write = %v, ran %v", goos, err, runner.ran)
		}
		if _, statErr := os.Stat(path); statErr != nil {
			t.Errorf("%s: refused, and the unit is gone: %v", goos, statErr)
		}

		// Not root: nothing is looked at.
		if err := serviceOn(theirs).loaded(root).uninstall(t.Context(), goos, root, 501, runner); err == nil || !strings.Contains(err.Error(), "requires root") || len(runner.ran) != 0 {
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
		if err := serviceOn(alias).loaded(root).uninstall(t.Context(), goos, root, 0, runner); err != nil {
			t.Errorf("%s: uninstall of the service's own directory = %v", goos, err)
		}
		if _, statErr := os.Stat(path); !errors.Is(statErr, os.ErrNotExist) || len(runner.ran) == 0 {
			t.Errorf("%s: uninstalled, and the unit is still there (%v) or nothing was run: %v", goos, statErr, runner.ran)
		}
	}
}

// The withdrawal refuses an identity it cannot send anywhere: a node.json
// that is not one, or that names no control origin, or one that is no
// address. Running leave again gets no further, so the service is not
// removed for such a directory: each is found before the service is looked
// at, and says that nothing was removed, which is then so.
func TestReleaseRefusesAnIdentityTheWithdrawalCouldNotSend(t *testing.T) {
	for name, node := range map[string]string{
		"not JSON":                     "{ this is not json",
		"an empty file":                "",
		"no control origin":            `{"node_id":"n1","node_credential":"c"}`,
		"no node":                      `{"origin":"https://control.example","node_credential":"c"}`,
		"an origin that is no address": `{"node_id":"n1","node_credential":"c","origin":"not a url"}`,
	} {
		for _, service := range []fakeService{
			{installed: true, supervises: true},
			{installed: true},
			{installed: true, unreadable: errors.New("permission denied")},
			{},
		} {
			dir := t.TempDir()
			if err := os.WriteFile(filepath.Join(dir, "node.json"), []byte(node), 0o600); err != nil {
				t.Fatal(err)
			}
			var out strings.Builder
			uninstalled, err := releaseOf(t, dir, &service, &out)
			if err == nil || !strings.Contains(err.Error(), "Nothing was removed") {
				t.Errorf("%s, with %+v: Release = %v", name, service, err)
			}
			if uninstalled || service.uninstalled != 0 || out.Len() != 0 {
				t.Errorf("%s, with %+v: refused, and the service was touched: uninstalled %t (%d), said %q", name, service, uninstalled, service.uninstalled, out.String())
			}
			// It is what the withdrawal itself would have said.
			p := DefaultProduct()
			p.StateDir = dir
			if revoke := (Client{Product: p}).Revoke(t.Context()); revoke == nil || revoke.Error() != err.Error() {
				t.Errorf("%s: Release said %q, and the withdrawal says %q", name, err, revoke)
			}
		}
	}

	// An identity's other files with no node.json among them.
	dir := t.TempDir()
	if err := os.Mkdir(filepath.Join(dir, state.TSNetDir), 0o700); err != nil {
		t.Fatal(err)
	}
	service := fakeService{installed: true, supervises: true}
	if uninstalled, err := releaseOf(t, dir, &service, nil); err == nil || uninstalled || service.uninstalled != 0 {
		t.Errorf("a directory with a key and no node: %v, uninstalled %t (%d)", err, uninstalled, service.uninstalled)
	}

	// What the withdrawal takes: a whole identity, a first join that was
	// staged and never exchanged, and a directory with nothing in it.
	whole := t.TempDir()
	if err := (&state.Store{Dir: whole}).SaveNode(state.Node{NodeID: "n1", NodeCredential: "c", Origin: "https://control.example"}); err != nil {
		t.Fatal(err)
	}
	staged := t.TempDir()
	if err := (&state.Store{Dir: staged}).SaveEnrollment(state.Enrollment{Origin: "https://control.example", EnrollmentID: "e1", PreauthKey: "k"}); err != nil {
		t.Fatal(err)
	}
	// With the start of a key beside it, which is no identity to withdraw
	// while the enrollment is still there to say so.
	if err := os.Mkdir(filepath.Join(staged, state.TSNetDir), 0o700); err != nil {
		t.Fatal(err)
	}
	if !(&state.Store{Dir: staged}).Unexchanged() {
		t.Fatal("the staged enrollment does not read as one")
	}
	for name, dir := range map[string]string{"a whole identity": whole, "a staged first join": staged, "an empty directory": t.TempDir()} {
		service := fakeService{installed: true, supervises: true}
		if uninstalled, err := releaseOf(t, dir, &service, nil); err != nil || !uninstalled || service.uninstalled != 1 {
			t.Errorf("%s: %v, uninstalled %t (%d)", name, err, uninstalled, service.uninstalled)
		}
	}
}

// halfDone is a service whose uninstall removes the unit and then fails.
type halfDone struct {
	installed bool
	fails     error
}

func (h *halfDone) Installed() bool           { return h.installed }
func (h *halfDone) Supervises() (bool, error) { return h.installed, nil }
func (h *halfDone) Uninstall(context.Context) error {
	h.installed = false
	return h.fails
}

// An uninstall that removed the unit and then failed has removed the unit.
// Release says so, and says what is left, whether what failed was the
// supervisor refusing to stop the daemon or something after the unit.
func TestReleaseSaysWhatAnUninstallThatFailedHadDone(t *testing.T) {
	refused := errors.New("systemctl disable --now 6net-connector: exit status 1")

	service := halfDone{installed: true, fails: &supervise.StopError{Failures: []error{refused}}}
	uninstalled, err := releaseOf(t, t.TempDir(), &service, nil)
	var stop *supervise.StopError
	if !uninstalled || !errors.As(err, &stop) {
		t.Fatalf("the supervisor refused to stop the daemon, after the unit was removed: uninstalled %t, %v", uninstalled, err)
	}
	for _, want := range []string{"unit was removed", refused.Error(), "may still be running", "identity was kept", "run leave again"} {
		if !strings.Contains(err.Error(), want) {
			t.Errorf("it does not say %q: %v", want, err)
		}
	}
	for _, untrue := range []string{"Nothing was removed", "stopped and removed"} {
		if strings.Contains(err.Error(), untrue) {
			t.Errorf("it says %q: %v", untrue, err)
		}
	}

	// Another service's unit was at the service's name. Nothing is withdrawn, also where
	// the uninstall did not finish there.
	for _, fails := range []error{&supervise.OtherUnitError{Unit: "another.service"}, &supervise.OtherUnitError{Unit: "another.service", Unconfirmed: true},
		&supervise.OtherUnitFailure{Unit: "another.service", Err: refused}} {
		service = halfDone{installed: true, fails: fails}
		uninstalled, err = releaseOf(t, t.TempDir(), &service, nil)
		if !uninstalled || !errors.Is(err, fails) {
			t.Fatalf("another unit was at the service's name: uninstalled %t, %v", uninstalled, err)
		}
		for _, want := range []string{"another.service", "left as it was", "Nothing was withdrawn", "identity was kept, with its key", "still on 6net", "See that no daemon runs on the state directory"} {
			if !strings.Contains(err.Error(), want) {
				t.Errorf("it does not say %q: %v", want, err)
			}
		}
		if strings.Contains(err.Error(), "stopped and removed") {
			t.Errorf("it says that the service was stopped: %v", err)
		}
		// What comes next is for the program that asked.
		for _, command := range []string{" again", "run leave"} {
			if strings.Contains(err.Error(), command) {
				t.Errorf("it says %q: %v", command, err)
			}
		}
	}

	failed := errors.New("restoring the resolver: permission denied")
	service = halfDone{installed: true, fails: failed}
	uninstalled, err = releaseOf(t, t.TempDir(), &service, nil)
	if !uninstalled || !errors.Is(err, failed) {
		t.Fatalf("something failed after the unit was removed: uninstalled %t, %v", uninstalled, err)
	}
	for _, want := range []string{failed.Error(), "service had been stopped and removed", "identity was kept", "Run leave again to finish"} {
		if !strings.Contains(err.Error(), want) {
			t.Errorf("it does not say %q: %v", want, err)
		}
	}

	// One that failed before it removed anything has removed nothing.
	kept := fakeService{installed: true, supervises: true, uninstall: errors.New("uninstall requires root")}
	if uninstalled, err := releaseOf(t, t.TempDir(), &kept, nil); uninstalled || err == nil || err.Error() != "uninstall requires root" {
		t.Fatalf("an uninstall that was refused: uninstalled %t, %v", uninstalled, err)
	}
}

// The real uninstall, through to Release: the supervisor refuses to stop
// the daemon, the unit is removed all the same, and that is what is said.
func TestReleaseOfAServiceTheSupervisorWouldNotStop(t *testing.T) {
	for _, goos := range []string{"linux", "darwin"} {
		dir := t.TempDir()
		root := t.TempDir()
		path := unitFor(t, goos, root, dir)
		// Without an interface, so that nothing of the machine's is cleaned up.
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
		service := &refusesToStop{onDisk: onDisk{Service: serviceOn(dir).loaded(root), goos: goos, root: root}}
		uninstalled, err := releaseOf(t, dir, service, nil)
		var stop *supervise.StopError
		if !uninstalled || !errors.As(err, &stop) || !strings.Contains(err.Error(), "may still be running") {
			t.Errorf("%s: uninstalled %t, %v", goos, uninstalled, err)
		}
		if _, statErr := os.Stat(path); !errors.Is(statErr, os.ErrNotExist) {
			t.Errorf("%s: the unit is still there: %v", goos, statErr)
		}
	}
}

// refusesToStop is a service on disk whose supervisor fails every command.
type refusesToStop struct{ onDisk }

func (s *refusesToStop) Uninstall(ctx context.Context) error {
	var out strings.Builder
	s.Output = &out
	return s.uninstall(ctx, s.goos, s.root, 0, failingRunner{})
}

type failingRunner struct{}

func (failingRunner) Run(_ context.Context, name string, args ...string) error {
	return errors.New(name + " " + strings.Join(args, " ") + ": exit status 1")
}

// Uninstall stops a unit by its name, and systemd runs a unit by that name
// from wherever it finds one. So with none where `install` puts it, one
// anywhere else is a refusal, and nothing is run: it is not a unit this
// program wrote, and the directory it runs cannot be tied to the one given.
func TestUninstallStopsNoUnitItDidNotInstall(t *testing.T) {
	const text = "[Service]\nExecStart=/usr/local/bin/6net serve --state-dir /b --interface\n"
	put := func(t *testing.T, path string) {
		t.Helper()
		if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte(text), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	for _, where := range []string{"run/systemd/system", "usr/lib/systemd/system", "run/systemd/transient", "etc/systemd/system.control"} {
		root := t.TempDir()
		path := filepath.Join(root, where, "6net-connector.service")
		put(t, path)
		runner := &ranCommands{}
		err := serviceOn("/b").loaded(root).uninstall(t.Context(), "linux", root, 0, runner)
		if err == nil || !strings.Contains(err.Error(), path) || len(runner.ran) != 0 {
			t.Errorf("a unit in /%s: uninstall = %v, ran %v", where, err, runner.ran)
		}
		if _, statErr := os.Stat(path); statErr != nil {
			t.Errorf("a unit in /%s is gone: %v", where, statErr)
		}
		if got, err := serviceOn("/b").loaded(root).supervises("linux", root); got || err == nil || !strings.Contains(err.Error(), path) {
			t.Errorf("a unit in /%s: supervises = %t, %v", where, got, err)
		}
	}

	// No file anywhere, on a machine systemd started: what it has loaded
	// decides, as systemd 252 said it of a unit in /run.
	root := t.TempDir()
	if err := os.MkdirAll(filepath.Join(root, "run/systemd/system"), 0o755); err != nil {
		t.Fatal(err)
	}
	recorded, err := os.ReadFile("../internal/supervise/testdata/systemd252/unit-only-in-run.show")
	if err != nil {
		t.Fatal(err)
	}
	service := serviceOn("/b")
	service.show = func(string, []string) (string, error) { return string(recorded), nil }
	runner := &ranCommands{}
	if err := service.uninstall(t.Context(), "linux", root, 0, runner); err == nil || !strings.Contains(err.Error(), "/run/systemd/system/6net-connector.service") || len(runner.ran) != 0 {
		t.Errorf("a unit systemd has loaded from /run: uninstall = %v, ran %v", err, runner.ran)
	}
	// And one that cannot be asked is not taken for one with nothing loaded.
	service.show = func(string, []string) (string, error) { return "", errors.New("Failed to connect to bus") }
	if err := service.uninstall(t.Context(), "linux", root, 0, runner); err == nil || len(runner.ran) != 0 {
		t.Errorf("a systemd that cannot be asked: uninstall = %v, ran %v", err, runner.ran)
	}

	// Nothing installed and nothing loaded: uninstall goes on as it always
	// has, and says there is no unit.
	service = serviceOn("/b").loaded(root)
	var out strings.Builder
	service.Output = &out
	runner = &ranCommands{}
	if err := service.uninstall(t.Context(), "linux", root, 0, runner); err != nil || len(runner.ran) == 0 || !strings.Contains(out.String(), "no unit at") {
		t.Errorf("nothing installed: uninstall = %v, ran %v, said %q", err, runner.ran, out.String())
	}
}

// releaseOf is Release for a leave of dir that has just begun: the directory
// is opened as the command opens it, and a service that reads a unit is
// asked about what was opened.
func releaseOf(t *testing.T, dir string, service Supervisor, out io.Writer) (bool, error) {
	t.Helper()
	d := (Client{Dir: dir}).Depart()
	defer d.Close()
	if on, ok := service.(interface{ of(*Departure) }); ok {
		on.of(d)
	}
	return Release(t.Context(), d, service, out)
}

func (s *onDisk) of(d *Departure) { s.Service = s.Service.Of(d) }
