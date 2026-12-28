package enroll

import (
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/state"
)

// busyControl answers every attach that it is busy, after took, and asks to
// be left alone for the seconds retryAfter names. It says how many asks came.
func busyControl(t *testing.T, took time.Duration, retryAfter string) (*httptest.Server, func() int) {
	t.Helper()
	var asks atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		asks.Add(1)
		select {
		case <-time.After(took):
		case <-r.Context().Done():
			return
		}
		w.Header().Set("Retry-After", retryAfter)
		w.WriteHeader(http.StatusServiceUnavailable)
		_, _ = io.WriteString(w, `{"error":"retry"}`)
	}))
	t.Cleanup(server.Close)
	return server, func() int { return int(asks.Load()) }
}

// The whole of an attach, every ask and every wait between them, is inside
// the time one ask is given. A daemon does this for a command that waits a
// minute for its answer: an attach that went on asking past that would be
// reported by the command as one that may have been spent, when every answer
// said that nothing was.
func TestAttachAsksAgainOnlyInsideTheTimeOneAskHas(t *testing.T) {
	if attachWhole != exchangeTimeout {
		t.Errorf("an attach may take %s in all, and one ask %s; a command waits for the one", attachWhole, exchangeTimeout)
	}
	// With the answers a busy control plane gives, five seconds in and five
	// to be left alone, three asks fit and a fourth does not.
	asks, spent := 0, time.Duration(0)
	for asks < attachTries {
		asks, spent = asks+1, spent+5*time.Second
		if attachWhole-spent < attachPauseMost+attachAskLeast {
			break
		}
		spent += attachPauseMost
	}
	if asks != 3 || spent != 25*time.Second || attachTries != 4 {
		t.Errorf("%d asks in %s, of %d at most; the README says three in 25 seconds, of four", asks, spent, attachTries)
	}

	for name, c := range map[string]struct {
		took       time.Duration
		retryAfter string
		whole      time.Duration
		least      time.Duration
		asks       int
	}{
		// 0 to 0.3 s, a second's wait, 1.3 to 1.6 s: 0.9 s are left, and
		// another ask needs the second's wait and 0.5 s.
		"it stops asking when the time left is not a wait and an ask": {
			took: 300 * time.Millisecond, retryAfter: "1", whole: 2500 * time.Millisecond, least: 500 * time.Millisecond, asks: 2,
		},
		// One ask used nearly all of it.
		"one ask that took most of the time is the only one": {
			took: 700 * time.Millisecond, retryAfter: "1", whole: time.Second, least: 100 * time.Millisecond, asks: 1,
		},
		// Time for every ask: the count is what ends it.
		"with time for all of them it asks four times": {
			took: 10 * time.Millisecond, retryAfter: "0", whole: 30 * time.Second, least: time.Second, asks: attachTries,
		},
	} {
		t.Run(name, func(t *testing.T) {
			server, at := busyControl(t, c.took, c.retryAfter)

			began := time.Now()
			_, err := attachWithin(t.Context(), server.Client(), server.URL, attachIdentity(), attachEnrollment(), c.whole, c.least)
			took := time.Since(began)

			var refused *AttachError
			if !errors.As(err, &refused) || !refused.Busy() {
				t.Fatalf("attach = %v, want the busy answer it was last given", err)
			}
			if at() != c.asks {
				t.Fatalf("asked %d times in %s, want %d", at(), took, c.asks)
			}
			if took > c.whole {
				t.Fatalf("the attach took %s, want it inside %s", took, c.whole)
			}
			// It ends on an answer, so it settles that nothing was spent and
			// is one to try again on.
			if !Unspent(err) {
				t.Fatalf("attach = %v, want an answer that settles that nothing was spent", err)
			}
			if code, _ := exitcodes.Of(err); code != exitcodes.Temporary {
				t.Fatalf("exit = %d, want %d", code, exitcodes.Temporary)
			}
		})
	}

	// An ask that the time runs out on is cut off there, and that settles
	// nothing: it was sent and not answered.
	t.Run("an ask is given no longer than the time that is left", func(t *testing.T) {
		server, at := busyControl(t, 5*time.Second, "0")

		began := time.Now()
		_, err := attachWithin(t.Context(), server.Client(), server.URL, attachIdentity(), attachEnrollment(), 500*time.Millisecond, 100*time.Millisecond)
		took := time.Since(began)

		if err == nil || Unspent(err) || at() != 1 {
			t.Fatalf("attach = %v after %d ask(s), want one ask that was not answered and settles nothing", err, at())
		}
		if took > 3*time.Second {
			t.Fatalf("the attach took %s, want it cut off at half a second", took)
		}
	})
}

// A control plane that is busy every time wrote nothing down, so the claim
// that was recorded before the enrolment was presented is taken back: left
// there, `6net logout` would treat a device nobody else holds as shared. A
// claim that was on record before is not this attach's to take back.
func TestABusyGiveUpTakesBackTheClaimItRecorded(t *testing.T) {
	server, at := busyControl(t, 0, "0")

	store := &state.Store{Dir: t.TempDir()}
	if err := store.StartClaims("node-1", state.Claim{Via: state.ViaLogin, EnrollmentID: "enrollment-1"}); err != nil {
		t.Fatal(err)
	}
	_, err := Spend(t.Context(), server.Client(), server.URL, store, attachIdentity(), "node-1", attachEnrollment(), state.ViaEnrollment, attachNow)
	var refused *AttachError
	if !errors.As(err, &refused) || !refused.Busy() || at() != attachTries {
		t.Fatalf("spend = %v after %d ask(s), want the busy answer after %d", err, at(), attachTries)
	}
	claims, err := store.LoadClaims("node-1")
	if err != nil || len(claims) != 1 || claims[0].Via != state.ViaLogin {
		t.Fatalf("claims = %+v, %v; want only the one the device had", claims, err)
	}
	if !store.OnlyLogin("node-1") {
		t.Fatal("an attach the control plane never took left a claim nobody holds")
	}

	// The same enrolment presented again, as the message says to, finds its
	// own earlier claim only if an attempt left one: here none did, and a
	// second give-up leaves the record as it was again.
	if _, err := Spend(t.Context(), server.Client(), server.URL, store, attachIdentity(), "node-1", attachEnrollment(), state.ViaEnrollment, attachNow); err == nil {
		t.Fatal("spend succeeded on a busy control plane")
	}
	if claims, err := store.LoadClaims("node-1"); err != nil || len(claims) != 1 {
		t.Fatalf("claims after a second give-up = %+v, %v", claims, err)
	}
}
