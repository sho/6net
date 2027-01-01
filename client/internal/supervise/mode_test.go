package supervise

import (
	"fmt"
	"os"
	"path/filepath"
	"testing"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/state"
)

// underUmasks runs f with each umask that an install may be run with: the usual
// one, and one that leaves others nothing.
func underUmasks(t *testing.T, name string, f func(t *testing.T)) {
	t.Helper()
	for _, mask := range []int{0o022, 0o077} {
		t.Run(fmt.Sprintf("%s, umask %03o", name, mask), func(t *testing.T) {
			was := unix.Umask(mask)
			defer unix.Umask(was)
			f(t)
		})
	}
}

// hasMode fails unless the state directory has the mode.
func hasMode(t *testing.T, opts Options, want os.FileMode) {
	t.Helper()
	info, err := os.Lstat(opts.StateDir)
	must(t, err)
	if got := info.Mode(); got != os.ModeDir|want {
		t.Errorf("the state directory has mode %v, want %04o", got, want)
	}
}

// daemons is each daemon an install or PrepareDirectories makes a directory for.
func daemons() map[string]func(*Options) {
	return map[string]func(*Options){
		"macOS":                             func(o *Options) { o.GOOS, o.Interface = "darwin", true },
		"Linux, a daemon that runs as root": func(o *Options) { o.GOOS, o.Interface = "linux", true },
		"Linux, the service user's daemon":  func(o *Options) { o.GOOS, o.Interface = "linux", false },
	}
}

// A state directory that a first install makes has mode 0711 whatever the umask.
func TestAStateDirectoryAnInstallMakesIs0711(t *testing.T) {
	for name, daemon := range daemons() {
		underUmasks(t, name, func(t *testing.T) {
			opts, _ := onLinux(t, true)
			daemon(&opts)
			must(t, os.RemoveAll(filepath.Dir(opts.StateDir)))
			must(t, Install(t.Context(), opts, &fakeRunner{}))
			hasMode(t, opts, 0o711)
		})
	}
}

// And so has one that PrepareDirectories makes.
func TestAStateDirectoryPrepareDirectoriesMakesIs0711(t *testing.T) {
	for name, daemon := range daemons() {
		underUmasks(t, name, func(t *testing.T) {
			opts, _ := onLinux(t, true)
			daemon(&opts)
			must(t, os.RemoveAll(filepath.Dir(opts.StateDir)))
			must(t, PrepareDirectories(t.Context(), opts, &fakeRunner{}))
			hasMode(t, opts, 0o711)
		})
	}
}

// So have the directories above it that are made with it: the daemon's account
// gets to its state directory through them.
func TestTheDirectoriesMadeAboveAStateDirectoryAre0711(t *testing.T) {
	underUmasks(t, "two", func(t *testing.T) {
		top := t.TempDir()
		opts := Options{StateDir: filepath.Join(top, "a", "b", "state")}
		must(t, mkStateDir(opts.StateDir))
		for opts.StateDir != top {
			hasMode(t, opts, 0o711)
			opts.StateDir = filepath.Dir(opts.StateDir)
		}
	})
}

// It keeps that mode where it is given to the other account with what is in it.
func TestAStateDirectoryIs0711AfterAChange(t *testing.T) {
	for name, stages := range map[string]bool{"nothing staged": false, "an enrollment staged": true} {
		bothWays(t, name, func(t *testing.T, changes func(*testing.T) *changing) {
			underUmasks(t, name, func(t *testing.T) {
				m := changes(t)
				must(t, os.Chmod(m.opts.StateDir, 0o711))
				if stages {
					m.stages(t)
				}
				must(t, Install(t.Context(), m.opts, m.runner))
				m.finished(t)
				hasMode(t, m.opts, 0o711)
			})
		})
	}
}

// foundModes are modes a directory may be found at.
var foundModes = []os.FileMode{0o700, 0o755}

// PrepareDirectories leaves a state directory that is there at its mode.
func TestPrepareDirectoriesLeavesTheModeOfAStateDirectoryThatIsThere(t *testing.T) {
	for name, daemon := range daemons() {
		for _, mode := range foundModes {
			underUmasks(t, fmt.Sprintf("%s, %04o", name, mode), func(t *testing.T) {
				opts, _ := onLinux(t, true)
				daemon(&opts)
				must(t, os.Chmod(opts.StateDir, mode))
				must(t, PrepareDirectories(t.Context(), opts, &fakeRunner{}))
				hasMode(t, opts, mode)
			})
		}
	}
}

// So does an install that has nothing to stage.
func TestAnInstallWithNothingToStageLeavesTheModeOfAStateDirectoryThatIsThere(t *testing.T) {
	for name, daemon := range daemons() {
		for _, mode := range foundModes {
			underUmasks(t, fmt.Sprintf("%s, %04o", name, mode), func(t *testing.T) {
				opts, _ := onLinux(t, true)
				daemon(&opts)
				must(t, os.RemoveAll(filepath.Join(opts.SourceStateDir, "enrollment.json")))
				exchanged(t, opts.StateDir)
				must(t, os.Chmod(opts.StateDir, mode))
				must(t, Install(t.Context(), opts, &fakeRunner{}))
				hasMode(t, opts, mode)
			})
		}
	}
	for _, mode := range foundModes {
		bothWays(t, fmt.Sprintf("given, %04o", mode), func(t *testing.T, changes func(*testing.T) *changing) {
			underUmasks(t, "given", func(t *testing.T) {
				m := changes(t)
				must(t, os.Chmod(m.opts.StateDir, mode))
				must(t, Install(t.Context(), m.opts, m.runner))
				m.finished(t)
				hasMode(t, m.opts, mode)
			})
		})
	}
}

// An install that stages an enrollment in one sets it to 0711, as the store does
// whenever it writes there.
func TestAnInstallThatStagesSetsTheStateDirectoryTo0711(t *testing.T) {
	for name, daemon := range daemons() {
		for _, mode := range foundModes {
			underUmasks(t, fmt.Sprintf("%s, %04o", name, mode), func(t *testing.T) {
				opts, _ := onLinux(t, true)
				daemon(&opts)
				must(t, os.Chmod(opts.StateDir, mode))
				must(t, Install(t.Context(), opts, &fakeRunner{}))
				if _, err := (&state.Store{Dir: opts.StateDir}).LoadEnrollment(); err != nil {
					t.Fatalf("nothing is staged: %v", err)
				}
				hasMode(t, opts, 0o711)
			})
		}
	}
}
