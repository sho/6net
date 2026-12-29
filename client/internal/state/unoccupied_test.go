package state

import (
	"errors"
	"os"
	"path/filepath"
	"testing"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/exitcodes"
)

// Unoccupied says what the lock on a directory would answer, and keeps
// nothing: a directory nothing holds is free before and after, one that is
// held is not, and one that is not there is held by nobody and is not made.
func TestUnoccupiedAsksAndTakesNothing(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "state")
	if free, err := Unoccupied(dir); err != nil || !free {
		t.Fatalf("a directory that is not there: free %t, %v", free, err)
	}
	if _, err := os.Lstat(dir); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("asking made the directory: %v", err)
	}

	release, err := Occupy(dir)
	if err != nil {
		t.Fatal(err)
	}
	if free, err := Unoccupied(dir); err != nil || free {
		t.Errorf("a directory a program holds: free %t, %v", free, err)
	}
	release()

	for i := 0; i < 2; i++ {
		if free, err := Unoccupied(dir); err != nil || !free {
			t.Errorf("a directory nothing holds, asked the %d. time: free %t, %v", i+1, free, err)
		}
	}
	// Asked, and not taken: a program can take it straight after.
	again, err := Occupy(dir)
	if err != nil {
		t.Fatalf("the directory after it was asked about: %v", err)
	}
	again()
}

