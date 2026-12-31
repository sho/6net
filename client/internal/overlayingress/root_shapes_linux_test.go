//go:build linux && interface_root

package overlayingress

import (
	"bufio"
	"bytes"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"os"
	"os/exec"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/google/nftables"
	"github.com/google/nftables/expr"
	"github.com/mdlayher/netlink"
	"golang.org/x/sys/unix"
)

// More of the filter's rules against a real kernel, in the same two namespaces
// as root_linux_test.go: ICMPv6 errors in fragments, a table that is not as it
// was written, a filter that could not be installed when its node started, and
// what leaves for the overlay.

// options is an eight-byte hop-by-hop or destination options header that
// names next and holds padding; routing is a routing header of the same
// size with no segments left, which a machine reads past.
func options(next uint8) []byte { return []byte{next, 0, 1, 4, 0, 0, 0, 0} }
func routing(next uint8) []byte { return []byte{next, 0, 0, 0, 0, 0, 0, 0} }

// hexes is packets as a raw probe takes them.
func hexes(packets ...[]byte) string {
	each := make([]string, len(packets))
	for i, p := range packets {
		each[i] = hex.EncodeToString(p)
	}
	return strings.Join(each, ",")
}

// An ICMPv6 error about the overlay is dropped in each of its forms: whole,
// behind each extension header, and in fragments that end before the error's
// quoted packet, before its own header, or in the middle of the extension
// headers before that. A fragment that is not the first is let by, and the
// first is not, so the kernel never has the packet to put together. What the
// link's own traffic sends in fragments still passes.
func TestAnICMPv6ErrorInFragmentsIsDropped(t *testing.T) {
	rooted(t)
	pinging(t)
	if os.Getenv(insideEnv) == "" {
		inNamespaces(t)
		return
	}
	m := setUp(t)
	src, dst := neighbourLAN, nodeLAN

	// A socket between two overlay addresses, which is told, as the kernel
	// tells a connected socket, when an error quoting its packet is let in.
	from, to := netip.AddrPortFrom(nodeOverlay, 7101), netip.AddrPortFrom(peer, 7201)
	conn, err := net.DialUDP("udp6", net.UDPAddrFromAddrPort(from), net.UDPAddrFromAddrPort(to))
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	told := func(within time.Duration) bool {
		conn.SetReadDeadline(time.Now().Add(within))
		_, err := conn.Read(make([]byte, 64))
		return errors.Is(err, unix.ECONNREFUSED)
	}
	message := icmpError(src, dst, 1, 4, 0, udp6(from, to, nil))

	const (
		fragmented  = unix.IPPROTO_FRAGMENT
		icmp        = unix.IPPROTO_ICMPV6
		destination = unix.IPPROTO_DSTOPTS
		route       = unix.IPPROTO_ROUTING
	)
	// two is a packet in two fragments: what follows the fragment header is
	// first, which names its own first header as next, and then rest.
	two := func(next uint8, first, rest []byte) [][]byte {
		id := newID()
		return [][]byte{
			ip6(src, dst, fragmented, fragment(id, next, 0, true, first)),
			ip6(src, dst, fragmented, fragment(id, next, uint16(len(first)), false, rest)),
		}
	}
	shapes := []struct {
		what    string
		packets func() [][]byte
		// discarded says the kernel does not deliver this one itself: its
		// first fragment names ICMPv6 and ends before the ICMPv6 header,
		// which the kernel finds and discards (RFC 8200, 4.5). One that ends
		// earlier, among the extension headers, it does not find.
		discarded bool
	}{
		{"whole", func() [][]byte { return [][]byte{ip6(src, dst, icmp, message)} }, false},
		{"behind destination options", func() [][]byte {
			return [][]byte{ip6(src, dst, destination, append(options(icmp), message...))}
		}, false},
		{"behind a routing header with no segments left", func() [][]byte {
			return [][]byte{ip6(src, dst, route, append(routing(icmp), message...))}
		}, false},
		{"behind hop-by-hop options", func() [][]byte {
			return [][]byte{ip6(src, dst, unix.IPPROTO_HOPOPTS, append(options(icmp), message...))}
		}, false},
		{"behind a fragment header, in one piece", func() [][]byte {
			return [][]byte{ip6(src, dst, fragmented, fragment(newID(), icmp, 0, false, message))}
		}, false},
		{"cut after its own header, before the packet it quotes", func() [][]byte {
			return two(icmp, message[:8], message[8:])
		}, false},
		{"cut after an options header, before its own", func() [][]byte {
			return two(destination, options(icmp), message)
		}, true},
		{"cut in the extension headers: an options header that names another", func() [][]byte {
			return two(destination, options(destination), append(options(icmp), message...))
		}, false},
		{"the same, the later fragment sent first", func() [][]byte {
			both := two(destination, options(destination), append(options(icmp), message...))
			return [][]byte{both[1], both[0]}
		}, false},
		{"cut in the extension headers: an options header that names a routing header", func() [][]byte {
			return two(destination, options(route), append(routing(icmp), message...))
		}, false},
	}
	send := func(packets [][]byte) {
		t.Helper()
		if _, ok := fromNeighbour(t, "raw", src.String(), dst.String(), hexes(packets...)); !ok {
			t.Fatal("the neighbour could not send")
		}
	}

	// What must go on passing: the link's own datagrams in fragments as the
	// kernel makes them, a datagram in fragments behind an options header
	// that is whole in the first, and an echo too large for one packet.
	lanUDP := netip.AddrPortFrom(nodeLAN, udpLANPort)
	behind := []byte(big("behind-options"))
	datagram := append(options(unix.IPPROTO_UDP), udp6(netip.AddrPortFrom(src, 4444), lanUDP, behind)[40:]...)
	pieces := func() [][]byte {
		id := newID()
		return [][]byte{
			ip6(src, dst, fragmented, fragment(id, destination, 0, true, datagram[:1208])),
			ip6(src, dst, fragmented, fragment(id, destination, 1208, true, datagram[1208:2416])),
			ip6(src, dst, fragmented, fragment(id, destination, 2416, false, datagram[2416:])),
		}
	}
	passes := func(stage string) {
		t.Helper()
		fromNeighbour(t, "udp-big", src.String(), lanUDP.String(), "kernel-made-"+stage)
		if _, ok := heard(m.onLAN, big("kernel-made-"+stage), 2*time.Second); !ok {
			t.Errorf("%s, a datagram the kernel sent in fragments to the node's address on the link did not arrive", stage)
		}
		send(pieces())
		if _, ok := heard(m.onLAN, string(behind), 2*time.Second); !ok {
			t.Errorf("%s, a datagram in fragments behind an options header did not arrive", stage)
		}
		out, err := exec.Command("ip", "netns", "exec", os.Getenv(neighbourEnv),
			"ping", "-6", "-c", "1", "-W", "3", "-s", fmt.Sprint(bigSize), nodeLAN.String()).CombinedOutput()
		if err != nil {
			t.Errorf("%s, an echo in fragments was not answered: %v\n%s", stage, err, out)
		}
	}

	// The rig delivers every one of them when no filter is written, but for the one
	// the kernel discards itself.
	for _, s := range shapes {
		send(s.packets())
		if got := told(2 * time.Second); got == s.discarded {
			t.Fatalf("when no filter is written, the rig delivering an error %s is %v, want %v", s.what, got, !s.discarded)
		}
		t.Logf("when no filter is written, the rig delivers an error %s: %v", s.what, !s.discarded)
	}
	passes("when no filter is written")

	filter, err := Install(tunName, range48, t.Logf)
	if err != nil {
		t.Fatalf("Install: %v", err)
	}
	defer filter.Close()
	refused := func(stage string) {
		t.Helper()
		for _, s := range shapes {
			before := filter.State()
			send(s.packets())
			if told(time.Second) {
				t.Errorf("%s, an error %s was delivered", stage, s.what)
				continue
			}
			after := filter.State()
			if !after.Installed || after.AboutOverlay != before.AboutOverlay+1 ||
				after.ToOverlay != before.ToOverlay || after.FromOverlay != before.FromOverlay || after.Leaving != before.Leaving {
				t.Errorf("%s, an error %s: %+v, then %+v, want one more ICMPv6 error dropped and nothing else", stage, s.what, before, after)
			}
			t.Logf("%s, an error %s: refused and counted once", stage, s.what)
		}
		before := filter.State()
		passes(stage)
		if after := filter.State(); after != before {
			t.Errorf("%s, what should pass was counted: %+v, then %+v", stage, before, after)
		}
	}
	refused("with the filter in place")

	// And on a machine that tracks connections, as one with a firewall or a
	// container runtime does. The kernel then puts fragments together before
	// these rules see them, and each error comes to them whole. A rule that
	// asks for a connection's state, in any table, is what turns that on.
	// That it is on is shown by a datagram in three fragments to the overlay
	// address being counted once, where it was three packets before.
	overlayUDP := netip.AddrPortFrom(nodeOverlay, udpOverlayPort).String()
	inPieces := func(marker string) uint64 {
		t.Helper()
		before := filter.State().ToOverlay
		fromNeighbour(t, "udp-big", src.String(), overlayUDP, marker)
		if _, ok := heard(m.onOverlay, big(marker), 700*time.Millisecond); ok {
			t.Errorf("a datagram in fragments to the overlay address arrived with the filter in place")
		}
		return filter.State().ToOverlay - before
	}
	if got := inPieces("pieces-untracked"); got != 3 {
		t.Fatalf("a datagram in three fragments was counted %d times, want 3 where nothing puts them together first", got)
	}
	c, err := nftables.New()
	if err != nil {
		t.Fatal(err)
	}
	tracking := c.AddTable(&nftables.Table{Family: nftables.TableFamilyIPv6, Name: "oitest_tracking"})
	states := c.AddChain(&nftables.Chain{Name: "states", Table: tracking})
	c.AddRule(&nftables.Rule{Table: tracking, Chain: states, Exprs: []expr.Any{
		&expr.Ct{Register: 1, Key: expr.CtKeySTATE},
		&expr.Counter{},
	}})
	if err := c.Flush(); err != nil {
		t.Fatalf("a rule that asks for a connection's state: %v", err)
	}
	if got := inPieces("pieces-tracked"); got != 1 {
		t.Fatalf("with connections tracked, a datagram in three fragments was counted %d times, want 1: the kernel is not putting fragments together before the filter, and this part of the test shows nothing", got)
	}
	if state := filter.State(); !state.Installed || state.Restored != 0 {
		t.Fatalf("another table being added disturbed the filter: %+v", state)
	}
	refused("with the filter in place, with connections tracked")
}

