package sixnet

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/supervise"
	"golang.org/x/sys/unix"
)

// What uninstall, leave and logout ask of a service's file that is a link, and what an
// uninstall then does. On macOS a link to a file is read through: the service is removed,
// and the link, and never the file it leads to. On Linux it is refused, with what to do.
// What is no file ends each at once on both, with nothing stopped.
func TestTheWaysOutWhereTheServicesFileIsNotAFile(t *testing.T) {
	check := func(t *testing.T, err error) {
		t.Helper()
		if err != nil {
			t.Fatal(err)
		}
	}
	for _, goos := range []string{"linux", "darwin"} {
		for what, c := range map[string]struct {
			pipe, link bool
		}{"a link to a file": {link: true}, "a link to a pipe": {pipe: true, link: true}, "a pipe": {pipe: true}} {
			t.Run(goos+", "+what, func(t *testing.T) {
				root, dir := t.TempDir(), t.TempDir()
				path, at := unitFor(t, goos, root, dir), filepath.Join(t.TempDir(), "kept")
				text, err := os.ReadFile(path)
				check(t, err)
				check(t, os.Remove(path))
				if !c.link {
					at = path
				}
				if c.pipe {
					check(t, unix.Mkfifo(at, 0o644))
				} else {
					check(t, os.WriteFile(at, text, 0o644))
				}
				if c.link {
					check(t, os.Symlink(at, path))
				}
				s := serviceOn(dir).loaded(root)
				s.cleanup = func() error { return nil }
				runner := &ranCommands{}

				type answer struct {
					ours        bool
					asked, done error
				}
				over := make(chan answer, 1)
				go func() {
					ours, asked := s.supervises(goos, root)
					over <- answer{ours, asked, s.uninstall(t.Context(), goos, root, 0, runner)}
				}()
				var got answer
				select {
				case got = <-over:
				case <-time.After(5 * time.Second):
					t.Fatal("still waiting after five seconds")
				}
				_, left := os.Lstat(path)
				if goos == "darwin" && !c.pipe {
					if !got.ours || got.asked != nil || got.done != nil || !errors.Is(left, os.ErrNotExist) {
						t.Errorf("supervises = %t, %v; uninstall = %v; the link: %v", got.ours, got.asked, got.done, left)
					}
				} else {
					for _, err := range []error{got.asked, got.done} {
						if !errors.Is(err, supervise.ErrUnitNotAFile) || !strings.Contains(err.Error(), path) || strings.Contains(err.Error(), "again") {
							t.Errorf("the refusal is %v, want ErrUnitNotAFile", err)
						}
					}
					if left != nil || len(runner.ran) != 0 {
						t.Errorf("refused, and the service's path is %v, and %v were run", left, runner.ran)
					}
				}
				if now, err := os.Lstat(at); err != nil || now.Mode().IsRegular() == c.pipe {
					t.Errorf("what was kept elsewhere is %v, %v", now, err)
				}
				if !c.pipe {
					if now, err := os.ReadFile(at); err != nil || string(now) != string(text) {
						t.Errorf("the file the link leads to was changed: %v", err)
					}
				}
			})
		}
	}
}

// A link that leads nowhere is no installed service on Linux. With no process of the
// service left the uninstall clears the link away, and with one it is refused.
func TestUninstallWhereTheServicesFileLeadsNowhere(t *testing.T) {
	for _, runs := range []bool{false, true} {
		root, dir := t.TempDir(), t.TempDir()
		path := unitFor(t, "linux", root, dir)
		if err := errors.Join(os.Remove(path), os.Symlink(filepath.Join(t.TempDir(), "gone"), path)); err != nil {
			t.Fatal(err)
		}
		s := serviceOn(dir).loaded(root)
		s.show = func(_ string, properties []string) (string, error) {
			said := ""
			for _, name := range properties {
				said += name + "=" + map[string]string{"LoadState": "not-found", "ActiveState": map[bool]string{true: "active", false: "inactive"}[runs], "MainPID": map[bool]string{true: "4242", false: "0"}[runs]}[name] + "\n"
			}
			return said, nil
		}
		runner := &ranCommands{}
		err := s.uninstall(t.Context(), "linux", root, 0, runner)
		_, left := os.Lstat(path)
		if runs {
			if err == nil || !strings.Contains(err.Error(), "still runs the service") || left != nil || len(runner.ran) != 0 {
				t.Errorf("with a process: uninstall = %v, after %v; the link: %v", err, runner.ran, left)
			}
		} else if err != nil || !errors.Is(left, os.ErrNotExist) {
			t.Errorf("with none: uninstall = %v; the link: %v", err, left)
		}
	}
}
