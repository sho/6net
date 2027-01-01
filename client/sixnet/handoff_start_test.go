package sixnet

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/attach"
	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/serve"
	"github.com/sho/6net/client/internal/state"
)

const handoffNode = "6f1c2d3e-4a5b-4c6d-8e7f-a1b2c3d4e5f6"

var errNodeDown = errors.New("the node did not come up")

// deviceWithANode is a joined device's directory and an enrolment to add it
// to another organization with.
func deviceWithANode(t *testing.T) (Client, Enrollment) {
	t.Helper()
	e := fixture(t)
	e.EnrollmentID = "7a2d3e4f-5b6c-4d7e-9f8a-b2c3d4e5f6a7"
	e.Origin = "https://control.example"
	c := Client{Dir: t.TempDir()}
	if err := c.store().SaveNode(state.Node{NodeID: handoffNode, NodeCredential: "the-nodes-own-credential", Origin: e.Origin,
		HeadURL: "https://head.example", Hostname: "box", GatewayAddr: "fd06:6e7:0:9::1", GatewayPort: 443, CAPEM: e.GatewayCA, LastRevision: 3}); err != nil {
		t.Fatal(err)
	}
	return c, e
}

// leftBy is a handoff a command left, with id as its name.
func leftBy(id string, e Enrollment) state.AttachRequest {
	return state.AttachRequest{ID: id, NodeID: handoffNode, Via: state.ViaEnrollment,
		NotAfter: time.Now().Add(time.Minute).UTC().Format(time.RFC3339), Enrollment: e.ForAttach()}
}

// command runs the command that adds the device to another organization, as
// it is with a daemon there, and sends what it ended with.
func command(t *testing.T, c Client, e Enrollment, wait time.Duration) <-chan error {
	t.Helper()
	ended := make(chan error, 1)
	go func() {
		_, err := attach.Run(t.Context(), attach.Options{Dir: c.Dir, NodeID: handoffNode, Enrollment: e, Via: state.ViaEnrollment, Wait: wait},
			attach.Deps{Poll: 5 * time.Millisecond, Session: func(context.Context, enroll.Env, state.Node) (attach.Session, error) {
				return attach.Session{}, errors.New("the command took the directory a daemon was to have")
			}})
		ended <- err
	}()
	return ended
}

func handoffWaits(c Client) bool {
	_, err := os.Lstat(filepath.Join(c.Dir, "attach.json"))
	return err == nil
}

func waitForHandoff(t *testing.T, c Client) {
	t.Helper()
	for deadline := time.Now().Add(5 * time.Second); !handoffWaits(c); time.Sleep(2 * time.Millisecond) {
		if time.Now().After(deadline) {
			t.Error("the command left nothing for the daemon")
			return
		}
	}
}

// daemonWhoseNodeFails runs a daemon to its end. While its node comes up it
// calls comingUp, and then the node does not come up.
func daemonWhoseNodeFails(t *testing.T, c Client, comingUp func()) {
	t.Helper()
	joins := 0
	err := c.run(t.Context(), serve.Deps{Join: func(context.Context, enroll.Env, func(context.Context) bool) (serve.Session, error) {
		joins++
		comingUp()
		return serve.Session{}, errNodeDown
	}})
	if !errors.Is(err, errNodeDown) || joins != 1 {
		t.Fatalf("the daemon ended with %v after %d joins, want %v after one", err, joins, errNodeDown)
	}
}