// The filter is in place when its table is as it was written. One that is
// dormant, and one with another rule in a rule's place, are each found
// changed, said, and put back.
func TestATableThatIsNotAsWrittenIsPutBack(t *testing.T) {
	rooted(t)
	if os.Getenv(insideEnv) == "" {
		inNamespaces(t)
		return
	}
	setUp(t)
	overlayTCP := netip.AddrPortFrom(nodeOverlay, tcpOverlayPort).String()
	reaches := func() bool {
		_, ok := fromNeighbour(t, "tcp", neighbourLAN.String(), overlayTCP, "")
		return ok
	}
	table := &nftables.Table{Family: nftables.TableFamilyIPv6, Name: tableName(tunName)}
	change := func(what string, how func(c *nftables.Conn)) {
		t.Helper()
		c, err := nftables.New()
		if err != nil {
			t.Fatal(err)
		}
		how(c)
		if err := c.Flush(); err != nil {
			t.Fatalf("%s: %v", what, err)
		}
	}
	// swap replaces the rule at index in chain, which is not its first, with
	// one that keeps its place, its comment, its counter and its verdict,
	// and matches no packet. It is deleted and the other added after the
	// rule before it, in one batch: the library's own replacement reads the
	// answer of a kernel before 5.12 as an error.
	swap := func(chain string, index int) func(*nftables.Conn) {
		return func(c *nftables.Conn) {
			in := &nftables.Chain{Name: chain, Table: table}
			rules, err := c.GetRules(table, in)
			if err != nil || len(rules) <= index || index == 0 {
				t.Fatalf("reading %s: %d rules, %v", chain, len(rules), err)
			}
			was := rules[index]
			if err := c.DelRule(was); err != nil {
				t.Fatal(err)
			}
			c.AddRule(&nftables.Rule{Table: table, Chain: in, Position: rules[index-1].Handle, UserData: was.UserData, Exprs: []expr.Any{
				&expr.Meta{Key: expr.MetaKeyIIFNAME, Register: 1},
				&expr.Cmp{Op: expr.CmpOpEq, Register: 1, Data: append([]byte("nosuchif"), make([]byte, 8)...)},
				&expr.Counter{},
				was.Exprs[len(was.Exprs)-1],
			}})
		}
	}
	// The library writes every table with no flags at all, so this one is
	// said to the kernel as it is: a batch of one request, for the table
	// that is there, with the flag.
	dormant := func(*nftables.Conn) {
		conn, err := netlink.Dial(unix.NETLINK_NETFILTER, nil)
		if err != nil {
			t.Fatal(err)
		}
		defer conn.Close()
		batch := func(kind netlink.HeaderType) netlink.Message {
			return netlink.Message{
				Header: netlink.Header{Type: kind, Flags: netlink.Request},
				Data:   []byte{unix.AF_UNSPEC, unix.NFNETLINK_V0, 0, unix.NFNL_SUBSYS_NFTABLES},
			}
		}
		attributes, err := netlink.MarshalAttributes([]netlink.Attribute{
			{Type: unix.NFTA_TABLE_NAME, Data: []byte(table.Name + "\x00")},
			{Type: unix.NFTA_TABLE_FLAGS, Data: []byte{0, 0, 0, unix.NFT_TABLE_F_DORMANT}},
		})
		if err != nil {
			t.Fatal(err)
		}
		if _, err := conn.SendMessages([]netlink.Message{
			batch(unix.NFNL_MSG_BATCH_BEGIN),
			{
				Header: netlink.Header{
					Type:  netlink.HeaderType(unix.NFNL_SUBSYS_NFTABLES<<8 | unix.NFT_MSG_NEWTABLE),
					Flags: netlink.Request | netlink.Acknowledge | netlink.Create,
				},
				Data: append([]byte{unix.NFPROTO_IPV6, unix.NFNETLINK_V0, 0, 0}, attributes...),
			},
			batch(unix.NFNL_MSG_BATCH_END),
		}); err != nil {
			t.Fatalf("setting the table dormant: %v", err)
		}
		conn.SetReadDeadline(time.Now().Add(2 * time.Second))
		if _, err := conn.Receive(); err != nil {
			t.Fatalf("setting the table dormant: %v", err)
		}
	}
	// A base chain asked for again with another policy keeps its rules and
	// takes the policy.
	policy := func(chain string, hook *nftables.ChainHook) func(*nftables.Conn) {
		return func(c *nftables.Conn) {
			drop := nftables.ChainPolicyDrop
			c.AddChain(&nftables.Chain{
				Name: chain, Table: table, Type: nftables.ChainTypeFilter,
				Hooknum: hook, Priority: nftables.ChainPriorityRaw, Policy: &drop,
			})
		}
	}
	changes := []struct {
		what string
		how  func(*nftables.Conn)
		// lets says the overlay address answers the neighbour while it lasts.
		lets bool
	}{
		{"set dormant", dormant, true},
		{"the rule for what is sent to the overlay swapped for one that matches nothing", swap(chainName, 2), true},
		{"the rule for what leaves for the overlay swapped for one that matches nothing", swap(outChain, 2), false},
		{"the rule that passes later fragments swapped for one that matches nothing", swap(chainName, 4), false},
		{"given a policy of dropping what arrives", policy(chainName, nftables.ChainHookPrerouting), false},
		{"given a chain more", func(c *nftables.Conn) { c.AddChain(&nftables.Chain{Name: "more", Table: table}) }, false},
		{"given a policy of dropping what leaves", policy(outChain, nftables.ChainHookPostrouting), false},
	}

	// First with nobody watching, so that what the table then is can be
	// asked: the rules as they were read back when written are what the
	// kernel is given, on this kernel, by what rules builds.
	canon, _, err := install(&kept{plain: true}, tunName, range48)
	if err != nil {
		t.Fatal(err)
	}
	arriving, leaving := rules(table, &nftables.Chain{Name: chainName, Table: table}, &nftables.Chain{Name: outChain, Table: table}, tunName, range48)
	// A table with no flags, and so no owner, as this test writes it.
	built := append([]string{"table flags 0x0"}, shapesOf(chainName, arriving)...)
	if built = append(built, shapesOf(outChain, leaving)...); !slices.Equal(canon, built) {
		for i := range canon {
			if i >= len(built) || canon[i] != built[i] {
				t.Logf("rule %d was written as\n%s\nand read back as\n%s", i, built[min(i, len(built)-1)], canon[i])
			}
		}
		t.Error("this kernel gives the rules back otherwise than they were written: the comparison is with what it gave back, which is still exact, and this test should be told")
	}
	if reaches() {
		t.Fatal("the neighbour reached the overlay address through the table as written")
	}
	for _, c := range changes {
		if _, is, err := read(tunName, canon); err != nil || is != asInstalled {
			t.Fatalf("before it was %s, the table is %v, %v", c.what, is, err)
		}
		change(c.what, c.how)
		if _, is, err := read(tunName, canon); err != nil || is != changed {
			t.Errorf("a table %s is %v (%v), want changed", c.what, is, err)
		}
		if got := reaches(); got != c.lets {
			t.Errorf("with the table %s, the neighbour reaching the overlay address is %v, want %v", c.what, got, c.lets)
		}
		if canon, _, err = install(&kept{plain: true}, tunName, range48); err != nil {
			t.Fatal(err)
		}
		if reaches() {
			t.Fatalf("after the table %s was written again, the neighbour reached the overlay address", c.what)
		}
	}
	if err := Remove(tunName); err != nil {
		t.Fatal(err)
	}

	// Then kept: each is put back, and said.
	var said struct {
		sync.Mutex
		lines []string
	}
	filter, err := Install(tunName, range48, func(format string, args ...any) {
		said.Lock()
		defer said.Unlock()
		said.lines = append(said.lines, fmt.Sprintf(format, args...))
	})
	if err != nil {
		t.Fatalf("Install: %v", err)
	}
	defer filter.Close()
	for i, c := range changes {
		change(c.what, c.how)
		for start := time.Now(); filter.State().Restored != uint64(i+1) || !filter.State().Installed; time.Sleep(time.Millisecond) {
			if time.Since(start) > 5*time.Second {
				t.Fatalf("a table %s was not put back within 5s: %+v", c.what, filter.State())
			}
		}
		if reaches() {
			t.Errorf("after a table %s was put back, the neighbour reached the overlay address", c.what)
		}
	}
	said.Lock()
	defer said.Unlock()
	if len(said.lines) != len(changes) {
		t.Fatalf("said %q, want one line for each of %d changes", said.lines, len(changes))
	}
	for _, line := range said.lines {
		if !strings.Contains(line, "was put back: its rules are not the ones installed") {
			t.Errorf("said %q, want that the rules were not the ones installed and were put back", line)
		}
	}
	t.Logf("said:\n%s", strings.Join(said.lines, "\n"))
}

