package sixnet

import (
	"context"
	"errors"
	"fmt"
	"testing"
	"testing/synctest"
	"time"

	"github.com/sho/6net/client/internal/serve"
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

// What ends the daemon for another 6net is the cause of its context, by a type of its own.
func TestTheCauseSaysThatTheDaemonEndedForAnother(t *testing.T) {
	ended := make(chan error, 1)
	ctx, taken := Client{}.besideAnother(t.Context(), &state.PassedOver{Ended: ended})
	held := &state.HeldDirError{Dir: "/var/lib/6net", PID: 9}
	ended <- held
	select {
	case <-ctx.Done():
	case <-time.After(10 * time.Second):
		t.Fatal("the daemon was not ended")
	}
	if cause := new(serve.ForAnother); !errors.As(context.Cause(ctx), cause) || cause.Err != error(held) {
		t.Errorf("the cause is %#v, want a serve.ForAnother with what was found", context.Cause(ctx))
	}
	if err := taken(); err != error(held) {
		t.Errorf("it was ended for %v, want %v", err, held)
	}
}

// Another 6net that is found as the daemon is stopped has the directory all the same.
func TestWhatIsFoundBesideAStopCounts(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		ended := make(chan error, 1)
		ctx, stop := context.WithCancel(t.Context())
		_, taken := Client{}.besideAnother(ctx, &state.PassedOver{Ended: ended})
		stop()
		synctest.Wait() // The stop has been seen.
		held := &state.HeldDirError{Dir: "/var/lib/6net", PID: 9}
		ended <- held
		if err := taken(); err != error(held) {
			t.Errorf("it was ended for %v, want %v", err, held)
		}
	})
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