// Two that ask at once do not find each other: the try is shared.
func TestUnoccupiedIsSharedWithAnotherThatAsks(t *testing.T) {
	dir := t.TempDir()
	asking, err := os.Open(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer asking.Close()
	if err := unix.Flock(int(asking.Fd()), unix.LOCK_SH|unix.LOCK_NB); err != nil {
		t.Fatal(err)
	}
	if free, err := Unoccupied(dir); err != nil || !free {
		t.Errorf("beside another that is asking: free %t, %v", free, err)
	}
}

// Unoccupied asks the lock as every program takes it: the lock file and
// then the directory. So it finds a program that has the file and has not
// come to the directory yet, which asking the directory alone would call
// free; it leaves the file where there was none; and a file that is not
// what this makes is refused to it as to everything else.
func TestUnoccupiedAsksTheLockFileAndTheDirectory(t *testing.T) {
	t.Run("a program that holds the file and not yet the directory", func(t *testing.T) {
		_, dir := stateDir(t)
		must(t, Exclusive(dir, func(*Store) error { return nil }))
		f, err := os.OpenFile(filepath.Join(dir, lockFile), os.O_RDWR, 0)
		must(t, err)
		defer f.Close()
		must(t, unix.Flock(int(f.Fd()), unix.LOCK_EX|unix.LOCK_NB))
		if free, err := Unoccupied(dir); free || err != nil {
			t.Errorf("free %t, %v, want a directory that is not free", free, err)
		}
	})
	t.Run("a program from before the file, which holds the directory alone", func(t *testing.T) {
		_, dir := stateDir(t)
		before(t, dir, unix.LOCK_EX)
		if free, err := Unoccupied(dir); free || err != nil {
			t.Errorf("free %t, %v, want a directory that is not free", free, err)
		}
	})
	t.Run("the file is made where there was none, and nothing is kept", func(t *testing.T) {
		_, dir := stateDir(t)
		if free, err := Unoccupied(dir); !free || err != nil {
			t.Fatalf("free %t, %v, want a free directory", free, err)
		}
		info, err := os.Lstat(filepath.Join(dir, lockFile))
		if err != nil || !info.Mode().IsRegular() || info.Mode().Perm() != 0o600 || info.Size() != 0 {
			t.Errorf("the lock file after asking is %v, %v, want an empty file with mode 0600", info, err)
		}
		if onDir, onFile, _ := descriptors(t, dir); onDir != 0 || onFile != 0 {
			t.Errorf("%d descriptors on the directory and %d on its lock file were kept", onDir, onFile)
		}
		must(t, Exclusive(dir, func(*Store) error { return nil }))
	})
	t.Run("a lock file that is not what this makes", func(t *testing.T) {
		_, dir := stateDir(t)
		must(t, os.WriteFile(filepath.Join(dir, lockFile), nil, 0o600))
		must(t, os.Chmod(filepath.Join(dir, lockFile), 0o666))
		free, err := Unoccupied(dir)
		var typed *LockFileError
		if free || !errors.As(err, &typed) || errors.Is(err, ErrBusy) {
			t.Errorf("free %t, %v, want the lock file refused", free, err)
		}
		if code, ok := exitcodes.Of(err); !ok || code != exitcodes.Usage {
			t.Errorf("exit code %d (typed %v), want %d", code, ok, exitcodes.Usage)
		}
	})
	t.Run("a directory it cannot write in, with no file: the directory is asked alone", func(t *testing.T) {
		if os.Geteuid() == 0 {
			t.Skip("root writes where the mode says nobody may")
		}
		_, dir := stateDir(t)
		must(t, os.Chmod(dir, 0o500))
		t.Cleanup(func() { os.Chmod(dir, 0o700) })
		if free, err := Unoccupied(dir); !free || err != nil {
			t.Errorf("free %t, %v, want a free directory", free, err)
		}
		before(t, dir, unix.LOCK_EX)
		if free, err := Unoccupied(dir); free || err != nil {
			t.Errorf("free %t, %v with the directory held, want not free", free, err)
		}
	})
}

// A file system that takes no locks is not a directory that is held, and is
// not one that is free: it is ErrNoLocks, with the exit code that is not
// tried again, as it is at the lock itself.
func TestUnoccupiedOnAFileSystemWithNoLocksIsNoLocks(t *testing.T) {
	dir := t.TempDir()
	back := Answering(unix.ENOLCK)
	free, err := Unoccupied(dir)
	back()
	if free || !errors.Is(err, ErrNoLocks) || errors.Is(err, ErrBusy) {
		t.Fatalf("free %t, %v, want ErrNoLocks", free, err)
	}
	if code, _ := exitcodes.Of(err); code != exitcodes.Usage {
		t.Errorf("exit code %d, want %d", code, exitcodes.Usage)
	}
	// And the system is asked again once the stand-in is gone.
	if free, err := Unoccupied(dir); err != nil || !free {
		t.Errorf("after the stand-in was taken back: free %t, %v", free, err)
	}
}

// A store on a directory that was opened reads and deletes in that
// directory, whatever its name has come to lead to, and writes nothing.
func TestAStoreOnAnOpenedDirectoryClearsWhatIsInItAndNotWhatItsNameLeadsTo(t *testing.T) {
	top := t.TempDir()
	read, other := filepath.Join(top, "read"), filepath.Join(top, "other")
	for _, dir := range []string{read, other} {
		if err := (&Store{Dir: dir}).SaveEnrollment(Enrollment{EnrollmentID: "enr", PreauthKey: "key"}); err != nil {
			t.Fatal(err)
		}
	}
	d, err := os.Open(read)
	if err != nil {
		t.Fatal(err)
	}
	opened := Opened(d, read)
	defer opened.Close()

	// The name is made to lead to the other directory.
	if err := os.Rename(read, read+".away"); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(other, read); err != nil {
		t.Fatal(err)
	}
	if err := opened.ClearEnrollment(); err != nil {
		t.Fatalf("ClearEnrollment: %v", err)
	}
	if _, err := os.Lstat(filepath.Join(read+".away", "enrollment.json")); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("the directory that was opened still holds the enrollment: %v", err)
	}
	if _, err := (&Store{Dir: other}).LoadEnrollment(); err != nil {
		t.Errorf("the directory the name leads to lost its enrollment: %v", err)
	}
	if err := opened.SaveEnrollment(Enrollment{EnrollmentID: "enr", PreauthKey: "key"}); !errors.Is(err, ErrHeldWrites) {
		t.Errorf("a write through an opened directory: %v, want ErrHeldWrites", err)
	}
}