// A filter that could not be installed when its node started is installed
// when it can be, and says so: here the lock's directory could not be written
// and then can, and then another process held the lock for a moment, as a
// preflight does.
//
// That is a kernel without table owners, which this runs as: there, without
// the lock there is no table. With them the second table goes in without it:
// TestTheSecondTableIsInForceWithoutTheLock.
func TestAFilterRefusedAtTheStartIsInstalledWhenItCanBe(t *testing.T) {
	rooted(t)
	if os.Getenv(insideEnv) == "" {
		inNamespaces(t)
		return
	}
	setUp(t)
	withoutOwners(t)
	wasDirs, wasEvery, wasPatience := lockDirs, retryEvery, startPatience
	t.Cleanup(func() { lockDirs, retryEvery, startPatience = wasDirs, wasEvery, wasPatience })
	retryEvery = 100 * time.Millisecond
	// Install is refused at once here; that it waits out a lock held for a
	// moment is TestInstallWaitsForALockHeldForAMoment's.
	startPatience = 0

	overlayTCP := netip.AddrPortFrom(nodeOverlay, tcpOverlayPort).String()
	reaches := func() bool {
		_, ok := fromNeighbour(t, "tcp", neighbourLAN.String(), overlayTCP, "")
		return ok
	}
	dir := t.TempDir()
	if err := unix.Mount("tmpfs", dir, "tmpfs", unix.MS_RDONLY, ""); err != nil {
		t.Fatalf("mounting a read-only directory: %v", err)
	}
	t.Cleanup(func() { unix.Unmount(dir, unix.MNT_DETACH) })
	lockDirs = []string{dir}

	for _, c := range []struct {
		what string
		// refuse makes Install fail, and allow undoes it.
		refuse func()
		allow  func()
		reason string
	}{
		{
			what:   "the lock's directory read-only",
			refuse: func() {},
			allow: func() {
				if err := unix.Mount("", dir, "", unix.MS_REMOUNT, ""); err != nil {
					t.Fatalf("making the directory writable: %v", err)
				}
			},
			reason: "read-only file system",
		},
		func() struct {
			what          string
			refuse, allow func()
			reason        string
		} {
			var other *os.File
			return struct {
				what          string
				refuse, allow func()
				reason        string
			}{
				what: "the lock held by another",
				refuse: func() {
					var err error
					if other, err = hold(tunName); err != nil {
						t.Fatalf("taking the lock: %v", err)
					}
				},
				allow:  func() { other.Close() },
				reason: ErrBusy.Error(),
			}
		}(),
	} {
		c.refuse()
		var said struct {
			sync.Mutex
			lines  []string
			states []State
		}
		logf := func(format string, args ...any) {
			said.Lock()
			defer said.Unlock()
			said.lines = append(said.lines, fmt.Sprintf(format, args...))
		}
		filter, err := Install(tunName, range48, logf)
		if !errors.Is(err, ErrUnavailable) || filter != nil {
			filter.Close()
			t.Fatalf("with %s, Install: %v, want ErrUnavailable", c.what, err)
		}
		filter = Retry(tunName, range48, logf, err)
		filter.Watch(func(s State) { said.Lock(); defer said.Unlock(); said.states = append(said.states, s) })

		// Several tries, each refused as the first was: nothing is installed,
		// nothing is said again.
		time.Sleep(5 * retryEvery)
		if got := filter.State(); got.Installed || !strings.Contains(got.Reason, c.reason) {
			t.Fatalf("with %s: %+v, want not installed and why", c.what, got)
		}
		if out := listing(); out != "" {
			t.Fatalf("with %s, something was written:\n%s", c.what, out)
		}
		if !reaches() {
			t.Fatalf("with %s, the rig does not deliver to the overlay address when no filter is written", c.what)
		}
		said.Lock()
		if len(said.lines) != 0 || len(said.states) != 0 {
			t.Errorf("with %s, said %q and told the watcher %+v, want nothing new", c.what, said.lines, said.states)
		}
		said.Unlock()

		c.allow()
		start := time.Now()
		for !filter.State().Installed {
			if time.Since(start) > 5*time.Second {
				t.Fatalf("after %s was mended the filter was not installed: %+v", c.what, filter.State())
			}
			time.Sleep(5 * time.Millisecond)
		}
		t.Logf("with %s: installed %v after it was mended", c.what, time.Since(start).Round(time.Millisecond))
		if reaches() {
			t.Errorf("after %s was mended, the neighbour reached the overlay address", c.what)
		}
		if got := filter.State(); got.ToOverlay == 0 || got.Restored != 0 {
			t.Errorf("after %s was mended: %+v, want the refusal counted and nothing put back", c.what, got)
		}
		// Kept as any other is.
		if err := Remove(tunName); !errors.Is(err, ErrBusy) {
			t.Errorf("Remove while the filter is kept: %v, want ErrBusy", err)
		}
		change, err := nftables.New()
		if err != nil {
			t.Fatal(err)
		}
		change.DelTable(&nftables.Table{Family: nftables.TableFamilyIPv6, Name: tableName(tunName)})
		if err := change.Flush(); err != nil {
			t.Fatal(err)
		}
		for start := time.Now(); filter.State().Restored != 1 || !filter.State().Installed; time.Sleep(time.Millisecond) {
			if time.Since(start) > 5*time.Second {
				t.Fatalf("removed by somebody else, the filter was not put back: %+v", filter.State())
			}
		}
		if err := filter.Close(); err != nil {
			t.Fatalf("Close: %v", err)
		}
		if out := listing(); out != "" {
			t.Fatalf("something is left after Close:\n%s", out)
		}
		said.Lock()
		if want := []string{"the overlay ingress filter is in place", "the overlay ingress filter was put back: its table is gone"}; !slices.Equal(said.lines, want) {
			t.Errorf("with %s, said %q, want %q", c.what, said.lines, want)
		}
		if len(said.states) != 2 || !said.states[0].Installed || !said.states[1].Installed {
			t.Errorf("with %s, told the watcher %+v, want installed, and put back", c.what, said.states)
		}
		said.Unlock()
	}
}

