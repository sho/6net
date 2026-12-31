package join

import (
	"context"
	"errors"
	"fmt"
	"net/netip"
	"strings"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/rotationtest"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
)

const (
	rotatedNode    = "fd06:6e7:0:1::a"
	rotatedGateway = "fd06:6e7:0:1::1"
)

// enrolled is what a mode is run on here: a node that has enrolled under
// root, on an overlay with no head behind it, whose hop is dialled to the
// test's gateway. It returns the mode's environment, the node's state and
// that gateway, and stands the two in for the mode's own until the test ends.
func enrolled(t *testing.T, ctx context.Context, root *rotationtest.Root) (Env, *state.Store, *rotationtest.Gateway) {
	t.Helper()
	node := tsnodetest.GatewayNode(t, ctx, []string{rotatedNode}, []string{rotatedGateway})
	gateway := rotationtest.NewGateway(t, "["+rotatedGateway+"]:443",
		[]tsnode.ConfigGrant{{Org: "acme", OrgID: "org-acme", Address: rotatedNode, Label: "box"}}, root)

	store := &state.Store{Dir: t.TempDir()}
	if err := store.SaveNode(state.Node{
		NodeID: "node", NodeCredential: "credential", LastRevision: state.NoRevision,
		GatewayAddr: rotatedGateway, GatewayPort: 443, CAPEM: root.PEM,
	}); err != nil {
		t.Fatal(err)
	}

	// A `6net serve` that once ran this device and was stopped left its last
	// word on its last snapshot. What serves the device now takes the word
	// out with its first document, and leaves the snapshot: `status` must
	// not say the daemon stopped of a device that is being run.
	written := time.Now().Add(-time.Hour).UTC().Truncate(time.Second)
	if err := store.SaveStatus(state.Status{WrittenAt: written, Revision: 3, Connector: "0.3.5", PeerPaths: []state.PeerPath{}}); err != nil {
		t.Fatal(err)
	}
	if err := store.MarkStopped("0.3.5", state.Stopped{At: written.Add(time.Minute), Reason: state.StoppedAsked}); err != nil {
		t.Fatal(err)
	}
	if last, err := store.LoadStatus(); err != nil || last.Stopped == nil {
		t.Fatalf("the status before = %+v, %v; want a last word", last, err)
	}

	join, way := joinOverlay, reach
	t.Cleanup(func() { joinOverlay, reach = join, way })
	joinOverlay = func(context.Context, enroll.Env, func(string, ...any), func(string, ...any)) (*tsnode.Node, []netip.Addr, error) {
		return node, []netip.Addr{netip.MustParseAddr(rotatedNode)}, nil
	}
	// What resolveIdentity does for a node that has enrolled, with the hop's
	// dials going to the test's gateway and not out over the overlay.
	reach = func(_ context.Context, _ enroll.Env, store *state.Store, _ *tsnode.Node, _ []netip.Addr) (state.Node, string, *enroll.Hop, error) {
		stored, err := store.LoadNode()
		if err != nil {
			return state.Node{}, "", nil, err
		}
		base, hop, err := enroll.NewHop(gateway.Address, stored.CAPEM, false, gateway.Dial, netip.Addr{})
		return stored, base, hop, err
	}
	return Env{StateDir: store.Dir, Hostname: "box", GatewayAddr: gateway.Address}, store, gateway
}

// lostUnder runs one mode, whole, as a node set to run only behind the
// overlay ingress filter, and has that filter lost under it: the mode ends,
// saying so. Without the setting nothing watches the filter and the mode runs
// until it is stopped.
//
// The filter is stood in: these nodes are in userspace mode and have none.
// What is the mode's is that it asks for the watch with the node's own
// setting, runs under what the watch gives it, and ends with what the watch
// ended it for, which a session that was merely stopped does not.
func lostUnder(t *testing.T, run func(ctx context.Context, env Env, logf func(string, ...any)) error) {
	t.Helper()
	was := untilIngressLost
	t.Cleanup(func() { untilIngressLost = was })
	lost := fmt.Errorf("%w: its table is gone, and it could not be put back: operation not permitted", enroll.ErrIngressFilterLost)

	for _, require := range []bool{true, false} {
		ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
		env, _, _ := enrolled(t, ctx, rotationtest.NewRoot(t, "root"))
		env.RequireIngressFilter = require

		var asked []bool
		watched := make(chan struct{})
		untilIngressLost = func(ctx context.Context, node *tsnode.Node, require bool) (context.Context, func()) {
			asked = append(asked, require)
			if node == nil {
				t.Error("the watch was asked for with no node")
			}
			defer close(watched)
			if !require {
				return was(ctx, node, require)
			}
			ctx, end := context.WithCancelCause(ctx)
			// Lost a moment into the session, as a filter is.
			timer := time.AfterFunc(300*time.Millisecond, func() { end(lost) })
			return ctx, func() { timer.Stop(); end(nil) }
		}
		done := make(chan error, 1)
		go func() { done <- run(ctx, env, t.Logf) }()
		select {
		case <-watched:
		case err := <-done:
			cancel()
			t.Fatalf("the mode ended (%v) without asking for the watch", err)
		case <-time.After(15 * time.Second):
			cancel()
			<-done
			t.Fatal("the mode did not ask for the watch")
		}
		if !require {
			// Nothing ends it but the caller.
			select {
			case err := <-done:
				t.Fatalf("without the setting the mode ended by itself: %v", err)
			case <-time.After(time.Second):
			}
			cancel()
		}
		err := <-done
		cancel()
		if len(asked) != 1 || asked[0] != require {
			t.Fatalf("the watch was asked for %v, want once with the node's setting %v", asked, require)
		}
		switch {
		case require && (!errors.Is(err, enroll.ErrIngressFilterLost) || !strings.Contains(err.Error(), "operation not permitted")):
			t.Fatalf("with the filter lost the mode ended with %v, want ErrIngressFilterLost saying why", err)
		case !require && err != nil && !errors.Is(err, context.Canceled):
			t.Fatalf("stopped, the mode ended with %v", err)
		}
	}
}

