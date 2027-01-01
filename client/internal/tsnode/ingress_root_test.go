//go:build linux && interface_root

package tsnode_test

import (
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/google/nftables"
	"github.com/google/nftables/expr"
	"golang.org/x/sys/unix"
	"tailscale.com/client/local"
	"tailscale.com/feature/buildfeatures"
	"tailscale.com/net/netns"
	"tailscale.com/tsnet"

	"github.com/sho/6net/client/internal/product"
	"github.com/sho/6net/client/internal/sysenv"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
)

// The overlay ingress filter under a node that has joined: the real engine on
// a real TUN, with the OS router's routes and rules, against the local head.
// internal/overlayingress proves the rules packet by packet; this proves they
// are in place around a running node and leave its own traffic alone.
//
// Run as root, on Linux, with iproute2, in a container or VM that is thrown
// away afterwards, and say so with OVERLAY_INGRESS_JOIN=1:
//
//	go test -c -tags interface_root -o /tmp/tsnode.test ./internal/tsnode
//	OVERLAY_INGRESS_JOIN=1 /tmp/tsnode.test -test.v -test.run Joined
//
// The test makes two network namespaces of its own, joined by a veth, and
// runs itself again inside each. "node" holds the head, its relay and the
// node under test, in interface mode. "neighbour" holds a second node of the
// same head, in userspace mode: a peer of the first whose only way to it is
// the link between them. The node's namespace gets a resolv.conf of its own,
// so the engine's DNS configurator writes there; it is asked for explicitly
// because that configurator may still reach a host's resolver service.
const (
	joinEnv      = "OVERLAY_INGRESS_JOIN"
	joinNodeEnv  = "OVERLAY_INGRESS_JOIN_NODE"
	joinPeerEnv  = "OVERLAY_INGRESS_JOIN_PEER"
	joinPortsEnv = "OVERLAY_INGRESS_JOIN_PORTS"
	// noTablesEnv says this kernel has no nf_tables: see
	// TestWithoutTheFilterAFirstJoinIsRefusedAndARejoinSaysSo.
	noTablesEnv = "OVERLAY_INGRESS_NO_NFTABLES"

	joinedPort = 7001
	// Where the node listens on every address it has, as a program that
	// names none does: TCP and UDP.
	everyTCPPort = 8081
	everyUDPPort = 9092
)

var (
	joinNodeLAN      = netip.MustParseAddr("2001:db8:1::1")
	joinNeighbourLAN = netip.MustParseAddr("2001:db8:1::2")
	// The link's IPv4: an address each, and beside it one each in the
	// carrier-grade NAT range (100.64.0.0/10), which is where a head that
	// hands out IPv4 addresses takes them from and also where some networks
	// number their machines.
	joinNodeLAN4        = netip.MustParseAddr("192.0.2.1")
	joinNeighbourLAN4   = netip.MustParseAddr("192.0.2.2")
	joinNodeCGNAT       = netip.MustParseAddr("100.64.9.1")
	joinNeighbourCGNAT  = netip.MustParseAddr("100.64.9.2")
	carrierGradeNAT     = netip.MustParsePrefix("100.64.0.0/10")
	overlayRange        = netip.MustParsePrefix("fd06:6e7::/48")
	engineIPv4Resolver  = "100.100.100.100"
	overlayResolverAddr = "fd06:6e7::53"
)

func TestAJoinedNodeAcceptsOverlayTrafficOnlyFromItsPeers(t *testing.T) {
	if os.Geteuid() != 0 {
		t.Skip("needs root")
	}
	switch {
	case os.Getenv(joinPeerEnv) != "":
		joinedPeer(t, os.Getenv(joinPeerEnv))
	case os.Getenv(joinNodeEnv) != "":
		joinedNode(t, os.Getenv(joinNodeEnv))
	case !tsnode.JoinAsked:
		t.Skipf("%s unset: this test joins a node in interface mode, and is for a machine that is thrown away", joinEnv)
	case tsnode.NoTablesHere:
		t.Skipf("%s is set: this kernel has no nf_tables", noTablesEnv)
	default:
		joinNamespaces(t)
	}
}

