package tsnodetest

import (
	"context"
	"net/http/httptest"
	"net/netip"
	"slices"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/tsnode"
	"tailscale.com/net/netns"
	"tailscale.com/tailcfg"
	"tailscale.com/tsnet"
	"tailscale.com/tstest/integration/testcontrol"
	"tailscale.com/types/logger"
)

// Member is one node of Among.
type Member struct {
	// At is its addresses, one in each organization it is in, its first first.
	At []netip.Addr
	// Lets is its rules. With none it lets nothing in.
	Lets []Rule
}

// Rule lets one address reach another on a port.
type Rule struct {
	From, To netip.Addr
	Port     uint16
}

// lets is a rule as a node is told of it.
func (r Rule) lets() tailcfg.FilterRule {
	return tailcfg.FilterRule{
		SrcIPs:   []string{r.From.String()},
		DstPorts: []tailcfg.NetPortRange{{IP: r.To.String(), Ports: tailcfg.PortRange{First: r.Port, Last: r.Port}}},
	}
}

// ofOthers is a rule that is about none of the nodes: a node that is told of no
// rules at all keeps the ones it had.
var ofOthers = Rule{netip.MustParseAddr("fd06:6e7:0:ffff::1"), netip.MustParseAddr("fd06:6e7:0:ffff::2"), 1}

// Among is some nodes with a network of their own. As the head does, it tells
// each only of those it shares an organization with, and only of the addresses
// they have there. stop closes one of them, and its engine.
func Among(t *testing.T, ctx context.Context, members ...Member) (nodes []*tsnode.Node, stop func(i int)) {
	t.Helper()
	netns.SetEnabled(false)
	t.Cleanup(func() { netns.SetEnabled(true) })
	control := &testcontrol.Server{DERPMap: snapshotDERP(t), AllOnline: true, Logf: logger.Discard}
	control.HTTPTestServer = httptest.NewServer(control)
	t.Cleanup(control.HTTPTestServer.Close)

	until := func(what string, is func() bool) {
		t.Helper()
		for !is() {
			select {
			case <-ctx.Done():
				t.Fatalf("never: %s", what)
			case <-time.After(10 * time.Millisecond):
			}
		}
	}
	orgOf := func(at netip.Addr) netip.Prefix {
		t.Helper()
		org, err := tsnode.OrgPrefix(at)
		if err != nil {
			t.Fatal(err)
		}
		return org
	}

	nodes = make([]*tsnode.Node, len(members))
	servers := make([]*tsnet.Server, len(members))
	known := make([]*tailcfg.Node, len(members))
	for i := range members {
		srv := &tsnet.Server{
			Dir: t.TempDir(), Hostname: "member", ControlURL: control.HTTPTestServer.URL,
			AuthKey: "test", Logf: logger.Discard, UserLogf: logger.Discard,
		}
		servers[i] = srv
		t.Cleanup(func() { srv.Close() })
		self, err := srv.Up(ctx)
		if err != nil {
			t.Fatal(err)
		}
		if nodes[i], err = tsnode.New(srv); err != nil {
			t.Fatal(err)
		}
		until("a node said how it is reached", func() bool {
			n := control.Node(self.Self.PublicKey)
			if n == nil || n.DiscoKey.IsZero() || n.HomeDERP == 0 {
				return false
			}
			known[i] = n.Clone()
			return true
		})
	}

	// as is a node as it is told of itself, or as a peer in some organizations is.
	as := func(i int, in []netip.Prefix) *tailcfg.Node {
		n := known[i].Clone()
		n.Addresses = nil
		for _, at := range members[i].At {
			if in == nil || slices.Contains(in, orgOf(at)) {
				n.Addresses = append(n.Addresses, netip.PrefixFrom(at, at.BitLen()))
			}
		}
		n.AllowedIPs = n.Addresses
		return n
	}
	for i, member := range members {
		response, err := control.MapResponse(&tailcfg.MapRequest{NodeKey: known[i].Key})
		if err != nil {
			t.Fatal(err)
		}
		in, grants := []netip.Prefix{}, []tsnode.Grant{}
		for _, at := range member.At {
			in = append(in, orgOf(at))
			grants = append(grants, tsnode.Grant{Org: orgOf(at).String(), Address: at})
		}
		response.Node, response.Peers = as(i, nil), []*tailcfg.Node{}
		for j := range members {
			if peer := as(j, in); j != i && len(peer.Addresses) > 0 {
				response.Peers = append(response.Peers, peer)
			}
		}
		response.PacketFilter = []tailcfg.FilterRule{ofOthers.lets()}
		for _, rule := range member.Lets {
			response.PacketFilter = append(response.PacketFilter, rule.lets())
		}
		if !control.AddRawMapResponse(known[i].Key, response) {
			t.Fatal("node has no map stream")
		}
		nodes[i].SetGrants(grants)
	}
	for i, node := range nodes {
		until("a node had its addresses", func() bool {
			got, err := node.Addresses(ctx)
			return err == nil && slices.Equal(got, members[i].At)
		})
	}
	return nodes, func(i int) { nodes[i].Close(); servers[i].Close() }
}
