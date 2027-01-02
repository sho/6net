package supervise

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

// saysRunning is a systemd that answers the second question (running) with
// the given state and process, and counts how often it was asked.
func saysRunning(active string, pid string, asked *int) func(string, []string) (string, error) {
	return func(unit string, properties []string) (string, error) {
		// What an install asks first, of a unit that is not masked. It is
		// not counted: asked is how often the service's state was asked.
		if strings.Join(properties, ",") == "LoadState,FragmentPath" {
			return "LoadState=loaded\nFragmentPath=/etc/systemd/system/" + unit + "\n", nil
		}
		// Nor is which drop-ins it has read: none.
		if strings.Join(properties, ",") == "DropInPaths" {
			return "DropInPaths=\n", nil
		}
		// Nor is what it has loaded of the unit, of which it says nothing.
		if slices.Equal(properties, loadedProperties) {
			return "LoadState=not-found\n", nil
		}
		*asked++
		if !slices.Equal(properties, runningProperties) {
			return "", errors.New("the test's systemd was asked something else: " + strings.Join(properties, ","))
		}
		return "ActiveState=" + active + "\nMainPID=" + pid + "\n", nil
	}
}

// A unit whose file was removed while its service ran is a service systemd
// still runs. An install over it would write the unit, enable a service
// that is running already, start nothing, and say the machine is
// supervised, with the old daemon running on. It is refused before anything
// is written.
func TestInstallRefusesAServiceThatRunsWithNoUnitFile(t *testing.T) {
	unitOn := func(opts Options) string {
		return filepath.Join(opts.Root, "etc", "systemd", "system", "6net-connector.service")
	}
	untouched := func(t *testing.T, opts Options, runner *fakeRunner) {
		t.Helper()
		for _, path := range []string{unitOn(opts), opts.LogDir, opts.StateDir} {
			if _, err := os.Lstat(path); !errors.Is(err, os.ErrNotExist) {
				t.Errorf("refused, and %s was made (%v)", path, err)
			}
		}
		if len(runner.calls) != 0 {
			t.Errorf("refused, and commands were run: %v", runner.argv())
		}
		// The enrollment the person staged is where it was.
		if got := loadEnrollment(t, opts.SourceStateDir); got != enrollment() {
			t.Errorf("refused, and the staged enrollment was taken: %+v", got)
		}
	}
	for _, running := range []struct{ active, pid string }{
		{"active", "4242"},
		{"activating", "0"},
		{"deactivating", "4242"},
		{"reloading", "4242"},
		// A process and a state that says there is none: not knowing.
		{"inactive", "4242"},
	} {
		t.Run(running.active+" "+running.pid, func(t *testing.T) {
			opts := options(t, "linux")
			seedEnrollment(t, opts.SourceStateDir)
			asked := 0
			opts.Show = saysRunning(running.active, running.pid, &asked)
			runner := &fakeRunner{}
			err := Install(context.Background(), opts, runner)
			if err == nil {
				t.Fatal("Install over a service that runs with no unit file = nil")
			}
			for _, want := range []string{"6net-connector.service", "it is " + running.active, unitOn(opts), "Nothing was written", "`systemctl stop 6net-connector.service`"} {
				if !strings.Contains(err.Error(), want) {
					t.Errorf("the refusal does not say %q:\n%v", want, err)
				}
			}
			if running.pid != "0" && !strings.Contains(err.Error(), "process "+running.pid) {
				t.Errorf("the refusal does not name the process:\n%v", err)
			}
			if asked != 1 {
				t.Errorf("systemd was asked %d times, want once", asked)
			}
			untouched(t, opts, runner)
		})
	}

	t.Run("systemd cannot be asked", func(t *testing.T) {
		opts := options(t, "linux")
		seedEnrollment(t, opts.SourceStateDir)
		opts.Show = func(string, []string) (string, error) { return "", errors.New("Failed to connect to bus") }
		runner := &fakeRunner{}
		err := Install(context.Background(), opts, runner)
		if err == nil || !strings.Contains(err.Error(), "could not be asked") || !strings.Contains(err.Error(), "Failed to connect to bus") || !strings.Contains(err.Error(), "Nothing was written") {
			t.Fatalf("Install with a systemd that cannot be asked = %v", err)
		}
		untouched(t, opts, runner)
	})

	// Nothing running: a first install, and one after a service that failed.
	for _, active := range []string{"inactive", "failed"} {
		t.Run("nothing running, "+active, func(t *testing.T) {
			opts := options(t, "linux")
			seedEnrollment(t, opts.SourceStateDir)
			asked := 0
			opts.Show = saysRunning(active, "0", &asked)
			runner := &fakeRunner{}
			if err := Install(context.Background(), opts, runner); err != nil {
				t.Fatalf("Install = %v", err)
			}
			// Asked twice: before anything is written, for a service with
			// no unit, and again before the enrollment is staged, for a
			// daemon to stop first.
			if _, err := os.Stat(unitOn(opts)); err != nil || asked != 2 {
				t.Errorf("the unit: %v; systemd asked %d times", err, asked)
			}
		})
	}

	// With a unit file there, what runs is the unit's, and the install goes on. systemd
	// is asked what runs for one thing alone, whether that was started before the unit was
	// written (daemonBehind), and the install goes on where it does not answer that.
	t.Run("a unit file is there", func(t *testing.T) {
		opts := options(t, "linux")
		seedEnrollment(t, opts.SourceStateDir)
		if err := Install(context.Background(), opts, &fakeRunner{}); err != nil {
			t.Fatalf("the first Install = %v", err)
		}
		asked := 0
		opts.Show = saysRunning("active", "4242", &asked)
		if err := Install(context.Background(), opts, &fakeRunner{}); err != nil {
			t.Fatalf("Install over its own unit, service running = %v", err)
		}
		if asked != 1 {
			t.Errorf("systemd was asked %d times about a service that has its unit, want once", asked)
		}
	})

	// A unit under a tree that is not the machine's (an image, a test) is
	// one the machine's systemd knows nothing of.
	t.Run("under a root that is not the machine's nobody is asked", func(t *testing.T) {
		opts := options(t, "linux")
		seedEnrollment(t, opts.SourceStateDir)
		if err := opts.noDaemonWithoutUnit(unitOn(opts)); err != nil {
			t.Fatalf("with no systemd to ask and a root of the test's own: %v", err)
		}
	})

	// macOS has no such question: launchd is asked by the install already.
	t.Run("darwin is not asked", func(t *testing.T) {
		opts := options(t, "darwin")
		seedEnrollment(t, opts.SourceStateDir)
		asked := 0
		opts.Show = saysRunning("active", "4242", &asked)
		if err := Install(context.Background(), opts, &fakeRunner{}); err != nil || asked != 0 {
			t.Fatalf("Install on darwin = %v, systemd asked %d times", err, asked)
		}
	})
}