// On a kernel without nf_tables there is no filter. A node that has never
// joined is refused interface mode, at once and with nothing made, and so is
// one that has its identity and did not last run in interface mode, or that
// is set to run only behind the filter. One that last ran in interface mode
// starts, says so where it will be read, and stops cleanly. So does one that
// is told to start without the filter, at each start, and says it was told.
//
// Only where it is asked for: it needs a kernel whose nf_tables module is
// unloaded and kept from loading again, and OVERLAY_INGRESS_JOIN as above.
func TestWithoutTheFilterAFirstJoinIsRefusedAndARejoinSaysSo(t *testing.T) {
	if os.Geteuid() != 0 {
		t.Skip("needs root")
	}
	if !tsnode.JoinAsked || !tsnode.NoTablesHere {
		t.Skipf("%s or %s unset: this is for a kernel with no nf_tables, on a machine that is thrown away", joinEnv, noTablesEnv)
	}
	if os.Getenv(joinNodeEnv) == "" {
		joinNamespaces(t)
		return
	}
	ctx, cancel := context.WithTimeout(t.Context(), 2*time.Minute)
	defer cancel()
	head := tsnodetest.NewHead(t)
	dir := filepath.Join(t.TempDir(), "state")

	start := time.Now()
	node, err := tsnode.Up(ctx, tsnode.Options{
		ControlURL: head.URL, AuthKey: "test", Hostname: "node", Dir: dir, Interface: true,
	})
	if !errors.Is(err, tsnode.ErrNoIngressFilter) {
		node.Close()
		t.Fatalf("a first join in interface mode: %v, want ErrNoIngressFilter", err)
	}
	t.Logf("a first join, after %v: %v", time.Since(start).Round(time.Millisecond), err)
	if took := time.Since(start); took > 2*time.Second {
		t.Fatalf("the refusal took %v", took)
	}
	if _, err := os.Stat(dir); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("a refused join made its state directory: %v", err)
	}
	if _, err := net.InterfaceByName("6net0"); err == nil {
		t.Fatal("a refused join made the interface")
	}

	// The identity, earned in userspace mode, which needs no filter.
	node, err = tsnode.Up(ctx, tsnode.Options{ControlURL: head.URL, AuthKey: "test", Hostname: "node", Dir: dir})
	if err != nil {
		t.Fatalf("a join in userspace mode: %v", err)
	}
	if in := node.Ingress(); in.Applies {
		t.Fatalf("a userspace node has a filter: %+v", in)
	}
	node.Close()

	// Having that identity is not having run in interface mode: started in
	// it now, the node is refused as the first join was, and makes nothing.
	var warned []string
	warnf := func(format string, args ...any) { warned = append(warned, fmt.Sprintf(format, args...)) }
	for what, opts := range map[string]tsnode.Options{
		"a node that joined in userspace mode":                   {},
		"a node that ran in interface mode, the filter required": {RanOnInterface: true, RequireIngressFilter: true},
	} {
		opts.ControlURL, opts.Hostname, opts.Dir, opts.Interface, opts.Warnf = head.URL, "node", dir, true, warnf
		start := time.Now()
		node, err = tsnode.Up(ctx, opts)
		if !errors.Is(err, tsnode.ErrNoIngressFilter) {
			node.Close()
			t.Fatalf("%s, started in interface mode: %v, want ErrNoIngressFilter", what, err)
		}
		t.Logf("%s, after %v: %v", what, time.Since(start).Round(time.Millisecond), err)
		if _, err := net.InterfaceByName("6net0"); err == nil {
			t.Fatalf("%s: the refused start made the interface", what)
		}
		if len(warned) != 0 {
			t.Fatalf("%s: the refused start warned %q", what, warned)
		}
	}

	// One that last ran in interface mode starts, and says so.
	node, err = tsnode.Up(ctx, tsnode.Options{
		ControlURL: head.URL, Hostname: "node", Dir: dir, Interface: true, RanOnInterface: true, Warnf: warnf,
	})
	if err != nil {
		t.Fatalf("a rejoin in interface mode: %v", err)
	}
	in := node.Ingress()
	t.Logf("rejoined on 6net0 without the filter: %+v", in)
	if !in.Applies || in.Installed || in.Reason == "" || !strings.Contains(in.StartedWithout, "it last ran in interface mode") {
		t.Fatalf("Ingress = %+v, want one that applies, is not installed, and says why and why the node runs all the same", in)
	}
	if len(warned) != 1 || !strings.Contains(warned[0], "WARNING: the overlay ingress filter is not installed") {
		t.Fatalf("warned %q, want the one warning", warned)
	}
	t.Log(warned[0])
	if _, err := net.InterfaceByName("6net0"); err != nil {
		t.Fatalf("the rejoined node has no interface: %v", err)
	}
	node.Close()
	node.Close()
	if err := node.CloseErr(); err != nil {
		t.Fatalf("CloseErr = %v", err)
	}
	if _, err := net.InterfaceByName("6net0"); err == nil {
		t.Fatal("6net0 is still there after the node closed")
	}

	// One with no record of interface mode, told to start in it all the
	// same, starts, and says that it was told to: in its warning and in its
	// state, at every start and not the first alone.
	const told = "it was told to (--allow-unfiltered-interface)"
	for start := 1; start <= 2; start++ {
		warned = nil
		node, err = tsnode.Up(ctx, tsnode.Options{
			ControlURL: head.URL, Hostname: "node", Dir: dir, Interface: true, Warnf: warnf,
			AllowUnfilteredInterface: true, LastMode: "it last came up in userspace mode",
		})
		if err != nil {
			t.Fatalf("start %d of a node told to start without the filter: %v", start, err)
		}
		in := node.Ingress()
		t.Logf("start %d, told to start without the filter: %+v", start, in)
		if !in.Applies || in.Installed || in.Reason == "" || !strings.Contains(in.StartedWithout, told) {
			t.Fatalf("start %d: Ingress = %+v, want one that is not installed, and says why and that the node was told to start", start, in)
		}
		if len(warned) != 1 || !strings.Contains(warned[0], "WARNING: the overlay ingress filter is not installed") || !strings.Contains(warned[0], "because "+told) {
			t.Fatalf("start %d warned %q, want the one warning, saying it was told to", start, warned)
		}
		if _, err := net.InterfaceByName("6net0"); err != nil {
			t.Fatalf("start %d: the node has no interface: %v", start, err)
		}
		node.Close()
		if err := node.CloseErr(); err != nil {
			t.Fatalf("start %d: CloseErr = %v", start, err)
		}
	}
}

