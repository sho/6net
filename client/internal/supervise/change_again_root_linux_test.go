//go:build linux && directories_root

package supervise

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/state"
)

// rootsChange is changes, or the other way about, with the files in fact whose
// they are to come from.
func rootsChange(t *testing.T, changes func(*testing.T) *changing) *changing {
	t.Helper()
	if os.Geteuid() != 0 {
		t.Fatal("this test takes root")
	}
	m := changes(t)
	m.opts.look = &rootsLook{top: m.opts.look.top, owner: func(_ string, uid uint32) uint32 { return uid }, give: giveOpen}
	t.Cleanup(state.AsRootOnLinux(m.opts.look.owner))
	for _, path := range append(strings.Split(everything(t, m.opts.StateDir), "\n"), m.opts.StateDir) {
		must(t, os.Lchown(path, int(m.from), map[uint32]int{0: 0, serviceUID: serviceGID}[m.from]))
	}
	return m
}

// watched is a lock file of the account's the directory comes from, which is given
// to the service user and removed for root.
func (m *changing) watched(t *testing.T) string {
	t.Helper()
	lock := filepath.Join(m.opts.StateDir, ".watch.lock")
	must(t, os.WriteFile(lock, nil, 0o600))
	must(t, os.Lchown(lock, int(m.from), map[uint32]int{0: 0, serviceUID: serviceGID}[m.from]))
	return lock
}

// next is the install that is run again, with the service stopped.
func (m *changing) next(t *testing.T) {
	t.Helper()
	m.opts.look.give = giveOpen
	m.runner.letGo()
	asked := 0
	m.opts.Show = saysRunning("inactive", "0", &asked)
	if err := Install(t.Context(), m.opts, m.runner); err != nil {
		t.Fatalf("the next install: %v", err)
	}
	m.finished(t)
}

// An install that ends with no word at any file it gives, as one that is killed
// does, is finished by the next.
func TestRootGivesTheRestAfterAnInstallThatWasKilled(t *testing.T) {
	bothWays(t, "killed", func(t *testing.T, changes func(*testing.T) *changing) {
		for at, ended := 1, true; ended; at++ {
			t.Run(fmt.Sprint(at), func(t *testing.T) {
				m := rootsChange(t, changes)
				m.watched(t)
				n := 0
				m.opts.look.give = func(f *os.File, uid, gid int) error {
					if n++; n == at {
						runtime.Goexit()
					}
					return giveOpen(f, uid, gid)
				}
				done := make(chan bool)
				go func() {
					passed := false
					defer func() { done <- passed }()
					passed = Install(t.Context(), m.opts, m.runner) == nil
				}()
				if ended = !<-done; ended {
					m.next(t)
				} else if at < 4 {
					t.Fatalf("it gave %d things: the test set up something else", n)
				}
			})
		}
	})
}

// Killed once the directory is the service user's and the lock file is root's
// still, an install is finished by the next.
func TestRootGivesTheLockFileAfterTheDirectory(t *testing.T) {
	m := rootsChange(t, changesBack)
	m.opts.look.give = func(f *os.File, uid, gid int) error {
		if filepath.Base(f.Name()) == state.LockFile {
			runtime.Goexit()
		}
		return giveOpen(f, uid, gid)
	}
	done := make(chan struct{})
	go func() {
		defer close(done)
		Install(t.Context(), m.opts, m.runner)
		t.Error("the install was not ended")
	}()
	<-done
	for name, want := range map[string][2]uint32{".": {serviceUID, serviceGID}, state.LockFile: {0, 0}} {
		if got := owner(t, filepath.Join(m.opts.StateDir, name)); got != want {
			t.Fatalf("%s is %v's, want %v: the test set up something else", name, got, want)
		}
	}
	m.next(t)
}

// takes is what a daemon that runs as the account is answered as it takes its
// directory: root's, which has an interface, by state.ExclusiveBeside, and the
// service user's by state.Exclusive.
func takes(t *testing.T, uid int, dir string) error {
	t.Helper()
	defer state.As(uid)()
	answer := make(chan error)
	go func() {
		// The account is this thread's alone, and the thread ends with the
		// goroutine, since it is never unlocked.
		runtime.LockOSThread()
		if _, _, errno := unix.RawSyscall(unix.SYS_SETRESUID, ^uintptr(0), uintptr(uid), ^uintptr(0)); errno != 0 {
			answer <- fmt.Errorf("becoming uid %d: %w", uid, errno)
			return
		}
		if uid == 0 {
			answer <- state.ExclusiveBeside(dir, true, "", func(*state.Store, *state.PassedOver) (func(func()), error) { return nil, nil })
			return
		}
		answer <- state.Exclusive(dir, func(*state.Store) error { return nil })
	}()
	return <-answer
}

