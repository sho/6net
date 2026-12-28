package sixnet

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// A departure that found no directory has only the directory's name, and the
// service is asked about that name letter for letter (Service.Of carries
// that the directory was not there). Asked as an ordinary command asks, by
// where the name leads at the moment, a name that has since been made a
// link to the service's own directory says the service is this device's.
func TestAServiceAskedAboutADirectoryThatWasNotThereGoesByItsName(t *testing.T) {
	for _, goos := range []string{"linux", "darwin"} {
		t.Run(goos, func(t *testing.T) {
			root, base := t.TempDir(), t.TempDir()
			a, absent := filepath.Join(base, "a"), filepath.Join(base, "absent")
			deviceIn(t, a, "https://control.example", "device-a")
			unitFor(t, goos, root, a)

			d := (Client{Dir: absent}).Depart()
			defer d.Close()
			if held, was := d.Directory(); held != nil || !was {
				t.Fatalf("Directory = %v, %t for one that is not there", held, was)
			}
			// The name is made to lead to the service's directory.
			if err := os.Symlink(a, absent); err != nil {
				t.Fatal(err)
			}
			service := func() *onDisk {
				return &onDisk{Service: serviceOn(absent).loaded(root), goos: goos, root: root}
			}
			if got, err := service().supervises(goos, root); err != nil || !got {
				t.Fatalf("by where the name leads now: supervises = %t, %v (the test set up nothing)", got, err)
			}
			asked := service()
			asked.of(d)
			if got, err := asked.Supervises(); err != nil || got {
				t.Errorf("asked about the directory that was not there: supervises = %t, %v", got, err)
			}
			// And a unit that names the absent directory itself is its own.
			unitFor(t, goos, root, absent)
			if err := os.Remove(absent); err != nil {
				t.Fatal(err)
			}
			named := service()
			named.of(d)
			if got, err := named.Supervises(); err != nil || !got {
				t.Errorf("a unit that names the directory that was not there: supervises = %t, %v", got, err)
			}
		})
	}
}

// The service's own directory, renamed away while a person is asked, with a
// link to another device's put under its name. The unit's name then leads to
// a directory that is not the one in hand, and the service is left. What is
// said of it is only what is known: that the name leads elsewhere now. That
// the service "runs on another state directory" is not known, and here is
// not so: its daemon is on the directory that was moved.
func TestAServiceLeftBecauseTheNameWasRedirectedIsNotSaidToRunElsewhere(t *testing.T) {
	for _, goos := range []string{"linux", "darwin"} {
		t.Run(goos, func(t *testing.T) {
			root, base := t.TempDir(), t.TempDir()
			a, b := filepath.Join(base, "a"), filepath.Join(base, "b")
			deviceIn(t, a, "https://control.example", "device-a")
			deviceIn(t, b, "https://control.example", "device-b")
			unitFor(t, goos, root, a)
			d := (Client{Dir: a}).Depart()
			defer d.Close()
			if err := os.Rename(a, filepath.Join(base, "moved")); err != nil {
				t.Fatal(err)
			}
			if err := os.Symlink(b, a); err != nil {
				t.Fatal(err)
			}
			asked := &onDisk{Service: serviceOn(a).loaded(root), goos: goos, root: root}
			asked.of(d)
			var out strings.Builder
			if uninstalled, err := Release(t.Context(), d, asked, &out); err != nil || uninstalled || asked.uninstalled != 0 {
				t.Fatalf("Release = %t, %v, with %d uninstall(s)", uninstalled, err, asked.uninstalled)
			}
			if strings.Contains(out.String(), "runs on another state directory") {
				t.Errorf("it says the service runs on another directory, which is not known:\n%s", out.String())
			}
			for _, want := range []string{a, "leads to another directory now than the one this command opened", "The installed service is left as it is"} {
				if !strings.Contains(out.String(), want) {
					t.Errorf("it does not say %q:\n%s", want, out.String())
				}
			}
		})
	}
	// With nothing moved, a service on another directory is said to be.
	root, base := t.TempDir(), t.TempDir()
	a, b := filepath.Join(base, "a"), filepath.Join(base, "b")
	deviceIn(t, a, "https://control.example", "device-a")
	deviceIn(t, b, "https://control.example", "device-b")
	unitFor(t, "linux", root, a)
	d := (Client{Dir: b}).Depart()
	defer d.Close()
	asked := &onDisk{Service: serviceOn(b).loaded(root), goos: "linux", root: root}
	asked.of(d)
	var out strings.Builder
	if uninstalled, err := Release(t.Context(), d, asked, &out); err != nil || uninstalled {
		t.Fatalf("Release = %t, %v", uninstalled, err)
	}
	if out.String() != "The installed service runs on another state directory, and is left as it is.\n" {
		t.Errorf("with nothing moved it says:\n%s", out.String())
	}
}
