package tsnodetest

import (
	"context"
	"net/http/httptest"
	"net/netip"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/tsnode"
	"tailscale.com/net/netns"
	"tailscale.com/tailcfg"
	"tailscale.com/tsnet"
	"tailscale.com/tstest/integration/testcontrol"
	"tailscale.com/types/key"
	"tailscale.com/types/logger"
)

// Pair is two nodes with a network of their own, each at the address given.
// Each lets the other's connections in.
//
// vanish is the second node's machine going without a word: from then on
// nothing that either sends reaches the other, and the first still has it as a
// peer.
func Pair(t *testing.T, ctx context.Context, first, second netip.Addr) (one, other *tsnode.Node, vanish func()) {
	t.Helper()
	one, other, vanish, _ = pair(t, ctx, first, second, nil)
	return one, other, vanish
}

// pair is Pair with what the first node's map says of names, and a way to have it
// say something else.
func pair(t *testing.T, ctx context.Context, first, second netip.Addr, names *tailcfg.DNSConfig) (one, other *tsnode.Node, vanish func(), rename func(*tailcfg.DNSConfig)) {
	t.Helper()
	netns.SetEnabled(false)
	t.Cleanup(func() { netns.SetEnabled(true) })
	control := &testcontrol.Server{DERPMap: snapshotDERP(t), AllOnline: true, Logf: logger.Discard}
	control.HTTPTestServer = httptest.NewServer(control)
	t.Cleanup(control.HTTPTestServer.Close)

	up := func(name string) (*tsnode.Node, key.NodePublic) {
		t.Helper()
		srv := &tsnet.Server{
			Dir: t.TempDir(), Hostname: name, ControlURL: control.HTTPTestServer.URL,
			AuthKey: "test", Logf: logger.Discard, UserLogf: logger.Discard,
		}
		t.Cleanup(func() { srv.Close() })
		self, err := srv.Up(ctx)
		if err != nil {
			t.Fatal(err)
		}
		node, err := tsnode.New(srv)
		if err != nil {
			t.Fatal(err)
		}
		return node, self.Self.PublicKey
	}
	// known is a node as its peers are told of it, once it can be reached.
	known := func(k key.NodePublic, at netip.Addr) *tailcfg.Node {
		t.Helper()
		for {
			if n := control.Node(k); n != nil && !n.DiscoKey.IsZero() && n.HomeDERP != 0 {
				n = n.Clone()
				n.Addresses = []netip.Prefix{netip.PrefixFrom(at, 128)}
				n.AllowedIPs = n.Addresses
				return n
			}
			select {
			case <-ctx.Done():
				t.Fatal("a node never said how it is reached")
			case <-time.After(10 * time.Millisecond):
			}
		}
	}
	tell := func(k key.NodePublic, self, peer *tailcfg.Node, names *tailcfg.DNSConfig) {
		t.Helper()
		response, err := control.MapResponse(&tailcfg.MapRequest{NodeKey: k})
		if err != nil {
			t.Fatal(err)
		}
		response.Node, response.Peers = self, []*tailcfg.Node{peer}
		response.PacketFilter = tailcfg.FilterAllowAll
		response.DNSConfig = names
		if !control.AddRawMapResponse(k, response) {
			t.Fatal("node has no map stream")
		}
	}

	one, oneKey := up("one")
	other, otherKey := up("other")
	a, b := known(oneKey, first), known(otherKey, second)
	tell(oneKey, a, b, names)
	tell(otherKey, b, a, nil)
	for node, at := range map[*tsnode.Node]netip.Addr{one: first, other: second} {
		for {
			seen, err := node.Status(ctx)
			if err != nil {
				t.Fatal(err)
			}
			if len(seen.PeerPaths) == 1 && len(seen.Addresses) == 1 && seen.Addresses[0] == at {
				break
			}
			select {
			case <-ctx.Done():
				t.Fatal("the nodes never heard of each other")
			case <-time.After(10 * time.Millisecond):
			}
		}
	}

	return one, other, func() {
			t.Helper()
			// The same peer at the same address, by a key that nobody has.
			gone := b.Clone()
			gone.Key, gone.DiscoKey, gone.Endpoints = key.NewNode().Public(), key.NewDisco().Public(), nil
			tell(oneKey, a, gone, names)
		}, func(names *tailcfg.DNSConfig) {
			t.Helper()
			tell(oneKey, a, b, names)
		}
}
