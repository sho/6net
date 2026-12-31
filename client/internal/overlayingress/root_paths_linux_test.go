//go:build linux && interface_root

package overlayingress

import (
	"errors"
	"fmt"
	"net"
	"net/netip"
	"os"
	"os/exec"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

// The filter's rule for each form of packet and each kind of interface, against
// a real kernel and in the same two namespaces as root_linux_test.go:
// fragments, extension headers, ICMPv6 errors, a bridge, a macvlan and a
// tunnel. Each is sent first when no filter is written, to check the rig.

// sent is one thing the neighbour sends, and how the node would know it came.
type sent struct {
	what                    string
	kind, from, to, payload string
	// arrived waits that long for it.
	arrived func(within time.Duration) bool
	// counts is which of the filter's counts it adds to when it is
	// dropped, and by how much: exactly, or at least for a datagram that
	// goes in as many fragments as the link makes of it.
	counts, by int
}

// A datagram in fragments, a datagram behind extension headers and an ICMPv6
// error that quotes an overlay address are each refused; an error about the
// machine's own traffic on the link is not.
func TestTheFilterJudgesFragmentsExtensionHeadersAndErrors(t *testing.T) {
	rooted(t)
	pinging(t)
	if os.Getenv(insideEnv) == "" {
		inNamespaces(t)
		return
	}
	m := setUp(t)
	own, lan := neighbourLAN.String(), netip.AddrPortFrom(nodeLAN, 0).String()
	overlayUDP := netip.AddrPortFrom(nodeOverlay, udpOverlayPort).String()
	lanUDP := netip.AddrPortFrom(nodeLAN, udpLANPort).String()

	// Sockets that an error can be about: each is told, as the kernel tells
	// a connected socket, when an error quoting its packet is let in.
	type flow struct {
		conn     *net.UDPConn
		from, to netip.AddrPort
	}
	connect := func(from, to netip.AddrPort) flow {
		t.Helper()
		conn, err := net.DialUDP("udp6", net.UDPAddrFromAddrPort(from), net.UDPAddrFromAddrPort(to))
		if err != nil {
			t.Fatalf("a socket from %s to %s: %v", from, to, err)
		}
		t.Cleanup(func() { conn.Close() })
		return flow{conn, from, to}
	}
	// told waits for the socket to be given "connection refused".
	told := func(f flow) func(time.Duration) bool {
		return func(within time.Duration) bool {
			f.conn.SetReadDeadline(time.Now().Add(within))
			_, err := f.conn.Read(make([]byte, 64))
			return errors.Is(err, unix.ECONNREFUSED)
		}
	}
	// unreachable is "port unreachable" about the flow's packet.
	unreachable := func(f flow) string { return fmt.Sprintf("1 4 0 %s %s", f.from, f.to) }

	within := netip.AddrPortFrom(peer, 7201)
	between := connect(netip.AddrPortFrom(nodeOverlay, 7101), within)
	toOverlay := connect(netip.AddrPortFrom(nodeLAN, 7102), netip.AddrPortFrom(peer, 7202))
	fromOverlay := connect(netip.AddrPortFrom(nodeOverlay, 7103), netip.AddrPortFrom(neighbourLAN, 7203))
	onLink := connect(netip.AddrPortFrom(nodeLAN, 7104), netip.AddrPortFrom(neighbourLAN, 7204))

	heardOn := func(ch <-chan datagram, payload string) func(time.Duration) bool {
		return func(within time.Duration) bool { _, ok := heard(ch, payload, within); return ok }
	}
	refused := []sent{
		{"a datagram in fragments, to the overlay", "udp-big", own, overlayUDP, "big-to",
			heardOn(m.onOverlay, big("big-to")), 0, 2},
		{"a datagram in fragments, from the overlay", "udp-big", overlaySource.String(), lanUDP, "big-from",
			heardOn(m.onLAN, big("big-from")), 1, 2},
		{"a datagram behind hop-by-hop options, to the overlay", "udp-hbh", own, overlayUDP, "hbh-to",
			heardOn(m.onOverlay, "hbh-to"), 0, 1},
		{"a datagram behind hop-by-hop options, from the overlay", "udp-hbh", overlaySource.String(), lanUDP, "hbh-from",
			heardOn(m.onLAN, "hbh-from"), 1, 1},
		{"a datagram behind destination options, to the overlay", "udp-dst", own, overlayUDP, "dst-to",
			heardOn(m.onOverlay, "dst-to"), 0, 1},
		{"a datagram behind destination options, from the overlay", "udp-dst", overlaySource.String(), lanUDP, "dst-from",
			heardOn(m.onLAN, "dst-from"), 1, 1},
		{"an error about a packet between overlay addresses", "icmp", own, lan, unreachable(between),
			told(between), 2, 1},
		{"an error about a packet to the overlay", "icmp", own, lan, unreachable(toOverlay),
			told(toOverlay), 2, 1},
		{"an error about a packet from the overlay", "icmp", own, lan, unreachable(fromOverlay),
			told(fromOverlay), 2, 1},
		{"an error about the overlay, its quoted packet in a second fragment", "icmp-cut", own, lan, unreachable(between),
			told(between), 2, 1},
		// Not about the overlay, and dropped all the same: see the package
		// comment.
		{"an error about the link's own traffic, in fragments", "icmp-cut", own, lan, unreachable(onLink),
			told(onLink), 2, 1},
	}
	passed := sent{"an error about the machine's own traffic on the link", "icmp", own, lan, unreachable(onLink),
		told(onLink), -1, 0}

	// An echo of bigSize bytes from the neighbour to the node's own address
	// on the link: ICMPv6 in fragments that is not an error.
	bigEcho := func() ([]byte, error) {
		return exec.Command("ip", "netns", "exec", os.Getenv(neighbourEnv),
			"ping", "-6", "-c", "1", "-W", "3", "-s", fmt.Sprint(bigSize), nodeLAN.String()).CombinedOutput()
	}
	if out, err := bigEcho(); err != nil {
		t.Fatalf("the rig does not deliver an echo in fragments when no filter is written: %v\n%s", err, out)
	}

	// The rig delivers every one of them when no filter is written.
	for _, s := range append(refused, passed) {
		fromNeighbour(t, s.kind, s.from, s.to, s.payload)
		if !s.arrived(2 * time.Second) {
			t.Fatalf("the rig does not deliver %s when no filter is written", s.what)
		}
		t.Logf("the rig delivers %s when no filter is written", s.what)
	}

	filter, err := Install(tunName, range48, t.Logf)
	if err != nil {
		t.Fatalf("Install: %v", err)
	}
	defer filter.Close()
	count := func() counts {
		s := filter.State()
		if !s.Installed {
			t.Fatalf("the filter is not in place: %+v", s)
		}
		return counts{s.ToOverlay, s.FromOverlay, s.AboutOverlay, s.Leaving}
	}
	for _, s := range refused {
		before := count()
		fromNeighbour(t, s.kind, s.from, s.to, s.payload)
		if s.arrived(700 * time.Millisecond) {
			t.Errorf("%s arrived with the filter in place", s.what)
			continue
		}
		after := count()
		for i := range after {
			want := uint64(0)
			if i == s.counts {
				want = uint64(s.by)
			}
			if got := after[i] - before[i]; got < want || (got > want && s.kind != "udp-big") {
				t.Errorf("%s: counted %v, then %v, want %d more in place %d and none elsewhere", s.what, before, after, s.by, s.counts)
			}
		}
		t.Logf("%s: refused, counted %v then %v", s.what, before, after)
	}

	// What the engine's own traffic on the link depends on is untouched: an
	// error about it arrives, and so does the path's MTU. So is ICMPv6 that
	// is not an error, in fragments or not: an echo too large for one packet
	// is answered.
	before := count()
	if out, err := bigEcho(); err != nil {
		t.Errorf("an echo in fragments to the node's own address on the link was not answered with the filter in place: %v\n%s", err, out)
	}
	fromNeighbour(t, passed.kind, passed.from, passed.to, passed.payload)
	if !passed.arrived(2 * time.Second) {
		t.Errorf("%s did not arrive with the filter in place", passed.what)
	}
	fromNeighbour(t, "icmp", own, lan, fmt.Sprintf("2 0 1300 %s %s", onLink.from, onLink.to))
	route := ""
	for start := time.Now(); !strings.Contains(route, "mtu 1300"); time.Sleep(20 * time.Millisecond) {
		out, _ := exec.Command("ip", "-6", "route", "get", neighbourLAN.String()).CombinedOutput()
		if route = string(out); time.Since(start) > 2*time.Second {
			t.Errorf("\"packet too big\" about the link's own traffic did not lower the path's MTU with the filter in place:\n%s", route)
			break
		}
	}
	if after := count(); after != before {
		t.Errorf("errors about the link's own traffic were counted: %v, then %v", before, after)
	}
}

// path is one way the neighbour's packets can come to the node other than
// straight off the link.
type path struct {
	what string
	// make sets it up in both namespaces, and reports false where this
	// kernel cannot.
	make func(t *testing.T) bool
	// unmake puts both namespaces back.
	unmake func()
	// The node's address on the path, the neighbour's, and where the
	// neighbour sends the overlay's range.
	node, neighbour netip.Addr
	route           []string
}

// A packet that arrives through a bridge the link is a port of, to a macvlan
// on the link, or out of a tunnel that ends on this machine, has not arrived
// on the overlay interface either: it is refused, to the overlay and from it.
func TestABridgeAMacvlanAndATunnelAreOtherInterfaces(t *testing.T) {
	rooted(t)
	if os.Getenv(insideEnv) == "" {
		inNamespaces(t)
		return
	}
	m := setUp(t)
	neighbour := os.Getenv(neighbourEnv)
	link := strings.Split(os.Getenv(linkEnv), ",")
	vn, vb := link[0], link[1]
	try := func(name string, args ...string) bool { return exec.Command(name, args...).Run() == nil }
	there := func(args ...string) []string { return append([]string{"-n", neighbour}, args...) }

	// What the neighbour does with the overlay's range when no path has it.
	direct := []string{"via", nodeLAN.String(), "dev", vb}

	const bridge, child, tunnel = "oibr0", "oimv0", "oitnl0"
	tunnelKind := ""
	paths := []path{
		{
			what: "a bridge the link is a port of",
			make: func(t *testing.T) bool {
				run(t, "ip", "link", "add", bridge, "type", "bridge")
				run(t, "ip", "link", "set", vn, "master", bridge)
				run(t, "ip", "addr", "add", "2001:db8:4::1/64", "dev", bridge, "nodad")
				run(t, "ip", "link", "set", bridge, "up")
				run(t, "ip", there("addr", "add", "2001:db8:4::2/64", "dev", vb, "nodad")...)
				return true
			},
			unmake: func() {
				exec.Command("ip", "link", "del", bridge).Run()
				exec.Command("ip", there("addr", "del", "2001:db8:4::2/64", "dev", vb)...).Run()
			},
			node: netip.MustParseAddr("2001:db8:4::1"), neighbour: netip.MustParseAddr("2001:db8:4::2"),
			route: []string{"via", "2001:db8:4::1", "dev", vb},
		},
		{
			what: "a macvlan on the link",
			make: func(t *testing.T) bool {
				if !try("ip", "link", "add", child, "link", vn, "type", "macvlan", "mode", "bridge") {
					return false
				}
				run(t, "ip", "addr", "add", "2001:db8:2::1/64", "dev", child, "nodad")
				run(t, "ip", "link", "set", child, "up")
				run(t, "ip", there("addr", "add", "2001:db8:2::2/64", "dev", vb, "nodad")...)
				return true
			},
			unmake: func() {
				exec.Command("ip", "link", "del", child).Run()
				exec.Command("ip", there("addr", "del", "2001:db8:2::2/64", "dev", vb)...).Run()
			},
			node: netip.MustParseAddr("2001:db8:2::1"), neighbour: netip.MustParseAddr("2001:db8:2::2"),
			route: []string{"dev", vb, "via", "2001:db8:2::1"},
		},
		{
			what: "a tunnel that ends on this machine",
			make: func(t *testing.T) bool {
				// Whichever of these the kernel has: IPv6 in IPv6, IPv6 in
				// GRE over IPv6, IPv6 in IPv4.
				for _, k := range []struct {
					kind        string
					here, there []string
				}{
					{"ip6tnl", []string{"mode", "ip6ip6", "local", nodeLAN.String(), "remote", neighbourLAN.String()},
						[]string{"mode", "ip6ip6", "local", neighbourLAN.String(), "remote", nodeLAN.String()}},
					{"ip6gre", []string{"local", nodeLAN.String(), "remote", neighbourLAN.String()},
						[]string{"local", neighbourLAN.String(), "remote", nodeLAN.String()}},
					{"sit", []string{"local", "192.0.2.1", "remote", "192.0.2.2"},
						[]string{"local", "192.0.2.2", "remote", "192.0.2.1"}},
				} {
					if !try("ip", append([]string{"link", "add", tunnel, "type", k.kind}, k.here...)...) {
						continue
					}
					tunnelKind = k.kind
					if k.kind == "sit" {
						run(t, "ip", "addr", "add", "192.0.2.1/30", "dev", vn)
						run(t, "ip", there("addr", "add", "192.0.2.2/30", "dev", vb)...)
					}
					run(t, "ip", there(append([]string{"link", "add", tunnel, "type", k.kind}, k.there...)...)...)
					run(t, "ip", "addr", "add", "2001:db8:3::1/64", "dev", tunnel, "nodad")
					run(t, "ip", "link", "set", tunnel, "up")
					run(t, "ip", there("addr", "add", "2001:db8:3::2/64", "dev", tunnel, "nodad")...)
					run(t, "ip", there("link", "set", tunnel, "up")...)
					return true
				}
				return false
			},
			unmake: func() {
				exec.Command("ip", "link", "del", tunnel).Run()
				exec.Command("ip", there("link", "del", tunnel)...).Run()
			},
			node: netip.MustParseAddr("2001:db8:3::1"), neighbour: netip.MustParseAddr("2001:db8:3::2"),
			route: []string{"dev", tunnel},
		},
	}

	// With br_netfilter loaded the kernel also runs a bridged frame through
	// these rules while it is still in the bridge, and without it only once
	// it has left; the bridge is tried both ways where the kernel has it.
	const bridgeCalls = "/proc/sys/net/bridge/bridge-nf-call-ip6tables"
	_, statErr := os.Stat(bridgeCalls)
	hasBridgeNetfilter := statErr == nil

	overlayUDP := netip.AddrPortFrom(nodeOverlay, udpOverlayPort).String()
	port := udpLANPort + 10
	tested := 0
	across := func(p path, variant string) {
		what := p.what + variant
		port++
		local := netip.AddrPortFrom(p.node, uint16(port))
		onPath := hear(t, local, false)
		// Each asks the same two things: does a datagram to the overlay
		// address arrive, and one from an overlay address to the node's own
		// address on this path.
		reaches := func(marker string, within time.Duration) (to, from bool) {
			fromNeighbour(t, "udp", p.neighbour.String(), overlayUDP, marker+"-to")
			_, to = heard(m.onOverlay, marker+"-to", within)
			fromNeighbour(t, "udp", overlaySource.String(), local.String(), marker+"-from")
			_, from = heard(onPath, marker+"-from", within)
			return to, from
		}
		marker := fmt.Sprintf("path%d", port)
		if to, from := reaches(marker+"-open", 3*time.Second); !to || !from {
			t.Fatalf("by %s, the rig when no filter is written: to the overlay delivered %v, from the overlay delivered %v, want both", what, to, from)
		}
		filter, err := Install(tunName, range48, t.Logf)
		if err != nil {
			t.Fatalf("Install: %v", err)
		}
		defer filter.Close()
		before := filter.State()
		if to, from := reaches(marker+"-shut", 700*time.Millisecond); to || from {
			t.Errorf("by %s, with the filter in place: to the overlay arrived %v, from the overlay arrived %v, want neither", what, to, from)
		}
		after := filter.State()
		if !after.Installed || after.ToOverlay <= before.ToOverlay || after.FromOverlay <= before.FromOverlay {
			t.Errorf("by %s: %+v, then %+v, want one more dropped to the overlay and one more from it", what, before, after)
		}
		if err := filter.Close(); err != nil {
			t.Errorf("Close: %v", err)
		}
		tested++
		t.Logf("by %s: the rig delivers both when no filter is written, and the filter drops both (%d to and %d from)",
			what, after.ToOverlay-before.ToOverlay, after.FromOverlay-before.FromOverlay)
	}

	for _, p := range paths {
		if !p.make(t) {
			p.unmake()
			t.Errorf("%s could not be made on this kernel, and is not tested", p.what)
			continue
		}
		run(t, "ip", there(append([]string{"-6", "route", "replace", range48.String()}, p.route...)...)...)
		switch {
		case p.what != paths[0].what:
			variant := ""
			if tunnelKind != "" && p.what == paths[2].what {
				variant = " (" + tunnelKind + ")"
			}
			across(p, variant)
		case !hasBridgeNetfilter:
			t.Log("br_netfilter is not loaded here: the bridge is tested without it only")
			across(p, ", without br_netfilter")
		default:
			for _, calls := range []string{"0", "1"} {
				if err := os.WriteFile(bridgeCalls, []byte(calls), 0o644); err != nil {
					t.Fatal(err)
				}
				across(p, ", bridge-nf-call-ip6tables="+calls)
			}
		}
		p.unmake()
		run(t, "ip", there(append([]string{"-6", "route", "replace", range48.String()}, direct...)...)...)
	}
	if tested < len(paths) {
		t.Errorf("%d paths tested, want at least %d", tested, len(paths))
	}
}

// The rules name the overlay interface, so they are in place before it exists
// and stay while it is made again: a packet for the overlay address is
// accepted from the new one, and refused from the link before and after.
func TestTheFilterStaysWhileTheOverlayInterfaceIsMadeAgain(t *testing.T) {
	rooted(t)
	if os.Getenv(insideEnv) == "" {
		inNamespaces(t)
		return
	}
	m := setUp(t)
	overlayTCP := netip.AddrPortFrom(nodeOverlay, tcpOverlayPort).String()

	filter, err := Install(tunName, range48, t.Logf)
	if err != nil {
		t.Fatalf("Install: %v", err)
	}
	defer filter.Close()
	refused := func(when string) {
		t.Helper()
		if got, ok := fromNeighbour(t, "tcp", neighbourLAN.String(), overlayTCP, ""); ok {
			t.Fatalf("%s, the neighbour reached the overlay address: %q", when, got)
		}
	}
	refused("with the interface there")

	m.tun.Close()
	for start := time.Now(); exec.Command("ip", "link", "show", tunName).Run() == nil; time.Sleep(10 * time.Millisecond) {
		if time.Since(start) > 5*time.Second {
			t.Fatalf("%s is still there after its other end was closed", tunName)
		}
	}
	if state := filter.State(); !state.Installed || state.Restored != 0 {
		t.Fatalf("with the interface gone: %+v, want the filter as it was installed", state)
	}

	again := openTUN(t, tunName)
	run(t, "ip", "link", "set", tunName, "up")
	run(t, "ip", "addr", "add", nodeOverlay.String()+"/128", "dev", tunName, "nodad")
	run(t, "ip", "-6", "route", "add", range48.String(), "dev", tunName)
	packet := udp6(netip.AddrPortFrom(peer, 4000), netip.AddrPortFrom(nodeOverlay, udpOverlayPort), []byte("made-again"))
	if _, err := again.Write(packet); err != nil {
		t.Fatalf("writing to the TUN: %v", err)
	}
	if from, ok := heard(m.onOverlay, "made-again", 2*time.Second); !ok || from != peer {
		t.Fatalf("a packet from the interface made again did not arrive (from %v, %v)", from, ok)
	}
	refused("with the interface made again")
	if state := filter.State(); !state.Installed || state.Restored != 0 {
		t.Fatalf("with the interface made again: %+v, want the filter as it was installed", state)
	}
}

// The preflight needs what the installation needs, and finds out the same
// way: where the lock cannot be taken both refuse, and where it can the
// preflight writes and removes everything the installation writes. A table a
// preflight was interrupted in the middle of is removed by whatever runs next.
func TestThePreflightNeedsWhatTheInstallationNeeds(t *testing.T) {
	rooted(t)
	if os.Getenv(insideEnv) == "" {
		inNamespaces(t)
		return
	}
	was := lockDirs
	t.Cleanup(func() { lockDirs = was })

	// A runtime directory that cannot be written, as the daemon's can be
	// where a supervisor mounts it so.
	readOnly := t.TempDir()
	if err := unix.Mount("tmpfs", readOnly, "tmpfs", unix.MS_RDONLY, ""); err != nil {
		t.Fatalf("mounting a read-only directory: %v", err)
	}
	t.Cleanup(func() { unix.Unmount(readOnly, unix.MNT_DETACH) })
	lockDirs = []string{readOnly}

	// As on a kernel without table owners, where no lock is no table. With
	// them the installation goes on with its second table, which the
	// preflight does not ask about: it refuses where a node would be kept.
	check := Check(tunName)
	wasOwners := tableOwners
	tableOwners = false
	filter, install := Install(tunName, range48, t.Logf)
	filter.Close()
	tableOwners = wasOwners
	for what, err := range map[string]error{"Check": check, "Install": install} {
		if !errors.Is(err, ErrUnavailable) || !errors.Is(err, unix.EROFS) {
			t.Errorf("%s where the lock's directory is read-only: %v, want ErrUnavailable for a read-only file system", what, err)
		}
	}
	t.Logf("Check: %v", check)
	t.Logf("Install: %v", install)
	if out := listing(); out != "" {
		t.Fatalf("something was written without the lock:\n%s", out)
	}
	// Clean-up without the lock: fine where it can see there is nothing of
	// ours, and an error, with nothing deleted, where there is.
	if err := Remove(tunName); err != nil {
		t.Errorf("Remove without the lock, with nothing there: %v", err)
	}
	if _, _, err := installTable(&kept{plain: true}, tunName, range48); err != nil {
		t.Fatal(err)
	}
	if err := Remove(tunName); err == nil || !errors.Is(err, unix.EROFS) {
		t.Errorf("Remove without the lock, with a table of ours there: %v, want an error saying why", err)
	}
	if out := listing(); !strings.Contains(out, tableName(tunName)) {
		t.Fatalf("Remove deleted a table without the lock:\n%s", out)
	}

	// With the lock to be had, both agree again, and the preflight leaves
	// nothing behind and the leftover table as it was.
	lockDirs = []string{t.TempDir()}
	before := listing()
	if err := Check(tunName); err != nil {
		t.Fatalf("Check: %v", err)
	}
	if after := listing(); after != before {
		t.Fatalf("Check changed what is in the kernel:\n%s\nit was:\n%s", after, before)
	}

	// What a preflight killed half way leaves: its table, hooked as the
	// filter's is. Whatever runs next removes it.
	interrupted := func() {
		t.Helper()
		if err := write(begin(), &kept{plain: true}, probeName(tunName), tunName, probeRange); err != nil {
			t.Fatal(err)
		}
		if out := listing(); !strings.Contains(out, probeName(tunName)+"\n") || !strings.Contains(out, "11 rules") || !strings.Contains(out, "chain "+outChain+" (hook 4, priority -300), 3 rules") {
			t.Fatalf("the interrupted preflight's table is not there as the filter's would be:\n%s", out)
		}
	}
	interrupted()
	if err := Check(tunName); err != nil {
		t.Fatalf("Check after an interrupted one: %v", err)
	}
	if out := listing(); strings.Contains(out, probePrefix) {
		t.Fatalf("Check left an interrupted preflight's table:\n%s", out)
	}
	interrupted()
	filter, err := Install(tunName, range48, t.Logf)
	if err != nil {
		t.Fatalf("Install after an interrupted preflight: %v", err)
	}
	if out := listing(); strings.Contains(out, probePrefix) || !filter.State().Installed {
		t.Fatalf("Install left an interrupted preflight's table, or is not installed:\n%s", out)
	}
	// A preflight beside the running filter says yes and touches nothing.
	if err := Check(tunName); err != nil {
		t.Fatalf("Check beside a kept filter: %v", err)
	}
	if err := filter.Close(); err != nil {
		t.Fatal(err)
	}
	interrupted()
	if _, _, err := installTable(&kept{plain: true}, tunName, range48); err != nil {
		t.Fatal(err)
	}
	if err := Remove(tunName); err != nil {
		t.Fatalf("Remove: %v", err)
	}
	if out := listing(); out != "" {
		t.Fatalf("Remove left something behind:\n%s", out)
	}
}
