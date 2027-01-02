package sixnet

import (
	"bytes"
	"errors"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/state"
	internal "github.com/sho/6net/client/internal/supervise"
	public "github.com/sho/6net/client/sixnet/state"
	"github.com/sho/6net/client/sixnet/supervise"
)

// theirs makes path alone the uid 4242's to every check, and the rest root's.
func theirs(t *testing.T, path string) {
	t.Helper()
	t.Cleanup(state.AsRootOnLinux(func(at string, _ uint32) uint32 {
		if at == path {
			return 4242
		}
		return 0
	}))
}

// What the daemon answers of its state directory in interface mode and what
// supervise.CheckStart answers beforehand is the same, to the word.
func TestCheckStartAnswersWhatTheDaemonsStartDoes(t *testing.T) {
	for name, tc := range map[string]struct {
		// prepare changes the directory, and answers the path to start on and
		// the one that is another account's.
		prepare func(t *testing.T, dir string) (start, theirs string)
		want    func(error) bool
	}{
		"all root's": {
			func(_ *testing.T, dir string) (string, string) { return dir, "" },
			func(err error) bool { return err == nil },
		},
		"another program's file": {
			func(t *testing.T, dir string) (string, string) {
				jobs := filepath.Join(dir, "jobs")
				if err := os.Mkdir(jobs, 0o700); err != nil {
					t.Fatal(err)
				}
				return dir, jobs
			},
			func(err error) bool { return err == nil },
		},
		"no directory": {
			func(_ *testing.T, dir string) (string, string) { return filepath.Join(dir, "none"), "" },
			func(err error) bool { return err == nil },
		},
		"the identity another account's": {
			func(_ *testing.T, dir string) (string, string) { return dir, filepath.Join(dir, "node.json") },
			func(err error) bool { return errors.Is(err, ErrStateNotRoots) },
		},
		"a link of root's for the identity": {
			func(t *testing.T, dir string) (string, string) {
				at, to := filepath.Join(dir, "node.json"), filepath.Join(t.TempDir(), "node.json")
				if err := errors.Join(os.Rename(at, to), os.Symlink(to, at)); err != nil {
					t.Fatal(err)
				}
				return dir, to
			},
			func(err error) bool {
				var of *public.NotRootsError
				return errors.Is(err, ErrStateNotRoots) && errors.As(err, &of) && of.Fault == public.FaultKind && !strings.Contains(err.Error(), "install")
			},
		},
		"a pipe of root's for the identity": {
			func(t *testing.T, dir string) (string, string) {
				at := filepath.Join(dir, "node.json")
				if err := errors.Join(os.Remove(at), unix.Mkfifo(at, 0o600)); err != nil {
					t.Fatal(err)
				}
				return dir, ""
			},
			func(err error) bool { return errors.Is(err, ErrStateNotRoots) },
		},
		"the identity for others to write": {
			func(t *testing.T, dir string) (string, string) {
				if err := os.Chmod(filepath.Join(dir, "node.json"), 0o606); err != nil {
					t.Fatal(err)
				}
				return dir, ""
			},
			func(err error) bool {
				var of *public.NotRootsError
				return errors.Is(err, ErrStateNotRoots) && errors.As(err, &of) && of.Fault == public.FaultWritable && of.Mode == 0o606
			},
		},
		"the directory another account's": {
			func(_ *testing.T, dir string) (string, string) { return dir, dir },
			func(err error) bool {
				var other *state.OtherOwnerError
				return errors.Is(err, ErrStateNotRoots) && errors.As(err, &other)
			},
		},
		"writable by its group": {
			func(t *testing.T, dir string) (string, string) {
				if err := os.Chmod(dir, 0o770); err != nil {
					t.Fatal(err)
				}
				return dir, ""
			},
			func(err error) bool { return errors.Is(err, state.ErrOpenDir) },
		},
		"a link": {
			func(t *testing.T, dir string) (string, string) {
				link := filepath.Join(t.TempDir(), "link")
				if err := os.Symlink(dir, link); err != nil {
					t.Fatal(err)
				}
				return link, ""
			},
			func(err error) bool { return errors.Is(err, state.ErrLinkedDir) },
		},
		"the root": {
			func(*testing.T, string) (string, string) { return "/", "" },
			func(err error) bool { return err != nil },
		},
	} {
		t.Run(name, func(t *testing.T) {
			c := aDevice(t)
			start, owned := tc.prepare(t, c.Dir)
			theirs(t, owned)
			c.Dir, c.Interface = start, true
			asked := supervise.CheckStart(supervise.Options{StateDir: start, Interface: true})
			if !tc.want(asked) {
				t.Errorf("CheckStart = %v", asked)
			}
			ran := false
			started := c.hold(func(*state.Store, *state.PassedOver) (func(func()), error) { ran = true; return nil, nil })
			if ran != (asked == nil) || (started == nil) != (asked == nil) || started != nil && started.Error() != asked.Error() {
				t.Errorf("the start = %v, ran %t, and CheckStart = %v", started, ran, asked)
			}
			if errors.Is(started, state.ErrBusy) {
				t.Errorf("the start = %v, which is state.ErrBusy, and nobody has the directory", started)
			}
			code, fatal := exitcodes.Of(started)
			if askedCode, askedFatal := exitcodes.Of(asked); code != askedCode || fatal != askedFatal {
				t.Errorf("the start's code is %d, %t and CheckStart's %d, %t", code, fatal, askedCode, askedFatal)
			}
			// The root of the file system is no state directory at all.
			if refused := started != nil && name != "the root"; fatal != refused || refused && code != exitcodes.Usage {
				t.Errorf("the start's code is %d, %t, want %d for a directory that only a person can mend", code, fatal, exitcodes.Usage)
			}

			// Without an interface neither asks.
			if err := supervise.CheckStart(supervise.Options{StateDir: start}); err != nil {
				t.Errorf("CheckStart for a daemon without an interface = %v", err)
			}
		})
	}
}

