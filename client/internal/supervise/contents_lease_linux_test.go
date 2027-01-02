package supervise

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/state"
)

// lease has another open of the file at hold a lease on it.
func lease(t *testing.T, at string) *os.File {
	t.Helper()
	f, err := os.OpenFile(at, os.O_RDWR, 0)
	must(t, err)
	t.Cleanup(func() { f.Close() })
	_, err = unix.FcntlInt(f.Fd(), unix.F_SETLEASE, unix.F_WRLCK)
	must(t, err)
	return f
}

// letGoOnceAsked closes every one of the files once all of them have been asked for,
// and not before: a lease that is asked for is on its way to what the open allows.
func letGoOnceAsked(t *testing.T, files ...*os.File) {
	t.Helper()
	ended := make(chan struct{})
	ctx, stop := context.WithCancel(t.Context())
	t.Cleanup(func() { stop(); <-ended })
	go func() {
		defer close(ended)
		for asked := 0; asked < len(files) && ctx.Err() == nil; time.Sleep(time.Millisecond) {
			asked = 0
			for _, f := range files {
				if has, err := unix.FcntlInt(f.Fd(), unix.F_GETLEASE, 0); err != nil || has != unix.F_WRLCK {
					asked++
				}
			}
		}
		for _, f := range files {
			f.Close()
		}
	}()
}

// patience is how long a look waits for leases, for the length of a test.
func patience(t *testing.T, d time.Duration) {
	t.Helper()
	was := leasePatience
	leasePatience = d
	t.Cleanup(func() { leasePatience = was })
}

// swapped puts another file with the same in it by each of the names.
func swapped(t *testing.T, m *changing, names []string) {
	t.Helper()
	for _, name := range names {
		at := filepath.Join(m.opts.StateDir, name)
		had := read(t, at)
		must(t, os.Remove(at))
		must(t, os.WriteFile(at, []byte(had), 0o600))
		belongs(serviceUID, at)
	}
}

const leased = ": a program that has it open has a lease on it, which the system takes back\n"

// A lease is a lock that an open asks for, and not one a reader can pass by: who has
// it is told, and the install waits for it to be let go. Every file is asked for
// before any is waited for, and a person is told once.
func TestALeaseOnAFileStopsNoInstall(t *testing.T) {
	patience(t, 10*time.Second)
	names := []string{"node.json", "status.json", "claims.json", state.TSNetDir + "/tailscaled.state"}
	for _, when := range []string{"before anything is stopped", "as the daemon stops", "as the directory is given"} {
		t.Run(when, func(t *testing.T) {
			m := changes(t)
			m.lived(t)
			take := func() {
				var files []*os.File
				for _, name := range names {
					files = append(files, lease(t, filepath.Join(m.opts.StateDir, name)))
				}
				letGoOnceAsked(t, files...)
			}
			// A file that was there at the first look is open until the install ends, so
			// that nobody has a lease on it again: these are others by their names.
			swap := func() {
				swapped(t, m, names)
				take()
			}
			switch when {
			case "before anything is stopped":
				take()
			case "as the daemon stops":
				m.runner.before = func(line string) error {
					if line == m.c.stop {
						f, err := os.OpenFile(filepath.Join(m.opts.StateDir, "node.json"), os.O_RDWR, 0)
						must(t, err)
						if _, err := unix.FcntlInt(f.Fd(), unix.F_SETLEASE, unix.F_WRLCK); !errors.Is(err, unix.EAGAIN) {
							t.Errorf("a lease on a file the install has looked at: %v", err)
						}
						f.Close()
						swap()
					}
					return nil
				}
			default:
				give, done := m.opts.look.give, false
				m.opts.look.give = func(f *os.File, uid, gid int) error {
					if !done {
						done = true
						swap()
					}
					return give(f, uid, gid)
				}
			}
			must(t, Install(t.Context(), m.opts, m.runner))
			m.finished(t)
			whole(t, m.opts.StateDir, m.node)
			if update, err := (&state.Store{Dir: m.opts.StateDir}).LoadUpdate(); err != nil || update == nil || update.ManifestURL != manifest {
				t.Errorf("LoadUpdate = %+v, %v", update, err)
			}
			if want := "waiting for " + strings.Join(names, ", ") + " in " + m.opts.StateDir + leased; strings.Count(m.said.String(), leased) != 1 || !strings.Contains(m.said.String(), want) {
				t.Errorf("it said\n%s\nwant once\n%s", m.said, want)
			}
		})
	}
}