// After a step that failed, the daemon the unit still runs does not start on the
// directory, as at a boot of the machine: it is the other account's.
func TestRootRefusesTheOldDaemonADirectoryThatWasGiven(t *testing.T) {
	bothWays(t, "given", func(t *testing.T, changes func(*testing.T) *changing) {
		m := rootsChange(t, changes)
		// The service user's way to it.
		for dir := filepath.Dir(m.opts.StateDir); dir != "/" && dir != os.TempDir(); dir = filepath.Dir(dir) {
			must(t, os.Chmod(dir, 0o755))
		}
		m.opts.BeforeStart = func(context.Context, Starting) error { return errors.New("no") }
		m.runner.letGo()
		if err := takes(t, int(m.from), m.opts.StateDir); err != nil {
			t.Fatalf("the daemon is refused the directory it runs on: %v", err)
		}
		asked := 0
		m.opts.Show = saysRunning("inactive", "0", &asked)
		if err := Install(t.Context(), m.opts, m.runner); err == nil {
			t.Fatal("Install passed: the test set up something else")
		}
		if got := read(t, m.unit); got != m.had {
			t.Fatalf("the unit was written:\n%s", got)
		}
		var others *state.OtherOwnerError
		// The service user cannot open root's so much as to ask whose it is.
		if err := takes(t, int(m.from), m.opts.StateDir); !errors.As(err, &others) && !(m.to == 0 && errors.Is(err, os.ErrPermission)) {
			t.Errorf("the old daemon gets %v, want it refused uid %d's directory", err, m.to)
		}
		if err := takes(t, int(m.to), m.opts.StateDir); err != nil {
			t.Errorf("the account it was given to is refused it: %v", err)
		}
	})
}

// A directory of root's in which something the daemon opens is the service
// user's already is one an install ended part of the way through giving. Root's
// daemon does not start on it.
func TestRootRefusesItsDaemonADirectoryThatWasGivenInPart(t *testing.T) {
	m := rootsChange(t, changesBack)
	m.runner.letGo()
	given := 0
	m.opts.look.give = func(f *os.File, uid, gid int) error {
		if given++; given == 3 {
			return errors.New("no")
		}
		return giveOpen(f, uid, gid)
	}
	asked := 0
	m.opts.Show = saysRunning("inactive", "0", &asked)
	if err := Install(t.Context(), m.opts, m.runner); err == nil || given != 3 {
		t.Fatalf("Install = %v: the test set up something else", err)
	}
	if got := owner(t, m.opts.StateDir); got != [2]uint32{0, 0} {
		t.Fatalf("the directory is %v's: the test set up something else", got)
	}
	if err := takes(t, 0, m.opts.StateDir); !errors.Is(err, state.ErrStateNotRoots) {
		t.Errorf("root's daemon gets %v, want %v", err, state.ErrStateNotRoots)
	}
}

// A directory of root's under a unit that runs root's daemon, in which some of
// what the daemon opens is the service user's, is put right by an install for
// either account, with an identity in it and with none.
func TestRootGivesTheRestOfADirectoryThatIsInPartTheServiceUsers(t *testing.T) {
	for name, enrolled := range map[string]bool{"with an identity": true, "with none": false} {
		for _, root := range []bool{true, false} {
			t.Run(fmt.Sprintf("%s, to root %t", name, root), func(t *testing.T) {
				m := rootsChange(t, changesBack)
				want := Starting{From: "root", To: "6net", UID: serviceUID, GID: serviceGID, Stopped: true}
				if root {
					m.opts.Interface, m.to = true, 0
					m.give, m.account = "give root "+m.opts.StateDir, "root"
					want = Starting{From: "6net", To: "root", Stopped: true}
				}
				if !enrolled {
					unenrolled(t, &m.opts)
				}
				some := []string{"status.json", "tailscale/certs", "tailscale/certs/key"}
				if enrolled {
					some = append(some, "node.json")
				}
				must(t, os.WriteFile(filepath.Join(m.opts.StateDir, "status.json"), []byte("{}"), 0o600))
				for _, name := range some {
					must(t, os.Lchown(filepath.Join(m.opts.StateDir, name), serviceUID, serviceGID))
				}
				if got := owner(t, filepath.Join(m.opts.StateDir, "tailscale", "tailscaled.state")); got != [2]uint32{0, 0} {
					t.Fatalf("the engine's state is %v's: the test set up something else", got)
				}
				s := startsOf(t, m.opts, m.runner)
				must(t, Install(t.Context(), s.opts, s.runner))
				m.finished(t)
				m.ran(t, m.c.stop, m.give, "systemctl daemon-reload", m.c.start)
				if len(s.calls) != 1 || s.calls[0] != want {
					t.Errorf("the step was told %+v, want %+v once", s.calls, want)
				}
				if _, err := os.Lstat(filepath.Join(m.opts.StateDir, "node.json")); (err == nil) != enrolled {
					t.Errorf("the identity: %v", err)
				}
			})
		}
	}
}

