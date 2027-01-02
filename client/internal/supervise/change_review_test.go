package supervise

import (
	"context"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/state"
)

// A lock file that is given a second name once it was looked at is left behind, and
// root's daemon has a new one: nothing the service user has of the old one reaches
// it, neither the name nor a handle with the lock on it.
func TestAChangeDoesNotEndWithAFileOfTheServiceUsers(t *testing.T) {
	for _, staged := range []bool{false, true} {
		t.Run(map[bool]string{true: "with an enrollment"}[staged], func(t *testing.T) {
			m := changes(t)
			if staged {
				m.stages(t)
			}
			file, second := filepath.Join(m.opts.StateDir, state.LockFile), filepath.Join(filepath.Dir(m.opts.StateDir), "second")
			must(t, os.WriteFile(file, nil, 0o600))
			belongs(serviceUID, file)
			theirs, err := os.OpenFile(file, os.O_RDWR, 0)
			must(t, err)
			defer theirs.Close()
			was := fileAt(file).ino
			looked, seen := m.opts.look.owner, false
			m.opts.look.owner = func(at string, uid uint32) uint32 {
				if at == file && !seen && looked(m.opts.StateDir, uid) == 0 {
					seen = true
					must(t, os.Link(file, second))
				}
				return looked(at, uid)
			}
			err = Install(t.Context(), m.opts, m.runner)
			m.opts.look.owner = looked
			if err != nil || !seen {
				t.Fatalf("Install = %v; the file was looked at in root's directory: %t", err, seen)
			}
			m.finished(t)
			if is := fileAt(file).ino; is == was || fileAt(second).ino != was {
				t.Errorf("the lock file is %d, and the second name leads to %d, want another than %d and that one", is, fileAt(second).ino, was)
			}
			must(t, unix.Flock(int(theirs.Fd()), unix.LOCK_EX|unix.LOCK_NB))
			must(t, state.ExclusiveBeside(m.opts.StateDir, true, "", func(*state.Store, *state.PassedOver) (func(func()), error) { return nil, nil }))
		})
	}
}

// Another program's file is not touched, so one that the system lets nobody give
// (on a file system that is read-only, or marked so that nothing may change it)
// does not leave the machine with no daemon.
func TestAnotherProgramsFileThatCannotBeGivenIsNotTouched(t *testing.T) {
	for _, name := range []string{"other", "jobs"} {
		t.Run(name, func(t *testing.T) {
			m := changes(t)
			at := filepath.Join(m.opts.StateDir, name)
			if name == "jobs" {
				must(t, os.Mkdir(at, 0o700))
			} else {
				must(t, os.WriteFile(at, nil, 0o600))
			}
			belongs(serviceUID, at)
			give := m.opts.look.give
			m.opts.look.give = func(f *os.File, uid, gid int) error {
				if f.Name() == at {
					t.Errorf("%s was to be given", at)
					return &os.PathError{Op: "chown", Path: at, Err: unix.EROFS}
				}
				return give(f, uid, gid)
			}
			if err := Install(t.Context(), m.opts, m.runner); err != nil {
				t.Fatalf("Install: %v", err)
			}
			m.finished(t)
			if strings.Contains(m.said.String(), at) {
				t.Errorf("it spoke of it:\n%s", m.said)
			}
		})
	}
}

// One of this program's own that cannot be given is an error still, and so is the
// engine's directory, which is kept.
func TestAFileOfThisProgramsThatCannotBeGivenIsAnError(t *testing.T) {
	m := changes(t)
	give := m.opts.look.give
	m.opts.look.give = func(f *os.File, uid, gid int) error {
		if filepath.Base(f.Name()) == state.TSNetDir {
			return &os.PathError{Op: "chown", Path: f.Name(), Err: unix.EROFS}
		}
		return give(f, uid, gid)
	}
	if err := Install(t.Context(), m.opts, m.runner); !errors.Is(err, unix.EROFS) || wasRun(m.runner, m.c.start) {
		t.Errorf("Install = %v, and ran %q", err, m.runner.argv())
	}
}

// A drop-in that systemd does not enable the unit with is refused before the
// service is stopped for the change, with an enrollment or without.
func TestAChangeIsRefusedForADropInSystemdDoesNotEnableTheUnitWith(t *testing.T) {
	bothWays(t, "a link to nothing", func(t *testing.T, changes func(*testing.T) *changing) {
		m := changes(t)
		must(t, os.MkdirAll(m.unit+".d", 0o755))
		must(t, os.Symlink(filepath.Join(t.TempDir(), "gone"), filepath.Join(m.unit+".d", "10-gone.conf")))
		err := Install(t.Context(), m.opts, m.runner)
		if !errors.Is(err, ErrUnitDropIn) || len(m.runner.calls) != 0 {
			t.Errorf("Install = %v, and ran %q, want ErrUnitDropIn and nothing", err, m.runner.argv())
		}
		m.asItWas(t)
	})
}