// listens has the neighbour receive on at for a while, and returns what it
// hears, one datagram at a time.
func listens(t *testing.T, at netip.AddrPort, during time.Duration) <-chan string {
	t.Helper()
	cmd := exec.Command("ip", "netns", "exec", os.Getenv(neighbourEnv), os.Args[0])
	cmd.Env = append(os.Environ(), probeEnv+"="+strings.Join([]string{"hear", "", at.String(), fmt.Sprint(during.Milliseconds())}, " "))
	out, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	cmd.Stderr = os.Stderr
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { cmd.Process.Kill(); cmd.Wait() })
	lines := bufio.NewScanner(out)
	if !lines.Scan() || lines.Text() != "ready" {
		t.Fatalf("the neighbour is not listening on %s: %q", at, lines.Text())
	}
	ch := make(chan string, 64)
	go func() {
		defer close(ch)
		for lines.Scan() {
			ch <- lines.Text()
		}
	}()
	return ch
}

// reached waits for the neighbour to hear word.
func reached(ch <-chan string, word string, within time.Duration) bool {
	deadline := time.After(within)
	for {
		select {
		case got, ok := <-ch:
			if !ok {
				return false
			}
			if got == word {
				return true
			}
		case <-deadline:
			return false
		}
	}
}

// linkLocal is the link-local address of dev in the namespace ns, once the
// kernel has finished checking that nobody else on the link has it: until
// then nothing can be sent from it that needs the far end's hardware address
// found first.
func linkLocal(t *testing.T, ns, dev string) netip.Addr {
	t.Helper()
	for start := time.Now(); ; time.Sleep(50 * time.Millisecond) {
		out, err := exec.Command("ip", "-n", ns, "-6", "-o", "addr", "show", "dev", dev, "scope", "link").Output()
		fields := strings.Fields(string(out))
		if err == nil && len(fields) >= 4 && !strings.Contains(string(out), "tentative") {
			return netip.MustParsePrefix(fields[3]).Addr()
		}
		if time.Since(start) > 10*time.Second {
			t.Fatalf("the link-local address of %s: %q, %v", dev, out, err)
		}
	}
}

