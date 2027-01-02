package sixnet

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/attach"
	"github.com/sho/6net/client/internal/state"
)

// inTheWay keeps a handoff from being taken: what it is renamed to is a
// directory with something in it. mended takes that away.
func inTheWay(t *testing.T, c Client) (mended func()) {
	t.Helper()
	taken := filepath.Join(c.Dir, ".attach.taken")
	if err := errors.Join(os.Mkdir(taken, 0o700), os.WriteFile(filepath.Join(taken, "x"), nil, 0o600)); err != nil {
		t.Fatal(err)
	}
	return func() {
		if err := os.RemoveAll(taken); err != nil {
			t.Error(err)
		}
	}
}

// logged is what a daemon said.
type logged struct {
	mu   sync.Mutex
	text strings.Builder
}

func (l *logged) logf(format string, args ...any) {
	l.mu.Lock()
	defer l.mu.Unlock()
	fmt.Fprintf(&l.text, format+"\n", args...)
}
func (l *logged) String() string { l.mu.Lock(); defer l.mu.Unlock(); return l.text.String() }

// A daemon that cannot take away what was left before its start starts all the
// same, does not say that it takes enrolments, and names the file. A command then
// leaves nothing, and what was left is not touched.
func TestADaemonThatCannotTakeAwayAnEarlierEnrolmentTakesNone(t *testing.T) {
	c, e := deviceWithANode(t)
	if err := c.store().OfferAttach(leftBy("00000000-0000-4000-8000-00000000d001", e)); err != nil {
		t.Fatal(err)
	}
	inTheWay(t, c)
	file := filepath.Join(c.Dir, "attach.json")
	was, err := os.ReadFile(file)
	if err != nil {
		t.Fatal(err)
	}
	said := &logged{}
	c.Log = said.logf
	daemonWhoseNodeFails(t, c, func() {
		if watched, err := c.store().Watched(); err != nil || watched {
			t.Errorf("the daemon says that it takes enrolments: %t, %v", watched, err)
		}
		_, err := attach.Run(t.Context(), attach.Options{Dir: c.Dir, NodeID: handoffNode, Enrollment: e, Via: state.ViaEnrollment, Wait: 100 * time.Millisecond},
			attach.Deps{Poll: 5 * time.Millisecond, WatcherWait: 20 * time.Millisecond})
		if !errors.Is(err, attach.ErrNoWatcher) {
			t.Errorf("a command ended with %v, want %v", err, attach.ErrNoWatcher)
		}
	})
	if now, err := os.ReadFile(file); err != nil || string(now) != string(was) {
		t.Errorf("what was left is now %q, %v", now, err)
	}
	if !strings.Contains(said.String(), "what was left in "+file+" and "+filepath.Join(c.Dir, ".attach.taken")+" before") || strings.Contains(said.String(), e.Nonce) {
		t.Errorf("the daemon said %q", said)
	}
}

// What an enrolment is renamed to as it is taken is in a daemon's way where no
// enrolment waits: it takes none, and names that one alone. What is in it stays.
func TestADaemonThatCouldTakeNoEnrolmentSaysSo(t *testing.T) {
	c, _ := deviceWithANode(t)
	inTheWay(t, c)
	said := &logged{}
	c.Log = said.logf
	daemonWhoseNodeFails(t, c, func() {
		if watched, err := c.store().Watched(); err != nil || watched {
			t.Errorf("the daemon says that it takes enrolments: %t, %v", watched, err)
		}
	})
	if taken := filepath.Join(c.Dir, ".attach.taken"); !strings.Contains(said.String(), "what was left in "+taken+" before") {
		t.Errorf("the daemon said %q, want that %s is in the way", said, taken)
	}
	if !strings.Contains(said.String(), "attach: removing .attach.taken: ") {
		t.Errorf("the daemon said %q, want the error that kept it there", said)
	}
	if _, err := os.Lstat(filepath.Join(c.Dir, ".attach.taken", "x")); err != nil {
		t.Errorf("what was in the way: %v", err)
	}
}

// The status of a daemon that takes no enrolments says so and why, for as long as
// it runs, and it does not come to take them while it does. The next daemon's says
// nothing of it.
func TestTheStatusOfADaemonThatTakesNoEnrolments(t *testing.T) {
	for reason, prepare := range map[string]func(*testing.T, Client) (mend func()){
		EnrollmentsLeftOver: inTheWay,
		EnrollmentsNotAnnounced: func(t *testing.T, c Client) func() {
			lock := filepath.Join(c.Dir, ".watch.lock")
			if err := os.Mkdir(lock, 0o700); err != nil {
				t.Fatal(err)
			}
			return func() {
				if err := os.Remove(lock); err != nil {
					t.Error(err)
				}
			}
		},
	} {
		t.Run(reason, func(t *testing.T) {
			c, e := deviceWithANode(t)
			offer := func() {
				if err := c.store().OfferAttach(leftBy("00000000-0000-4000-8000-00000000d001", e)); err != nil {
					t.Error(err)
				}
			}
			if reason == EnrollmentsLeftOver {
				offer()
			}
			mend := prepare(t, c)
			if reason == EnrollmentsNotAnnounced {
				// What a daemon that was killed had taken.
				if err := os.WriteFile(filepath.Join(c.Dir, ".attach.taken"), []byte(e.Nonce), 0o600); err != nil {
					t.Fatal(err)
				}
			}
			// It is put right as soon as the daemon has said it, and a daemon that
			// looked would find an enrolment that it can take.
			c.Log = func(format string, _ ...any) {
				switch {
				case strings.HasPrefix(format, "this daemon takes no enrolment"):
					mend()
				case strings.HasPrefix(format, "this daemon cannot say"):
					mend()
					offer()
				}
			}
			stopped := waitForAPlace(t, c)
			time.Sleep(50 * time.Millisecond) // It would have looked at once.
			if !handoffWaits(c) {
				t.Error("the daemon took an enrolment")
			}
			if _, err := os.Lstat(filepath.Join(c.Dir, ".attach.taken")); !errors.Is(err, os.ErrNotExist) {
				t.Errorf("what an earlier daemon had taken is still there: %v", err)
			}
			got, err := c.Status()
			if want := (&EnrollmentsStatus{Reason: reason}); err != nil || !reflect.DeepEqual(got.Enrollments, want) {
				t.Errorf("status = %+v, %v; want %+v", got.Enrollments, err, want)
			}

			stopped()
			if got, err := c.Status(); err != nil || got.Stopped == nil || got.Enrollments != nil {
				t.Errorf("the status of the daemon that stopped = %+v, %v", got, err)
			}

			c.Log = nil
			waitForAPlace(t, c)
			if got, err := c.store().LoadStatus(); err != nil || got.Enrollments != nil {
				t.Errorf("the next daemon's status.json = %+v, %v", got.Enrollments, err)
			}
			if handoffWaits(c) {
				t.Error("the next daemon left the enrolment there")
			}
		})
	}
}
