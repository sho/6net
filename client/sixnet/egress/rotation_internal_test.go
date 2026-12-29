package egress

import (
	"context"
	"errors"
	"net/netip"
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

	node := tsnodetest.GatewayNode(t, ctx, []string{rotatedNode}, []string{rotatedGateway})

	old, next := rotationtest.NewRoot(t, "old"), rotationtest.NewRoot(t, "next")
	gateway := rotationtest.NewGateway(t, "["+rotatedGateway+"]:443",
		[]tsnode.ConfigGrant{{Org: "acme", OrgID: "org-acme", Address: rotatedNode, Label: "box"}}, old)

	store := &state.Store{Dir: t.TempDir()}
	if err := store.SaveNode(state.Node{
		NodeID: "node", NodeCredential: "credential", LastRevision: state.NoRevision,
		GatewayAddr: rotatedGateway, GatewayPort: 443, CAPEM: old.PEM,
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
	joinOverlay = func(context.Context, enroll.Env, func(string, ...any)) (*tsnode.Node, []netip.Addr, error) {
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

	env := Env{StateDir: store.Dir, Hostname: "box", GatewayAddr: gateway.Address}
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
}

func TestARootIsReplacedUnderTheRelay(t *testing.T) {
	rotated(t, func(ctx context.Context, env Env, logf func(string, ...any)) error {
		return RunRelay(ctx, RelayOptions{Env: env, Log: logf})
	})
}

// The preflight proxy took a document's grants and nothing else, so it never
// wrote a root down: it came back from every restart with the root it had
// enrolled with, and after a rotation that is the gateway lost for good.
func TestARootIsReplacedUnderTheProxy(t *testing.T) {
	rotated(t, func(ctx context.Context, env Env, logf func(string, ...any)) error {
		return RunProxy(ctx, ProxyOptions{Env: env, ListenAddr: "127.0.0.1:0", Log: logf})
	})
}