// joinNamespaces makes the two namespaces and the link, and runs this test
// again inside "node".
func joinNamespaces(t *testing.T) {
	if _, err := exec.LookPath("ip"); err != nil {
		t.Fatal("needs iproute2's ip")
	}
	id := os.Getpid()
	node, neighbour := fmt.Sprintf("ojn%d", id), fmt.Sprintf("ojb%d", id)
	vn, vb := fmt.Sprintf("oj%dn", id), fmt.Sprintf("oj%db", id)

	// ip netns exec puts these over /etc's own inside the namespace.
	etc := filepath.Join("/etc/netns", node)
	if err := os.MkdirAll(etc, 0o755); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(etc) })
	if err := os.WriteFile(filepath.Join(etc, "resolv.conf"), []byte("nameserver ::1\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	joinRun(t, "ip", "netns", "add", node)
	t.Cleanup(func() { exec.Command("ip", "netns", "del", node).Run() })
	joinRun(t, "ip", "netns", "add", neighbour)
	t.Cleanup(func() { exec.Command("ip", "netns", "del", neighbour).Run() })

	joinRun(t, "ip", "link", "add", vn, "type", "veth", "peer", "name", vb)
	joinRun(t, "ip", "link", "set", vn, "netns", node)
	joinRun(t, "ip", "link", "set", vb, "netns", neighbour)
	for _, end := range []struct {
		ns, dev string
		addr    netip.Addr
	}{{node, vn, joinNodeLAN}, {neighbour, vb, joinNeighbourLAN}} {
		joinRun(t, "ip", "-n", end.ns, "link", "set", "lo", "up")
		joinRun(t, "ip", "-n", end.ns, "addr", "add", end.addr.String()+"/64", "dev", end.dev, "nodad")
		joinRun(t, "ip", "-n", end.ns, "link", "set", end.dev, "up")
	}
	for _, end := range []struct {
		ns, dev    string
		lan, cgnat netip.Addr
	}{{node, vn, joinNodeLAN4, joinNodeCGNAT}, {neighbour, vb, joinNeighbourLAN4, joinNeighbourCGNAT}} {
		joinRun(t, "ip", "-n", end.ns, "addr", "add", end.lan.String()+"/24", "dev", end.dev)
		joinRun(t, "ip", "-n", end.ns, "addr", "add", end.cgnat.String()+"/24", "dev", end.dev)
	}
	// The neighbour's kernel sends the overlay's range to the node, and the
	// range a head's IPv4 addresses are in.
	joinRun(t, "ip", "-n", neighbour, "-6", "route", "add", "fd06:6e7::/48", "via", joinNodeLAN.String(), "dev", vb)
	joinRun(t, "ip", "-n", neighbour, "route", "add", carrierGradeNAT.String(), "via", joinNodeLAN4.String(), "dev", vb)
	// A new namespace takes the machine's own settings. With reverse-path
	// filtering the node's kernel would drop a datagram whose source it has
	// no route back to; this test is about what the node does with one that
	// arrives.
	for _, conf := range []string{"all", "default", vn} {
		joinRun(t, "ip", "netns", "exec", node, "sh", "-c", "echo 0 > /proc/sys/net/ipv4/conf/"+conf+"/rp_filter")
	}

	cmd := exec.Command("ip", "netns", "exec", node, os.Args[0],
		"-test.run", "^"+t.Name()+"$", "-test.v", "-test.count=1", "-test.timeout=4m")
	// With the PATH `6net` runs a node in interface mode with.
	cmd.Env = append(os.Environ(), sysenv.Env()[0], joinNodeEnv+"="+neighbour, joinEnv+"=1")
	if tsnode.NoTablesHere {
		cmd.Env = append(cmd.Env, noTablesEnv+"=1")
	}
	out, err := cmd.CombinedOutput()
	t.Logf("inside the node's namespace:\n%s", out)
	if err != nil {
		t.Fatalf("the test inside the node's namespace failed: %v", err)
	}
}

// joinedNode is the node's side: the head, the node in interface mode, a
// listener on its overlay address, and the peer started next door.
func joinedNode(t *testing.T, neighbour string) {
	ctx, cancel := context.WithTimeout(t.Context(), 3*time.Minute)
	defer cancel()

	head := tsnodetest.NewHead(t)
	head.Resolves()
	// The head and its relay listen on loopback. Hand both across the link.
	ports := []string{portOf(t, head.URL), strconv.Itoa(head.DERP.Regions[1].Nodes[0].DERPPort)}
	for _, port := range ports {
		passOn(t, net.JoinHostPort(joinNodeLAN.String(), port), net.JoinHostPort("127.0.0.1", port))
	}

	const tun = "6net0"
	node, err := tsnode.Up(ctx, tsnode.Options{
		ControlURL: head.URL, AuthKey: "test", Hostname: "node", Dir: t.TempDir(), Interface: true,
		Warnf: func(format string, args ...any) { t.Errorf("the node warned: "+format, args...) },
	})
	if err != nil {
		t.Fatalf("up in interface mode: %v", err)
	}
	closed := false
	defer func() {
		if !closed {
			node.Close()
		}
	}()

	if in := node.Ingress(); !in.Applies || !in.Installed {
		t.Fatalf("a joined node in interface mode has no filter: %+v", in)
	}
	if !hasTable(t, "overlay_ingress_"+tun) {
		t.Fatalf("no table for %s", tun)
	}
	// The numbers this process holds its two files at, in a start as the
	// daemon makes it. A process that is killed is let go of from its highest
	// descriptor down, so the overlay interface goes before the socket that
	// owns the filter's second table only where a descriptor of the
	// interface's file is numbered above that socket's: the filter keeps one
	// there.
	tunFD, owner, above := node.IngressDescriptors()
	t.Logf("descriptors in this start: the overlay interface's file as the engine opened it %d, the socket that owns the filter's second table %d, the interface's file as the filter keeps it %d", tunFD, owner, above)
	if tunFD < 0 || above < 0 {
		t.Errorf("the filter does not keep the overlay interface's file: descriptors %d and %d", tunFD, above)
	}
	if owner >= 0 && above <= owner {
		t.Errorf("the overlay interface's file is kept at %d, which is not above the owning socket's %d", above, owner)
	}
	if in := node.Ingress(); owner < 0 && in.Tables != "first" {
		t.Errorf("no socket owns a table, and the filter says it has %q", in.Tables)
	}
	addrs, err := node.Addresses(ctx)
	if err != nil || len(addrs) == 0 {
		t.Fatalf("the node's overlay addresses: %v %v", addrs, err)
	}
	overlay := netip.AddrPortFrom(addrs[0], joinedPort)
	t.Logf("joined as %s on %s", addrs[0], tun)

	// A kernel socket on the overlay address, as any program here has. The
	// node knows its address before the kernel has it on the interface, so
	// wait for that, and not for ever.
	var ln net.Listener
	for start := time.Now(); ; time.Sleep(20 * time.Millisecond) {
		if ln, err = net.Listen("tcp6", overlay.String()); err == nil {
			break
		}
		if !errors.Is(err, unix.EADDRNOTAVAIL) || time.Since(start) > 15*time.Second {
			t.Fatalf("listen on %s, %v after the node was up: %v", overlay, time.Since(start).Round(time.Millisecond), err)
		}
	}
	defer ln.Close()
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			fmt.Fprintf(c, "overlay from %s\n", c.RemoteAddr())
			c.Close()
		}
	}()

	// This machine reaches its own overlay address.
	if got, err := joinDial(ctx, nil, "", overlay.String()); err != nil {
		t.Fatalf("a local connection to the overlay address: %v", err)
	} else {
		t.Logf("local: %s", got)
	}

	// And the node's own listener beside it, which is bound to the interface
	// as well as to the address: this machine reaches that too, and so does
	// the peer next door, below.
	own, err := node.Listen(addrs[0], joinedPort+1)
	if err != nil {
		t.Fatalf("the node's own listener on %s: %v", addrs[0], err)
	}
	defer own.Close()
	go func() {
		for {
			c, err := own.Accept()
			if err != nil {
				return
			}
			fmt.Fprintf(c, "the node's own listener from %s\n", c.RemoteAddr())
			c.Close()
		}
	}()
	if got, err := joinDial(ctx, nil, "", netip.AddrPortFrom(addrs[0], joinedPort+1).String()); err != nil {
		t.Fatalf("a local connection to the node's own listener: %v", err)
	} else {
		t.Logf("local, to the node's own listener: %s", got)
	}

	// Every TCP listener this process has on the overlay address, as the
	// kernel lists them. This test's own, above, is on the address alone, as
	// any program's is. The node's is bound to the interface. In a build as a
	// release is built there is no other. A build without
	// ts_omit_peerapiserver has the engine's peer listener too, which is on
	// the address alone: it has the filter and the engine's own check of who
	// is calling, and not the binding.
	if out, err := exec.Command("ss", "-H", "-6", "-ltn").Output(); err != nil {
		t.Logf("the listeners were not listed: ss: %v", err)
	} else {
		var bound, alone []string
		for _, line := range strings.Split(string(out), "\n") {
			fields := strings.Fields(line)
			if len(fields) < 4 || !strings.HasPrefix(fields[3], "["+addrs[0].String()+"]") {
				continue
			}
			switch local := fields[3]; {
			case strings.HasPrefix(local, "["+addrs[0].String()+"]%"+tun+":"):
				bound = append(bound, local)
			case local == "["+addrs[0].String()+"]:"+strconv.Itoa(joinedPort):
				// This test's own.
			default:
				alone = append(alone, local)
			}
		}
		t.Logf("listeners on the overlay address: bound to %s %q, on the address alone beside this test's %q", tun, bound, alone)
		if len(bound) != 1 {
			t.Errorf("%d listeners on the overlay address are bound to %s, want the node's own: %q", len(bound), tun, bound)
		}
		switch {
		case buildfeatures.HasPeerAPIServer:
			t.Logf("this build has the engine's peer listener, which a release build (ts_omit_peerapiserver) has not: %d on the address alone", len(alone))
		case len(alone) != 0:
			t.Errorf("a build as a release is built has listeners on the overlay address that are not bound to %s: %q", tun, alone)
		}
	}

	// The head of this test hands every node an IPv4 address beside its
	// overlay address, as a head does that is not told what a node's
	// addresses are. None of that is the machine's: see onlyTheOverlay.
	every := listenOnEveryAddress(t)
	onlyTheOverlay(t, tun)
	watched := watchIPv4Routes(ctx, tun)
	crossed := watchPackets(t, tun)

	cmd := exec.CommandContext(ctx, "ip", "netns", "exec", neighbour, os.Args[0],
		"-test.run", "^"+t.Name()+"$", "-test.v", "-test.count=1", "-test.timeout=3m")
	cmd.Env = append(os.Environ(), joinPeerEnv+"="+overlay.String(), joinPortsEnv+"="+strings.Join(ports, ","))
	out, err := cmd.CombinedOutput()
	t.Logf("inside the neighbour's namespace:\n%s", out)
	if err != nil {
		// And on: what the node has to say of it is below.
		t.Errorf("the neighbour's side failed: %v", err)
	}

	// With a peer in the netmap, which has an IPv4 address of the head's too.
	onlyTheOverlay(t, tun)
	if routes := watched(); len(routes) != 0 {
		t.Errorf("while the peer was there, IPv4 was routed into %s:\n%s", tun, strings.Join(routes, "\n"))
	}
	if ipv4, ipv6 := crossed(); ipv4 != 0 || ipv6 == 0 {
		t.Errorf("%d IPv4 and %d IPv6 packets crossed %s, want none and some", ipv4, ipv6, tun)
	}
	heard := every()
	t.Logf("datagrams at the node's every-address socket: %v", heard)
	if from, ok := heard["to the node's IPv4 address of the head's"]; ok {
		t.Errorf("a datagram from %s for the IPv4 address the head gave the node was delivered", from)
	}
	if from, ok := heard["on the carrier-grade NAT link"]; !ok || from.Addr() != joinNeighbourCGNAT {
		t.Errorf("the neighbour's datagram on the link's own carrier-grade NAT addresses was not delivered (from %v, %v)", from, ok)
	}
	// A datagram on the link from an IPv4 address the head gave a peer is
	// attributed to nobody, and is not answered into the overlay.
	if from, ok := heard["from a peer's IPv4 address"]; !ok || !carrierGradeNAT.Contains(from.Addr()) {
		t.Errorf("the rig: the datagram from a peer's IPv4 address did not arrive at the link's address (from %v, %v)", from, ok)
	} else {
		if peer, err := node.WhoIs(ctx, from, addrs[0]); !errors.Is(err, local.ErrPeerNotFound) {
			t.Errorf("a datagram on the link from %s, a peer's IPv4 address, is attributed to %+v (%v), want to nobody", from, peer, err)
		}
		route, err := exec.Command("ip", "route", "get", from.Addr().String()).CombinedOutput()
		if strings.Contains(string(route), tun) {
			t.Errorf("what is sent to %s, a peer's IPv4 address, goes into %s: %s", from.Addr(), tun, route)
		}
		t.Logf("to %s, a peer's IPv4 address, the node's kernel says: %s (%v)", from.Addr(), strings.TrimSpace(string(route)), err)
	}

	in := node.Ingress()
	t.Logf("after the neighbour: %+v", in)
	if !in.Installed || in.DroppedToOverlay == 0 {
		t.Fatalf("the filter counted nothing the neighbour's kernel sent: %+v", in)
	}
	if in.DroppedFromOverlay != 0 {
		t.Fatalf("the filter counted a packet from an overlay source, and nothing here sent one: %+v", in)
	}

	// Clean-up beside a running node leaves the filter it is keeping.
	if err := tsnode.CleanUp(t.Logf, product.Default()); err != nil {
		t.Fatalf("CleanUp beside a running node: %v", err)
	}
	if in := node.Ingress(); !in.Installed || in.Restored != 0 {
		t.Fatalf("after CleanUp beside the running node: %+v, want the filter as it was", in)
	}

	// Closed from two places at once, and again.
	var closing sync.WaitGroup
	for range 2 {
		closing.Go(node.Close)
	}
	closing.Wait()
	node.Close()
	closed = true
	if err := node.CloseErr(); err != nil {
		t.Fatalf("CloseErr = %v", err)
	}
	if hasTable(t, "overlay_ingress_"+tun) {
		t.Fatal("the table is still there after the node closed")
	}
	if _, err := net.InterfaceByName(tun); err == nil {
		t.Fatalf("%s is still there after the node closed", tun)
	}
}

