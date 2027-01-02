package sixnet

import (
	"context"
	"fmt"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/state"
)

// Where a daemon that runs beside another's lock cannot tell who has that lock by now, it
// says so and runs on.
func TestADaemonSaysThatItCannotTellWhoHasTheLock(t *testing.T) {
	lines := make(chan string, 4)
	untold, ended := make(chan state.LockHolder), make(chan error)
	c := Client{Log: func(format string, args ...any) { lines <- fmt.Sprintf(format, args...) }}
	ctx, taken := c.besideAnother(t.Context(), &state.PassedOver{Holder: state.LockHolder{PID: 7, UID: 998}, Untold: untold, Ended: ended})
	says := func(want string) {
		t.Helper()
		select {
		case line := <-lines:
			if line != want {
				t.Errorf("it said\n%s\nwant\n%s", line, want)
			}
		case <-time.After(10 * time.Second):
			t.Fatalf("it did not say %q", want)
		}
	}
	says("process 7, of uid 998, has a lock on the state directory. This daemon holds the directory's lock file, which decides, and runs.")
	const line = "the state directory is locked, and whether by an older 6net is not known: the system's lock table names %s for it. " +
		"This daemon runs on, and does not keep an older 6net from running beside it. Make sure that none does"
	tells(t, untold, state.LockHolder{})
	says(fmt.Sprintf(line, "no process"))
	tells(t, untold, state.LockHolder{PID: 9, UID: 65534, Command: "other"})
	says(fmt.Sprintf(line, "process 9 (other), of uid 65534,"))
	if err := context.Cause(ctx); err != nil {
		t.Errorf("the daemon was ended: %v", err)
	}
	tells(t, ended, nil)
	says("nothing else has a lock on the state directory now. This daemon has it.")
	if err := taken(); err != nil {
		t.Errorf("it was ended for %v", err)
	}
}

// tells gives the daemon what one of the channels it listens on says.
func tells[T any](t *testing.T, to chan<- T, what T) {
	t.Helper()
	select {
	case to <- what:
	case <-time.After(10 * time.Second):
		t.Fatalf("nothing took %v", what)
	}
}
