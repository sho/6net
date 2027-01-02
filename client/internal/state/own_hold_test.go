package state

import (
	"errors"
	"os"
	"path/filepath"
	"runtime"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

// heldByThis checks that everything that takes the directory, or asks for it, finds it held
// by this program, and that none of them makes a lock file there.
func heldByThis(t *testing.T, dir string) {
	t.Helper()
	file := filepath.Join(dir, lockFile)
	_, before := os.Lstat(file)
	store, err := Hold(dir)
	must(t, err)
	defer store.Close()
	_, occupied := Occupy(dir)
	_, _, named := OccupyNamed(dir)
	for name, err := range map[string]error{
		"Occupy": occupied, "OccupyNamed": named, "Lock": store.Lock(),
		"Exclusive": Exclusive(dir, func(*Store) error { return nil }),
		"ExclusiveBeside": ExclusiveBeside(dir, false, "", func(*Store, *PassedOver) (func(func()), error) {
			return nil, nil
		}),
	} {
		if !busy(err) || !errors.Is(err, ErrHeldHere) {
			t.Errorf("%s = %v, want busy, and that this program holds it", name, err)
		}
	}
	for name, ask := range map[string]func() (bool, error){
		"Unoccupied": func() (bool, error) { return Unoccupied(dir) }, "Free": store.Free,
	} {
		if free, err := ask(); free || err != nil {
			t.Errorf("%s = %t, %v, want false", name, free, err)
		}
	}
	if _, after := os.Lstat(file); errors.Is(before, os.ErrNotExist) != errors.Is(after, os.ErrNotExist) {
		t.Errorf("the lock file was %v and is %v: one that is refused makes none", before, after)
	}
}

// anothers is the directory taken by another program of this version, until the test ends:
// by what does not count what this one has. So it is the system's locks that refuse it,
// and that refuse this program what it has.
func anothers(t *testing.T, dir string) error {
	t.Helper()
	d, err := os.Open(dir)
	must(t, err)
	h, err := takeBoth(d, unix.LOCK_EX, false)
	t.Cleanup(func() { h.release(); d.Close() })
	return err
}

// A directory this program has is refused to the rest of this program for as long as it
// has it, also where the system's locks would refuse nobody: the lock file has gone, or
// is another one, and the lock on the directory is not there.
func TestADirectoryThisProgramHasIsRefusedWhateverTheLocksSay(t *testing.T) {
	for name, then := range map[string]func(t *testing.T, file string){
		"with its locks":             nil,
		"the lock file removed":      func(t *testing.T, file string) { must(t, os.Remove(file)) },
		"the lock file another file": func(t *testing.T, file string) { must(t, os.Remove(file)); must(t, os.WriteFile(file, nil, 0o600)) },
	} {
		t.Run(name, func(t *testing.T) {
			_, dir := stateDir(t)
			s, release, err := OccupyNamed(dir)
			must(t, err)
			if then != nil {
				then(t, filepath.Join(dir, lockFile))
				unlock(s.taken.dir)
				// No lock of the system's is left there.
				d, err := os.Open(dir)
				must(t, err)
				h, err := takeBoth(d, unix.LOCK_EX, false)
				if err != nil {
					t.Fatalf("another program = %v: the test set up something else", err)
				}
				h.release()
				d.Close()
				if name == "the lock file removed" {
					must(t, os.Remove(filepath.Join(dir, lockFile)))
				}
			}
			heldByThis(t, dir)
			release()
			for range 2 {
				release, err := Occupy(dir)
				if err != nil {
					t.Fatalf("Occupy once it was let go = %v", err)
				}
				release()
			}
		})
	}
}

// What this program may still do beside a hold of its own.
func TestWhatAHoldOfThisProgramLeavesToIt(t *testing.T) {
	open := func(t *testing.T, dir string) *os.File {
		d, err := os.Open(dir)
		must(t, err)
		t.Cleanup(func() { d.Close() })
		return d
	}
	for name, try := range map[string]func(t *testing.T, dir string){
		"two that only ask": func(t *testing.T, dir string) {
			one, err := take(open(t, dir), unix.LOCK_SH, false)
			must(t, err)
			two, err := take(open(t, dir), unix.LOCK_SH, false)
			if err != nil {
				t.Errorf("a second that only asks = %v", err)
			}
			one.release()
			two.release()
		},
		"a lock asked of the store that has it": func(t *testing.T, dir string) {
			must(t, Exclusive(dir, func(s *Store) error { return s.Lock() }))
			s, err := Hold(dir)
			must(t, err)
			defer s.Close()
			for range 2 {
				if err := s.Lock(); err != nil {
					t.Errorf("Lock = %v", err)
				}
			}
		},
		"the lock file made anew by the one that has it": func(t *testing.T, dir string) {
			s, release, err := OccupyNamed(dir)
			must(t, err)
			defer release()
			for range 2 {
				if err := errors.Join(s.LockAnew(), s.Lock()); err != nil {
					t.Errorf("LockAnew, and Lock = %v", err)
				}
			}
			heldByThis(t, dir)
		},
		"a hold let go twice": func(t *testing.T, dir string) {
			s, release, err := OccupyNamed(dir)
			must(t, err)
			must(t, s.Close())
			again, err := Occupy(dir)
			must(t, err)
			release()
			heldByThis(t, dir)
			again()
		},
		"another directory": func(t *testing.T, dir string) {
			_, release, err := OccupyNamed(dir)
			must(t, err)
			defer release()
			_, other := stateDir(t)
			if free, err := Unoccupied(other); !free || err != nil {
				t.Errorf("Unoccupied of another directory = %t, %v", free, err)
			}
			release, err = Occupy(other)
			if err != nil {
				t.Fatalf("Occupy of another directory = %v", err)
			}
			release()
		},
	} {
		t.Run(name, func(t *testing.T) {
			_, dir := stateDir(t)
			try(t, dir)
			if free, err := Unoccupied(dir); !free || err != nil {
				t.Errorf("Unoccupied after it = %t, %v", free, err)
			}
			release, err := Occupy(dir)
			if err != nil {
				t.Fatalf("Occupy after it = %v", err)
			}
			release()
		})
	}
}

// startingACommand has each lock that is taken from here on stay with a command that is
// being started, until the test ends: it has the same open file again.
func startingACommand(t *testing.T) {
	flock = func(fd, how int) error {
		err := unix.Flock(fd, how)
		if err == nil && how&unix.LOCK_UN == 0 {
			if again, err := unix.Dup(fd); err != nil {
				t.Error(err)
			} else {
				t.Cleanup(func() { unix.Close(again) })
			}
		}
		return err
	}
	t.Cleanup(func() { flock = unix.Flock })
}

// The locks beside the directory's own are free once they are let go too, also while this
// program starts a command.
func TestTheOtherLocksLetGoAreFreeWhileACommandIsStarted(t *testing.T) {
	_, dir := stateDir(t)
	s := &Store{Dir: dir}
	startingACommand(t)
	for range 2 {
		release, err := s.LockAttach()
		if err != nil {
			t.Fatalf("LockAttach = %v", err)
		}
		release()
	}
	for range 2 {
		release, err := s.LockWatch()
		if err != nil {
			t.Fatalf("LockWatch = %v, after one that was let go and a look at it", err)
		}
		if watched, err := s.Watched(); !watched || err != nil {
			t.Errorf("Watched = %t, %v while it is held", watched, err)
		}
		release()
		if watched, err := s.Watched(); watched || err != nil {
			t.Errorf("Watched = %t, %v once it is let go", watched, err)
		}
	}
}

// A lock file that has lost its name is let go too: whoever has it open gets its lock, and
// finds by it that the name leads elsewhere.
func TestALockFileThatLostItsNameIsLetGoWhileACommandIsStarted(t *testing.T) {
	_, dir := stateDir(t)
	file := filepath.Join(dir, lockFile)
	s, release, err := OccupyNamed(dir)
	must(t, err)
	release()
	free := func(f *os.File, what string) {
		t.Helper()
		if err := unix.Flock(int(f.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != nil {
			t.Errorf("a lock on the old file, %s = %v", what, err)
		}
		f.Close()
	}
	old := func() *os.File {
		f, err := os.OpenFile(file, os.O_RDWR, 0)
		must(t, err)
		return f
	}

	startingACommand(t)
	s, release, err = OccupyNamed(dir)
	must(t, err)
	f := old()
	must(t, s.LockAnew())
	free(f, "made anew")
	release()

	// Removed between the moment it is opened and the moment it is locked.
	f = old()
	with, removed := flock, false
	flock = func(fd, how int) error {
		if !removed {
			removed = true
			must(t, os.Remove(file))
		}
		return with(fd, how)
	}
	release, err = Occupy(dir)
	must(t, err)
	free(f, "replaced while it was opened")
	release()
}

// An install has the directory, makes its lock file anew, and lets it go for the daemon it
// starts; the next has it after that, in the same program.
func TestAnInstallHasTheDirectoryAgainAfterItWasLetGo(t *testing.T) {
	_, dir := stateDir(t)
	for range 3 {
		if free, err := Unoccupied(dir); !free || err != nil {
			t.Fatalf("Unoccupied before an install = %t, %v", free, err)
		}
		s, release, err := OccupyNamed(dir)
		must(t, err)
		must(t, s.Lock())
		must(t, s.LockAnew())
		must(t, s.Held())
		release()
		done := make(chan error, 1)
		go func() { done <- Exclusive(dir, func(*Store) error { return nil }) }()
		select {
		case err := <-done:
			must(t, err)
		case <-time.After(10 * time.Second):
			t.Fatal("the daemon does not get the directory")
		}
	}
}

// A hold outlives a panic in the call that took it, where that call had said what the
// directory is let go with. One that had said nothing lets it go, and one that returns
// lets it go with what it answers.
func TestAHoldOutlivesAPanicInTheCallThatTookIt(t *testing.T) {
	_, dir := stateDir(t)
	letGo := func() {}
	keeps := func(release func()) { letGo = release }
	free := func(after string) {
		t.Helper()
		if err := Exclusive(dir, func(*Store) error { return nil }); err != nil {
			t.Errorf("Exclusive after %s = %v", after, err)
		}
	}
	panics := func(fn func(*Store)) {
		t.Helper()
		defer func() {
			if recover() == nil {
				t.Error("the panic did not reach the caller")
			}
		}()
		ExclusiveUntil(dir, func(s *Store) (func(func()), error) { fn(s); panic("in the call") })
	}

	panics(func(s *Store) { s.LetGoAfter(keeps) })
	heldByThis(t, dir)
	letGo()
	free("the hold was let go")

	panics(func(*Store) {})
	free("a panic in a call that had said nothing")

	must(t, ExclusiveUntil(dir, func(s *Store) (func(func()), error) { s.LetGoAfter(keeps); return nil, nil }))
	free("a call that returned")
}

// A hold that its program dropped without letting it go lasts as long as the process does:
// what it was taken for, a node that nobody closed, is still running.
func TestAHoldThatIsDroppedIsNotLetGo(t *testing.T) {
	for name, drop := range map[string]func(dir string) error{
		"Occupy":      func(dir string) error { _, err := Occupy(dir); return err },
		"OccupyNamed": func(dir string) error { _, _, err := OccupyNamed(dir); return err },
		"ExclusiveUntil": func(dir string) error {
			return ExclusiveUntil(dir, func(*Store) (func(func()), error) { return func(func()) {}, nil })
		},
	} {
		t.Run(name, func(t *testing.T) {
			_, dir := stateDir(t)
			must(t, drop(dir))
			for range 20 {
				runtime.GC()
				time.Sleep(5 * time.Millisecond) // What is collected is closed by a goroutine of the runtime's.
			}
			// What another program is told, which has only the system's locks to go by.
			if err := anothers(t, dir); !errors.Is(err, ErrBusy) {
				t.Errorf("another program takes the directory: %v", err)
			}
			heldByThis(t, dir)
		})
	}
}
