package state

import (
	"errors"
	"os"
	"path/filepath"
	"testing"

	"golang.org/x/sys/unix"
)

// A lock file that is made anew is another file, empty, its owner's alone and locked,
// and the old one decides nothing any more: whoever has it open and locked keeps
// nobody out, and a program that was about to lock it finds the new one held.
func TestTheLockFileIsMadeAnew(t *testing.T) {
	_, dir := stateDir(t)
	file := filepath.Join(dir, lockFile)
	s, release, err := OccupyNamed(dir)
	must(t, err)
	old, err := os.OpenFile(file, os.O_RDWR, 0)
	must(t, err)
	defer old.Close()
	// What one that was killed has left, and another program's name that is like it.
	left, theirs := filepath.Join(dir, ".."+lockFile[1:]+".7"), filepath.Join(dir, "..lock.old")
	for _, path := range []string{left, theirs} {
		must(t, os.WriteFile(path, nil, 0o600))
	}

	was, err := old.Stat()
	must(t, err)
	t.Cleanup(func() { flock = unix.Flock })
	flock = func(fd, how int) error {
		if named, err := os.Lstat(file); err != nil || !os.SameFile(was, named) {
			t.Errorf("the new file had the name before it was locked: %v", err)
		}
		return unix.Flock(fd, how)
	}
	must(t, s.LockAnew())
	flock = unix.Flock
	is, err := os.Lstat(file)
	must(t, err)
	if os.SameFile(was, is) || !is.Mode().IsRegular() || is.Mode().Perm() != 0o600 || is.Size() != 0 {
		t.Errorf("the lock file is %v, and the same: %t; want another, empty, with mode 0600", is, os.SameFile(was, is))
	}
	if _, err := os.Lstat(left); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("%s: %v, want it gone", left, err)
	}
	if _, err := os.Lstat(theirs); err != nil {
		t.Errorf("%s: %v, want it left", theirs, err)
	}
	if names, err := s.names(); err != nil || len(names) != 2 {
		t.Errorf("there is %q, %v, want the lock file and %s", names, err, theirs)
	}

	must(t, unix.Flock(int(old.Fd()), unix.LOCK_EX|unix.LOCK_NB))
	if err := Exclusive(dir, func(*Store) error { return nil }); !errors.Is(err, ErrBusy) {
		t.Errorf("Exclusive beside the one that made it = %v, want busy", err)
	}
	made, err := os.OpenFile(file, os.O_RDWR, 0)
	must(t, err)
	defer made.Close()
	if err := unix.Flock(int(made.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != unix.EWOULDBLOCK {
		t.Errorf("a lock on the new file = %v, want it held", err)
	}
	// Once more, over the one it has made itself.
	must(t, s.LockAnew())
	release()
	must(t, Exclusive(dir, func(*Store) error { return nil }))
}

// A program that opened the old lock file before the new one had the name does not go
// on with the lock on it: it finds another file by the name, and takes that one.
func TestAProgramThatOpenedTheOldLockFileTakesTheNewOne(t *testing.T) {
	_, dir := stateDir(t)
	s, release, err := OccupyNamed(dir)
	must(t, err)
	made := false
	t.Cleanup(func() { flock = unix.Flock })
	flock = func(fd, how int) error {
		// The other has opened the old one, and is about to lock it.
		if !made {
			made = true
			flock = unix.Flock
			must(t, s.LockAnew())
			release()
		}
		return unix.Flock(fd, how)
	}
	d, err := os.Open(dir)
	must(t, err)
	defer d.Close()
	h, err := take(d, unix.LOCK_EX)
	must(t, err)
	defer h.release()
	if !made || !sameFileAt(d, h.file) {
		t.Errorf("made anew: %t; the lock is on the file by the name: %t", made, sameFileAt(d, h.file))
	}
}

// Only whoever holds the directory makes its lock file anew.
func TestTheLockFileIsMadeAnewByItsHolderAlone(t *testing.T) {
	_, dir := stateDir(t)
	must(t, os.WriteFile(filepath.Join(dir, lockFile), nil, 0o600))
	was, err := os.Lstat(filepath.Join(dir, lockFile))
	must(t, err)
	s, err := Hold(dir)
	must(t, err)
	defer s.Close()
	for _, s := range []*Store{{Dir: dir}, s} {
		if err := s.LockAnew(); err == nil {
			t.Error("LockAnew passed on a store that holds no lock")
		}
	}
	if is, err := os.Lstat(filepath.Join(dir, lockFile)); err != nil || !os.SameFile(was, is) {
		t.Errorf("the lock file is %v, %v, want the one that was there", is, err)
	}
}
