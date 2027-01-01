package sixnet

import (
	"errors"
	"os"
	"strings"
	"testing"
	"testing/synctest"

	"github.com/sho/6net/client/internal/supervise"
)

// Where the supervisor did not stop the daemon of an interface service, the
// message says which command restores the resolver once it has stopped, by
// the product's name. That of a service without an interface says nothing of
// it. Neither runs the cleanup, and both read as a stop that failed: to the
// caller, and to a leave, which says so and keeps the identity.
func TestAStopThatFailedNamesTheCleanupForAnInterfaceService(t *testing.T) {
	for name, iface := range map[string]bool{"an interface service": true, "a service without an interface": false} {
		for _, goos := range []string{"linux", "darwin"} {
			t.Run(name+", "+goos, func(t *testing.T) {
				synctest.Test(t, func(t *testing.T) {
					dir, root := t.TempDir(), t.TempDir()
					install := func() (path string) {
						path = unitFor(t, goos, root, dir)
						if iface {
							return path
						}
						p := DefaultProduct()
						unit := supervise.Unit{Product: p, BinaryPath: "/usr/local/bin/6net", StateDir: dir, Label: p.Label, LogDir: "/var/log/6net"}
						render := supervise.RenderSystemd
						if goos == "darwin" {
							render = supervise.RenderLaunchd
						}
						text, err := render(unit)
						if err != nil {
							t.Fatal(err)
						}
						if err := os.WriteFile(path, []byte(text), 0o644); err != nil {
							t.Fatal(err)
						}
						return path
					}
					if goos == "linux" {
						// A machine systemd started: the service is stopped by it.
						if err := os.MkdirAll(root+"/run/systemd/system", 0o755); err != nil {
							t.Fatal(err)
						}
					}
					service := serviceOn(dir).loaded(root)
					service.Product.Name = "gentility"
					service.cleanup = func() error { t.Error("the cleanup was run"); return nil }
					check := func(what string, err error) {
						t.Helper()
						var stop *supervise.StopError
						if !errors.As(err, &stop) || len(stop.Failures) == 0 {
							t.Fatalf("%s = %v, want a StopError with what the supervisor answered", what, err)
						}
						if !strings.Contains(err.Error(), "the supervisor did not stop the daemon: ") {
							t.Errorf("%s = %v", what, err)
						}
						if got := strings.Contains(err.Error(), "run `sudo gentility cleanup --interface` once the daemon has stopped"); got != iface {
							t.Errorf("%s names the cleanup: %t, want %t:\n%v", what, got, iface, err)
						}
						if !iface && strings.Contains(err.Error(), "resolver") {
							t.Errorf("%s speaks of the resolver: %v", what, err)
						}
					}

					install()
					check("uninstall", service.uninstall(t.Context(), goos, root, 0, failingRunner{}))

					path := install()
					uninstalled, err := releaseOf(t, dir, &refusesToStop{onDisk: onDisk{Service: service, goos: goos, root: root}}, nil)
					check("Release", err)
					if !uninstalled || !strings.Contains(err.Error(), "The installed service's unit was removed, and ") ||
						!strings.Contains(err.Error(), ".\nThe daemon may still be running. This machine's identity was kept") {
						t.Errorf("Release = %t, %v", uninstalled, err)
					}
					if _, err := os.Lstat(path); !errors.Is(err, os.ErrNotExist) {
						t.Errorf("the unit is still there: %v", err)
					}
				})
			})
		}
	}
}