// A unit that could not be written is the one that was there.
//
// The limit that stops the writing is a process's, and the process that `go test`
// runs writes files of its own. So it is a process started for this that has it.
func TestAUnitThatCannotBeWrittenIsAsItWas(t *testing.T) {
	const limited = "SIXNET_TEST_WRITES_NOTHING"
	if os.Getenv(limited) == "" {
		c := exec.Command(os.Args[0], "-test.run=^TestAUnitThatCannotBeWrittenIsAsItWas$", "-test.v")
		c.Env = append(os.Environ(), limited+"=1")
		if said, err := c.CombinedOutput(); err != nil || !strings.Contains(string(said), "--- PASS: TestAUnitThatCannotBeWrittenIsAsItWas") {
			t.Fatalf("%v:\n%s", err, said)
		}
		return
	}
	m := changes(t)
	var was unix.Rlimit
	must(t, unix.Getrlimit(unix.RLIMIT_FSIZE, &was))
	m.opts.handing = func(context.Context, Runner, string, string) error {
		return unix.Setrlimit(unix.RLIMIT_FSIZE, &unix.Rlimit{Cur: 0, Max: was.Max})
	}
	err := Install(t.Context(), m.opts, m.runner)
	must(t, unix.Setrlimit(unix.RLIMIT_FSIZE, &was))
	if err == nil {
		t.Fatal("Install passed: the test set up something else")
	}
	if got := read(t, m.unit); got != m.had {
		t.Errorf("the unit reads %q", got)
	}
	m.opts.handing = nil
	asked := 0
	m.opts.Show = saysRunning("inactive", "0", &asked)
	if err := Install(t.Context(), m.opts, m.runner); err != nil {
		t.Errorf("the next install: %v", err)
	}
}

// What is wrong by the time the daemon has stopped is refused before root takes
// anything.
func TestAChangeLooksAgainBeforeRootTakesTheDirectory(t *testing.T) {
	for name, c := range map[string]struct {
		last func(t *testing.T, m *changing)
		want error
	}{
		"a third account's file": {want: ErrUntrustedDirectory, last: func(_ *testing.T, m *changing) {
			belongs(person, filepath.Join(m.opts.StateDir, "node.json"))
		}},
	} {
		t.Run(name, func(t *testing.T) {
			m := changes(t)
			names := gives(t, &m.opts)
			letGo := m.runner.letGo
			m.runner.letGo = func() { letGo(); c.last(t, m) }
			if err := Install(t.Context(), m.opts, m.runner); !errors.Is(err, c.want) {
				t.Fatalf("Install = %v, want %v", err, c.want)
			}
			if len(*names) != 0 {
				t.Errorf("gave %q", *names)
			}
			m.runner.wants(t, m.c.stop, m.c.resume)
		})
	}
}

// Once root takes the directory the install goes to its end, whatever becomes
// of who asked for it.
func TestAChangeThatHasBegunIsNotCalledOff(t *testing.T) {
	m := changes(t)
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	m.opts.handing = func(context.Context, Runner, string, string) error { cancel(); return nil }
	if err := Install(ctx, m.opts, m.runner); err != nil {
		t.Fatalf("Install: %v", err)
	}
	m.finished(t)
	m.runner.wants(t, m.c.stop, "systemctl daemon-reload", m.c.start)
}

// A service that is started again finds its directory free.
func TestAChangeThatIsRefusedLetsTheDirectoryGoFirst(t *testing.T) {
	for _, staged := range []bool{false, true} {
		m := changes(t)
		if staged {
			m.stages(t)
		}
		m.opts.look.give = func(*os.File, int, int) error { return unix.EIO }
		asked := false
		m.runner.before = func(line string) error {
			if line == m.c.resume {
				if asked = true; !free(t, m.opts.StateDir) {
					t.Errorf("with an enrollment %t: the directory is held as the service is started again", staged)
				}
			}
			return nil
		}
		if err := Install(t.Context(), m.opts, m.runner); !errors.Is(err, unix.EIO) || !asked {
			t.Errorf("with an enrollment %t: Install = %v; the service was started again: %t", staged, err, asked)
		}
	}
}

// Where systemd does not answer, nothing is stopped or written.
func TestAChangeIsRefusedWhereSystemdCannotBeAsked(t *testing.T) {
	m := changes(t)
	show := m.opts.Show
	m.opts.Show = func(unit string, properties []string) (string, error) {
		if strings.Join(properties, " ") == strings.Join(runningProperties, " ") {
			return "", errors.New("no answer")
		}
		return show(unit, properties)
	}
	err := Install(t.Context(), m.opts, m.runner)
	if err == nil || len(m.runner.calls) != 0 {
		t.Errorf("Install = %v, and ran %q", err, m.runner.argv())
	}
	m.asItWas(t)
}

// What a failure says was written is what was: the unit, once it is, and not
// before.
func TestAChangeThatFailsSaysWhetherTheUnitWasWritten(t *testing.T) {
	m := changes(t)
	m.runner.before = func(line string) error {
		if line == "systemctl daemon-reload" {
			return errors.New("not read")
		}
		return nil
	}
	err := Install(t.Context(), m.opts, m.runner)
	if err == nil {
		t.Fatal("Install passed: the test set up something else")
	}
	says(t, err, "is left in place: the unit at "+m.unit)

	unwritten := written{unit: "/unit", hadUnit: true, changed: true, placed: true, binary: "/binary", later: func() error { return nil }}
	for _, now := range []service{untouched, down} {
		if got := unwritten.stays(now); !strings.Contains(got, "the binary at /binary. The unit was not written") || strings.Contains(got, "/unit") {
			t.Errorf("stays(%d) = %q", now, got)
		}
	}
}
