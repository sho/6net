package enroll

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/state"
)

// What a withdrawal would be refused for is looked for in the directory a
// held store was opened on. A node key with no identity beside it is a
// device whose connection details are missing, and stays that when the
// directory is renamed away and an empty one is put where it was named: read
// by the name, there would be nothing to withdraw, and the key would go.
func TestAWithdrawalIsWorkedOutFromTheDirectoryThatWasOpened(t *testing.T) {
	directories := func(t *testing.T) (keyOnly, empty string) {
		t.Helper()
		base := t.TempDir()
		keyOnly, empty = filepath.Join(base, "key-only"), filepath.Join(base, "empty")
		for _, dir := range []string{keyOnly, empty} {
			if err := os.Mkdir(dir, 0o700); err != nil {
				t.Fatal(err)
			}
		}
		if err := os.Mkdir(filepath.Join(keyOnly, state.TSNetDir), 0o700); err != nil {
			t.Fatal(err)
		}
		return keyOnly, empty
	}
	// swap puts b where a is named, and a aside.
	swap := func(t *testing.T, a, b string) {
		t.Helper()
		if err := os.Rename(a, a+".aside"); err != nil {
			t.Fatal(err)
		}
		if err := os.Rename(b, a); err != nil {
			t.Fatal(err)
		}
	}

	t.Run("a key with no identity, and an empty directory put in its place", func(t *testing.T) {
		keyOnly, empty := directories(t)
		store, err := state.Hold(keyOnly)
		if err != nil {
			t.Fatal(err)
		}
		defer store.Close()
		swap(t, keyOnly, empty)
		if err := Withdrawable(store); err == nil || !strings.Contains(err.Error(), "saved connection details are missing") {
			t.Errorf("Withdrawable = %v, and the directory that was opened holds a key with no identity", err)
		}
		if err := RevokeNode(t.Context(), store); err == nil {
			t.Error("RevokeNode found nothing to withdraw")
		}
		if err := Withdrawable(&state.Store{Dir: keyOnly}); err != nil {
			t.Fatalf("by its name the directory is not empty (%v): the test set up nothing", err)
		}
	})

	t.Run("an empty directory, and a key with no identity put in its place", func(t *testing.T) {
		keyOnly, empty := directories(t)
		store, err := state.Hold(empty)
		if err != nil {
			t.Fatal(err)
		}
		defer store.Close()
		swap(t, empty, keyOnly)
		if err := Withdrawable(store); err != nil {
			t.Errorf("Withdrawable = %v, and the directory that was opened is empty", err)
		}
		if err := Withdrawable(&state.Store{Dir: empty}); err == nil {
			t.Fatal("by its name the directory has no key: the test set up nothing")
		}
	})
}
