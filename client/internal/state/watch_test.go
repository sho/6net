package state

import (
	"errors"
	"os"
	"path/filepath"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

// The lock that says a program takes handoffs is held by that program and
// read by a command, which takes nothing and makes nothing.
func TestTheWatchLockSaysAProgramTakesHandoffsForAsLongAsItIsHeld(t *testing.T) {
	_, dir := stateDir(t)
	daemon, command := &Store{Dir: dir}, &Store{Dir: dir}

	if watched, err := command.Watched(); watched || err != nil {
		t.Fatalf("Watched = %v, %v in a directory no daemon was ever on", watched, err)
	}
	if entries, err := os.ReadDir(dir); err != nil || len(entries) != 0 {
		t.Fatalf("looking made something: %v, %v", entries, err)
	}

	release, err := daemon.LockWatch()
	if err != nil {
		t.Fatal(err)
	}
	for range 2 {
		if watched, err := command.Watched(); !watched || err != nil {
			t.Fatalf("Watched = %v, %v with the lock held", watched, err)
		}
	}
	info, err := os.Lstat(filepath.Join(dir, watchLockFile))
	if err != nil || !info.Mode().IsRegular() || info.Mode().Perm() != filePerm || info.Size() != 0 {
		t.Errorf("the lock file is %v, %v, want an empty file for its owner alone", info, err)
	}

	release()
	if watched, err := command.Watched(); watched || err != nil {
		t.Errorf("Watched = %v, %v after the daemon let go", watched, err)
	}
	// The file stays, and says nothing by being there.
	if _, err := os.Lstat(filepath.Join(dir, watchLockFile)); err != nil {
		t.Errorf("the lock file: %v", err)
	}
	again, err := daemon.LockWatch()
	if err != nil {
		t.Fatalf("a daemon that starts again = %v", err)
	}
	again()
}

// Two commands that look at once do not each take the other for a daemon,
// and a daemon that starts while a command is looking waits out the look.
func TestALookAtTheWatchLockIsNotADaemon(t *testing.T) {
	_, dir := stateDir(t)
	store := &Store{Dir: dir}
	release, err := store.LockWatch()
	if err != nil {
		t.Fatal(err)
	}
	release()

	look, err := os.Open(filepath.Join(dir, watchLockFile))
	if err != nil {
		t.Fatal(err)
	}
	defer look.Close()
	if err := unix.Flock(int(look.Fd()), unix.LOCK_SH|unix.LOCK_NB); err != nil {
		t.Fatal(err)
	}
	if watched, err := store.Watched(); watched || err != nil {
		t.Errorf("Watched = %v, %v beside another command's look, want false", watched, err)
	}

	go func() {
		time.Sleep(100 * time.Millisecond)
		look.Close()
	}()
	started := time.Now()
	release, err = store.LockWatch()
	if err != nil {
		t.Fatalf("a daemon starting during a command's look = %v, want it to wait the look out", err)
	}
	defer release()
	if elapsed := time.Since(started); elapsed < 50*time.Millisecond {
		t.Errorf("the lock was taken after %s, beside the look", elapsed)
	}
}

// One program at a time says it takes handoffs, and a second is told so
// after a bounded wait.
func TestTheWatchLockIsOneProgramsAtATime(t *testing.T) {
	_, dir := stateDir(t)
	release, err := (&Store{Dir: dir}).LockWatch()
	if err != nil {
		t.Fatal(err)
	}
	defer release()
	started := time.Now()
	if _, err := (&Store{Dir: dir}).LockWatch(); err == nil {
		t.Fatal("a second program took the lock")
	}
	if elapsed := time.Since(started); elapsed > 10*time.Second {
		t.Errorf("the second program waited %s", elapsed)
	}
}

// The daemon takes the lock in the directory it holds, whatever the
// directory's name has come to lead to.
func TestTheWatchLockIsInTheDirectoryThatIsHeld(t *testing.T) {
	base, dir := stateDir(t)
	moved := filepath.Join(base, "moved")
	err := Exclusive(dir, func(held *Store) error {
		if err := os.Rename(dir, moved); err != nil {
			return err
		}
		if err := os.Mkdir(dir, dirPerm); err != nil {
			return err
		}
		release, err := held.LockWatch()
		if err != nil {
			return err
		}
		defer release()
		if _, err := os.Lstat(filepath.Join(moved, watchLockFile)); err != nil {
			t.Errorf("the lock is not in the directory that is held: %v", err)
		}
		if _, err := os.Lstat(filepath.Join(dir, watchLockFile)); !errors.Is(err, os.ErrNotExist) {
			t.Errorf("a lock was made in the directory put in its place: %v", err)
		}
		if watched, err := (&Store{Dir: moved}).Watched(); !watched || err != nil {
			t.Errorf("Watched on the held directory = %v, %v", watched, err)
		}
		if watched, err := (&Store{Dir: dir}).Watched(); watched || err != nil {
			t.Errorf("Watched on the directory put in its place = %v, %v", watched, err)
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
}

// A link where the lock file goes is followed by neither side: it says
// nothing about the directory it is in.
func TestALinkWhereTheWatchLockGoesIsNotFollowed(t *testing.T) {
	base, dir := stateDir(t)
	elsewhere := filepath.Join(base, "elsewhere")
	if err := os.WriteFile(elsewhere, nil, filePerm); err != nil {
		t.Fatal(err)
	}
	held, err := os.Open(elsewhere)
	if err != nil {
		t.Fatal(err)
	}
	defer held.Close()
	if err := unix.Flock(int(held.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(elsewhere, filepath.Join(dir, watchLockFile)); err != nil {
		t.Fatal(err)
	}
	store := &Store{Dir: dir}
	if watched, err := store.Watched(); watched || err == nil {
		t.Errorf("Watched = %v, %v through a link to a file that is locked, want an error and no daemon", watched, err)
	}
	if _, err := store.LockWatch(); err == nil {
		t.Error("the lock was taken through a link")
	}

	// Nor through a link to a file nothing has locked, which could be
	// taken, or to a place where there is no file, which would be made.
	for name, target := range map[string]string{"a file that is free": filepath.Join(base, "free"), "nothing": filepath.Join(base, "absent")} {
		if name != "nothing" {
			if err := os.WriteFile(target, nil, filePerm); err != nil {
				t.Fatal(err)
			}
		}
		if err := os.Remove(filepath.Join(dir, watchLockFile)); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink(target, filepath.Join(dir, watchLockFile)); err != nil {
			t.Fatal(err)
		}
		release, err := store.LockWatch()
		if err == nil {
			release()
			t.Errorf("a link to %s: the lock was taken through it", name)
		}
		if watched, err := store.Watched(); watched || err == nil {
			t.Errorf("a link to %s: Watched = %v, %v, want an error and no daemon", name, watched, err)
		}
	}
	if _, err := os.Lstat(filepath.Join(base, "absent")); err == nil {
		t.Error("a file was made where the link leads")
	}
}

// A directory that is another account's, or named by a link, has no lock
// made in it by this one.
func TestTheWatchLockIsNotMadeInAnotherAccountsDirectory(t *testing.T) {
	base, dir := stateDir(t)
	back := As(os.Geteuid() + 1)
	_, err := (&Store{Dir: dir}).LockWatch()
	back()
	var other *OtherOwnerError
	if !errors.As(err, &other) {
		t.Errorf("LockWatch in another account's directory = %v, want OtherOwnerError", err)
	}
	link := filepath.Join(base, "link")
	if err := os.Symlink(dir, link); err != nil {
		t.Fatal(err)
	}
	if _, err := (&Store{Dir: link}).LockWatch(); !errors.Is(err, ErrLinkedDir) {
		t.Errorf("LockWatch in a directory named by a link = %v, want ErrLinkedDir", err)
	}
	if entries, err := os.ReadDir(dir); err != nil || len(entries) != 0 {
		t.Errorf("something was made: %v, %v", entries, err)
	}
}
