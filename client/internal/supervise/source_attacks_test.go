package supervise

import (
	"context"
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"

	"github.com/sho/6net/client/internal/state"
)

// person is the account whose directory root reads the enrollment from in
// these tests, when they are run as root: nobody, which every machine has.
const person = 65534

// asThePerson has the install read the person's directory as root does.
//
// Run as root, it is root: the directory and what is in it are given to
// another account, the one that would be attacking, and nothing is stood in
// for. Run as anybody else, the account that runs the test owns them, and
// the install is told it is root (Options.Euid), which is the one thing
// stood in for.
func asThePerson(t *testing.T, opts *Options, paths ...string) {
	t.Helper()
	if os.Geteuid() != 0 {
		opts.Euid = func() int { return 0 }
		return
	}
	// The fixture stands an account that is not root in for whoever runs
	// the install. Here that is taken away: the install asks the system who
	// it is, and is root.
	opts.Euid = nil
	for _, path := range paths {
		if err := os.Lchown(path, person, person); err != nil {
			t.Fatal(err)
		}
	}
}

// victim is another device's state directory, with an enrollment staged in
// it and a file beside it, and what both read as.
type victim struct {
	dir string
	was string
}

func aVictim(t *testing.T) victim {
	t.Helper()
	dir := filepath.Join(t.TempDir(), "another-device")
	seedEnrollment(t, dir)
	if err := os.WriteFile(filepath.Join(dir, "kept"), []byte("kept\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	return victim{dir: dir, was: contents(t, dir)}
}

// contents is every name under dir with what each file holds.
func contents(t *testing.T, dir string) string {
	t.Helper()
	var all strings.Builder
	err := filepath.WalkDir(dir, func(path string, entry fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		all.WriteString(path + " " + entry.Type().String())
		if entry.Type().IsRegular() {
			data, err := os.ReadFile(path)
			if err != nil {
				return err
			}
			all.WriteString(" " + string(data))
		}
		all.WriteString("\n")
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	return all.String()
}

// The person's directory is read as root long before the enrollment is
// cleared from it: the daemon is stopped in between, and the directory is
// the person's to change meanwhile. Whatever they make of it, root removes
// nothing that is anybody else's, and nothing from the directory it has just
// staged into: what is cleared is cleared from the directory that was read,
// by way of what was opened then, and by one name in it, which is not
// followed.
//
// Seven things the person can do between the read and the clear. After
// each: another device's directory is as it was, and the daemon's directory
// holds the enrollment that was staged.
func TestWhatThePersonDoesToTheirDirectoryDuringTheStopRemovesNothingElse(t *testing.T) {
	entry := func(source string) string { return filepath.Join(source, "enrollment.json") }
	for name, attack := range map[string]func(t *testing.T, source string, v victim, daemon string){
		"the directory replaced by a file": func(t *testing.T, source string, _ victim, _ string) {
			if err := os.Rename(source, source+".away"); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(source, []byte("a file\n"), 0o600); err != nil {
				t.Fatal(err)
			}
		},
		"the directory removed": func(t *testing.T, source string, _ victim, _ string) {
			if err := os.RemoveAll(source); err != nil {
				t.Fatal(err)
			}
		},
		"the directory renamed, with a link to another device's in its place": func(t *testing.T, source string, v victim, _ string) {
			if err := os.Rename(source, source+".away"); err != nil {
				t.Fatal(err)
			}
			if err := os.Symlink(v.dir, source); err != nil {
				t.Fatal(err)
			}
		},
		"the directory renamed, with a link to the daemon's in its place": func(t *testing.T, source string, _ victim, daemon string) {
			if err := os.Rename(source, source+".away"); err != nil {
				t.Fatal(err)
			}
			if err := os.Symlink(daemon, source); err != nil {
				t.Fatal(err)
			}
		},
		"the entry replaced by a link": func(t *testing.T, source string, v victim, _ string) {
			if err := os.Remove(entry(source)); err != nil {
				t.Fatal(err)
			}
			if err := os.Symlink(entry(v.dir), entry(source)); err != nil {
				t.Fatal(err)
			}
		},
		"the entry replaced by a hard link": func(t *testing.T, source string, v victim, _ string) {
			if err := os.Remove(entry(source)); err != nil {
				t.Fatal(err)
			}
			if err := os.Link(entry(v.dir), entry(source)); err != nil {
				t.Skipf("no hard link from here to there: %v", err)
			}
		},
		"the entry replaced by a directory": func(t *testing.T, source string, _ victim, _ string) {
			if err := os.Remove(entry(source)); err != nil {
				t.Fatal(err)
			}
			if err := os.MkdirAll(filepath.Join(entry(source), "x"), 0o700); err != nil {
				t.Fatal(err)
			}
		},
		"the entry replaced by a link to a directory": func(t *testing.T, source string, v victim, _ string) {
			if err := os.Remove(entry(source)); err != nil {
				t.Fatal(err)
			}
			if err := os.Symlink(v.dir, entry(source)); err != nil {
				t.Fatal(err)
			}
		},
	} {
		t.Run(name, func(t *testing.T) {
			opts, runner := served(t, "linux")
			seedEnrollment(t, opts.SourceStateDir)
			asThePerson(t, &opts, opts.SourceStateDir, entry(opts.SourceStateDir))
			v := aVictim(t)
			done := false
			runner.before = func(line string) error {
				if line == "systemctl stop 6net-connector" {
					attack(t, opts.SourceStateDir, v, opts.StateDir)
					done = true
				}
				return nil
			}

			err := Install(context.Background(), opts, runner)
			if !done {
				t.Fatalf("the daemon was never stopped, so nothing was done to the directory: %v", err)
			}
			// The install either cleared what it read or says it could not:
			// either way the daemon was started on what was staged.
			if err != nil {
				t.Logf("install answered: %v", err)
				says(t, err, "clearing the enrollment from "+opts.SourceStateDir, "was started on it")
			}
			if ranLast(runner) != "systemctl enable --now 6net-connector" {
				t.Errorf("the daemon was not started: the last command was %q", ranLast(runner))
			}
			if got := loadEnrollment(t, opts.StateDir); got != enrollment() {
				t.Errorf("the daemon's directory holds %+v, want the enrollment that was staged", got)
			}
			if got := contents(t, v.dir); got != v.was {
				t.Errorf("another device's directory changed:\n%s\nwas:\n%s", got, v.was)
			}
		})
	}
}

// And three shapes of the person's directory that are refused at the read,
// before anything is written or run: a directory that is a link, an entry
// that is a link, and an entry that is a fifo, which would hang a reader.
func TestWhatRootWillNotReadFromIsRefusedBeforeAnythingIsRun(t *testing.T) {
	for name, shape := range map[string]func(t *testing.T, opts *Options, v victim){
		"the directory is a link": func(t *testing.T, opts *Options, v victim) {
			real := opts.SourceStateDir + ".real"
			seedEnrollment(t, real)
			if err := os.Symlink(real, opts.SourceStateDir); err != nil {
				t.Fatal(err)
			}
			asThePerson(t, opts, real, filepath.Join(real, "enrollment.json"), opts.SourceStateDir)
		},
		"the entry is a link": func(t *testing.T, opts *Options, v victim) {
			if err := os.MkdirAll(opts.SourceStateDir, 0o700); err != nil {
				t.Fatal(err)
			}
			if err := os.Symlink(filepath.Join(v.dir, "enrollment.json"), filepath.Join(opts.SourceStateDir, "enrollment.json")); err != nil {
				t.Fatal(err)
			}
			asThePerson(t, opts, opts.SourceStateDir, filepath.Join(opts.SourceStateDir, "enrollment.json"))
		},
		"the entry is a fifo": func(t *testing.T, opts *Options, _ victim) {
			if err := os.MkdirAll(opts.SourceStateDir, 0o700); err != nil {
				t.Fatal(err)
			}
			if err := syscall.Mkfifo(filepath.Join(opts.SourceStateDir, "enrollment.json"), 0o600); err != nil {
				t.Fatal(err)
			}
			asThePerson(t, opts, opts.SourceStateDir, filepath.Join(opts.SourceStateDir, "enrollment.json"))
		},
	} {
		t.Run(name, func(t *testing.T) {
			opts, runner := served(t, "linux")
			// The daemon's directory is not there: no daemon has run yet,
			// and systemd says so.
			runner.letGo()
			if err := os.Remove(opts.StateDir); err != nil {
				t.Fatal(err)
			}
			asked := 0
			opts.Show = saysRunning("inactive", "0", &asked)
			v := aVictim(t)
			shape(t, &opts, v)
			unit := unitText(t, opts)

			err := Install(context.Background(), opts, runner)
			says(t, err, "refusing "+opts.SourceStateDir)
			if len(runner.calls) != 0 {
				t.Errorf("commands were run:\n%v", runner.argv())
			}
			if got := unitText(t, opts); got != unit {
				t.Errorf("the unit was written:\n%s", got)
			}
			if _, err := os.Lstat(opts.StateDir); !errors.Is(err, fs.ErrNotExist) {
				t.Errorf("the daemon's directory was made: %v", err)
			}
			if got := contents(t, v.dir); got != v.was {
				t.Errorf("another device's directory changed:\n%s\nwas:\n%s", got, v.was)
			}
		})
	}
}

// The daemon's own directory is gone by its name, and its account can put
// what it likes there before an install: a link where the enrollment is
// staged, links where an identity is discarded. The staging writes a file
// beside the name and renames it over, and the discard removes names and
// follows none, so what the links lead to is as it was. And an install that
// looks for what is staged there already reads a file in the directory and
// follows no link: one that leads to another device's enrollment is not kept
// as what is staged here.
func TestLinksTheDaemonsAccountLeftInItsDirectoryLeadNowhereForAnInstall(t *testing.T) {
	linked := func(t *testing.T, opts Options, target string) string {
		t.Helper()
		if err := os.MkdirAll(opts.StateDir, 0o711); err != nil {
			t.Fatal(err)
		}
		staged := filepath.Join(opts.StateDir, "enrollment.json")
		if err := os.Symlink(target, staged); err != nil {
			t.Fatal(err)
		}
		return staged
	}

	// An install that reads what is staged: with nothing in the environment
	// and no identity. The link is refused whatever it leads to.
	for name, target := range map[string]func(v victim) string{
		"to a name that is not there":           func(v victim) string { return filepath.Join(v.dir, "made-through-the-link") },
		"to another device's staged enrollment": func(v victim) string { return filepath.Join(v.dir, "enrollment.json") },
	} {
		t.Run("where the enrollment is staged, a link "+name+", read", func(t *testing.T) {
			opts, runner := served(t, "linux")
			seedEnrollment(t, opts.SourceStateDir)
			asThePerson(t, &opts, opts.SourceStateDir, filepath.Join(opts.SourceStateDir, "enrollment.json"))
			v := aVictim(t)
			staged := linked(t, opts, target(v))
			unit := unitText(t, opts)

			err := Install(context.Background(), opts, runner)
			if !errors.Is(err, state.ErrEnrollmentNotAFile) {
				t.Fatalf("Install = %v, want state.ErrEnrollmentNotAFile", err)
			}
			says(t, err, staged+" is a symbolic link", "follows no link there", "Nothing was written, and nothing was stopped", "Remove it")
			if len(runner.calls) != 0 {
				t.Errorf("commands were run:\n%v", runner.argv())
			}
			if got := unitText(t, opts); got != unit {
				t.Errorf("the unit was written:\n%s", got)
			}
			if got := contents(t, v.dir); got != v.was {
				t.Errorf("what the link led to changed:\n%s\nwas:\n%s", got, v.was)
			}
			if info, err := os.Lstat(staged); err != nil || info.Mode()&fs.ModeSymlink == 0 {
				t.Errorf("the link is not as it was: %v, %v", info, err)
			}
			if got := loadEnrollment(t, opts.SourceStateDir); got != enrollment() {
				t.Errorf("the person's directory holds %+v, want the enrollment left there", got)
			}
		})
	}

	// An install that has its enrollment from the environment reads nothing
	// that is staged, and stages over the name.
	t.Run("where the enrollment is staged, staged over", func(t *testing.T) {
		opts, runner := served(t, "linux")
		opts.LookupEnv = environment(minted(t))
		v := aVictim(t)
		// To a name that is not there: written through, it would be made.
		staged := linked(t, opts, filepath.Join(v.dir, "made-through-the-link"))
		if err := Install(context.Background(), opts, runner); err != nil {
			t.Fatalf("Install: %v", err)
		}
		if got := contents(t, v.dir); got != v.was {
			t.Errorf("what the link led to changed:\n%s\nwas:\n%s", got, v.was)
		}
		if info, err := os.Lstat(staged); err != nil || !info.Mode().IsRegular() {
			t.Errorf("what is staged is not a file of its own: %v, %v", info, err)
		}
		if got := loadEnrollment(t, opts.StateDir); got.PreauthKey == "" || got == enrollment() {
			t.Errorf("the daemon's directory holds %+v, want the enrollment from the environment", got)
		}
	})

	t.Run("where an identity is discarded", func(t *testing.T) {
		opts, runner, _ := replacing(t, "linux")
		v := aVictim(t)
		for _, name := range []string{"status.json", state.TSNetDir} {
			path := filepath.Join(opts.StateDir, name)
			if err := os.RemoveAll(path); err != nil {
				t.Fatal(err)
			}
			target := filepath.Join(v.dir, "kept")
			if name == state.TSNetDir {
				target = v.dir
			}
			if err := os.Symlink(target, path); err != nil {
				t.Fatal(err)
			}
		}
		if err := Install(context.Background(), opts, runner); err != nil {
			t.Fatalf("Install: %v", err)
		}
		if got := contents(t, v.dir); got != v.was {
			t.Errorf("what the links led to changed:\n%s\nwas:\n%s", got, v.was)
		}
		for _, name := range []string{"status.json", state.TSNetDir} {
			if _, err := os.Lstat(filepath.Join(opts.StateDir, name)); !errors.Is(err, fs.ErrNotExist) {
				t.Errorf("%s was not discarded: %v", name, err)
			}
		}
	})
}