// onlyTheOverlay says what of the node is on the machine: on its interface no
// address but the overlay's, into it no route but the overlay's, and for a
// resolver not the engine's IPv4 one.
func onlyTheOverlay(t *testing.T, tun string) {
	t.Helper()
	dev, err := net.InterfaceByName(tun)
	if err != nil {
		t.Fatal(err)
	}
	held, err := dev.Addrs()
	if err != nil {
		t.Fatal(err)
	}
	overlays := 0
	for _, a := range held {
		p := netip.MustParsePrefix(a.String())
		switch {
		case overlayRange.Contains(p.Addr()):
			overlays++
		case p.Addr().Is6() && p.Addr().IsLinkLocalUnicast():
		default:
			t.Errorf("%s holds %s, which is not the overlay's", tun, p)
		}
	}
	if overlays == 0 {
		t.Errorf("%s holds no overlay address: %v", tun, held)
	}
	for _, family := range []string{"-4", "-6"} {
		out, err := exec.Command("ip", family, "route", "show", "table", "all").CombinedOutput()
		if err != nil {
			t.Fatalf("ip %s route show table all: %v\n%s", family, err, out)
		}
		for _, line := range strings.Split(strings.TrimSpace(string(out)), "\n") {
			fields := strings.Fields(line)
			if !strings.Contains(line, "dev "+tun) || len(fields) == 0 {
				continue
			}
			to := fields[0]
			if to == "local" || to == "anycast" || to == "multicast" {
				to = fields[1]
			}
			p, err := netip.ParsePrefix(to)
			if err != nil {
				if a, addrErr := netip.ParseAddr(to); addrErr == nil {
					p, err = netip.PrefixFrom(a, a.BitLen()), nil
				}
			}
			linkLocal := err == nil && p.Addr().Is6() && (p.Addr().IsLinkLocalUnicast() || p.Addr().IsMulticast())
			if err != nil || !(linkLocal || (p.Bits() >= overlayRange.Bits() && overlayRange.Contains(p.Addr()))) {
				t.Errorf("a route into %s that is not the overlay's: %s", tun, line)
			}
		}
	}
	conf, err := os.ReadFile("/etc/resolv.conf")
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(conf), engineIPv4Resolver) {
		t.Errorf("the machine's resolver is the engine's IPv4 address, which has no route:\n%s", conf)
	}
	if !strings.Contains(string(conf), "nameserver "+overlayResolverAddr) {
		t.Errorf("the machine's resolver is not the overlay's service address:\n%s", conf)
	}
}