// Told to run again, an install that had discarded the identity and could not
// stage the enrollment goes on.
func TestRootGivesTheRestAfterADiscardWithNothingStaged(t *testing.T) {
	m := rootsChange(t, changes)
	m.stages(t)
	way := filepath.Join(m.opts.StateDir, "enrollment.json")
	beforeStaging = func() { must(t, os.MkdirAll(filepath.Join(way, "in the way"), 0o700)) }
	t.Cleanup(func() { beforeStaging = nil })
	err := Install(t.Context(), m.opts, m.runner)
	if err == nil {
		t.Fatal("Install passed: the test set up something else")
	}
	says(t, err, "run the same command again")
	beforeStaging = nil
	must(t, os.RemoveAll(way))
	m.next(t)
	if _, err := os.Lstat(way); err != nil {
		t.Errorf("the enrollment is not staged: %v", err)
	}
}

// Where the new lock file has the name and the install is refused all the same, it is
// the new one that goes back with the directory, and it says no more that it decides:
// the service user's daemon does not start on one of root's.
func TestRootGivesTheNewLockFileBack(t *testing.T) {
	m := rootsChange(t, changes)
	m.runner.letGo()
	held, release, err := state.OccupyNamed(m.opts.StateDir)
	must(t, err)
	defer release()
	lock, late := filepath.Join(m.opts.StateDir, state.LockFile), errors.New("the directory could not be synced")
	was := fileAt(lock)
	took, err := m.opts.withDefaults().take(t.Context(), m.runner, held.Directory(), func() error {
		must(t, held.LockAnew())
		if has, err := os.ReadFile(lock); err != nil || len(has) == 0 {
			t.Errorf("the new lock file holds %q, %v: the test set up something else", has, err)
		}
		return late
	})
	if took != nil || !errors.Is(err, late) {
		t.Fatalf("take = %v, %v", took, err)
	}
	if fileAt(lock) == was {
		t.Fatal("the lock file is the one that was there: the test set up something else")
	}
	for _, name := range []string{".", state.LockFile} {
		if got := owner(t, filepath.Join(m.opts.StateDir, name)); got != [2]uint32{serviceUID, serviceGID} {
			t.Errorf("%s is %v's, want the service user's", name, got)
		}
	}
	if has, err := os.ReadFile(lock); err != nil || len(has) != 0 {
		t.Errorf("the lock file holds %q, %v, want nothing", has, err)
	}
}

// Refused once root has the directory, the lock file is the service user's
// again: that account's daemon does not start on one of root's. It is so of the
// file that was there, and of the new one.
func TestRootGivesTheLockFileBack(t *testing.T) {
	for _, anew := range []bool{false, true} {
		t.Run(fmt.Sprintf("a new one %t", anew), func(t *testing.T) {
			m := rootsChange(t, changes)
			lock, n := filepath.Join(m.opts.StateDir, state.LockFile), 0
			var was ownedFile
			m.opts.look.give = func(f *os.File, uid, gid int) error {
				switch n++; {
				case n == 1:
					was = fileAt(lock)
				case n == 2 && !anew:
					must(t, os.Link(lock, filepath.Join(filepath.Dir(m.opts.StateDir), "second")))
				case filepath.Base(f.Name()) == state.TSNetDir:
					return &os.PathError{Op: "chown", Path: f.Name(), Err: unix.EIO}
				}
				return giveOpen(f, uid, gid)
			}
			if err := Install(t.Context(), m.opts, m.runner); err == nil {
				t.Fatal("Install passed: the test set up something else")
			}
			if is := fileAt(lock) != was; is != anew {
				t.Errorf("the lock file is another: %t, want %t", is, anew)
			}
			for _, name := range []string{".", state.LockFile} {
				if got := owner(t, filepath.Join(m.opts.StateDir, name)); got != [2]uint32{serviceUID, serviceGID} {
					t.Errorf("%s is %v's", name, got)
				}
			}
		})
	}
}
