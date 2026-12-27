package state

import (
	"errors"
	"os"
	"path/filepath"
	"testing"
)

// A state directory belongs to the account its daemon runs as. A command run
// as another account, root included, is told whose it is before it has written
// anything there.
func TestAStateDirectoryThatIsAnotherAccountsIsSaidToBe(t *testing.T) {
	dir := t.TempDir()
	if err := OwnedByAnother(dir); err != nil {
		t.Fatalf("this account's own directory = %v", err)
	}
	if err := OwnedByAnother(filepath.Join(dir, "missing")); err != nil {
		t.Fatalf("a directory that is not there = %v", err)
	}

	// As another account would see it.
	euid = func() int { return os.Geteuid() + 1 }
	t.Cleanup(func() { euid = os.Geteuid })

	var other *OtherOwnerError
	if err := OwnedByAnother(dir); !errors.As(err, &other) || other.UID != os.Geteuid() || other.Dir != dir {
		t.Fatalf("another account's directory = %v", err)
	}
	ran := false
	err := Exclusive(dir, func(*Store) error { ran = true; return nil })
	if !errors.As(err, &other) || ran {
		t.Fatalf("exclusive = %v, ran %t: want the directory refused as another account's", err, ran)
	}
}

// Whose a link is says nothing about whose the directory it leads to is: root
// can make a link to a service account's state directory, and the link is
// root's. So the directory is opened without following a link and its owner is
// read from what was opened, and nothing is written through a link or into a
// directory that is another account's. The lock is the first thing an attach
// writes.
func TestNothingIsWrittenThroughALinkOrIntoAnotherAccountsDirectory(t *testing.T) {
	target := t.TempDir()
	link := filepath.Join(t.TempDir(), "state")
	if err := os.Symlink(target, link); err != nil {
		t.Fatal(err)
	}
	empty := func(t *testing.T) {
		t.Helper()
		if entries, err := os.ReadDir(target); err != nil || len(entries) != 0 {
			t.Fatalf("the directory holds %d file(s), %v: something was written there", len(entries), err)
		}
	}

	t.Run("a link to a directory", func(t *testing.T) {
		if err := OwnedByAnother(link); !errors.Is(err, ErrLinkedDir) {
			t.Fatalf("owned by another = %v, want %v", err, ErrLinkedDir)
		}
		release, err := (&Store{Dir: link}).LockAttach()
		if !errors.Is(err, ErrLinkedDir) {
			if release != nil {
				release()
			}
			t.Fatalf("lock = %v, want %v", err, ErrLinkedDir)
		}
		empty(t)
	})

	t.Run("a directory that is another account's", func(t *testing.T) {
		euid = func() int { return os.Geteuid() + 1 }
		t.Cleanup(func() { euid = os.Geteuid })

		var other *OtherOwnerError
		release, err := (&Store{Dir: target}).LockAttach()
		if !errors.As(err, &other) || other.UID != os.Geteuid() {
			if release != nil {
				release()
			}
			t.Fatalf("lock = %v, want the directory refused as another account's", err)
		}
		empty(t)
	})

	t.Run("this account's own directory", func(t *testing.T) {
		release, err := (&Store{Dir: target}).LockAttach()
		if err != nil {
			t.Fatal(err)
		}
		release()
		info, err := os.Lstat(filepath.Join(target, attachLockFile))
		if err != nil || !info.Mode().IsRegular() || info.Mode().Perm() != filePerm {
			t.Fatalf("the lock = %v, %v: want a private file", info, err)
		}
	})
}