// watchPackets counts, until the returned function is called, the packets the
// machine is given by tun or gives to it. It listens for every protocol: a
// packet socket for one alone is not told of what the machine sends.
func watchPackets(t *testing.T, tun string) func() (ipv4, ipv6 int) {
	t.Helper()
	dev, err := net.InterfaceByName(tun)
	if err != nil {
		t.Fatal(err)
	}
	every := binary.BigEndian.Uint16(binary.NativeEndian.AppendUint16(nil, unix.ETH_P_ALL)) // in network byte order
	fd, err := unix.Socket(unix.AF_PACKET, unix.SOCK_DGRAM|unix.SOCK_CLOEXEC|unix.SOCK_NONBLOCK, int(every))
	if err != nil {
		t.Fatal(err)
	}
	f := os.NewFile(uintptr(fd), "the packets on "+tun)
	if err := unix.Bind(fd, &unix.SockaddrLinklayer{Protocol: every, Ifindex: dev.Index}); err != nil {
		f.Close()
		t.Fatal(err)
	}
	var seen [2]int
	done := make(chan struct{})
	go func() {
		defer close(done)
		for b := make([]byte, 2048); ; {
			n, err := f.Read(b)
			switch {
			case err != nil:
				return
			case n > 0 && b[0]>>4 == 4:
				seen[0]++
			case n > 0 && b[0]>>4 == 6:
				seen[1]++
			}
		}
	}()
	return func() (ipv4, ipv6 int) {
		defer f.Close()
		if err := f.SetReadDeadline(time.Now().Add(100 * time.Millisecond)); err != nil {
			t.Fatal(err)
		}
		<-done
		return seen[0], seen[1]
	}
}