// rotated runs one mode, whole, as a node that enrolled under one root, and
// replaces that root under it. run is the mode's own entry point.
//
// Only the overlay and the gateway are the test's: the node is on an overlay
// with no head behind it, and its hop is dialled to a gateway that changes
// certificate. The config loop, what the mode does with a document and what it
// writes down are the mode's.
func rotated(t *testing.T, run func(ctx context.Context, env Env, logf func(string, ...any)) error) {
	ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
	defer cancel()

	old, next := rotationtest.NewRoot(t, "old"), rotationtest.NewRoot(t, "next")
	env, store, gateway := enrolled(t, ctx, old)

	// A `6net serve` that once ran this device and was stopped left its last
	// word on its last snapshot. What serves the device now takes the word
	// out with its first document, and leaves the snapshot: `status` must
	// not say the daemon stopped of a device that is being run.
	written := time.Now().Add(-time.Hour).UTC().Truncate(time.Second)
	if err := store.SaveStatus(state.Status{WrittenAt: written, Revision: 3, Connector: "0.3.5", PeerPaths: []state.PeerPath{}}); err != nil {
		t.Fatal(err)
	}
	if err := store.MarkStopped("0.3.5", state.Stopped{At: written.Add(time.Minute), Reason: state.StoppedAsked}); err != nil {
		t.Fatal(err)
	}
	if last, err := store.LoadStatus(); err != nil || last.Stopped == nil {
		t.Fatalf("the status before = %+v, %v; want a last word", last, err)
	}

	done := make(chan error, 1)
	go func() { done <- run(ctx, env, t.Logf) }()

	gateway.Walk(t, old, next)

	if last, err := store.LoadStatus(); err != nil || last.Stopped != nil || !last.WrittenAt.Equal(written) || last.Revision != 3 {
		t.Fatalf("the status of a device that is being served = %+v, %v; want the last word taken out and the snapshot left", last, err)
	}

	cancel()
	if err := <-done; err != nil && !errors.Is(err, context.Canceled) {
		t.Fatalf("the mode ended with %v", err)
	}
	// What the next start of this node begins from.
	if held, err := store.LoadNode(); err != nil || held.CAPEM != next.PEM {
		t.Fatalf("the node's state holds %q (%v), want the new root alone", held.CAPEM, err)
	}
	// And the mode it came up in, which a later start in interface mode is
	// decided on: this node is on no kernel interface.
	if mode, err := store.LoadMode(); err != nil || mode.NodeID != "node" || mode.Interface != "" {
		t.Fatalf("the mode written down is %+v (%v), want this node's, on no interface", mode, err)
	}
}

func TestARootIsReplacedUnderAHeadlessJoin(t *testing.T) {
	rotated(t, func(ctx context.Context, env Env, logf func(string, ...any)) error {
		return Run(ctx, Options{Env: env, Log: logf})
	})
}

// A node that last came up in interface mode is joined as one, which is what
// lets it start where the overlay ingress filter cannot be installed.
func TestRunTellsTheJoinHowTheNodeLastCameUp(t *testing.T) {
	store := &state.Store{Dir: t.TempDir()}
	if err := store.SaveNode(state.Node{NodeID: "node", NodeCredential: "credential", LastRevision: state.NoRevision}); err != nil {
		t.Fatal(err)
	}
	join := joinOverlay
	t.Cleanup(func() { joinOverlay = join })
	var joined enroll.Env
	refused := errors.New("no further")
	joinOverlay = func(_ context.Context, env enroll.Env, _, _ func(string, ...any)) (*tsnode.Node, []netip.Addr, error) {
		joined = env
		return nil, nil, refused
	}

	env := Env{StateDir: store.Dir, Hostname: "box", Interface: true}
	if err := Run(t.Context(), Options{Env: env, Log: t.Logf}); !errors.Is(err, refused) {
		t.Fatalf("Run = %v", err)
	}
	if joined.RanOnInterface {
		t.Fatal("a node with no record of its mode was joined as one that last ran in interface mode")
	}

	if err := store.SaveMode(state.Mode{Interface: "6net0", NodeID: "node", At: time.Now()}); err != nil {
		t.Fatal(err)
	}
	if err := Run(t.Context(), Options{Env: env, Log: t.Logf}); !errors.Is(err, refused) {
		t.Fatalf("Run = %v", err)
	}
	if !joined.RanOnInterface {
		t.Fatal("a node that last came up on 6net0 was not joined as one")
	}
}

func TestALostRequiredFilterEndsAHeadlessJoin(t *testing.T) {
	lostUnder(t, func(ctx context.Context, env Env, logf func(string, ...any)) error {
		return Run(ctx, Options{Env: env, Log: logf})
	})
}
