package tsnode_test

import (
	"context"
	"net/netip"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
)

func asks(ctx context.Context, node *tsnode.Node, from, far netip.Addr, within time.Duration) bool {
	ctx, cancel := context.WithTimeout(ctx, within)
	defer cancel()
	return node.Ask(ctx, from, far)
}

// Real engines, encrypted transport, a local control plane and DERP. One node is
// in two organizations, and its peer in the second of them alone. The peer may
// reach it on one port, and nothing may reach the peer.
func TestANodeAnswersWhateverItsRulesAndWhicheverOrganizationItIsAskedIn(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), time.Minute)
	defer cancel()
	first, second := netip.MustParseAddr("fd06:6e7:0:1::1"), netip.MustParseAddr("fd06:6e7:0:2::1")
	peer := netip.MustParseAddr("fd06:6e7:0:2::2")
	nodes, _ := tsnodetest.Among(t, ctx,
		tsnodetest.Member{At: []netip.Addr{first, second}, Lets: []tsnodetest.Rule{{From: peer, To: second, Port: 8080}}},
		tsnodetest.Member{At: []netip.Addr{peer}},
	)
	in, only := nodes[0], nodes[1]

	if !asks(ctx, in, second, peer, 20*time.Second) {
		t.Error("the peer did not answer in the organization the two share")
	}
	if !asks(ctx, only, peer, second, 20*time.Second) {
		t.Error("the node in two organizations did not answer its peer")
	}

	// The peer's rules do let nothing in: it listens, and is not reached.
	ln, err := only.Listen(peer, 8080)
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	short, stop := context.WithTimeout(ctx, time.Second)
	defer stop()
	if conn, err := in.DialInOrg(short, netip.AddrPortFrom(peer, 8080)); err == nil {
		conn.Close()
		t.Error("the peer was reached, so its rules let something in")
	}

	// It is not told of the node's other address, so a question from there is
	// one it never sees.
	if asks(ctx, in, first, peer, time.Second) {
		t.Error("the peer answered an address that it is not told of")
	}
	// Nor is there anybody at an address no node has.
	if asks(ctx, in, second, netip.MustParseAddr("fd06:6e7:0:2::3"), time.Second) {
		t.Error("an address that no node has answered")
	}
}