// watchIPv4Routes looks, until the returned function is called, for an IPv4
// route into tun, and returns each it saw.
func watchIPv4Routes(ctx context.Context, tun string) func() []string {
	ctx, stop := context.WithCancel(ctx)
	done := make(chan []string, 1)
	go func() {
		seen := map[string]bool{}
		var routes []string
		for {
			out, _ := exec.Command("ip", "-4", "route", "show", "table", "all").CombinedOutput()
			for _, line := range strings.Split(string(out), "\n") {
				if strings.Contains(line, "dev "+tun) && !seen[line] {
					seen[line] = true
					routes = append(routes, line)
				}
			}
			select {
			case <-ctx.Done():
				done <- routes
				return
			case <-time.After(100 * time.Millisecond):
			}
		}
	}()
	return func() []string { stop(); return <-done }
}

// listenOnEveryAddress listens as a program does that names no address: TCP,
// answering each connection with where it came from, and UDP. The returned
// function says which datagrams arrived, by what they said, and from where.
func listenOnEveryAddress(t *testing.T) func() map[string]netip.AddrPort {
	t.Helper()
	ln, err := net.Listen("tcp", net.JoinHostPort("", strconv.Itoa(everyTCPPort)))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close() })
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			fmt.Fprintf(c, "every address, from %s\n", c.RemoteAddr())
			c.Close()
		}
	}()
	pc, err := net.ListenUDP("udp", &net.UDPAddr{Port: everyUDPPort})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { pc.Close() })
	var mu sync.Mutex
	heard := map[string]netip.AddrPort{}
	go func() {
		for b := make([]byte, 256); ; {
			n, from, err := pc.ReadFromUDPAddrPort(b)
			if err != nil {
				return
			}
			mu.Lock()
			heard[string(b[:n])] = netip.AddrPortFrom(from.Addr().Unmap(), from.Port())
			mu.Unlock()
		}
	}()
	return func() map[string]netip.AddrPort {
		time.Sleep(200 * time.Millisecond)
		mu.Lock()
		defer mu.Unlock()
		out := map[string]netip.AddrPort{}
		for said, from := range heard {
			out[said] = from
		}
		return out
	}
}

// joinedPeer is the neighbour's side. Its kernel is refused; the node it runs,
// a peer of the first, is answered, relayed and then direct across the link.
func joinedPeer(t *testing.T, target string) {
	ctx, cancel := context.WithTimeout(t.Context(), 2*time.Minute)
	defer cancel()
	netns.SetEnabled(false)

	var control string
	for i, port := range strings.Split(os.Getenv(joinPortsEnv), ",") {
		passOn(t, net.JoinHostPort("127.0.0.1", port), net.JoinHostPort(joinNodeLAN.String(), port))
		if i == 0 {
			control = "http://" + net.JoinHostPort("127.0.0.1", port)
		}
	}

	// Not a peer: the neighbour's kernel, sending to the overlay address.
	if got, err := joinDial(ctx, nil, joinNeighbourLAN.String(), target); err == nil {
		t.Fatalf("the neighbour's kernel reached the overlay address: %q", got)
	} else {
		t.Logf("the neighbour's kernel: %v", err)
	}

	// First with no way to the node but the relay: this namespace sends no
	// UDP to the node's address, so no direct path can form.
	unblock := blockUDPTo(t, joinNodeLAN, joinNodeLAN4, joinNodeCGNAT)

	srv := &tsnet.Server{Dir: t.TempDir(), Hostname: "peer", ControlURL: control, AuthKey: "test", Ephemeral: true}
	defer srv.Close()
	if _, err := srv.Up(ctx); err != nil {
		t.Fatalf("the peer did not come up: %v", err)
	}
	lc, err := srv.LocalClient()
	if err != nil {
		t.Fatal(err)
	}
	got, err := joinDial(ctx, srv, "", target)
	if err != nil {
		t.Fatalf("the peer did not reach the node through the relay: %v", err)
	}
	st, err := lc.Status(ctx)
	if err != nil {
		t.Fatal(err)
	}
	relayed := ""
	for _, p := range st.Peer {
		if p.CurAddr != "" {
			t.Fatalf("the peer has a direct path to %s while its UDP to the node is dropped", p.CurAddr)
		}
		relayed = p.Relay
	}
	if relayed == "" {
		t.Fatalf("the peer reached the node and names no relay: %+v", st.Peer)
	}
	t.Logf("the peer, by relay %q: %s", relayed, got)
	unblock()

	// Then until the path between the two is the link itself: WireGuard on
	// the node's physical interface, from the neighbour's address.
	direct := ""
	for direct == "" {
		st, err := lc.Status(ctx)
		if err != nil {
			t.Fatal(err)
		}
		for _, p := range st.Peer {
			// By whichever of the node's addresses on the link.
			if at, err := netip.ParseAddrPort(p.CurAddr); err == nil &&
				(at.Addr() == joinNodeLAN || at.Addr() == joinNodeLAN4 || at.Addr() == joinNodeCGNAT) {
				direct = p.CurAddr
			}
		}
		if direct != "" {
			break
		}
		if _, err := joinDial(ctx, srv, "", target); err != nil {
			t.Fatalf("the peer lost the node while waiting for a direct path: %v", err)
		}
		select {
		case <-ctx.Done():
			t.Fatalf("no direct path across the link: %+v", st.Peer)
		case <-time.After(500 * time.Millisecond):
		}
	}
	got, err = joinDial(ctx, srv, "", target)
	if err != nil {
		t.Fatalf("the peer did not reach the node over the direct path: %v", err)
	}
	t.Logf("the peer, direct to %s: %s", direct, got)

	// The node's own listener, one port up, is bound to its interface: the
	// peer reaches it as it reaches the other, and this kernel does not.
	at, err := netip.ParseAddrPort(target)
	if err != nil {
		t.Fatal(err)
	}
	own := netip.AddrPortFrom(at.Addr(), at.Port()+1).String()
	if got, err := joinDial(ctx, srv, "", own); err != nil {
		t.Fatalf("the peer did not reach the node's own listener: %v", err)
	} else {
		t.Logf("the peer, to the node's own listener: %s", got)
	}
	if got, err := joinDial(ctx, nil, joinNeighbourLAN.String(), own); err == nil {
		t.Fatalf("the neighbour's kernel reached the node's own listener: %q", got)
	}

	ipv4FromTheNeighbour(t, ctx, srv)

	// And its kernel is still refused.
	if got, err := joinDial(ctx, nil, joinNeighbourLAN.String(), target); err == nil {
		t.Fatalf("the neighbour's kernel reached the overlay address: %q", got)
	}
}

