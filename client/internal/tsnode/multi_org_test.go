package tsnode

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http/httptest"
	"net/netip"
	"reflect"
	"slices"
	"strings"
	"testing"
	"time"

	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv6"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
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

// A local control plane does not prevent tsnet from requesting real router
// mappings. Set the cached knob before any test starts a network engine.
func init() {
	envknob.Setenv("TS_DISABLE_PORTMAPPER", "1")
}

// Real netstacks and encrypted transport, with a local control plane and DERP.
// This deliberately keeps both addresses on one node throughout the test:
// testing the organizations separately would miss tsnet's primary-address bug.
func TestMultiOrgConnections(t *testing.T) {
	quietLibrary()
	netns.SetEnabled(false)
	t.Cleanup(func() { netns.SetEnabled(true) })
	control := &testcontrol.Server{
		DERPMap:   multiOrgDERP(t),
		AllOnline: true, Logf: t.Logf,
	}
	control.HTTPTestServer = httptest.NewServer(control)
	t.Cleanup(control.HTTPTestServer.Close)
	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()

	addresses := [][]netip.Addr{
		{addr(t, "fd06:6e7:0:1::1"), addr(t, "fd06:6e7:0:2::1")},
		{addr(t, "fd06:6e7:0:1::2")},
		{addr(t, "fd06:6e7:0:2::2")},
	}
	nodes := make([]*Node, 3)
	servers := make([]*tsnet.Server, 3)
	records := make([]*tailcfg.Node, 3)
	for i := range nodes {
		srv := &tsnet.Server{Dir: t.TempDir(), Hostname: fmt.Sprintf("multi-org-%d", i),
			ControlURL: control.HTTPTestServer.URL, AuthKey: "test", Logf: t.Logf}
		t.Cleanup(func() { srv.Close() })
		servers[i] = srv
		st, err := srv.Up(ctx)
		if err != nil {
			t.Fatal(err)
		}
		nodes[i], err = New(srv)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(nodes[i].Close)
		records[i] = control.Node(st.Self.PublicKey)
	}
	// Up means registered, not that discovery has advertised a usable path.
	// Raw maps suppress later updates, so wait before freezing the peer map.
	for i, record := range records {
		for {
			current := control.Node(record.Key)
			if current.HomeDERP != 0 && len(current.Endpoints) > 0 {
				records[i] = current
				break
			}
			select {
			case <-ctx.Done():
				t.Fatalf("node %d has not advertised its paths: DERP=%d endpoints=%v", i, current.HomeDERP, current.Endpoints)
			case <-time.After(10 * time.Millisecond):
			}
		}
	}
	// Diagnostics must come from these engines' actual sockets, not merely
	// from a populated fake Report. The local STUN service answered discovery.
	for i, node := range nodes {
		observed, err := node.Status(ctx)
		if err != nil {
			t.Fatal(err)
		}
		if observed.UDPProbe == nil || !observed.UDPProbe.UDP || observed.UDPProbe.ObservedAt.IsZero() {
			t.Fatalf("node %d lost its engine's STUN observation: %+v", i, observed.UDPProbe)
		}
	}
	// Freeze a complete world after registration. Each destination accepts only
	// its own org's source prefix. Peers remain visible so the negative checks
	// exercise the packet filter rather than merely a missing route.
	for i, record := range records {
		record.Addresses = nil
		for _, a := range addresses[i] {
			record.Addresses = append(record.Addresses, netip.PrefixFrom(a, 128))
		}
		record.AllowedIPs = slices.Clone(record.Addresses)
	}
	for i, record := range records {
		response, err := control.MapResponse(&tailcfg.MapRequest{NodeKey: record.Key})
		if err != nil {
			t.Fatal(err)
		}
		// Rewrite only this response. Updating the server with an earlier node
		// snapshot could overwrite newly advertised discovery information.
		for _, peer := range response.Peers {
			for _, granted := range records {
				if peer.Key == granted.Key {
					peer.Addresses = slices.Clone(granted.Addresses)
					peer.AllowedIPs = slices.Clone(granted.AllowedIPs)
				}
			}
		}
		response.Node.Addresses = slices.Clone(record.Addresses)
		response.Node.AllowedIPs = slices.Clone(record.AllowedIPs)
		response.PacketFilter = nil
		var grants []Grant
		for _, a := range addresses[i] {
			prefix, err := OrgPrefix(a)
			if err != nil {
				t.Fatal(err)
			}
			response.PacketFilter = append(response.PacketFilter, tailcfg.FilterRule{
				SrcIPs:   []string{prefix.String()},
				DstPorts: []tailcfg.NetPortRange{{IP: a.String(), Ports: tailcfg.PortRange{First: 8080, Last: 8080}}},
			})
			grants = append(grants, Grant{Org: prefix.String(), Address: a})
		}
		if !control.AddRawMapResponse(record.Key, response) {
			t.Fatal("node has no map stream")
		}
		nodes[i].SetGrants(grants)
	}
	for i, node := range nodes {
		for {
			got, err := node.Addresses(ctx)
			if err != nil {
				t.Fatal(err)
			}
			if slices.Equal(got, addresses[i]) {
				break
			}
			select {
			case <-ctx.Done():
				t.Fatalf("node %d addresses = %v, want %v", i, got, addresses[i])
			case <-time.After(10 * time.Millisecond):
			}
		}
		if !HasPeerAPIServer {
			status, err := node.selfStatus(ctx)
			if err != nil {
				t.Fatal(err)
			}
			if len(status.Self.PeerAPIURL) != 0 {
				t.Fatalf("node %d has PeerAPI listeners in a restricted build: %v", i, status.Self.PeerAPIURL)
			}
		}
		observed, err := node.DiagnosticStatus(ctx)
		if err != nil {
			t.Fatal(err)
		}
		if len(observed.PeerDiagnostics) == 0 {
			t.Fatalf("node %d has no peer diagnostics", i)
		}
		for _, peer := range observed.PeerDiagnostics {
			if len(peer.Endpoints) == 0 {
				t.Fatalf("node %d lost advertised candidates for %s", i, peer.Address)
			}
		}
		listeners, err := node.ListenAll(addresses[i], 8080)
		if err != nil {
			t.Fatal(err)
		}
		for _, ln := range listeners {
			go func(ln net.Listener) {
				for {
					conn, err := ln.Accept()
					if err != nil {
						return
					}
					// Report what the receiver actually saw, not what the caller asked for.
					fmt.Fprintln(conn, conn.RemoteAddr().(*net.TCPAddr).AddrPort().Addr())
					conn.Close()
				}
			}(ln)
		}
	}
	check := func(t *testing.T, from int, destination, source netip.Addr) {
		t.Helper()
		dialCtx, cancel := context.WithTimeout(ctx, 20*time.Second)
		defer cancel()
		conn, err := nodes[from].DialInOrg(dialCtx, netip.AddrPortFrom(destination, 8080))
		if err != nil {
			t.Fatal(err)
		}
		defer conn.Close()
		conn.SetDeadline(time.Now().Add(5 * time.Second))
		got, err := io.ReadAll(conn)
		if err != nil {
			t.Fatal(err)
		}
		if string(got) != source.String()+"\n" {
			t.Fatalf("peer saw source %q, want %s", got, source)
		}
	}
	for org := range 2 {
		t.Run(fmt.Sprintf("org_%d", org), func(t *testing.T) {
			check(t, 0, addresses[org+1][0], addresses[0][org])
			check(t, org+1, addresses[0][org], addresses[org+1][0])
		})
	}
	// DialBound deliberately bypasses source selection using another address
	// the dual-org node really owns. The destination must drop that traffic.
	for org := range 2 {
		t.Run(fmt.Sprintf("wrong_source_%d", org), func(t *testing.T) {
			deniedCtx, cancel := context.WithTimeout(ctx, time.Second)
			defer cancel()
			conn, err := nodes[0].DialBound(deniedCtx, addresses[0][1-org], netip.AddrPortFrom(addresses[org+1][0], 8080))
			if conn != nil {
				conn.Close()
			}
			if !errors.Is(err, context.DeadlineExceeded) {
				t.Fatalf("cross-org dial = %v, want packet-filter timeout", err)
			}
			check(t, 0, addresses[org+1][0], addresses[0][org])
		})
	}
	// The listeners above answer and close first, so the far end is the one
	// left holding the connection in TIME-WAIT. A second connection from the
	// same source port must open once timeWaitHold has passed: with the
	// library's sixty seconds its SYN is dropped until the minute is up.
	t.Run("reused_source_port", func(t *testing.T) {
		ipstack := netstackOf(t, servers[0])
		local := tcpip.FullAddress{NIC: 1, Addr: tcpip.AddrFromSlice(addresses[0][0].AsSlice()), Port: 40123}
		remote := tcpip.FullAddress{NIC: 1, Addr: tcpip.AddrFromSlice(addresses[1][0].AsSlice()), Port: 8080}
		connect := func() error {
			dialCtx, cancel := context.WithTimeout(ctx, 3*time.Second)
			defer cancel()
			conn, err := gonet.DialTCPWithBind(dialCtx, ipstack, local, remote, ipv6.ProtocolNumber)
			if err != nil {
				return err
			}
			defer conn.Close()
			conn.SetDeadline(time.Now().Add(5 * time.Second))
			_, err = io.ReadAll(conn)
			return err
		}
		if err := connect(); err != nil {
			t.Fatalf("the first connection from port %d: %v", local.Port, err)
		}
		time.Sleep(timeWaitHold + 500*time.Millisecond)
		if err := connect(); err != nil {
			t.Fatalf("a second connection from port %d, %s after the first closed: %v", local.Port, timeWaitHold+500*time.Millisecond, err)
		}
	})
}

