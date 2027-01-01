package supervise

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/state"
)

// The daemon starts on no state directory that is itself a link
// (state.Exclusive), so no install puts a service on one: whatever the
// directory the link leads to holds, whatever is on offer, and whether or not
// the install was told to replace an identity. It is refused by reading. The
// same install that names the directory itself goes through, or is refused for
// a reason of its own.
func TestNoInstallPutsAServiceOnALinkedStateDirectory(t *testing.T) {
	for _, goos := range []string{"linux", "darwin"} {
		for _, identity := range []bool{true, false} {
			for _, staged := range []bool{true, false} {
				for _, offered := range []bool{true, false} {
					for _, replace := range []bool{true, false} {
						for _, euid := range []int{0, 1000} {
							name := fmt.Sprintf("%s, identity %t, staged %t, offered %t, replace %t, euid %d", goos, identity, staged, offered, replace, euid)
							t.Run(name, func(t *testing.T) {
								opts := options(t, goos)
								opts.Euid = func() int { return euid }
								opts.BinaryPath = rootsBinary(t)
								opts.ReplaceIdentity = replace
								real, link := filepath.Join(filepath.Dir(opts.StateDir), "real"), opts.StateDir
								if err := os.Mkdir(real, 0o700); err != nil {
									t.Fatal(err)
								}
								if identity {
									exchanged(t, real)
								}
								if staged {
									seedEnrollment(t, real)
								}
								if offered {
									opts.LookupEnv = environment(minted(t))
								}
								if err := os.Symlink(real, link); err != nil {
									t.Fatal(err)
								}
								before, runner := everything(t, real), &fakeRunner{}

								refusedAsALink(t, Install(context.Background(), opts, runner), link)
								if len(runner.calls) != 0 {
									t.Errorf("commands were run:\n%v", runner.argv())
								}
								for _, path := range []string{opts.Root, opts.LogDir} {
									if _, err := os.Lstat(path); !errors.Is(err, os.ErrNotExist) {
										t.Errorf("%s was written (%v)", path, err)
									}
								}
								if got := everything(t, real); got != before {
									t.Errorf("the directory the link leads to changed:\n%s\nwas:\n%s", got, before)
								}
								if to, err := os.Readlink(link); err != nil || to != real {
									t.Errorf("the link leads to %q (%v), want %s", to, err, real)
								}

								opts.StateDir = real
								err := Install(context.Background(), opts, &fakeRunner{})
								if errors.Is(err, state.ErrLinkedDir) {
									t.Fatalf("Install on the directory itself = %v", err)
								}
								var would *WouldReplaceError
								switch goes := identity || staged || offered; {
								case identity && offered && !replace:
									if !errors.As(err, &would) {
										t.Errorf("Install on the directory itself = %v, want WouldReplaceError", err)
									}
								case goes && err != nil:
									t.Errorf("Install on the directory itself = %v", err)
								case !goes && err == nil:
									t.Error("Install on an empty directory with nothing on offer went through")
								}
							})
						}
					}
				}
			}
		}
	}
}

func refusedAsALink(t *testing.T, err error, link string) {
	t.Helper()
	if !errors.Is(err, state.ErrLinkedDir) {
		t.Fatalf("Install = %v, want state.ErrLinkedDir", err)
	}
	says(t, err, "refusing "+link+": the state directory is a symbolic link; name the directory it leads to", "Nothing was written, and nothing was stopped")
	if code, coded := exitcodes.Of(err); coded {
		t.Errorf("the refusal carries exit code %d, want a plain failure", code)
	}
}

// Beside a service that is running on the directory, the refusal stops
// nothing and leaves the unit as it was.
func TestARunningServiceIsLeftByAnInstallThatNamesItsDirectoryByALink(t *testing.T) {
	for _, goos := range []string{"linux", "darwin"} {
		t.Run(goos, func(t *testing.T) {
			opts, runner, node := replacing(t, goos)
			unit, before, real := unitText(t, opts), everything(t, opts.StateDir), opts.StateDir
			opts.StateDir = real + "-link"
			if err := os.Symlink(real, opts.StateDir); err != nil {
				t.Fatal(err)
			}
			refusedAsALink(t, Install(context.Background(), opts, runner), opts.StateDir)
			opts.StateDir = real
			nothingDone(t, opts, runner, unit, before, node)
		})
	}
}

// What the last name of the path is decides it. Where the link leads does
// not, and a slash after its name makes no difference. A link earlier in the
// path is one the daemon follows too.
func TestWhichStateDirectoriesAreNamedByALink(t *testing.T) {
	base := t.TempDir()
	real := filepath.Join(base, "real")
	if err := os.MkdirAll(filepath.Join(real, "6net"), 0o700); err != nil {
		t.Fatal(err)
	}
	for name, to := range map[string]string{"link": real, "nowhere": filepath.Join(base, "gone"), "loop": filepath.Join(base, "loop")} {
		if err := os.Symlink(to, filepath.Join(base, name)); err != nil {
			t.Fatal(err)
		}
	}
	for path, linked := range map[string]bool{
		"link": true, "link/": true, "nowhere": true, "loop": true,
		"real": false, "real/6net": false, "link/6net": false, "link/not-there-yet": false, "not-there-yet": false,
	} {
		t.Run(strings.ReplaceAll(path, "/", "|"), func(t *testing.T) {
			dir := base + "/" + path
			opts := options(t, "darwin")
			opts.StateDir, opts.LookupEnv = dir, environment(minted(t))
			err := Install(context.Background(), opts, &fakeRunner{})
			if errors.Is(err, state.ErrLinkedDir) != linked || (err == nil) == linked {
				t.Errorf("Install = %v, want it refused as a link: %t", err, linked)
			}
			// As the daemon has it.
			held := state.Exclusive(filepath.Clean(dir), func(*state.Store) error { return nil })
			if path == "link" || path == "real" || path == "link/6net" {
				if errors.Is(held, state.ErrLinkedDir) != linked {
					t.Errorf("the daemon's own lock = %v, want it refused as a link: %t", held, linked)
				}
			}
		})
	}
}
