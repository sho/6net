package join

import (
	"context"
	"net"
	"net/netip"
	"testing"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/forward"
	"github.com/sho/6net/client/internal/forward/forwardtest"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
)

// A forward asks its peers by the node.
func TestAForwardAsksItsPeers(t *testing.T) {
	spec := forward.Spec{Kind: forward.KindRunner, Socket: "/run/runner.sock"}
	if forwarding(spec, &tsnode.Node{}, t.Logf).Ask == nil {
		t.Error("the forward has nobody to ask")
	}
}

// A document the node cannot use ends what the forward carries at once, for the
// node goes on. A node that stops asks the peers in between.
func TestAForwardEndsAtOnceUnlessTheNodeStops(t *testing.T) {
	door := forwardtest.New(t)
	node := tsnodetest.GatewayNode(t, t.Context(), []string{forwardtest.Own}, []string{forwardtest.Gateway})
	at := netip.MustParseAddrPort("[" + forwardtest.Gateway + "]:443")
	store := &state.Store{Dir: t.TempDir()}
	if err := store.SaveNode(state.Node{
		NodeID: "node", NodeCredential: "credential", LastRevision: state.NoRevision,
		GatewayAddr: forwardtest.Gateway, GatewayPort: 443,
	}); err != nil {
		t.Fatal(err)
	}

	join, way, forwards := joinOverlay, reach, forwarding
	t.Cleanup(func() { joinOverlay, reach, forwarding = join, way, forwards })
	joinOverlay = func(context.Context, enroll.Env, func(string, ...any), func(string, ...any)) (*tsnode.Node, []netip.Addr, error) {
		return node, []netip.Addr{netip.MustParseAddr(forwardtest.Own)}, nil
	}
	reach = func(context.Context, enroll.Env, *state.Store, *tsnode.Node, []netip.Addr) (state.Node, string, *enroll.Hop, error) {
		stored, err := store.LoadNode()
		if err != nil {
			return state.Node{}, "", nil, err
		}
		dial := func(ctx context.Context, network, _ string) (net.Conn, error) {
			return (&net.Dialer{}).DialContext(ctx, network, door.Control.Listener.Addr().String())
		}
		base, hop, err := enroll.NewHop(at, "", true, dial, netip.Addr{})
		return stored, base, hop, err
	}
	forwarding = func(spec forward.Spec, node *tsnode.Node, say func(string, ...any)) *forward.Forwarder {
		return door.Stand(forwards(spec, node, say))
	}

	env := Env{StateDir: store.Dir, Hostname: "box", GatewayAddr: at}
	service := config.Service{Kind: forward.KindRunner, Org: "acme", Port: forward.RunnerPort, State: "approved", Address: forwardtest.Own, Forwardable: true}
	door.Walk(t, service, func(ctx context.Context) error {
		return Run(ctx, Options{Env: env, Log: t.Logf, Forward: forward.Spec{Kind: forward.KindRunner, Socket: door.Socket}})
	})
}
