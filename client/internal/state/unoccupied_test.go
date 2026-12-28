package state

import (
	"errors"
	"os"
	"path/filepath"
	"testing"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/exitcodes"
)

// Unoccupied says what the lock on a directory would answer, and takes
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
