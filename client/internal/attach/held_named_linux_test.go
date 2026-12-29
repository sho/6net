package attach

import (
	"errors"
	"fmt"
	"os"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/state"
)

// The command itself, beside a directory held as a 6net from before the lock
// file holds it: the lock on the directory and nothing on the file. The
// system's lock table names this test's own process, and the refusal says
// so.
func TestAnAttachBesideADirectoryHeldWithoutItsLockFileNamesTheHolder(t *testing.T) {
	newControl(t)
	store := joined(t)
	d, err := os.Open(store.Dir)
	if err != nil {
		t.Fatal(err)
	}
	defer d.Close()
	if err := unix.Flock(int(d.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != nil {
		t.Fatal(err)
	}
	// What the table says of it, as every command reads it.
	var held *state.HeldDirError
	if err := state.Exclusive(store.Dir, func(*state.Store) error { return nil }); !errors.As(err, &held) {
		t.Fatalf("the directory held without its lock file = %v, want a state.HeldDirError", err)
	}
	if held.PID == 0 {
		t.Skip("the system's lock table names nobody for this directory (another device is reported for it than it is locked by)")
	}

	_, err = Run(t.Context(), Options{Dir: store.Dir, NodeID: nodeID, Enrollment: enrollment(), Via: state.ViaEnrollment, Wait: time.Minute},
		Deps{Poll: 10 * time.Millisecond, WatcherWait: 200 * time.Millisecond})
	if !errors.Is(err, ErrNoWatcher) {
		t.Fatalf("run = %v, want ErrNoWatcher", err)
	}
	if code, typed := exitcodes.Of(err); !typed || code != exitcodes.Temporary {
		t.Errorf("the exit code is %d (typed %v), want %d", code, typed, exitcodes.Temporary)
	}
	want := fmt.Sprintf("The system's lock table names process %d (", os.Getpid())
	if text := err.Error(); !strings.Contains(text, want) || !strings.Contains(text, "does not take enrolments") || !strings.Contains(text, "not spent") {
		t.Errorf("the refusal does not name this process as the holder, or lost what it said before:\n%s", text)
	}
	nothingLeft(t, store.Dir)
}