// netstackOf reaches the gvisor stack under a server's netstack, which the
// library does not export, so a test can choose a connection's source port.
func netstackOf(t *testing.T, srv *tsnet.Server) *stack.Stack {
	t.Helper()
	impl, err := netstackImpl(srv)
	if err != nil {
		t.Fatal(err)
	}
	field := reflect.ValueOf(impl).Elem().FieldByName("ipstack")
	if !field.IsValid() || field.Kind() != reflect.Pointer {
		t.Fatal("netstack.Impl has no ipstack pointer: the pinned library has moved")
	}
	return (*stack.Stack)(field.UnsafePointer())
}

// Keep the test's relay local; no public DERP or external credentials.
func multiOrgDERP(t *testing.T) *tailcfg.DERPMap {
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

// A device that is on 6net already is given to a second organization, and later
// let go by one of them, without ever becoming a different node. This is what
// the head does to a running device when a second tenant claims it and when a
// tenant releases its claim: the same node key, and a netmap with one address
// more or one fewer.
//
// Real engines, encrypted transport, a local control plane and DERP, as in
// TestMultiOrgConnections. The local control plane stands in for the head, so
// the claim is not what is under test. What is: that an engine carries traffic
// in an organization it gains mid-session, goes on carrying it in the one it
// keeps, and stops carrying it in the one it loses. Both orders are walked,
// the organization the device joined first and the one it was added to later.
func TestOrganizationGainedAndLostMidSession(t *testing.T) {
	quietLibrary()
	netns.SetEnabled(false)
	t.Cleanup(func() { netns.SetEnabled(true) })
	control := &testcontrol.Server{
		DERPMap:   multiOrgDERP(t),
		AllOnline: true, Logf: t.Logf,
	}
	control.HTTPTestServer = httptest.NewServer(control)
	t.Cleanup(control.HTTPTestServer.Close)
	ctx, cancel := context.WithTimeout(context.Background(), 150*time.Second)
	defer cancel()

	// Node 0 is the device. Node 1 is a peer in the first organization and
	// node 2 a peer in the second, and neither ever changes.
	const device, peerFirst, peerSecond = 0, 1, 2
	first, second := addr(t, "fd06:6e7:0:1::1"), addr(t, "fd06:6e7:0:2::1")
	peers := map[int]netip.Addr{peerFirst: addr(t, "fd06:6e7:0:1::2"), peerSecond: addr(t, "fd06:6e7:0:2::2")}

	nodes := make([]*Node, 3)
	keys := make([]key.NodePublic, 3)
	for i := range nodes {
		srv := &tsnet.Server{Dir: t.TempDir(), Hostname: fmt.Sprintf("claimed-%d", i),
			ControlURL: control.HTTPTestServer.URL, AuthKey: "test", Logf: t.Logf}
		t.Cleanup(func() { srv.Close() })
		st, err := srv.Up(ctx)
		if err != nil {
			t.Fatal(err)
		}
		nodes[i], err = New(srv)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(nodes[i].Close)
		keys[i] = st.Self.PublicKey
	}
	for i, nodeKey := range keys {
		for {
			current := control.Node(nodeKey)
			if current.HomeDERP != 0 && len(current.Endpoints) > 0 {
				break
			}
			select {
			case <-ctx.Done():
				t.Fatalf("node %d has not advertised its paths", i)
			case <-time.After(10 * time.Millisecond):
			}
		}
	}

	sorted := func(addresses []netip.Addr) []netip.Addr {
		out := slices.Clone(addresses)
		slices.SortFunc(out, netip.Addr.Compare)
		return out
	}
	// The source-and-echo service every node offers on each address it holds:
	// it says which address the connection came from, then echoes.
	serve := func(listeners map[netip.Addr]net.Listener) {
		for _, ln := range listeners {
			go func() {
				for {
					conn, err := ln.Accept()
					if err != nil {
						return
					}
					go func() {
						defer conn.Close()
						fmt.Fprintln(conn, conn.RemoteAddr().(*net.TCPAddr).AddrPort().Addr())
						io.Copy(conn, conn)
					}()
				}
			}()
		}
	}

	listening := map[netip.Addr]bool{}

	// publish is the head changing what the device holds: every node is sent
	// the world in which the device has exactly `held`, and the device is told
	// its grants as a config document would tell it. It returns once every
	// engine has taken the change.
	publish := func(held ...netip.Addr) {
		t.Helper()
		world := [][]netip.Addr{held, {peers[peerFirst]}, {peers[peerSecond]}}
		prefixes := func(i int) []netip.Prefix {
			var out []netip.Prefix
			for _, a := range world[i] {
				out = append(out, netip.PrefixFrom(a, 128))
			}
			return out
		}
		for i, nodeKey := range keys {
			response, err := control.MapResponse(&tailcfg.MapRequest{NodeKey: nodeKey})
			if err != nil {
				t.Fatal(err)
			}
			for _, peer := range response.Peers {
				for j, other := range keys {
					if peer.Key == other {
						peer.Addresses, peer.AllowedIPs = prefixes(j), prefixes(j)
					}
				}
			}
			response.Node.Addresses, response.Node.AllowedIPs = prefixes(i), prefixes(i)
			response.PacketFilter = nil
			var grants []Grant
			for _, a := range world[i] {
				prefix, err := OrgPrefix(a)
				if err != nil {
					t.Fatal(err)
				}
				response.PacketFilter = append(response.PacketFilter, tailcfg.FilterRule{
					SrcIPs:   []string{prefix.String()},
					DstPorts: []tailcfg.NetPortRange{{IP: a.String(), Ports: tailcfg.PortRange{First: 8080, Last: 8080}}},
				})
				grants = append(grants, Grant{Org: prefix.String(), Address: a})
			}
			if !control.AddRawMapResponse(nodeKey, response) {
				t.Fatal("node has no map stream")
			}
			nodes[i].SetGrants(grants)
		}
		for i, node := range nodes {
			for {
				got, err := node.Addresses(ctx)
				if err != nil {
					t.Fatal(err)
				}
				status, err := node.selfStatus(ctx)
				if err != nil {
					t.Fatal(err)
				}
				settled := slices.Equal(sorted(got), sorted(world[i]))
				for j, other := range keys {
					if j == i {
						continue
					}
					peer := status.Peer[other]
					if peer == nil || !slices.Equal(sorted(overlayAddresses(peer.TailscaleIPs)), sorted(world[j])) {
						settled = false
					}
				}
				if settled {
					break
				}
				select {
				case <-ctx.Done():
					t.Fatalf("node %d never took the world %v: it holds %v", i, world, got)
				case <-time.After(10 * time.Millisecond):
				}
			}
			if i != device {
				listeners, err := node.ListenAll(world[i], 8080)
				if err != nil {
					t.Fatal(err)
				}
				serve(listeners)
				continue
			}
			// The device's listeners are bound once and never closed, so that
			// an address it has lost goes unanswered because the overlay no
			// longer carries anything to it, and not because nothing listens.
			for _, a := range world[i] {
				if listening[a] {
					continue
				}
				ln, err := node.Listen(a, 8080)
				if err != nil {
					t.Fatal(err)
				}
				t.Cleanup(func() { ln.Close() })
				listening[a] = true
				serve(map[netip.Addr]net.Listener{a: ln})
			}
		}
	}

	type session struct {
		conn   net.Conn
		reader *bufio.Reader
	}
	// open dials the way every connection in the connector is dialled, and
	// returns the connection with the address the far end saw it come from.
	open := func(from int, destination netip.Addr, timeout time.Duration) (*session, string, error) {
		dialCtx, cancel := context.WithTimeout(ctx, timeout)
		defer cancel()
		conn, err := nodes[from].DialInOrg(dialCtx, netip.AddrPortFrom(destination, 8080))
		if err != nil {
			return nil, "", err
		}
		conn.SetDeadline(time.Now().Add(timeout))
		reader := bufio.NewReader(conn)
		seen, err := reader.ReadString('\n')
		if err != nil {
			conn.Close()
			return nil, "", err
		}
		return &session{conn, reader}, strings.TrimSpace(seen), nil
	}
	// echoes sends a line down an open connection and wants it back.
	echoes := func(s *session) error {
		s.conn.SetDeadline(time.Now().Add(3 * time.Second))
		if _, err := fmt.Fprintln(s.conn, "still here"); err != nil {
			return err
		}
		line, err := s.reader.ReadString('\n')
		if err != nil {
			return err
		}
		if line != "still here\n" {
			return fmt.Errorf("echoed %q", line)
		}
		return nil
	}
	// carries is traffic in an organization, both ways, each end seeing the
	// other's address in that organization.
	carries := func(t *testing.T, own netip.Addr, peer int) {
		t.Helper()
		for _, way := range []struct {
			from        int
			destination netip.Addr
			source      netip.Addr
		}{{device, peers[peer], own}, {peer, own, peers[peer]}} {
			s, seen, err := open(way.from, way.destination, 20*time.Second)
			if err != nil {
				t.Fatalf("node %d to %s: %v", way.from, way.destination, err)
			}
			s.conn.Close()
			if seen != way.source.String() {
				t.Fatalf("node %d to %s was seen coming from %s, want %s", way.from, way.destination, seen, way.source)
			}
		}
	}
	// fails wants an attempt to stop succeeding, and then to go on failing. An
	// engine takes a new netmap a moment after it reports it, so the first few
	// attempts may still get through.
	fails := func(t *testing.T, what string, attempt func() error) {
		t.Helper()
		deadline := time.Now().Add(30 * time.Second)
		for attempt() == nil {
			if time.Now().After(deadline) {
				t.Fatalf("%s still works", what)
			}
			time.Sleep(200 * time.Millisecond)
		}
		err := attempt()
		if err == nil {
			t.Fatalf("%s failed once and then worked again", what)
		}
		t.Logf("%s: %v", what, err)
	}
	// lost is everything that must be true of an organization the device no
	// longer belongs to: it will not dial into it, nothing in it reaches the
	// address it had, and a connection it had open there carries nothing more.
	lost := func(t *testing.T, was netip.Addr, peer int, open_ *session) {
		t.Helper()
		_, _, err := open(device, peers[peer], 2*time.Second)
		if !errors.Is(err, ErrNoGrant) {
			t.Fatalf("the device dialling into the organization it lost = %v, want %v", err, ErrNoGrant)
		}
		fails(t, fmt.Sprintf("the lost organization's peer reaching the device at %s", was), func() error {
			s, _, err := open(peer, was, 2*time.Second)
			if err == nil {
				s.conn.Close()
			}
			return err
		})
		fails(t, "the connection the device had open in the lost organization", func() error { return echoes(open_) })
		open_.conn.Close()
	}
	identity := func() key.NodePublic {
		t.Helper()
		status, err := nodes[device].selfStatus(ctx)
		if err != nil {
			t.Fatal(err)
		}
		return status.Self.PublicKey
	}
	held := func(want ...netip.Addr) {
		t.Helper()
		got, err := nodes[device].Addresses(ctx)
		if err != nil {
			t.Fatal(err)
		}
		if !slices.Equal(sorted(got), sorted(want)) {
			t.Fatalf("the device holds %v, want %v", got, want)
		}
		if identity() != keys[device] {
			t.Fatal("the device is a different node than the one that joined")
		}
	}
	keep := func(t *testing.T, own netip.Addr, peer int) *session {
		t.Helper()
		s, seen, err := open(device, peers[peer], 20*time.Second)
		if err != nil {
			t.Fatal(err)
		}
		if seen != own.String() {
			t.Fatalf("seen coming from %s, want %s", seen, own)
		}
		t.Cleanup(func() { s.conn.Close() })
		return s
	}

	// Joined through the first organization, and only that.
	publish(first)
	held(first)
	carries(t, first, peerFirst)
	if _, _, err := open(device, peers[peerSecond], 2*time.Second); !errors.Is(err, ErrNoGrant) {
		t.Fatalf("dialling into an organization the device is not in = %v, want %v", err, ErrNoGrant)
	}
	if s, _, err := open(peerSecond, second, 2*time.Second); err == nil {
		s.conn.Close()
		t.Fatalf("%s answered before the device was given it", second)
	}
	inFirst := keep(t, first, peerFirst)

	// Given to the second organization while it runs: the same node, the
	// address it had, one more, and the connection it had open still carrying.
	publish(first, second)
	held(first, second)
	if err := echoes(inFirst); err != nil {
		t.Fatalf("the connection open in the first organization did not survive joining the second: %v", err)
	}
	carries(t, first, peerFirst)
	carries(t, second, peerSecond)
	inSecond := keep(t, second, peerSecond)

	// The organization it joined first lets go. It is still the same node, in
	// the second alone.
	publish(second)
	held(second)
	lost(t, first, peerFirst, inFirst)
	if err := echoes(inSecond); err != nil {
		t.Fatalf("the connection open in the organization that kept the device: %v", err)
	}
	carries(t, second, peerSecond)

	// And the other order: back in both, then the one it was added to later
	// lets go, and the first is what remains.
	publish(first, second)
	held(first, second)
	if err := echoes(inSecond); err != nil {
		t.Fatalf("the connection open in the second organization did not survive rejoining the first: %v", err)
	}
	carries(t, first, peerFirst)
	carries(t, second, peerSecond)
	inFirst = keep(t, first, peerFirst)

	publish(first)
	held(first)
	lost(t, second, peerSecond, inSecond)
	if err := echoes(inFirst); err != nil {
		t.Fatalf("the connection open in the organization that kept the device: %v", err)
	}
	carries(t, first, peerFirst)
}