// A packet whose destination address is in the overlay's range leaves by the
// overlay interface only. The test has the kernel add a route for part of the
// range that points at the link, by a router advertisement, which is how the
// kernel adds one of its own accord. What this machine then sends to a peer
// in that part, and what it forwards there, is dropped and not sent out by
// the link. What goes into the overlay interface, and what the machine sends
// itself, is as it was.
func TestNothingLeavesForTheOverlayButByTheOverlayInterface(t *testing.T) {
	rooted(t)
	if os.Getenv(insideEnv) == "" {
		inNamespaces(t)
		return
	}
	m := setUp(t)
	ns := os.Getenv(neighbourEnv)
	link := strings.Split(os.Getenv(linkEnv), ",")
	vn, vb := link[0], link[1]

	const port = 7400
	// The neighbour's overlay address is in the prefix it advertises. A peer
	// outside that prefix is still the overlay's.
	advertised := netip.MustParsePrefix("fd06:6e7:0:1::/64")
	elsewhere := netip.MustParseAddr("fd06:6e7:0:2::c")
	at := netip.AddrPortFrom(overlaySource, port)
	hears := listens(t, at, 60*time.Second)

	// sends is the node, sending word to at from a socket of its own. What
	// the kernel says of the sending is returned: it refuses a packet its
	// own rules drop.
	sends := func(word string, to netip.AddrPort) error {
		t.Helper()
		conn, err := net.ListenUDP("udp6", &net.UDPAddr{})
		if err != nil {
			t.Fatal(err)
		}
		defer conn.Close()
		_, err = conn.WriteToUDPAddrPort([]byte(word), to)
		return err
	}
	// forwards is a peer elsewhere on the overlay, sending word to at through
	// this machine: it comes in by the overlay interface and is routed on.
	forwards := func(word string) {
		t.Helper()
		if _, err := m.tun.Write(udp6(netip.AddrPortFrom(elsewhere, 4000), at, []byte(word))); err != nil {
			t.Fatalf("writing to the TUN: %v", err)
		}
	}

	// Before the advertisement, what is for the neighbour's overlay address
	// goes into the overlay interface like the rest of the range.
	if err := sends("before-advert", at); err != nil {
		t.Fatal(err)
	}
	if !seenTo(m.intoOverlay, "before-advert", overlaySource, 2*time.Second) {
		t.Fatal("before the advertisement, a packet for the overlay's range did not go into the overlay interface")
	}

	// The advertisement: accepted on the link though this machine forwards,
	// as a host that is also a router can be set to.
	if err := os.WriteFile("/proc/sys/net/ipv6/conf/"+vn+"/accept_ra", []byte("2"), 0o644); err != nil {
		t.Fatal(err)
	}
	router := linkLocal(t, ns, vb)
	everyone := netip.MustParseAddr("ff02::1")
	advert := make([]byte, 16+32)
	advert[0] = 134 // router advertisement
	advert[4] = 64  // hop limit for the hosts
	prefix := advert[16:]
	prefix[0], prefix[1] = 3, 4 // prefix information, 32 bytes
	prefix[2] = uint8(advertised.Bits())
	prefix[3] = 0xc0 // on-link, and for making addresses from
	binary.BigEndian.PutUint32(prefix[4:], 3600)
	binary.BigEndian.PutUint32(prefix[8:], 3600)
	network := advertised.Addr().As16()
	copy(prefix[16:], network[:])
	binary.BigEndian.PutUint16(advert[2:], checksum(router, everyone, unix.IPPROTO_ICMPV6, advert))
	packet := ip6(router, everyone, unix.IPPROTO_ICMPV6, advert)
	packet[7] = 255
	if _, ok := fromNeighbour(t, "raw", router.String(), everyone.String()+"%"+vb, hexes(packet)); !ok {
		t.Fatal("the neighbour could not send its advertisement")
	}
	routes := func() string {
		out, _ := exec.Command("ip", "-6", "route", "show").CombinedOutput()
		return string(out)
	}
	for start := time.Now(); !strings.Contains(routes(), advertised.String()+" dev "+vn); time.Sleep(20 * time.Millisecond) {
		if time.Since(start) > 5*time.Second {
			t.Fatalf("the advertisement gave this machine no route for %s by the link:\n%s", advertised, routes())
		}
	}
	t.Logf("after the advertisement:\n%s", routes())

	// The rig delivers both by the link when no filter is written.
	if err := sends("sent-before", at); err != nil {
		t.Fatal(err)
	}
	if !reached(hears, "sent-before", 3*time.Second) {
		t.Fatal("the rig does not deliver by the link what this machine sends to a peer in the advertised prefix when no filter is written")
	}
	forwards("forwarded-before")
	if !reached(hears, "forwarded-before", 3*time.Second) {
		t.Fatal("the rig does not deliver by the link what this machine forwards to a peer in the advertised prefix when no filter is written")
	}

	filter, err := Install(tunName, range48, t.Logf)
	if err != nil {
		t.Fatalf("Install: %v", err)
	}
	defer filter.Close()
	before := filter.State()

	// With it, neither does, and each is counted.
	err = sends("sent-after", at)
	t.Logf("sending to a peer in the advertised prefix, with the filter in place: %v", err)
	if !errors.Is(err, unix.EPERM) {
		t.Errorf("the sender was told %v, want that the packet was not permitted", err)
	}
	if reached(hears, "sent-after", 700*time.Millisecond) {
		t.Error("what this machine sent to a peer in the advertised prefix reached the neighbour by the link, with the filter in place")
	}
	forwards("forwarded-after")
	if reached(hears, "forwarded-after", 700*time.Millisecond) {
		t.Error("what this machine forwarded to a peer in the advertised prefix reached the neighbour by the link, with the filter in place")
	}
	after := filter.State()
	if !after.Installed || after.Leaving != before.Leaving+2 {
		t.Errorf("%+v, then %+v, want two more dropped leaving for the overlay", before, after)
	}

	// The rest is as it was. To a peer elsewhere in the range: into the
	// overlay interface.
	if err := sends("elsewhere", netip.AddrPortFrom(elsewhere, port)); err != nil {
		t.Errorf("sending to a peer outside the advertised prefix: %v", err)
	}
	if !seenTo(m.intoOverlay, "elsewhere", elsewhere, 2*time.Second) {
		t.Error("a packet for a peer outside the advertised prefix did not go into the overlay interface")
	}
	// From a peer, in by the overlay interface, and the reply back out of it.
	if _, err := m.tun.Write(udp6(netip.AddrPortFrom(elsewhere, 4000), netip.AddrPortFrom(nodeOverlay, udpOverlayPort), []byte("from-a-peer"))); err != nil {
		t.Fatal(err)
	}
	if from, ok := heard(m.onOverlay, "from-a-peer", 2*time.Second); !ok || from != elsewhere {
		t.Errorf("a packet from the overlay interface did not arrive (from %v, %v)", from, ok)
	}
	if !seenTo(m.intoOverlay, "from-a-peer", elsewhere, 2*time.Second) {
		t.Error("the reply to a peer did not go back out of the overlay interface")
	}
	// The machine to its own overlay address.
	if got, err := dialTCP("", netip.AddrPortFrom(nodeOverlay, tcpOverlayPort).String()); err != nil || got != "overlay" {
		t.Errorf("the node did not reach its own overlay address: %q, %v", got, err)
	}
	// And the link's own traffic, both ways.
	if got, ok := fromNeighbour(t, "tcp", neighbourLAN.String(), netip.AddrPortFrom(nodeLAN, tcpLANPort).String(), ""); !ok || got != "lan" {
		t.Errorf("the neighbour did not reach the node's LAN address: %q", got)
	}
	onLink := listens(t, netip.AddrPortFrom(neighbourLAN, port), 10*time.Second)
	if err := sends("to-the-link", netip.AddrPortFrom(neighbourLAN, port)); err != nil {
		t.Errorf("sending to the neighbour's address on the link: %v", err)
	}
	if !reached(onLink, "to-the-link", 3*time.Second) {
		t.Error("what this machine sent to the neighbour's address on the link did not arrive")
	}
	if last := filter.State(); last.Leaving != after.Leaving {
		t.Errorf("what should leave was counted: %+v, then %+v", after, last)
	}
	t.Logf("after all of it: %+v", filter.State())
}

