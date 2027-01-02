package sixnet

import (
	"context"
	"errors"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/attach"
	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/serve"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
)

// waitingDaemon runs a daemon on a joined device that the head gives no
// address, and returns once it has said that it waits. The daemon is stopped,
// and waited for, when the test ends.
func waitingDaemon(t *testing.T) (Client, state.Node, Enrollment) {
	t.Helper()
	const nodeID = "6f1c2d3e-4a5b-4c6d-8e7f-a1b2c3d4e5f6"
	e := fixture(t)
	e.EnrollmentID = "7a2d3e4f-5b6c-4d7e-9f8a-b2c3d4e5f6a7"
	e.Origin = "https://control.example"

	c := Client{Dir: t.TempDir()}
	node := state.Node{NodeID: nodeID, NodeCredential: "the-nodes-own-credential", Origin: "https://control.example",
		HeadURL: "https://head.example", Hostname: "box", GatewayAddr: "fd06:6e7:0:9::1", GatewayPort: 443, CAPEM: e.GatewayCA, LastRevision: 3}
	if err := c.store().SaveNode(node); err != nil {
		t.Fatal(err)
	}
	if err := c.store().StartClaims(nodeID, state.Claim{Via: state.ViaLogin, EnrollmentID: "5e0b1c2d-3f4a-4b5c-8d6e-f0a1b2c3d4e5"}); err != nil {
		t.Fatal(err)
	}

	waitForAPlace(t, c)
	return c, node, e
}

// waitForAPlace runs the daemon of waitingDaemon on a device's directory.
func waitForAPlace(t *testing.T, c Client) (stopped func()) {
	t.Helper()
	// What a daemon before it wrote says the same once its last word is taken out,
	// which is the first thing that this one does.
	before, err := c.store().LoadStatus()
	if err != nil && !errors.Is(err, state.ErrNoStatus) {
		t.Fatal(err)
	}
	ctx, stop := context.WithCancel(t.Context())
	ended := make(chan error, 1)
	go func() {
		ended <- c.run(ctx, serve.Deps{
			NoPlaceLook: 10 * time.Millisecond,
			// A head that holds the node and gives it no address, for as long
			// as the daemon runs.
			Join: func(ctx context.Context, _ enroll.Env, noAddress func(context.Context) bool) (serve.Session, error) {
				if noAddress == nil {
					t.Error("a daemon with its identity was not told to wait for a place")
					return serve.Session{}, tsnode.ErrNoAddress
				}
				for noAddress(ctx) {
				}
				return serve.Session{}, tsnode.ErrNoAddress
			},
		})
	}()
	stopped = sync.OnceFunc(func() {
		stop()
		select {
		case err := <-ended:
			if err != nil {
				t.Errorf("the waiting daemon, stopped, ended with %v; want a clean stop", err)
			}
		case <-time.After(10 * time.Second):
			t.Error("the waiting daemon did not stop")
		}
	})
	t.Cleanup(stopped)

	for deadline := time.Now().Add(10 * time.Second); ; time.Sleep(5 * time.Millisecond) {
		if last, err := c.store().LoadStatus(); err == nil && last.State == state.StateNoPlace && last.Stopped == nil && last.WrittenAt.After(before.WrittenAt) {
			return stopped
		}
		if time.Now().After(deadline) {
			t.Fatal("the daemon did not write down that it waits for a place")
		}
	}
}

// A daemon that waits for a place holds the state directory as one that has a
// place does: nothing else takes it, and a second daemon on it is refused.
func TestAWaitingDaemonHoldsTheStateDirectory(t *testing.T) {
	c, _, _ := waitingDaemon(t)

	err := state.Exclusive(c.Dir, func(*state.Store) error {
		t.Error("the directory of a daemon that waits for a place was taken by another")
		return nil
	})
	if !errors.Is(err, state.ErrBusy) {
		t.Fatalf("taking the directory = %v, want %v", err, state.ErrBusy)
	}
	if watched, err := c.store().Watched(); err != nil || !watched {
		t.Fatalf("the daemon says it takes enrolments: %t, %v; want it to, as a daemon with a place does", watched, err)
	}

	second := Client{Dir: c.Dir}.run(t.Context(), serve.Deps{
		Join: func(context.Context, enroll.Env, func(context.Context) bool) (serve.Session, error) {
			t.Error("a second daemon joined from a directory a waiting one holds")
			return serve.Session{}, nil
		},
	})
	if !errors.Is(second, state.ErrHeldHere) {
		t.Fatalf("a second daemon = %v, want %v", second, state.ErrHeldHere)
	}
	if code, _ := exitcodes.Of(second); code != exitcodes.Temporary {
		t.Fatalf("a second daemon exits %d, want %d as on a directory a running daemon holds", code, exitcodes.Temporary)
	}
}

// An enrolment a command leaves for a daemon that waits for a place is
// answered at once: the device has no address to present it from. Nothing is
// presented, nothing is spent, and the command is not told to try again.
func TestAnAttachToADeviceWhoseDaemonWaitsForAPlaceIsToldSoAtOnce(t *testing.T) {
	for name, confirm := range map[string]func(attach.Description) error{
		"an enrolment that is presented":       nil,
		"an enrolment that is described first": func(attach.Description) error { return errors.New("asked to agree to an enrolment nothing described") },
	} {
		t.Run(name, func(t *testing.T) {
			c, node, e := waitingDaemon(t)

			began := time.Now()
			_, err := attach.Run(t.Context(), attach.Options{
				Dir: c.Dir, NodeID: node.NodeID, Enrollment: e, Via: state.ViaEnrollment, Confirm: confirm,
				// A daemon that never answered would be waited on this long.
				Wait: 15 * time.Second,
			}, attach.Deps{
				Poll: 10 * time.Millisecond,
				Session: func(context.Context, enroll.Env, state.Node) (attach.Session, error) {
					t.Error("the command brought the node up itself in a directory a daemon holds")
					return attach.Session{}, errors.New("not reached")
				},
			})
			took := time.Since(began)

			if !errors.Is(err, attach.ErrNoPlace) {
				t.Fatalf("attach = %v, want %v", err, attach.ErrNoPlace)
			}
			if code, typed := exitcodes.Of(err); !typed || code != exitcodes.Usage {
				t.Fatalf("exit = %d (typed %t), want %d: the same command answers the same until the device has a place", code, typed, exitcodes.Usage)
			}
			for _, said := range []string{"no place in any organization", "Nothing was added", "the enrolment was not used"} {
				if !strings.Contains(err.Error(), said) {
					t.Errorf("the refusal does not say %q: %v", said, err)
				}
			}
			// The daemon looks once a second, and a command waits a minute
			// for one that never answers.
			if took > 5*time.Second {
				t.Errorf("the command waited %s, want an answer within the daemon's next look or two", took)
			}

			// Nothing was claimed, and nothing is left in the directory for a
			// daemon to find later.
			claims, err := c.store().LoadClaims(node.NodeID)
			if err != nil || len(claims) != 1 || claims[0].Via != state.ViaLogin {
				t.Fatalf("claims = %+v, %v; want the one the device had", claims, err)
			}
			if _, found, err := c.store().TakeAttach(); err != nil || found {
				t.Fatalf("a handoff is still there: %t, %v", found, err)
			}
			if outcome, err := c.store().LoadAttachOutcome(); err == nil {
				t.Fatalf("an answer was left behind: %+v", outcome)
			}
		})
	}
}