// What a daemon finds waiting when it has the directory was left for an
// earlier one. It discards that before it says it takes enrolments, and
// leaves alone whatever is left after.
func TestADaemonDiscardsWhatWasWaitingBeforeItSaysItTakesEnrolments(t *testing.T) {
	c, e := deviceWithANode(t)
	const before, after = "00000000-0000-4000-8000-00000000d001", "00000000-0000-4000-8000-00000000d002"
	if err := c.store().OfferAttach(leftBy(before, e)); err != nil {
		t.Fatal(err)
	}

	var gap <-chan error
	discards := 0
	c.Log = func(format string, args ...any) {
		if !strings.HasPrefix(format, "attach: enrolment") {
			return
		}
		// The daemon has discarded, and has not gone on.
		discards++
		outcome, err := c.store().LoadAttachOutcome()
		if err != nil || outcome.ID != before || outcome.Result != state.AttachDiscarded || outcome.Reason != "daemon_started" {
			t.Errorf("what was waiting was answered %+v, %v; want it discarded by the daemon that started", outcome, err)
		}
		if watched, err := c.store().Watched(); err != nil || watched {
			t.Errorf("the daemon said that it takes enrolments before it had discarded what was waiting: %t, %v", watched, err)
		}
		// A command that arrives here sees no daemon that takes enrolments. It
		// waits, and leaves nothing yet.
		gap = command(t, c, e, 300*time.Millisecond)
		for range 20 {
			time.Sleep(5 * time.Millisecond)
			if handoffWaits(c) {
				t.Error("a command left an enrolment before a daemon said that it takes them")
				return
			}
		}
	}
	daemonWhoseNodeFails(t, c, func() {
		if watched, err := c.store().Watched(); err != nil || !watched {
			t.Errorf("the daemon whose node is coming up says it takes enrolments: %t, %v; want it to", watched, err)
		}
		// The command that waited leaves its enrolment now, and it stays.
		waitForHandoff(t, c)
	})
	if discards != 1 {
		t.Fatalf("the daemon answered %d enrolments, want the one that was waiting", discards)
	}
	if err := <-gap; !errors.Is(err, attach.ErrNotTaken) {
		t.Fatalf("the command that waited ended with %v, want %v", err, attach.ErrNotTaken)
	}

	// A command that saw the earlier daemon may leave its enrolment in the
	// same moment. It is not discarded: the daemon that has the directory now
	// presents it once its node is up.
	if err := c.store().OfferAttach(leftBy(before, e)); err != nil {
		t.Fatal(err)
	}
	c.Log = func(format string, _ ...any) {
		if strings.HasPrefix(format, "attach: enrolment") {
			if err := c.store().OfferAttach(leftBy(after, e)); err != nil {
				t.Error(err)
			}
		}
	}
	daemonWhoseNodeFails(t, c, func() {
		if request, found, err := c.store().TakeAttach(); err != nil || !found || request.ID != after {
			t.Errorf("there for the daemon's watcher: %q, %t, %v; want %q", request.ID, found, err, after)
		}
	})
}

// A command that leaves its enrolment for a daemon whose node then does not
// come up is told at the end of its own wait that nothing took it, and takes
// it back: no later daemon finds it.
func TestAnEnrolmentLeftForADaemonWhoseNodeDoesNotComeUpIsTakenBack(t *testing.T) {
	c, e := deviceWithANode(t)
	var ended <-chan error
	daemonWhoseNodeFails(t, c, func() {
		ended = command(t, c, e, 300*time.Millisecond)
		waitForHandoff(t, c)
	})
	err := <-ended
	if code, _ := exitcodes.Of(err); !errors.Is(err, attach.ErrNotTaken) || code != exitcodes.Temporary {
		t.Fatalf("the command ended with %v (exit %d), want %v", err, code, attach.ErrNotTaken)
	}
	if handoffWaits(c) {
		t.Fatal("the command gave up and left its enrolment for a later daemon")
	}
}

// Where another daemon starts while the command still waits, as one a
// supervisor starts again does, that daemon discards the enrolment and the
// command is told at once.
func TestAnEnrolmentLeftForADaemonWhoseNodeDoesNotComeUpIsDiscardedByTheNext(t *testing.T) {
	c, e := deviceWithANode(t)
	var ended <-chan error
	daemonWhoseNodeFails(t, c, func() {
		ended = command(t, c, e, time.Minute)
		waitForHandoff(t, c)
	})
	daemonWhoseNodeFails(t, c, func() {
		if handoffWaits(c) {
			t.Error("an enrolment left for an earlier daemon was there for the next one's watcher")
		}
	})
	select {
	case err := <-ended:
		if code, _ := exitcodes.Of(err); err == nil || code != exitcodes.Temporary || !strings.Contains(err.Error(), "was starting") || !strings.Contains(err.Error(), "not spent") {
			t.Fatalf("the command ended with %v (exit %d), want it told that a starting daemon did not take it up", err, code)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("the command was not told that the next daemon discarded its enrolment")
	}
}