// A daemon that is refused the directory for what that is itself ends with the code
// that a service is not started again on. Without an interface there is one that a
// restart can mend: until a volume is mounted, what is in its place is root's.
func TestADaemonIsNotStartedAgainOnADirectoryAPersonMends(t *testing.T) {
	another := func(t *testing.T, dir string) string {
		t.Cleanup(state.As(os.Geteuid() + 1))
		return dir
	}
	open := func(t *testing.T, dir string) string {
		if err := os.Chmod(dir, 0o770); err != nil {
			t.Fatal(err)
		}
		return dir
	}
	link := func(t *testing.T, dir string) string {
		at := filepath.Join(t.TempDir(), "link")
		if err := os.Symlink(dir, at); err != nil {
			t.Fatal(err)
		}
		return at
	}
	isAnothers := func(err error) bool { return errors.As(err, new(*state.OtherOwnerError)) }
	for name, tc := range map[string]struct {
		prepare func(t *testing.T, dir string) string
		is      func(error) bool
		iface   bool
		usage   bool
	}{
		"another account's, with an interface":  {another, isAnothers, true, true},
		"another account's":                     {another, isAnothers, false, false},
		"writable by others, with an interface": {open, func(err error) bool { return errors.Is(err, state.ErrOpenDir) }, true, true},
		"writable by others":                    {open, func(err error) bool { return errors.Is(err, state.ErrOpenDir) }, false, true},
		"by a link, with an interface":          {link, func(err error) bool { return errors.Is(err, state.ErrLinkedDir) }, true, true},
		"by a link":                             {link, func(err error) bool { return errors.Is(err, state.ErrLinkedDir) }, false, true},
	} {
		t.Run(name, func(t *testing.T) {
			c := aDevice(t)
			c.Dir, c.Interface = tc.prepare(t, c.Dir), tc.iface
			err := c.hold(func(*state.Store, *state.PassedOver) (func(func()), error) {
				t.Error("the daemon had the directory")
				return nil, nil
			})
			if code, fatal := exitcodes.Of(err); !tc.is(err) || fatal != tc.usage || fatal && code != exitcodes.Usage {
				t.Errorf("the start = %v, with the code %d, %t", err, code, fatal)
			}
			// A command that takes the directory ends as it did.
			if err := state.Exclusive(c.Dir, func(*state.Store) error { return nil }); !tc.is(err) {
				t.Errorf("taking the directory = %v", err)
			} else if code, fatal := exitcodes.Of(err); fatal {
				t.Errorf("taking the directory has the code %d", code)
			}
		})
	}

	// What the daemon ends with once it has the directory is its own.
	c := aDevice(t)
	for _, c.Interface = range []bool{false, true} {
		if err := c.hold(func(*state.Store, *state.PassedOver) (func(func()), error) { return nil, state.ErrOpenDir }); err != state.ErrOpenDir {
			t.Errorf("what the daemon ended with came back as %#v", err)
		}
	}
}

