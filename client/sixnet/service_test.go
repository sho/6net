package sixnet

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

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
				theirs:                           true,
				theirs + "/":                     true,
				"/var/lib/../lib/6net & co":      true,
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
			for _, dir := range []string{real, link, link + "/"} {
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
			err := Release(t.Context(), &service, &out)
			if !errors.Is(err, tc.err) {
				t.Fatalf("Release = %v, want %v", err, tc.err)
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
