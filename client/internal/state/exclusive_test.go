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