// ipv4FromTheNeighbour is what the neighbour does with the IPv4 addresses the
// head gave the node and the peer. The node's is no address of the node's
// machine: the neighbour's kernel reaches nothing there, and neither does the
// peer through the overlay, which carries no IPv4. The link's own addresses
// in the same range work as any others do.
func ipv4FromTheNeighbour(t *testing.T, ctx context.Context, srv *tsnet.Server) {
	t.Helper()
	lc, err := srv.LocalClient()
	if err != nil {
		t.Fatal(err)
	}
	st, err := lc.Status(ctx)
	if err != nil {
		t.Fatal(err)
	}
	var node4, peer4 netip.Addr
	for _, p := range st.Peer {
		for _, a := range p.TailscaleIPs {
			if a.Is4() {
				node4 = a
			}
		}
	}
	for _, a := range st.Self.TailscaleIPs {
		if a.Is4() {
			peer4 = a
		}
	}
	if !node4.IsValid() || !peer4.IsValid() {
		t.Fatalf("the rig: this test's head gave the node %v and the peer %v for IPv4 addresses, and the test is about a head that gives each one", node4, peer4)
	}
	t.Logf("the head gave the node %s and the peer %s", node4, peer4)

	// The peer is a userspace node: its addresses are inside its process,
	// and its machine holds neither.
	held, err := net.InterfaceAddrs()
	if err != nil {
		t.Fatal(err)
	}
	for _, a := range held {
		if p := netip.MustParsePrefix(a.String()); p.Addr() == peer4 || overlayRange.Contains(p.Addr()) {
			t.Errorf("the machine of a userspace node holds %s", p)
		}
	}

	dial := func(from netip.Addr, to netip.AddrPort) (string, error) {
		d := net.Dialer{LocalAddr: &net.TCPAddr{IP: from.AsSlice()}, Timeout: 2 * time.Second}
		c, err := d.DialContext(ctx, "tcp4", to.String())
		if err != nil {
			return "", err
		}
		defer c.Close()
		c.SetDeadline(time.Now().Add(2 * time.Second))
		b, err := io.ReadAll(c)
		return strings.TrimSpace(string(b)), err
	}
	send := func(from netip.Addr, to netip.AddrPort, what string) {
		t.Helper()
		c, err := net.DialUDP("udp4", &net.UDPAddr{IP: from.AsSlice()}, net.UDPAddrFromAddrPort(to))
		if err != nil {
			t.Fatalf("a datagram from %s to %s: %v", from, to, err)
		}
		defer c.Close()
		for range 3 {
			c.Write([]byte(what))
			time.Sleep(20 * time.Millisecond)
		}
	}

	// The rig, and what must go on working: the link's own addresses in the
	// carrier-grade NAT range, both ways of a connection and a datagram.
	if got, err := dial(joinNeighbourCGNAT, netip.AddrPortFrom(joinNodeCGNAT, everyTCPPort)); err != nil || !strings.Contains(got, joinNeighbourCGNAT.String()) {
		t.Errorf("on the link's own carrier-grade NAT addresses the neighbour did not reach the node: %q, %v", got, err)
	} else {
		t.Logf("on the link's own carrier-grade NAT addresses: %s", got)
	}
	send(joinNeighbourCGNAT, netip.AddrPortFrom(joinNodeCGNAT, everyUDPPort), "on the carrier-grade NAT link")

	// The neighbour's kernel, at the IPv4 address the head gave the node. Its
	// route for that range is the node (joinNamespaces).
	if got, err := dial(joinNeighbourLAN4, netip.AddrPortFrom(node4, everyTCPPort)); err == nil {
		t.Errorf("the neighbour's kernel reached the IPv4 address the head gave the node: %q", got)
	} else {
		t.Logf("the neighbour's kernel, to %s: %v", node4, err)
	}
	send(joinNeighbourLAN4, netip.AddrPortFrom(node4, everyUDPPort), "to the node's IPv4 address of the head's")

	// The peer, through the overlay, at that address: the head lets it, and
	// the overlay interface carries no IPv4.
	if got, err := joinDial(ctx, srv, "", netip.AddrPortFrom(node4, everyTCPPort).String()); err == nil {
		t.Errorf("the peer reached the node's kernel at %s through the overlay: %q", node4, got)
	} else {
		t.Logf("the peer, through the overlay to %s: %v", node4, err)
	}

	// The neighbour's kernel, from the peer's IPv4 address, to the node's
	// address on the link. It arrives: it is a datagram for the
	// link's address. Who the node takes it to be from is the node's side.
	var link string
	ifaces, _ := net.Interfaces()
	for _, dev := range ifaces {
		addrs, _ := dev.Addrs()
		for _, a := range addrs {
			if netip.MustParsePrefix(a.String()).Addr() == joinNeighbourLAN4 {
				link = dev.Name
			}
		}
	}
	joinRun(t, "ip", "addr", "add", peer4.String()+"/32", "dev", link)
	defer exec.Command("ip", "addr", "del", peer4.String()+"/32", "dev", link).Run()
	send(peer4, netip.AddrPortFrom(joinNodeLAN4, everyUDPPort), "from a peer's IPv4 address")
}