// The refusal says what to run, for the directory it is about.
func TestTheDaemonsRefusalNamesTheInstall(t *testing.T) {
	c := aDevice(t)
	theirs(t, filepath.Join(c.Dir, "node.json"))
	c.Interface = true
	never := func(*state.Store, *state.PassedOver) (func(func()), error) {
		t.Error("the daemon had the directory")
		return nil, nil
	}
	err := c.hold(never)
	if err == nil || !strings.Contains(err.Error(), ". Run `sudo 6net install --state-dir "+c.Dir+"`, which gives it to root. ") {
		t.Errorf("the refusal says %q", err)
	}
	// As `6net serve --state-dir` has it: in the configuration.
	dir := c.Dir
	c.Product = DefaultProduct()
	c.Product.StateDir, c.Dir = dir, ""
	for how, err := range map[string]error{"the start": c.hold(never), "CheckStart": supervise.CheckStart(supervise.Options{Product: c.Product, Interface: true})} {
		if err == nil || !strings.Contains(err.Error(), ". Run `sudo 6net install --state-dir "+dir+"`, which gives it to root. ") {
			t.Errorf("%s on a directory the configuration names says %q", how, err)
		}
	}
	if says := internal.InstallGivesRoot(DefaultProduct(), DefaultProduct().StateDir); says != "Run `sudo 6net install`, which gives it to root" {
		t.Errorf("the refusal of the default directory says %q", says)
	}
}

// A start that is refused its directory leaves no last word there, and no lock
// file: nothing in it is root's to go by. That is so whatever ended the start.
func TestARefusedStartWithAnInterfaceWritesNothing(t *testing.T) {
	c := aDevice(t)
	if err := c.store().SaveStatus(aSnapshot(time.Now())); err != nil {
		t.Fatal(err)
	}
	theirs(t, filepath.Join(c.Dir, "status.json"))
	c.Interface = true
	names := func() (all []string) {
		entries, err := os.ReadDir(c.Dir)
		if err != nil {
			t.Fatal(err)
		}
		for _, entry := range entries {
			all = append(all, entry.Name())
		}
		return all
	}
	was, before := names(), statusBytes(t, c)
	c.failedStart(errors.New("the interface is another daemon's"))
	if got := names(); !slices.Equal(got, was) {
		t.Errorf("the directory held %q and holds %q", was, got)
	}
	if after := statusBytes(t, c); !bytes.Equal(before, after) {
		t.Errorf("status.json = %s", after)
	}
	// One that is all root's has the last word.
	theirs(t, "")
	c.failedStart(errors.New("the interface is another daemon's"))
	if after := statusBytes(t, c); bytes.Equal(before, after) {
		t.Error("a start that failed on a directory that is root's left no last word")
	}
}