// An install over a service is for the service's own directory when it
// names the directory the unit names, by whatever name: one directory, by
// device and inode, is one device. A name that leads to another directory
// is another device's, however alike it is written.
func TestAUnitIsADirectorysByWhateverNameLeadsToIt(t *testing.T) {
	for _, goos := range []string{"linux", "darwin"} {
		t.Run(goos, func(t *testing.T) {
			base, err := filepath.EvalSymlinks(t.TempDir())
			if err != nil {
				t.Fatal(err)
			}
			a, b := filepath.Join(base, "a", "6net"), filepath.Join(base, "b", "6net")
			for _, dir := range []string{a, b} {
				if err := os.MkdirAll(dir, 0o700); err != nil {
					t.Fatal(err)
				}
			}
			for link, target := range map[string]string{"link": "a", "other": "b", "nowhere": "gone"} {
				if err := os.Symlink(target, filepath.Join(base, link)); err != nil {
					t.Fatal(err)
				}
			}
			// The service is installed on a, by that name.
			o := Options{GOOS: goos, Root: t.TempDir(), StateDir: a, Interface: true, BinaryPath: "/usr/bin/6net"}.withDefaults()
			p, err := platformFor(o)
			if err != nil {
				t.Fatal(err)
			}
			unit, err := o.unit()
			if err != nil {
				t.Fatal(err)
			}
			text, err := p.render(unit)
			if err != nil {
				t.Fatal(err)
			}
			if err := os.MkdirAll(filepath.Dir(p.unitPath), 0o755); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(p.unitPath, []byte(text), 0o644); err != nil {
				t.Fatal(err)
			}
			for name, want := range map[string]bool{
				a:                                   true,
				filepath.Join(base, "link/6net"):    true,
				b:                                   false,
				filepath.Join(base, "other/6net"):   false,
				filepath.Join(base, "nowhere/6net"): false,
				filepath.Join(base, "a/6netx"):      false,
				filepath.Join(base, "a"):            false,
			} {
				asked := o
				asked.StateDir = name
				if got, err := OwnsState(asked); err != nil || got != want {
					t.Errorf("OwnsState for %s = %t, %v, want %t", name, got, err, want)
				}
			}
			// The unit's own directory gone: only its name is its.
			if err := os.RemoveAll(a); err != nil {
				t.Fatal(err)
			}
			for name, want := range map[string]bool{a: true, filepath.Join(base, "link/6net"): false, b: false} {
				asked := o
				asked.StateDir = name
				if got, err := OwnsState(asked); err != nil || got != want {
					t.Errorf("with the unit's directory gone, OwnsState for %s = %t, %v, want %t", name, got, err, want)
				}
			}
		})
	}
}