// blockUDPTo drops this namespace's UDP to each of addrs until the returned
// function is called.
func blockUDPTo(t *testing.T, addrs ...netip.Addr) func() {
	t.Helper()
	c, err := nftables.New()
	if err != nil {
		t.Fatal(err)
	}
	accept := nftables.ChainPolicyAccept
	var tables []*nftables.Table
	for _, family := range []nftables.TableFamily{nftables.TableFamilyIPv4, nftables.TableFamilyIPv6} {
		table := c.AddTable(&nftables.Table{Family: family, Name: "overlay_ingress_test_relay_only"})
		tables = append(tables, table)
		chain := c.AddChain(&nftables.Chain{
			Name: "output", Table: table, Type: nftables.ChainTypeFilter,
			Hooknum: nftables.ChainHookOutput, Priority: nftables.ChainPriorityFilter, Policy: &accept,
		})
		for _, addr := range addrs {
			// Where a packet's destination is, in each family's header.
			offset, to := uint32(24), addr.AsSlice()
			if addr.Is4() {
				offset = 16
			}
			if addr.Is4() != (family == nftables.TableFamilyIPv4) {
				continue
			}
			c.AddRule(&nftables.Rule{Table: table, Chain: chain, Exprs: []expr.Any{
				&expr.Meta{Key: expr.MetaKeyL4PROTO, Register: 1},
				&expr.Cmp{Op: expr.CmpOpEq, Register: 1, Data: []byte{unix.IPPROTO_UDP}},
				&expr.Payload{DestRegister: 1, Base: expr.PayloadBaseNetworkHeader, Offset: offset, Len: uint32(len(to))},
				&expr.Cmp{Op: expr.CmpOpEq, Register: 1, Data: to},
				&expr.Counter{},
				&expr.Verdict{Kind: expr.VerdictDrop},
			}})
		}
	}
	if err := c.Flush(); err != nil {
		t.Fatalf("dropping UDP to %v: %v", addrs, err)
	}
	return func() {
		c, err := nftables.New()
		if err != nil {
			t.Fatal(err)
		}
		for _, table := range tables {
			c.DelTable(table)
		}
		if err := c.Flush(); err != nil {
			t.Fatalf("letting UDP to %v through again: %v", addrs, err)
		}
	}
}

// joinDial reads the line the listener at to answers with: through srv's
// overlay when there is one, through this namespace's kernel when not.
func joinDial(ctx context.Context, srv *tsnet.Server, from, to string) (string, error) {
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	var c net.Conn
	var err error
	if srv != nil {
		c, err = srv.Dial(ctx, "tcp", to)
	} else {
		d := net.Dialer{}
		if from != "" {
			d.LocalAddr = &net.TCPAddr{IP: net.ParseIP(from)}
		}
		c, err = d.DialContext(ctx, "tcp6", to)
	}
	if err != nil {
		return "", err
	}
	defer c.Close()
	c.SetDeadline(time.Now().Add(5 * time.Second))
	b, err := io.ReadAll(c)
	return strings.TrimSpace(string(b)), err
}

// passOn passes TCP connections made to listen on to to.
func passOn(t *testing.T, listen, to string) {
	t.Helper()
	ln, err := net.Listen("tcp", listen)
	if err != nil {
		t.Fatalf("listen on %s: %v", listen, err)
	}
	t.Cleanup(func() { ln.Close() })
	go func() {
		for {
			in, err := ln.Accept()
			if err != nil {
				return
			}
			go func() {
				defer in.Close()
				out, err := net.DialTimeout("tcp", to, 5*time.Second)
				if err != nil {
					return
				}
				defer out.Close()
				go func() { io.Copy(out, in); out.Close() }()
				io.Copy(in, out)
			}()
		}
	}()
}

func portOf(t *testing.T, raw string) string {
	t.Helper()
	u, err := url.Parse(raw)
	if err != nil {
		t.Fatal(err)
	}
	return u.Port()
}

func hasTable(t *testing.T, name string) bool {
	t.Helper()
	conn, err := nftables.New()
	if err != nil {
		t.Fatal(err)
	}
	tables, err := conn.ListTablesOfFamily(nftables.TableFamilyIPv6)
	if err != nil {
		t.Fatal(err)
	}
	for _, table := range tables {
		if table.Name == name {
			return true
		}
	}
	return false
}

func joinRun(t *testing.T, name string, args ...string) {
	t.Helper()
	if out, err := exec.Command(name, args...).CombinedOutput(); err != nil {
		t.Fatalf("%s %s: %v\n%s", name, strings.Join(args, " "), err, out)
	}
}
