package egress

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

// A site's forward asks its peers by the node, and has the time a proxy has.
func TestASitesForwardAsksItsPeers(t *testing.T) {
	spec := forward.Spec{Kind: forward.KindSiteRuntime, Socket: "/run/site.sock"}
	f := siteForwarding(spec, &tsnode.Node{}, t.Logf)
	if f.Ask == nil {
		t.Error("the forward has nobody to ask")
	}
	if f.StopWithin != drainWait {
		t.Errorf("the forward has %s to stop in, want %s", f.StopWithin, drainWait)
	}
}

// A document the node cannot use ends what a site's forward carries at once, for
// the node goes on. A node that stops asks the peers in between.
func TestASitesForwardEndsAtOnceUnlessTheNodeStops(t *testing.T) {
	if tsnode.HasPeerAPIServer {
		t.Skip("this build runs no site forward: it has a peer API server")
	}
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

	join, way, forwards := joinOverlay, reach, siteForwarding
	t.Cleanup(func() { joinOverlay, reach, siteForwarding = join, way, forwards })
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
	siteForwarding = func(spec forward.Spec, node *tsnode.Node, say func(string, ...any)) *forward.Forwarder {
		return door.Stand(forwards(spec, node, say))
	}

	env := Env{StateDir: store.Dir, Hostname: "box", GatewayAddr: at}
	service := config.Service{Kind: forward.KindSiteRuntime, Org: "acme", Port: forward.SiteRuntimePort, State: "approved", Address: forwardtest.Own, Forwardable: true}
	door.Walk(t, service, func(ctx context.Context) error {
		return RunProxy(ctx, ProxyOptions{
			Env: env, Log: t.Logf, ListenAddr: "127.0.0.1:0",
			SiteRuntime: true, SiteRuntimeSocket: door.Socket,
		})
	})
}