// Who does not let go is waited for once in all, however many files it has a lease
// on, and the install is refused with its files as they were.
func TestALeaseThatIsNotLetGoIsRefused(t *testing.T) {
	const wait = 300 * time.Millisecond
	patience(t, wait)
	names := []string{"node.json", state.TSNetDir + "/tailscaled.state"}
	for name, late := range map[string]bool{"before anything is stopped": false, "as the daemon stops": true} {
		t.Run(name, func(t *testing.T) {
			m := changes(t)
			take := func() {
				for _, name := range names {
					lease(t, filepath.Join(m.opts.StateDir, name))
				}
			}
			if !late {
				take()
			}
			m.runner.before = func(line string) error {
				if late && line == m.c.stop {
					swapped(t, m, names)
					take()
				}
				return nil
			}
			began := time.Now()
			err := Install(t.Context(), m.opts, m.runner)
			if took := time.Since(began); took < wait {
				t.Errorf("it waited %v, want %v", took, wait)
			}
			if !errors.Is(err, ErrUnfitIdentity) || !errors.Is(err, unix.EAGAIN) || late != (ranLast(m.runner) == m.c.resume) || !late && len(m.runner.calls) != 0 {
				t.Fatalf("Install = %v, and ran %q", err, m.runner.argv())
			}
			says(t, err, strings.Join(names, ", ")+" in "+m.opts.StateDir+" cannot be kept: a program that has it open has a lease on it, and did not let go")
			if strings.Contains(err.Error(), "Enroll this machine again") {
				t.Errorf("it has a person enroll a machine that is enrolled: %v", err)
			}
			if strings.Count(m.said.String(), leased) != 1 {
				t.Errorf("it said\n%s", m.said)
			}
			m.asItWas(t)
		})
	}
}

// An install that is told to stop does not wait for a lease, and starts the service
// again if it had stopped it.
func TestAnInstallToldToStopWaitsForNoLease(t *testing.T) {
	patience(t, 10*time.Second)
	for name, late := range map[string]bool{"before anything is stopped": false, "as the daemon stops": true} {
		t.Run(name, func(t *testing.T) {
			m := changes(t)
			ctx, stop := context.WithCancel(t.Context())
			take := func() {
				lease(t, filepath.Join(m.opts.StateDir, "node.json"))
				time.AfterFunc(100*time.Millisecond, stop)
			}
			if !late {
				take()
			}
			m.runner.before = func(line string) error {
				if late && line == m.c.stop {
					swapped(t, m, []string{"node.json"})
					take()
				}
				return nil
			}
			err := Install(ctx, m.opts, m.runner)
			if !errors.Is(err, context.Canceled) || late != (ranLast(m.runner) == m.c.resume) || !late && len(m.runner.calls) != 0 {
				t.Errorf("Install = %v, and ran %q", err, m.runner.argv())
			}
			m.asItWas(t)
		})
	}
}

// An install that puts an enrollment there reads the identity it discards first, and
// waits for that too.
func TestALeaseStopsNoInstallThatStages(t *testing.T) {
	patience(t, 10*time.Second)
	m := changes(t)
	m.stages(t)
	m.runner.before = func(line string) error {
		if line == m.c.stop {
			swapped(t, m, []string{"node.json"})
			letGoOnceAsked(t, lease(t, filepath.Join(m.opts.StateDir, "node.json")))
		}
		return nil
	}
	must(t, Install(t.Context(), m.opts, m.runner))
	m.finished(t)
	if _, err := (&state.Store{Dir: m.opts.StateDir}).LoadEnrollment(); err != nil {
		t.Errorf("the enrollment: %v", err)
	}
}

// An identity that is leased is there: an enrollment beside it is not read, and may
// be anything.
func TestALeasedIdentityIsOne(t *testing.T) {
	m := changes(t)
	at := filepath.Join(m.opts.StateDir, "enrollment.json")
	must(t, unix.Mkfifo(at, 0o600))
	belongs(serviceUID, at)
	letGoOnceAsked(t, lease(t, filepath.Join(m.opts.StateDir, "node.json")))
	must(t, Install(t.Context(), m.opts, m.runner))
	m.finished(t)
	whole(t, m.opts.StateDir, m.node)
}

