package tsnodetest

import (
	"context"
	"net"
	"net/http/httptest"
	"net/netip"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/tsnode"
	"tailscale.com/derp/derpserver"
	"tailscale.com/envknob"
	"tailscale.com/net/netns"
	"tailscale.com/net/stun/stuntest"
	"tailscale.com/tailcfg"
	"tailscale.com/tsnet"
	"tailscale.com/tstest/integration/testcontrol"
	"tailscale.com/types/key"
	"tailscale.com/types/logger"
)

// PeerNode runs in a different test binary from tsnode's own tests.
// Keep its synthetic peer off the router and its logs on this machine.
func init() {
	envknob.Setenv("TS_DISABLE_PORTMAPPER", "1")
	envknob.SetNoLogsNoSupport()
}

// PeerNode starts an isolated tsnet node and gives it a synthetic peer through
// a local control plane. Import this fixture package only from _test.go files.
func PeerNode(t *testing.T, ctx context.Context) (*tsnode.Node, string, string) {
	node, addr, endpoint, _ := PeerNodeWithKey(t, ctx)
	return node, addr, endpoint
}

// PeerNodeWithKey also returns a live observation of the tsnet public key.
func PeerNodeWithKey(t *testing.T, ctx context.Context) (*tsnode.Node, string, string, func() key.NodePublic) {
	return peerNode(t, ctx, nil, nil)
}

// GatewayNode delivers a live self address set and gateway DNS records.
func GatewayNode(t *testing.T, ctx context.Context, addresses, gateways []string) *tsnode.Node {
	t.Helper()
	node, _, _, _ := peerNode(t, ctx, addresses, gateways)
	return node
}

// RuledNode is GatewayNode with a way to give the node other rules: each call
// of the function sends it a map that differs from its last in the packet
// filter and in nothing else.
func RuledNode(t *testing.T, ctx context.Context, addresses []string) (*tsnode.Node, func(rules []tailcfg.FilterRule)) {
	t.Helper()
	node, _, _, _, rule := ruledNode(t, ctx, addresses, nil)
	return node, rule
}

func peerNode(t *testing.T, ctx context.Context, addresses, gateways []string) (*tsnode.Node, string, string, func() key.NodePublic) {
	t.Helper()
	node, address, endpoint, self, _ := ruledNode(t, ctx, addresses, gateways)
	return node, address, endpoint, self
}

func ruledNode(t *testing.T, ctx context.Context, addresses, gateways []string) (*tsnode.Node, string, string, func() key.NodePublic, func([]tailcfg.FilterRule)) {
	t.Helper()
	netns.SetEnabled(false)
	t.Cleanup(func() { netns.SetEnabled(true) })
	control := &testcontrol.Server{DERPMap: snapshotDERP(t), AllOnline: true, Logf: t.Logf}
	control.HTTPTestServer = httptest.NewServer(control)
	t.Cleanup(control.HTTPTestServer.Close)
	srv := &tsnet.Server{Dir: t.TempDir(), Hostname: "snapshot-writer", ControlURL: control.HTTPTestServer.URL, AuthKey: "test", Logf: t.Logf}
	t.Cleanup(func() { srv.Close() })
	self, err := srv.Up(ctx)
	if err != nil {
		t.Fatal(err)
	}
	node, err := tsnode.New(srv)
	if err != nil {
		t.Fatal(err)
	}
	response, err := control.MapResponse(&tailcfg.MapRequest{NodeKey: self.Self.PublicKey})
	if err != nil {
		t.Fatal(err)
	}
	if addresses != nil {
		response.Node.Addresses = nil
		for _, addr := range addresses {
			response.Node.Addresses = append(response.Node.Addresses, netip.PrefixFrom(netip.MustParseAddr(addr), 128))
		}
		response.Node.AllowedIPs = response.Node.Addresses
		response.DNSConfig = &tailcfg.DNSConfig{}
		for _, addr := range gateways {
			response.DNSConfig.ExtraRecords = append(response.DNSConfig.ExtraRecords, tailcfg.DNSRecord{Name: "control.example", Value: addr})
		}
	}
	address := netip.MustParseAddr("fd06:6e7:0:1::b")
	endpoint := netip.MustParseAddrPort("127.0.0.1:54321")
	response.Peers = []*tailcfg.Node{{
		ID: 123, Key: key.NewNode().Public(), DiscoKey: key.NewDisco().Public(),
		Name: "peer.example.", Hostinfo: (&tailcfg.Hostinfo{Hostname: "peer"}).View(),
		Addresses:  []netip.Prefix{netip.PrefixFrom(address, 128)},
		AllowedIPs: []netip.Prefix{netip.PrefixFrom(address, 128)},
		Endpoints:  []netip.AddrPort{endpoint},
	}}
	if !control.AddRawMapResponse(self.Self.PublicKey, response) {
		t.Fatal("node has no map stream")
	}
	// Wait for the ordinary observation to see the peer before testing writers.
	for {
		seen, err := node.Status(ctx)
		if err != nil {
			t.Fatal(err)
		}
		if len(seen.PeerPaths) == 1 {
			break
		}
		select {
		case <-ctx.Done():
			t.Fatal("node never observed the control-plane peer")
		case <-time.After(10 * time.Millisecond):
		}
	}
	rule := func(rules []tailcfg.FilterRule) {
		t.Helper()
		next := *response
		next.PacketFilter = rules
		if !control.AddRawMapResponse(self.Self.PublicKey, &next) {
			t.Fatal("node has no map stream")
		}
	}
	return node, address.String(), endpoint.String(), func() key.NodePublic {
		lc, err := srv.LocalClient()
		if err != nil {
			t.Fatal(err)
		}
		st, err := lc.Status(ctx)
		if err != nil {
			t.Fatal(err)
		}
		return st.Self.PublicKey
	}, rule
}

func snapshotDERP(t *testing.T) *tailcfg.DERPMap {
	t.Helper()
	stun, closeSTUN := stuntest.Serve(t)
	t.Cleanup(closeSTUN)
	relay := derpserver.New(key.NewNode(), logger.Discard)
	server := httptest.NewTLSServer(derpserver.Handler(relay))
	t.Cleanup(func() { relay.Close(); server.Close() })
	return &tailcfg.DERPMap{Regions: map[int]*tailcfg.DERPRegion{
		1: {RegionID: 1, RegionCode: "test", Nodes: []*tailcfg.DERPNode{
			{Name: "test", RegionID: 1, HostName: "127.0.0.1", IPv4: "127.0.0.1", IPv6: "none",
				STUNPort: stun.Port, STUNTestIP: "127.0.0.1", DERPPort: server.Listener.Addr().(*net.TCPAddr).Port, InsecureForTests: true},
		}},
	}}
}
