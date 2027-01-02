package state

import (
	"errors"
	"os"
	"path/filepath"
	"testing"

	"golang.org/x/sys/unix"
)

// A lock file that is made anew is another file, its owner's alone, which is locked and
// says that it decides before it has the name. The old one decides nothing any more:
// whoever has it open and locked keeps nobody out, and a program that was about to lock
// it finds the new one held.
func TestTheLockFileIsMadeAnew(t *testing.T) {
	dir := rootsTest(t)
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
	before := func(what string) {
		if named, err := os.Lstat(file); err != nil || !os.SameFile(was, named) {
			t.Errorf("the new file had the name before it was %s: %v", what, err)
		}
	}
	flock = func(fd, how int) error {
		if how&unix.LOCK_UN == 0 {
			before("locked")
		} else if named, err := os.Lstat(file); err != nil || os.SameFile(was, named) {
			t.Errorf("the old file was let go before the new one had the name: %v", err)
		}
		return unix.Flock(fd, how)
	}
	whose = func(string, uint32) uint32 { before("marked"); return 0 }
	must(t, s.LockAnew())
	flock, whose = unix.Flock, func(string, uint32) uint32 { return 0 }
	is, err := os.Lstat(file)
	must(t, err)
	if os.SameFile(was, is) || !is.Mode().IsRegular() || is.Mode().Perm() != 0o600 {
		t.Errorf("the lock file is %v, and the same: %t; want another, with mode 0600", is, os.SameFile(was, is))
	}
	if has, want := says(t, dir); has != want {
		t.Errorf("the lock file holds %q, want %q", has, want)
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
	if err := unix.Flock(int(made.Fd()), unix.LOCK_SH|unix.LOCK_NB); err != unix.EWOULDBLOCK {
		t.Errorf("a shared lock on the new file = %v, want it held by one that has it alone", err)
	}
	// Once more, over the one it has made itself, and in a directory that is not root's.
	whose = func(string, uint32) uint32 { return 4242 }
	must(t, s.LockAnew())
	if has, _ := says(t, dir); has != "" {
		t.Errorf("in a directory that is not root's the lock file holds %q", has)
	}
	whose = func(string, uint32) uint32 { return 0 }
	release()
	must(t, Exclusive(dir, func(*Store) error { return nil }))
}

// A new lock file has the mode a lock file has under any mask, and one that does not get
// the name leaves nothing there.
func TestALockFileMadeAnewUnderAnyMask(t *testing.T) {
	dir := rootsTest(t)
	file := filepath.Join(dir, lockFile)
	s, release, err := OccupyNamed(dir)
	must(t, err)
	defer release()
	mask := unix.Umask(0o777)
	err = s.LockAnew()
	unix.Umask(mask)
	must(t, err)
	if is, err := os.Lstat(file); err != nil || is.Mode().Perm() != 0o600 {
		t.Errorf("the lock file is %v, %v, want mode 0600", is, err)
	}

	must(t, os.Remove(file))
	must(t, os.Mkdir(file, 0o700)) // No file takes a directory's name.
	if err := s.LockAnew(); err == nil {
		t.Error("a new lock file has the name of a directory")
	}
	if names, err := s.names(); err != nil || len(names) != 1 {
		t.Errorf("there is %q, %v, want the directory alone", names, err)
	}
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
	// Another program's: two calls of this one take the lock one after the other.
	h, err := takeBoth(d, unix.LOCK_EX, false)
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