// The lock file is opened to be written once the daemon is stopped, which a lease to
// read stands in the way of too. It is waited for before that.
func TestALeaseOnTheLockFileIsWaitedForFirst(t *testing.T) {
	patience(t, 10*time.Second)
	m := changes(t)
	at := filepath.Join(m.opts.StateDir, state.LockFile)
	must(t, os.WriteFile(at, nil, 0o600))
	belongs(serviceUID, at)
	f, err := os.Open(at)
	must(t, err)
	t.Cleanup(func() { f.Close() })
	_, err = unix.FcntlInt(f.Fd(), unix.F_SETLEASE, unix.F_RDLCK)
	must(t, err)
	time.AfterFunc(300*time.Millisecond, func() { f.Close() })
	must(t, Install(t.Context(), m.opts, m.runner))
	m.finished(t)
	if !strings.Contains(m.said.String(), "waiting for .lock in "+m.opts.StateDir+leased) {
		t.Errorf("it said\n%s", m.said)
	}
}

// The two looks with the service stopped have one limit between them, and a caller
// who ends the install ends the wait at either.
func TestTheWaitsWithTheServiceStoppedHaveOneLimit(t *testing.T) {
	const wait, first = 2 * time.Second, 1500 * time.Millisecond
	patience(t, wait)
	for name, called := range map[string]bool{"not let go": false, "called off": true} {
		t.Run(name, func(t *testing.T) {
			m := changes(t)
			m.lived(t)
			ctx, stop := context.WithCancel(t.Context())
			defer stop()
			m.runner.before = func(line string) error {
				if line == m.c.stop && !called {
					swapped(t, m, []string{"node.json"})
					f := lease(t, filepath.Join(m.opts.StateDir, "node.json"))
					time.AfterFunc(first, func() { f.Close() })
				}
				return nil
			}
			give, done := m.opts.look.give, false
			m.opts.look.give = func(f *os.File, uid, gid int) error {
				if !done {
					done = true
					swapped(t, m, []string{"claims.json"})
					lease(t, filepath.Join(m.opts.StateDir, "claims.json"))
					if called {
						time.AfterFunc(100*time.Millisecond, stop)
					}
				}
				return give(f, uid, gid)
			}
			want, limit := error(unix.EAGAIN), first+wait
			if called {
				want, limit = context.Canceled, wait
			}
			began := time.Now()
			err := Install(ctx, m.opts, m.runner)
			if took := time.Since(began); took >= limit {
				t.Errorf("it waited %v", took)
			}
			if !errors.Is(err, want) || ranLast(m.runner) != m.c.resume {
				t.Errorf("Install = %v, and ran %q", err, m.runner.argv())
			}
			// Each look says what it waits for, and of each file it is said once.
			waited := []string{"claims.json"}
			if !called {
				waited = append(waited, "node.json")
			}
			for _, name := range waited {
				if line := "waiting for " + name + " in " + m.opts.StateDir + leased; strings.Count(m.said.String(), line) != 1 {
					t.Errorf("it said\n%s\nwant once\n%s", m.said, line)
				}
			}
			m.asItWas(t)
		})
	}
}

// The lock files of the two other locks are removed by their names, and not opened: a
// lease on one is nothing to wait for.
func TestALeaseOnALockFileThatGoesIsNotWaitedFor(t *testing.T) {
	patience(t, 10*time.Second)
	m := changes(t)
	for _, name := range []string{".attach.lock", ".watch.lock"} {
		at := filepath.Join(m.opts.StateDir, name)
		must(t, os.WriteFile(at, nil, 0o600))
		belongs(serviceUID, at)
		lease(t, at)
	}
	must(t, Install(t.Context(), m.opts, m.runner))
	m.finished(t)
	if strings.Contains(m.said.String(), leased) {
		t.Errorf("it said\n%s", m.said)
	}
	for _, name := range []string{".attach.lock", ".watch.lock"} {
		if _, err := os.Lstat(filepath.Join(m.opts.StateDir, name)); !errors.Is(err, os.ErrNotExist) {
			t.Errorf("%s is there: %v", name, err)
		}
	}
}
