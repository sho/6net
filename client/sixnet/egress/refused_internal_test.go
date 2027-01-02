package egress

import (
	"context"
	"net/netip"
	"testing"

	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/refusedtest"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
)

// heads is the head that the refused node is one of.
var heads = refusedtest.Heads{
	New: func(t *testing.T) (refusedtest.Head, string) {
		head := tsnodetest.NewHead(t)
		return head, head.URL
	},
	NotFound: tsnodetest.NodeNotFound, Outage: tsnodetest.Outages()["502"],
}

// refusedIn puts the test's node, and its way to 6net, in for the modes' own.
func refusedIn(t *testing.T, r *refusedtest.Refused) {
	join, way := joinOverlay, reach
	t.Cleanup(func() { joinOverlay, reach = join, way })
	joinOverlay = func(context.Context, enroll.Env, func(string, ...any), func(string, ...any)) (*tsnode.Node, []netip.Addr, error) {
		return r.Node, r.Own, nil
	}
	reach = func(context.Context, enroll.Env, *state.Store, *tsnode.Node, []netip.Addr) (state.Node, string, *enroll.Hop, error) {
		return r.Reach()
	}
}

func TestARelayThatItsGatewayRefusesEndsOnlyWhereItIsRevoked(t *testing.T) {
	refusedtest.Stay(t, heads, func(ctx context.Context, t *testing.T, r *refusedtest.Refused) error {
		refusedIn(t, r)
		return RunRelay(ctx, RelayOptions{Env: r.Env})
	})
}

func TestAProxyThatItsGatewayRefusesEndsOnlyWhereItIsRevoked(t *testing.T) {
	refusedtest.Stay(t, heads, func(ctx context.Context, t *testing.T, r *refusedtest.Refused) error {
		refusedIn(t, r)
		return RunProxy(ctx, ProxyOptions{Env: r.Env, ListenAddr: "127.0.0.1:0"})
	})
}
