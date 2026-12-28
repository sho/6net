package attach

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/overlayhttp"
	"github.com/sho/6net/client/internal/state"
)

// The origin a device holds and the one an enrolment is brought with. A
// device that joined with `6net login` holds the accounts service's, and an
// organization of another tenant gives its enrolment with its own: one 6net,
// two origins.
const (
	heldOrigin    = "https://login.example"
	broughtOrigin = "https://control.example"
)

// joinedAt is a device on 6net that holds origin.
func joinedAt(t *testing.T, origin string) (*state.Store, state.Node) {
	t.Helper()
	store := joined(t)
	node, err := store.LoadNode()
	if err != nil {
		t.Fatal(err)
	}
	node.Origin = origin
	if err := store.SaveNode(node); err != nil {
		t.Fatal(err)
	}
	return store, node
}

func broughtWith(origin string) state.Enrollment {
	e := enrollment()
	e.Origin = origin
	return e
}

// An enrolment brought with another origin than the device holds is for the
// same 6net, by its head and its gateway's certificates, and is presented.
// The device keeps the origin it had.
func TestAnEnrolmentBroughtWithAnotherOriginIsPresented(t *testing.T) {
	attached := Result{NodeID: "00000000-0000-4000-8000-0000000000a1", NetworkID: "00000000-0000-4000-8000-0000000000b2"}

	t.Run("with no daemon", func(t *testing.T) {
		c := newControl(t)
		store, was := joinedAt(t, heldOrigin)
		var opened atomic.Int32
		result, err := Run(t.Context(), Options{Dir: store.Dir, NodeID: nodeID, Enrollment: broughtWith(broughtOrigin), Via: state.ViaEnrollment}, Deps{Session: sessionAt(c, &opened)})
		if err != nil || result != attached {
			t.Fatalf("run = %+v, %v", result, err)
		}
		if c.calls.Load() != 1 {
			t.Fatalf("the enrolment was presented %d time(s)", c.calls.Load())
		}
		if after, err := store.LoadNode(); err != nil || after != was {
			t.Fatalf("the identity changed: %+v, %v", after, err)
		}
		noSecretOnDisk(t, store.Dir)
	})

	t.Run("by the daemon", func(t *testing.T) {
		c := newControl(t)
		store, was := joinedAt(t, heldOrigin)
		hold(t, store.Dir)
		ticks, _ := daemon(t, store, c)
		go func() {
			for {
				select {
				case ticks <- time.Now():
					time.Sleep(5 * time.Millisecond)
				case <-t.Context().Done():
					return
				}
			}
		}()
		want := attached
		want.Daemon = true
		result, err := Run(t.Context(), Options{Dir: store.Dir, NodeID: nodeID, Enrollment: broughtWith(broughtOrigin), Via: state.ViaEnrollment, Wait: 20 * time.Second},
			Deps{Poll: 5 * time.Millisecond, Session: func(context.Context, enroll.Env, state.Node) (string, overlayhttp.Client, func(), error) {
				t.Error("a second session was brought up beside the daemon's")
				return "", nil, nil, errors.New("no")
			}})
		if err != nil || result != want {
			t.Fatalf("run = %+v, %v", result, err)
		}
		if c.calls.Load() != 1 {
			t.Fatalf("the enrolment was presented %d time(s)", c.calls.Load())
		}
		if after, err := store.LoadNode(); err != nil || after != was {
			t.Fatalf("the identity changed: %+v, %v", after, err)
		}
		noSecretOnDisk(t, store.Dir)
	})

	// Another 6net is still another 6net, whatever origin comes with it.
	t.Run("and another head is refused with either origin", func(t *testing.T) {
		for _, origin := range []string{heldOrigin, broughtOrigin} {
			c := newControl(t)
			store, _ := joinedAt(t, heldOrigin)
			e := broughtWith(origin)
			e.HeadURL = "https://head.elsewhere.example"
			var opened atomic.Int32
			_, err := Run(t.Context(), Options{Dir: store.Dir, NodeID: nodeID, Enrollment: e, Via: state.ViaEnrollment}, Deps{Session: sessionAt(c, &opened)})
			if !errors.Is(err, enroll.ErrOtherInstallation) || c.calls.Load() != 0 {
				t.Fatalf("brought with %s: run = %v, presented %d time(s)", origin, err, c.calls.Load())
			}
		}
	})
}

// A command from before the origin was left out of the handoff writes it in.
// This daemon takes such a handoff, origin and all, and presents it: it does
// not compare the origin, and what an older command left is not lost.
func TestDaemon_AHandoffFromAnOlderCommandThatNamesAnOriginIsPresented(t *testing.T) {
	for name, origin := range map[string]string{"another origin than the device holds": broughtOrigin, "the device's own": heldOrigin} {
		t.Run(name, func(t *testing.T) {
			c := newControl(t)
			store, _ := joinedAt(t, heldOrigin)
			older := request()
			older.Enrollment = older.Enrollment.ForAttach()
			older.Enrollment.Origin = origin
			raw, err := json.Marshal(older)
			if err != nil {
				t.Fatal(err)
			}
			// As the file, and not through OfferAttach, which leaves it out.
			if err := os.WriteFile(filepath.Join(store.Dir, "attach.json"), raw, 0o600); err != nil {
				t.Fatal(err)
			}
			Watcher{Store: store, HTTP: c.Client(), BaseURL: c.URL, Log: func(string, ...any) {}}.Once(t.Context())

			outcome, err := store.LoadAttachOutcome()
			if err != nil {
				t.Fatal(err)
			}
			if outcome.Result != state.AttachAttached || c.calls.Load() != 1 {
				t.Fatalf("outcome = %s %q, presented %d time(s)", outcome.Result, outcome.Reason, c.calls.Load())
			}
			noSecretOnDisk(t, store.Dir)
		})
	}
}