// The interface a packet in a VRF arrived on is the VRF, as the kernel says
// it, and that is not the overlay interface. So what arrives by a link in one
// is dropped, and so is what arrives by the overlay interface in one, which is
// why it stays out of a VRF.
func TestTheInterfaceOfAPacketInAVRFIsTheVRF(t *testing.T) {
	rooted(t)
	if os.Getenv(insideEnv) == "" {
		inNamespaces(t)
		return
	}
	m := setUp(t)
	vn := strings.Split(os.Getenv(linkEnv), ",")[0]
	const vrf = "oivrf0"
	if out, err := exec.Command("ip", "link", "add", vrf, "type", "vrf", "table", "100").CombinedOutput(); err != nil {
		t.Skipf("this kernel makes no VRF: %v: %s", err, out)
	}
	run(t, "ip", "link", "set", vrf, "up")
	// Sockets outside the VRF hear what arrives in it.
	for _, name := range []string{"udp_l3mdev_accept", "tcp_l3mdev_accept"} {
		if err := os.WriteFile("/proc/sys/net/ipv4/"+name, []byte("1"), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	overlayUDP := netip.AddrPortFrom(nodeOverlay, udpOverlayPort)
	own := neighbourLAN.String()

	// The link in the VRF, with the overlay's route there too, as an
	// operator who wanted the overlay in it would have it.
	run(t, "ip", "link", "set", vn, "master", vrf)
	run(t, "ip", "addr", "replace", nodeLAN.String()+"/64", "dev", vn, "nodad")
	run(t, "ip", "-6", "route", "add", range48.String(), "dev", tunName, "table", "100")
	run(t, "ip", "-6", "route", "add", "local", nodeOverlay.String(), "dev", tunName, "table", "100")
	arrives := func(marker string, within time.Duration) (delivered, forwarded bool) {
		fromNeighbour(t, "udp", own, overlayUDP.String(), marker+"-to")
		_, delivered = heard(m.onOverlay, marker+"-to", within)
		fromNeighbour(t, "udp", own, netip.AddrPortFrom(peer, 9).String(), marker+"-onward")
		return delivered, seen(m.intoOverlay, marker+"-onward", within)
	}
	var delivered, forwarded bool
	for start := time.Now(); !(delivered && forwarded) && time.Since(start) < 10*time.Second; {
		d, f := arrives("vrf-open", time.Second)
		delivered, forwarded = delivered || d, forwarded || f
	}
	if !delivered && !forwarded {
		t.Fatalf("with the link in a VRF the rig delivers nothing when no filter is written: delivered %v, forwarded %v", delivered, forwarded)
	}
	t.Logf("with the link in a VRF, the rig when no filter is written: delivered %v, forwarded %v", delivered, forwarded)

	filter, err := Install(tunName, range48, t.Logf)
	if err != nil {
		t.Fatalf("Install: %v", err)
	}
	defer filter.Close()
	before := filter.State()
	if d, f := arrives("vrf-shut", 700*time.Millisecond); d || f {
		t.Errorf("with the link in a VRF, with the filter in place: delivered %v, forwarded %v, want neither", d, f)
	}
	if after := filter.State(); after.ToOverlay != before.ToOverlay+2 {
		t.Errorf("with the link in a VRF: %+v, then %+v, want two more dropped to the overlay", before, after)
	}

	// The overlay interface in the VRF: a peer's packet, which arrived
	// before, is dropped as one from another interface.
	fromPeer := func(marker string) bool {
		if _, err := m.tun.Write(udp6(netip.AddrPortFrom(peer, 4000), overlayUDP, []byte(marker))); err != nil {
			t.Fatalf("writing to the TUN: %v", err)
		}
		_, ok := heard(m.onOverlay, marker, time.Second)
		return ok
	}
	if !fromPeer("peer-before") {
		t.Fatal("a peer's packet did not arrive by the overlay interface")
	}
	run(t, "ip", "link", "set", tunName, "master", vrf)
	run(t, "ip", "addr", "replace", nodeOverlay.String()+"/128", "dev", tunName, "nodad")
	before = filter.State()
	if fromPeer("peer-in-vrf") {
		t.Fatal("with the overlay interface in a VRF a peer's packet still arrives: the package comment says it does not, and should be put right")
	}
	after := filter.State()
	if after.ToOverlay+after.FromOverlay == before.ToOverlay+before.FromOverlay {
		t.Errorf("with the overlay interface in a VRF a peer's packet did not arrive, and the filter did not count it: %+v, then %+v", before, after)
	}
	t.Logf("with the overlay interface in a VRF, a peer's packet is dropped by the filter: %+v", after)
}

// After an ICMPv6 redirect about an open connection to a peer, what the kernel
// keeps for that peer still leaves by the overlay interface, and the
// connection goes on. The rule for what leaves counts nothing here.
func TestAConnectionStaysOnTheOverlayInterfaceAfterARedirect(t *testing.T) {
	rooted(t)
	if os.Getenv(insideEnv) == "" {
		inNamespaces(t)
		return
	}
	m := setUp(t)
	ns := os.Getenv(neighbourEnv)
	link := strings.Split(os.Getenv(linkEnv), ",")
	vn, vb := link[0], link[1]
	// A host.
	for _, name := range []string{"all", vn} {
		if err := os.WriteFile("/proc/sys/net/ipv6/conf/"+name+"/forwarding", []byte("0"), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.WriteFile("/proc/sys/net/ipv6/conf/"+vn+"/accept_redirects", []byte("1"), 0o644); err != nil {
		t.Fatal(err)
	}
	router := linkLocal(t, ns, vb)
	out, err := exec.Command("ip", "-n", ns, "-o", "link", "show", "dev", vb).Output()
	_, after, found := strings.Cut(string(out), "link/ether ")
	if err != nil || !found {
		t.Fatalf("the neighbour's hardware address: %q, %v", out, err)
	}
	mac, err := net.ParseMAC(strings.Fields(after)[0])
	if err != nil {
		t.Fatal(err)
	}

	filter, err := Install(tunName, range48, t.Logf)
	if err != nil {
		t.Fatalf("Install: %v", err)
	}
	defer filter.Close()

	// A connection to a peer, with the test answering for the peer.
	const port = 7300
	type dialed struct {
		conn net.Conn
		err  error
	}
	done := make(chan dialed, 1)
	go func() {
		d := net.Dialer{Timeout: 5 * time.Second, LocalAddr: &net.TCPAddr{IP: net.IP(nodeOverlay.AsSlice())}}
		conn, err := d.Dial("tcp6", netip.AddrPortFrom(peer, port).String())
		done <- dialed{conn, err}
	}()
	var syn []byte
	for deadline := time.After(5 * time.Second); syn == nil; {
		select {
		case p := <-m.intoOverlay:
			if len(p) >= 60 && p[6] == unix.IPPROTO_TCP && p[40+13]&0x02 != 0 {
				syn = p
			}
		case <-deadline:
			t.Fatal("the connection's first packet did not go into the overlay interface")
		}
	}
	from := binary.BigEndian.Uint16(syn[40:])
	sequence := binary.BigEndian.Uint32(syn[44:]) + 1
	answer := make([]byte, 20)
	binary.BigEndian.PutUint16(answer[0:], port)
	binary.BigEndian.PutUint16(answer[2:], from)
	binary.BigEndian.PutUint32(answer[4:], 1000)
	binary.BigEndian.PutUint32(answer[8:], sequence)
	answer[12], answer[13] = 5<<4, 0x12 // SYN and ACK
	binary.BigEndian.PutUint16(answer[14:], 65535)
	binary.BigEndian.PutUint16(answer[16:], checksum(peer, nodeOverlay, unix.IPPROTO_TCP, answer))
	if _, err := m.tun.Write(ip6(peer, nodeOverlay, unix.IPPROTO_TCP, answer)); err != nil {
		t.Fatal(err)
	}
	made := <-done
	if made.err != nil {
		t.Fatalf("the connection to a peer: %v", made.err)
	}
	defer made.conn.Close()

	// redirect is the router's, about the connection's next packet.
	redirect := func(target netip.Addr) []byte {
		quoted := make([]byte, 24)
		binary.BigEndian.PutUint16(quoted[0:], from)
		binary.BigEndian.PutUint16(quoted[2:], port)
		binary.BigEndian.PutUint32(quoted[4:], sequence)
		quoted[12] = 5 << 4
		about := ip6(nodeOverlay, peer, unix.IPPROTO_TCP, quoted)
		b := make([]byte, 40)
		b[0] = 137 // redirect
		to, of := target.As16(), peer.As16()
		copy(b[8:], to[:])
		copy(b[24:], of[:])
		b = append(b, 2, 1) // the target's hardware address
		b = append(b, mac...)
		b = append(b, 4, uint8((8+len(about))/8), 0, 0, 0, 0, 0, 0) // the packet it is about
		b = append(b, about...)
		binary.BigEndian.PutUint16(b[2:], checksum(router, nodeLAN, unix.IPPROTO_ICMPV6, b))
		packet := ip6(router, nodeLAN, unix.IPPROTO_ICMPV6, b)
		packet[7] = 255
		return packet
	}
	cache := func() string {
		out, _ := exec.Command("ip", "-6", "route", "show", "cache").CombinedOutput()
		return string(out)
	}
	// says writes word on the connection, waits for it to go into the
	// overlay interface and acknowledges it as the peer would.
	says := func(word string) bool {
		t.Helper()
		if _, err := made.conn.Write([]byte(word)); err != nil {
			t.Fatalf("writing to the peer: %v", err)
		}
		for deadline := time.After(5 * time.Second); ; {
			select {
			case p := <-m.intoOverlay:
				if len(p) < 60 || p[6] != unix.IPPROTO_TCP || !bytes.Contains(p, []byte(word)) {
					continue
				}
				if to, _ := netip.AddrFromSlice(p[24:40]); to != peer {
					continue
				}
				header := int(p[40+12]>>4) * 4
				sequence = binary.BigEndian.Uint32(p[44:]) + uint32(len(p)-40-header)
				ack := make([]byte, 20)
				binary.BigEndian.PutUint16(ack[0:], port)
				binary.BigEndian.PutUint16(ack[2:], from)
				binary.BigEndian.PutUint32(ack[4:], 1001)
				binary.BigEndian.PutUint32(ack[8:], sequence)
				ack[12], ack[13] = 5<<4, 0x10
				binary.BigEndian.PutUint16(ack[14:], 65535)
				binary.BigEndian.PutUint16(ack[16:], checksum(peer, nodeOverlay, unix.IPPROTO_TCP, ack))
				if _, err := m.tun.Write(ip6(peer, nodeOverlay, unix.IPPROTO_TCP, ack)); err != nil {
					t.Fatalf("acknowledging for the peer: %v", err)
				}
				return true
			case <-deadline:
				return false
			}
		}
	}
	for i, c := range []struct {
		what   string
		target netip.Addr
		// kept is what the kernel keeps for the peer.
		kept string
	}{
		{"the peer is on the link", peer, peer.String() + " dev "},
		{"the peer is behind the neighbour", router, peer.String() + " via " + router.String()},
	} {
		exec.Command("ip", "-6", "route", "flush", "cache").Run()
		if !says(fmt.Sprintf("before-redirect-%d", i)) {
			t.Fatalf("before a redirect saying %s, the connection's data did not go into the overlay interface", c.what)
		}
		if _, ok := fromNeighbour(t, "raw", router.String(), nodeLAN.String(), hexes(redirect(c.target))); !ok {
			t.Fatal("the neighbour could not send its redirect")
		}
		// The kernel keeps a route of its own for the peer.
		for start := time.Now(); !strings.Contains(cache(), c.kept); time.Sleep(20 * time.Millisecond) {
			if time.Since(start) > 2*time.Second {
				t.Fatalf("a redirect saying %s was not taken, and this test shows nothing:\n%s", c.what, cache())
			}
		}
		t.Logf("after a redirect saying %s, the kernel keeps:\n%s", c.what, cache())
		if !strings.Contains(cache(), "dev "+tunName) || strings.Contains(cache(), "dev "+vn) {
			t.Errorf("after a redirect saying %s, the route kept for the peer does not leave by the overlay interface:\n%s", c.what, cache())
		}
		if !says(fmt.Sprintf("after-redirect-%d", i)) {
			t.Errorf("after a redirect saying %s, the connection's data did not go into the overlay interface", c.what)
		}
	}
	if state := filter.State(); !state.Installed || state.Leaving != 0 {
		t.Errorf("%+v, want the filter in place and nothing dropped leaving for the overlay", state)
	}
}
