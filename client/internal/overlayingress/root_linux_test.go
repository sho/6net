//go:build linux && interface_root

package overlayingress

import (
	"bytes"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"os/exec"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/google/nftables"
	"github.com/google/nftables/expr"
	"golang.org/x/sys/unix"
)

// The filter against a real kernel: a machine with the overlay on a TUN, and
// a neighbour on its link that is not on the overlay.
//
// Run as root, on Linux, with iproute2:
//
//	go test -c -tags interface_root -o /tmp/ingress.test ./internal/overlayingress
//	sudo /tmp/ingress.test -test.v
//
// The test makes two network namespaces of its own, joined by a veth, and
// runs itself again inside the first; nothing of the host's network is read
// or changed. It does take the filter's lock for the name 6net0, in /run, so
// it fails where a node of that name is running. "node" holds the TUN, an
// overlay address on it and the route for the overlay's range, as the
// engine's router leaves them. "neighbour" is the other end of the link. The
// test holds the TUN's other end itself, so it can say what the kernel sends
// into the overlay and can send what a peer would.
const (
	insideEnv    = "OVERLAY_INGRESS_INSIDE"
	neighbourEnv = "OVERLAY_INGRESS_NEIGHBOUR"
	// linkEnv is the link's two ends by name: the node's, then the
	// neighbour's.
	linkEnv  = "OVERLAY_INGRESS_LINK"
	probeEnv = "OVERLAY_INGRESS_PROBE"
	// noTablesEnv says this kernel has no nf_tables, which is what
	// TestAKernelWithoutNFTablesIsToldSoInTime is for and every other test
	// here cannot run on.
	noTablesEnv = "OVERLAY_INGRESS_NO_NFTABLES"
	// plainEnv leaves out the filter's second table, the one with an owner, so
	// that the whole suite runs as it does on a kernel that has no table owners.
	plainEnv = "OVERLAY_INGRESS_PLAIN"

	tunName = "6net0"
)

var (
	range48 = netip.MustParsePrefix("fd06:6e7::/48")

	nodeLAN      = netip.MustParseAddr("2001:db8:1::1")
	neighbourLAN = netip.MustParseAddr("2001:db8:1::2")

	nodeOverlay = netip.MustParseAddr("fd06:6e7:0:1::a")
	// An overlay address the neighbour gives itself.
	overlaySource = netip.MustParseAddr("fd06:6e7:0:1::b")
	// A peer that exists only as packets on the TUN.
	peer = netip.MustParseAddr("fd06:6e7:0:1::c")
)

const (
	tcpOverlayPort = 7001
	udpOverlayPort = 7002
	tcpLANPort     = 7003
	udpLANPort     = 7004
)

func TestMain(m *testing.M) {
	if spec := os.Getenv(probeEnv); spec != "" {
		os.Exit(probe(spec))
	}
	if os.Getenv(plainEnv) != "" {
		tableOwners = false
	}
	os.Exit(m.Run())
}

// rooted skips a test that cannot run here: not root, or a kernel that was
// made to have no nf_tables.
func rooted(t *testing.T) {
	t.Helper()
	if os.Geteuid() != 0 {
		t.Skip("needs root")
	}
	if os.Getenv(noTablesEnv) != "" {
		t.Skipf("%s is set: this kernel has no nf_tables", noTablesEnv)
	}
}

// pinging skips a test that sends an echo with ping where there is none: the
// test is then one this machine cannot run, which is not one that failed.
func pinging(t *testing.T) {
	t.Helper()
	if _, err := exec.LookPath("ping"); err != nil {
		t.Skip("needs ping (iputils)")
	}
}

func TestOverlayTrafficIsAcceptedOnlyFromTheOverlayInterface(t *testing.T) {
	rooted(t)
	if os.Getenv(insideEnv) == "" {
		inNamespaces(t)
		return
	}
	insideNode(t)
}

// inNamespaces makes the two namespaces and the link, and runs this test
// again inside "node".
func inNamespaces(t *testing.T) {
	if _, err := exec.LookPath("ip"); err != nil {
		t.Fatal("needs iproute2's ip")
	}
	id := os.Getpid()
	node, neighbour := fmt.Sprintf("oin%d", id), fmt.Sprintf("oib%d", id)
	vn, vb := fmt.Sprintf("oi%dn", id), fmt.Sprintf("oi%db", id)

	run(t, "ip", "netns", "add", node)
	t.Cleanup(func() { exec.Command("ip", "netns", "del", node).Run() })
	run(t, "ip", "netns", "add", neighbour)
	t.Cleanup(func() { exec.Command("ip", "netns", "del", neighbour).Run() })

	run(t, "ip", "link", "add", vn, "type", "veth", "peer", "name", vb)
	run(t, "ip", "link", "set", vn, "netns", node)
	run(t, "ip", "link", "set", vb, "netns", neighbour)
	for _, end := range []struct {
		ns, dev string
		addr    netip.Addr
	}{{node, vn, nodeLAN}, {neighbour, vb, neighbourLAN}} {
		run(t, "ip", "-n", end.ns, "link", "set", "lo", "up")
		run(t, "ip", "-n", end.ns, "addr", "add", end.addr.String()+"/64", "dev", end.dev, "nodad")
		run(t, "ip", "-n", end.ns, "link", "set", end.dev, "up")
	}
	// The neighbour sends the overlay's range to the node, and gives itself
	// an address in it.
	run(t, "ip", "-n", neighbour, "addr", "add", overlaySource.String()+"/128", "dev", vb, "nodad")
	run(t, "ip", "-n", neighbour, "-6", "route", "add", range48.String(), "via", nodeLAN.String(), "dev", vb)

	cmd := exec.Command("ip", "netns", "exec", node, os.Args[0],
		"-test.run", "^"+t.Name()+"$", "-test.v", "-test.count=1")
	cmd.Env = append(os.Environ(), insideEnv+"=1", neighbourEnv+"="+neighbour, linkEnv+"="+vn+","+vb)
	out, err := cmd.CombinedOutput()
	t.Logf("inside the node's namespace:\n%s", out)
	if err != nil {
		t.Fatalf("the test inside the node's namespace failed: %v", err)
	}
}

// machine is the node as setUp leaves it.
type machine struct {
	// tun is the overlay interface's other end.
	tun *os.File
	// intoOverlay is what the kernel sends into the overlay.
	intoOverlay chan []byte
	// What arrives at the node's own sockets on its overlay address and on
	// its LAN one.
	onOverlay, onLAN <-chan datagram
}

// setUp makes the overlay interface with the node's overlay address on it and
// the route for the overlay's range, as the engine's router leaves them, and
// the node's own sockets: two on its overlay address, two on its LAN one.
func setUp(t *testing.T) *machine {
	t.Helper()
	tun := openTUN(t, tunName)
	run(t, "ip", "link", "set", tunName, "up")
	run(t, "ip", "addr", "add", nodeOverlay.String()+"/128", "dev", tunName, "nodad")
	run(t, "ip", "-6", "route", "add", range48.String(), "dev", tunName)
	// A host that forwards: what arrives for another machine is sent on.
	if err := os.WriteFile("/proc/sys/net/ipv6/conf/all/forwarding", []byte("1"), 0o644); err != nil {
		t.Fatal(err)
	}

	intoOverlay := make(chan []byte, 256)
	go func() {
		for {
			b := make([]byte, 4096)
			n, err := tun.Read(b)
			if err != nil {
				return
			}
			select {
			case intoOverlay <- b[:n]:
			default:
			}
		}
	}()

	answer(t, netip.AddrPortFrom(nodeOverlay, tcpOverlayPort), "overlay")
	answer(t, netip.AddrPortFrom(nodeLAN, tcpLANPort), "lan")
	return &machine{
		tun: tun, intoOverlay: intoOverlay,
		onOverlay: hear(t, netip.AddrPortFrom(nodeOverlay, udpOverlayPort), true),
		onLAN:     hear(t, netip.AddrPortFrom(nodeLAN, udpLANPort), false),
	}
}

func insideNode(t *testing.T) {
	m := setUp(t)
	tun, intoOverlay, onOverlay, onLAN := m.tun, m.intoOverlay, m.onOverlay, m.onLAN

	overlayTCP := netip.AddrPortFrom(nodeOverlay, tcpOverlayPort).String()
	lanTCP := netip.AddrPortFrom(nodeLAN, tcpLANPort).String()
	lanUDP := netip.AddrPortFrom(nodeLAN, udpLANPort).String()
	onward := netip.AddrPortFrom(peer, 9).String()
	// The neighbour's own address, named each time: left to choose, it would
	// send from the overlay address it gave itself, as the nearer match.
	own := neighbourLAN.String()

	// The rig delivers each of the three when no filter is written.
	if got, ok := fromNeighbour(t, "tcp", own, overlayTCP, ""); !ok || got != "overlay" {
		t.Fatalf("the rig does not deliver to the overlay address when no filter is written: %q", got)
	}
	fromNeighbour(t, "udp", overlaySource.String(), lanUDP, "source-before")
	if from, ok := heard(onLAN, "source-before", 2*time.Second); !ok || from != overlaySource {
		t.Fatalf("the rig does not deliver a packet from an overlay source when no filter is written (from %v, %v)", from, ok)
	}
	fromNeighbour(t, "udp", own, onward, "onward-before")
	if !seen(intoOverlay, "onward-before", 2*time.Second) {
		t.Fatal("the rig does not send on a packet for another overlay address when no filter is written")
	}

	// What the filter says, and the states it tells its watcher of.
	var said struct {
		sync.Mutex
		lines  []string
		states []State
	}
	lines := func() []string { said.Lock(); defer said.Unlock(); return append([]string(nil), said.lines...) }
	states := func() []State { said.Lock(); defer said.Unlock(); return append([]State(nil), said.states...) }
	// Every look the filter takes at its table is counted, for part 8. Set
	// before the filter is, and put back when it has stopped.
	var looks atomic.Int64
	wasRead, wasPatience := readTable, startPatience
	readTable = func(tun string, canon []string) (counts, found, error) {
		looks.Add(1)
		return wasRead(tun, canon)
	}
	// Part 7 asks for a second filter, which waits this long to be refused.
	startPatience = 300 * time.Millisecond
	filter, err := Install(tunName, range48, func(format string, args ...any) {
		said.Lock()
		said.lines = append(said.lines, fmt.Sprintf(format, args...))
		said.Unlock()
		t.Logf(format, args...)
	})
	if err != nil {
		t.Fatalf("Install: %v", err)
	}
	defer func() {
		filter.Close()
		readTable, startPatience = wasRead, wasPatience
	}()
	filter.Watch(func(s State) { said.Lock(); said.states = append(said.states, s); said.Unlock() })
	t.Logf("installed:\n%s", listing())

	// 1. To the overlay, from the link: refused, delivered or forwarded.
	if got, ok := fromNeighbour(t, "tcp", own, overlayTCP, ""); ok {
		t.Fatalf("the neighbour reached the overlay address with the filter in place: %q", got)
	}
	fromNeighbour(t, "udp", own, onward, "onward-after")
	if seen(intoOverlay, "onward-after", 700*time.Millisecond) {
		t.Fatal("a packet from the link was sent on into the overlay with the filter in place")
	}
	// 2. From the overlay, on the link: refused.
	fromNeighbour(t, "udp", overlaySource.String(), lanUDP, "source-after")
	if from, ok := heard(onLAN, "source-after", 700*time.Millisecond); ok {
		t.Fatalf("a packet from an overlay source (%v) arrived with the filter in place", from)
	}
	state := filter.State()
	if !state.Installed || state.ToOverlay < 2 || state.FromOverlay < 1 {
		t.Fatalf("state = %+v, want installed, with at least 2 dropped to the overlay and 1 from it", state)
	}
	t.Logf("after the refusals: %+v", state)

	// 3. The machine to itself.
	if got, err := dialTCP("", overlayTCP); err != nil || got != "overlay" {
		t.Fatalf("the node did not reach its own overlay address: %q, %v", got, err)
	}

	// 4. Through the overlay interface, and the reply back out of it.
	packet := udp6(netip.AddrPortFrom(peer, 4000), netip.AddrPortFrom(nodeOverlay, udpOverlayPort), []byte("from-a-peer"))
	if _, err := tun.Write(packet); err != nil {
		t.Fatalf("writing to the TUN: %v", err)
	}
	if from, ok := heard(onOverlay, "from-a-peer", 2*time.Second); !ok || from != peer {
		t.Fatalf("a packet from the overlay interface did not arrive (from %v, %v)", from, ok)
	}
	if !seenTo(intoOverlay, "from-a-peer", peer, 2*time.Second) {
		t.Fatal("the reply to a peer did not go back out of the overlay interface")
	}

	// 5. Everything else on the link, which is where the engine's own
	// traffic to relays and to peers travels: untouched and uncounted.
	if got, ok := fromNeighbour(t, "tcp", own, lanTCP, ""); !ok || got != "lan" {
		t.Fatalf("the neighbour did not reach the node's LAN address over TCP: %q", got)
	}
	fromNeighbour(t, "udp", own, lanUDP, "underlay")
	if from, ok := heard(onLAN, "underlay", 2*time.Second); !ok || from != neighbourLAN {
		t.Fatalf("the neighbour's UDP to the node's LAN address did not arrive (from %v, %v)", from, ok)
	}
	if after := filter.State(); after.ToOverlay != state.ToOverlay || after.FromOverlay != state.FromOverlay {
		t.Fatalf("traffic between LAN addresses was counted: %+v, then %+v", state, after)
	}

	// 6. Removed by somebody else, twice over: back, and still refusing.
	for i, remove := range []func(*nftables.Conn){
		func(c *nftables.Conn) { c.FlushRuleset() },
		func(c *nftables.Conn) {
			c.DelTable(&nftables.Table{Family: nftables.TableFamilyIPv6, Name: tableName(tunName)})
		},
	} {
		c, err := nftables.New()
		if err != nil {
			t.Fatal(err)
		}
		remove(c)
		start := time.Now()
		if err := c.Flush(); err != nil {
			t.Fatalf("removing the rules: %v", err)
		}
		for filter.State().Restored != uint64(i+1) || !filter.State().Installed {
			if time.Since(start) > 5*time.Second {
				t.Fatalf("the rules were not put back within 5s: %+v", filter.State())
			}
			time.Sleep(time.Millisecond)
		}
		t.Logf("removal %d: put back within %v", i+1, time.Since(start).Round(time.Millisecond))
		if got, ok := fromNeighbour(t, "tcp", own, overlayTCP, ""); ok {
			t.Fatalf("after the rules were put back, the neighbour reached the overlay address: %q", got)
		}
	}
	if after := filter.State(); after.ToOverlay <= state.ToOverlay {
		t.Fatalf("the count did not carry across the rules being replaced: %+v, then %+v", state, after)
	}
	if got := lines(); len(got) != 2 || len(states()) != 2 {
		t.Fatalf("said %q and told the watcher %d times, want one of each for each time the rules were put back", got, len(states()))
	}

	// 7. Held: while this filter is kept, nothing else removes or replaces it.
	if err := Remove(tunName); !errors.Is(err, ErrBusy) {
		t.Fatalf("Remove while the filter is kept: %v, want ErrBusy", err)
	}
	if other, err := Install(tunName, range48, nil); !errors.Is(err, ErrUnavailable) || !errors.Is(err, ErrBusy) {
		other.Close()
		t.Fatalf("a second Install while the filter is kept: %v, want ErrUnavailable and ErrBusy", err)
	}
	if err := Check(tunName); err != nil {
		t.Fatalf("Check beside a kept filter: %v", err)
	}
	if after := filter.State(); !after.Installed || after.Restored != 2 || strings.Contains(listing(), probePrefix) {
		t.Fatalf("after being asked for by others: %+v\n%s", after, listing())
	}

	// 8. The kernel saying more than is heard: a subscription nobody reads
	// overflows, ends, and gives its socket back; and the filter, which does
	// read, is still watching afterwards.
	before := filesAtRest(t)
	deaf := subscribe()
	if deaf == nil {
		t.Fatal("the kernel could not be asked for its changes")
	}
	churn(t, 2000)
	ended := false
	for deadline := time.After(10 * time.Second); !ended; {
		select {
		case event, ok := <-deaf.events:
			ended = !ok || event.Type == nftables.MonitorEventTypeOOB
		case <-deadline:
			t.Fatal("a subscription that was not read through 4000 changes neither ended nor said it had lost any")
		}
	}
	deaf.close()
	for start := time.Now(); openFiles(t) > before; time.Sleep(10 * time.Millisecond) {
		if time.Since(start) > 5*time.Second {
			t.Fatalf("%d files open after a subscription ended on an error and was closed, %d before it", openFiles(t), before)
		}
	}
	for range 20 {
		s := subscribe()
		s.close()
	}
	for start := time.Now(); openFiles(t) > before; time.Sleep(10 * time.Millisecond) {
		if time.Since(start) > 5*time.Second {
			t.Fatalf("%d files open after 20 subscriptions were closed, %d before them", openFiles(t), before)
		}
	}
	if after := filter.State(); !after.Installed || after.Restored != 2 {
		t.Fatalf("after 4000 changes to other tables: %+v, want installed and put back twice", after)
	}
	// Changes to another table are heard and cost the filter nothing: not
	// one look at its own table for six thousand rules added and removed
	// elsewhere. (One is allowed for, should the half-minute's check fall
	// in the middle.)
	time.Sleep(3 * settle)
	looked := looks.Load()
	churnRules(t, 3000)
	time.Sleep(3 * settle)
	if more := looks.Load() - looked; more > 1 {
		t.Fatalf("the filter looked at its table %d times while 6000 rules changed in another", more)
	}
	c, err := nftables.New()
	if err != nil {
		t.Fatal(err)
	}
	c.DelTable(&nftables.Table{Family: nftables.TableFamilyIPv6, Name: tableName(tunName)})
	start := time.Now()
	if err := c.Flush(); err != nil {
		t.Fatal(err)
	}
	for filter.State().Restored != 3 || !filter.State().Installed {
		if time.Since(start) > 5*time.Second {
			t.Fatalf("after the changes the rules were not put back within 5s: %+v", filter.State())
		}
		time.Sleep(time.Millisecond)
	}
	t.Logf("after the changes: put back within %v", time.Since(start).Round(time.Millisecond))

	// 9. The mark removed by somebody else, and then replaced: while this
	// filter holds the lock a table of its name is its own, whatever it
	// holds, so each is put back like any other change, and said.
	table := &nftables.Table{Family: nftables.TableFamilyIPv6, Name: tableName(tunName)}
	owner := &nftables.Chain{Name: ownerChain, Table: table}
	for i, change := range []struct {
		what string
		how  func(c *nftables.Conn)
	}{
		{"the table emptied of its rules, its mark among them", func(c *nftables.Conn) { c.FlushTable(table) }},
		{"the mark's chain removed", func(c *nftables.Conn) { c.FlushChain(owner); c.DelChain(owner) }},
		{"a rule added beside the mark", func(c *nftables.Conn) {
			c.AddRule(&nftables.Rule{Table: table, Chain: owner, Exprs: []expr.Any{&expr.Counter{}}})
		}},
	} {
		c, _ = nftables.New()
		change.how(c)
		start := time.Now()
		if err := c.Flush(); err != nil {
			t.Fatalf("%s: %v", change.what, err)
		}
		want := uint64(4 + i)
		for filter.State().Restored != want || !filter.State().Installed || len(states()) < int(want) {
			if time.Since(start) > 5*time.Second {
				t.Fatalf("with %s, the table was not put back within 5s: %+v, %q", change.what, filter.State(), lines())
			}
			time.Sleep(time.Millisecond)
		}
		t.Logf("%s: put back within %v", change.what, time.Since(start).Round(time.Millisecond))
		if got, ok := fromNeighbour(t, "tcp", own, overlayTCP, ""); ok {
			t.Fatalf("after %s and its being put back, the neighbour reached the overlay address: %q", change.what, got)
		}
		if out := listing(); !strings.Contains(out, "chain "+ownerChain+", 1 rules") || !strings.Contains(out, "chain "+chainName+" (hook 0, priority -300), 11 rules") {
			t.Fatalf("after %s, the table is not as the filter writes it:\n%s", change.what, out)
		}
	}
	if got := lines(); len(got) != 6 || !strings.Contains(got[3], "was put back") || !strings.Contains(got[5], "has lost its mark") {
		t.Fatalf("said %q, want six lines, the last three that a table without its mark was put back", got)
	}
	if got := states(); len(got) != 6 || !got[5].Installed {
		t.Fatalf("the watcher was told %+v, want six states, each installed", got)
	}
	if got, ok := fromNeighbour(t, "tcp", own, overlayTCP, ""); ok {
		t.Fatalf("after all of that, the neighbour reached the overlay address: %q", got)
	}

	// 10. Closed, from several places at once and again: the table is gone
	// once, every call says the same, and with it goes the refusal.
	var closing sync.WaitGroup
	closed := make([]error, 4)
	for i := range closed {
		closing.Go(func() { closed[i] = filter.Close() })
	}
	closing.Wait()
	for _, err := range append(closed, filter.Close()) {
		if err != nil {
			t.Fatalf("Close: %v", err)
		}
	}
	if out := listing(); strings.Contains(out, tablePrefix) {
		t.Fatalf("a table is still there after Close:\n%s", out)
	}
	if got, ok := fromNeighbour(t, "tcp", own, overlayTCP, ""); !ok || got != "overlay" {
		t.Fatalf("after Close the neighbour did not reach the overlay address again: %q", got)
	}
	for range 2 {
		if err := Remove(tunName); err != nil {
			t.Fatalf("Remove of a filter that is not there: %v", err)
		}
	}
}

// churn makes and removes a table of no consequence n times: 2n changes for
// the kernel to say.
func churn(t *testing.T, n int) {
	t.Helper()
	table := &nftables.Table{Family: nftables.TableFamilyIPv6, Name: "overlay_ingress_test_churn"}
	for range n {
		c, err := nftables.New()
		if err != nil {
			t.Fatal(err)
		}
		c.AddTable(table)
		c.DelTable(table)
		if err := c.Flush(); err != nil {
			t.Fatalf("churn: %v", err)
		}
	}
}

// churnRules adds and removes n rules, one at a time, in a table of no
// consequence: 2n changes to rules for the kernel to say.
func churnRules(t *testing.T, n int) {
	t.Helper()
	table := &nftables.Table{Family: nftables.TableFamilyIPv6, Name: "overlay_ingress_test_churn"}
	chain := &nftables.Chain{Name: "rules", Table: table}
	c, err := nftables.New()
	if err != nil {
		t.Fatal(err)
	}
	c.AddTable(table)
	c.AddChain(chain)
	if err := c.Flush(); err != nil {
		t.Fatalf("churn: %v", err)
	}
	for range n {
		c.AddRule(&nftables.Rule{Table: table, Chain: chain, Exprs: []expr.Any{&expr.Counter{}}})
		if err := c.Flush(); err != nil {
			t.Fatalf("churn: %v", err)
		}
		c.FlushChain(chain)
		if err := c.Flush(); err != nil {
			t.Fatalf("churn: %v", err)
		}
	}
	c.DelTable(table)
	if err := c.Flush(); err != nil {
		t.Fatalf("churn: %v", err)
	}
}

// filesAtRest is how many descriptors this process holds between the filter's
// looks at the kernel, each of which opens a socket for a moment: the fewest
// seen over a short while.
func filesAtRest(t *testing.T) int {
	t.Helper()
	least := openFiles(t)
	for start := time.Now(); time.Since(start) < 500*time.Millisecond; time.Sleep(5 * time.Millisecond) {
		least = min(least, openFiles(t))
	}
	return least
}

// openFiles is how many descriptors this process holds.
func openFiles(t *testing.T) int {
	t.Helper()
	entries, err := os.ReadDir("/proc/self/fd")
	if err != nil {
		t.Fatal(err)
	}
	return len(entries)
}

// A table of the filter's name that somebody else made is theirs: it is not
// replaced, not removed and not added to, and the filter's first table is not
// written. That is the filter not installed, on a kernel without table
// owners. With them the filter is in place with its second table only, as
// TestTheSecondTableIsInForceWhereTheFirstsNameIsTaken shows.
func TestATableThatIsNotOursIsLeftAlone(t *testing.T) {
	rooted(t)
	if os.Getenv(insideEnv) == "" {
		inNamespaces(t)
		return
	}
	// An administrator's table, which happens to have the name.
	c, err := nftables.New()
	if err != nil {
		t.Fatal(err)
	}
	theirs := c.AddTable(&nftables.Table{Family: nftables.TableFamilyIPv6, Name: tableName(tunName)})
	chain := c.AddChain(&nftables.Chain{Name: "theirs", Table: theirs})
	c.AddRule(&nftables.Rule{Table: theirs, Chain: chain, Exprs: []expr.Any{&expr.Counter{}}})
	c.AddRule(&nftables.Rule{Table: theirs, Chain: chain, Exprs: []expr.Any{&expr.Verdict{Kind: expr.VerdictReturn}}})
	if err := c.Flush(); err != nil {
		t.Fatal(err)
	}
	before := listing()

	filter, err := Install(tunName, range48, t.Logf)
	if ownersHere(t) {
		if state := filter.State(); err != nil || state.Tables != TablesOwned || !strings.Contains(state.Lacking, "not this program's") {
			filter.Close()
			t.Fatalf("Install over somebody else's table: %v, %+v; want the second table only, saying whose the first's name is", err, state)
		}
		if err := filter.Close(); err != nil {
			t.Fatal(err)
		}
	} else if !errors.Is(err, ErrUnavailable) || filter != nil || !strings.Contains(fmt.Sprint(err), "not this program's") {
		filter.Close()
		t.Fatalf("Install over somebody else's table: %v, want ErrUnavailable saying whose it is", err)
	}
	t.Log(err)
	if err := Check(tunName); !errors.Is(err, ErrUnavailable) {
		t.Fatalf("Check beside somebody else's table: %v, want ErrUnavailable", err)
	}
	if err := Remove(tunName); err != nil {
		t.Fatalf("Remove beside somebody else's table: %v", err)
	}
	if after := listing(); after != before {
		t.Fatalf("somebody else's table was changed:\n%s\nit was:\n%s", after, before)
	}

	// Once it is gone, the name is free.
	c, _ = nftables.New()
	c.DelTable(theirs)
	if err := c.Flush(); err != nil {
		t.Fatal(err)
	}
	if err := Check(tunName); err != nil {
		t.Fatalf("Check: %v", err)
	}
	if out := listing(); out != "" {
		t.Fatalf("Check left something behind:\n%s", out)
	}
	filter, err = Install(tunName, range48, t.Logf)
	if err != nil {
		t.Fatalf("Install: %v", err)
	}
	t.Logf("installed:\n%s", listing())
	if err := filter.Close(); err != nil {
		t.Fatal(err)
	}
}

// On a kernel without nf_tables every request ends, and in time: the filter
// is unavailable, said at once, and nothing waits on the kernel for ever.
//
// Not in namespaces, and only where it is asked for: it needs a kernel whose
// nf_tables module is unloaded and kept from loading again.
func TestAKernelWithoutNFTablesIsToldSoInTime(t *testing.T) {
	if os.Geteuid() != 0 {
		t.Skip("needs root")
	}
	if os.Getenv(noTablesEnv) == "" {
		t.Skipf("%s unset: this is for a kernel with no nf_tables", noTablesEnv)
	}
	c, err := nftables.New()
	if err != nil {
		t.Fatal(err)
	}
	if tables, err := c.ListTables(); err == nil {
		t.Fatalf("this kernel has nf_tables: it listed %d tables", len(tables))
	} else {
		t.Logf("the kernel, asked for its tables: %v", err)
	}

	timed := func(what string, limit time.Duration, op func() error) error {
		t.Helper()
		start := time.Now()
		err := op()
		took := time.Since(start)
		t.Logf("%s: %v, after %v", what, err, took.Round(time.Millisecond))
		if took > limit {
			t.Fatalf("%s took %v, want under %v", what, took, limit)
		}
		return err
	}

	err = timed("Install", time.Second, func() error {
		f, err := Install(tunName, range48, t.Logf)
		f.Close()
		return err
	})
	if !errors.Is(err, ErrUnavailable) {
		t.Fatalf("Install: %v, want ErrUnavailable", err)
	}
	if err := timed("Check", time.Second, func() error { return Check(tunName) }); !errors.Is(err, ErrUnavailable) {
		t.Fatalf("Check: %v, want ErrUnavailable", err)
	}
	if err := timed("Remove", time.Second, func() error { return Remove(tunName) }); err != nil {
		t.Fatalf("Remove, where there is nothing that could be removed: %v", err)
	}

	// What those were spared: the batch itself, which this kernel refuses
	// whole. If the library waits on it, the wait ends at the exchange's
	// deadline, its socket is closed behind it, and the next exchange is
	// answered as promptly as the first was.
	files := openFiles(t)
	err = timed("the batch alone", kernelTimeout+2*time.Second, func() error {
		x := begin()
		c, err := x.conn()
		if err != nil {
			return err
		}
		table := c.AddTable(&nftables.Table{Family: nftables.TableFamilyIPv6, Name: tableName(tunName)})
		c.AddChain(&nftables.Chain{Name: ownerChain, Table: table})
		c.AddChain(&nftables.Chain{Name: chainName, Table: table})
		return x.answered(c.Flush())
	})
	if err == nil {
		t.Fatal("this kernel took a batch for nf_tables")
	}
	if now := openFiles(t); now != files {
		t.Fatalf("%d files open after the batch, %d before it", now, files)
	}
	err = timed("Install after it", time.Second, func() error {
		f, err := Install(tunName, range48, t.Logf)
		f.Close()
		return err
	})
	if !errors.Is(err, ErrUnavailable) || !errors.Is(err, errNoTables) {
		t.Fatalf("Install after an exchange that ended at its deadline: %v, want ErrUnavailable for want of nf_tables", err)
	}
}

// A filter a killed process left is replaced by the next Install and removed
// by Remove, and one filter does not answer for another interface's name.
func TestALeftoverFilterIsReplacedAndRemoved(t *testing.T) {
	rooted(t)
	if os.Getenv(insideEnv) == "" {
		inNamespaces(t)
		return
	}
	// What a killed process leaves: the table, and nobody keeping it.
	if _, _, err := install(&kept{plain: true}, tunName, range48); err != nil {
		t.Fatal(err)
	}
	filter, err := Install(tunName, range48, t.Logf)
	if err != nil {
		t.Fatalf("Install over a leftover: %v", err)
	}
	if got := strings.Count(listing(), "table ip6 "+tablePrefix); got != 1 {
		t.Fatalf("%d tables after installing over a leftover, want 1:\n%s", got, listing())
	}
	if state := filter.State(); !state.Installed || state.Restored != 0 {
		t.Fatalf("state = %+v, want installed and never put back", state)
	}
	if err := Remove("other0"); err != nil {
		t.Fatal(err)
	}
	if !filter.State().Installed {
		t.Fatal("removing another interface's filter removed this one")
	}
	if err := filter.Close(); err != nil {
		t.Fatal(err)
	}
	if out := listing(); strings.Contains(out, tablePrefix) {
		t.Fatalf("a table is still there after Close:\n%s", out)
	}
}

// listing is every IPv6 table's name and each chain in it, for the log and
// for saying a table is gone.
func listing() string {
	c, err := nftables.New()
	if err != nil {
		return err.Error()
	}
	tables, err := c.ListTablesOfFamily(nftables.TableFamilyIPv6)
	if err != nil {
		return err.Error()
	}
	var b strings.Builder
	for _, table := range tables {
		fmt.Fprintf(&b, "table ip6 %s\n", table.Name)
		chains, _ := c.ListChainsOfTableFamily(nftables.TableFamilyIPv6)
		for _, chain := range chains {
			if chain.Table == nil || chain.Table.Name != table.Name {
				continue
			}
			fmt.Fprintf(&b, "  chain %s", chain.Name)
			if chain.Hooknum != nil && chain.Priority != nil {
				fmt.Fprintf(&b, " (hook %d, priority %d)", *chain.Hooknum, *chain.Priority)
			}
			rules, _ := c.GetRules(table, chain)
			fmt.Fprintf(&b, ", %d rules\n", len(rules))
		}
	}
	return b.String()
}

func run(t *testing.T, name string, args ...string) {
	t.Helper()
	if out, err := exec.Command(name, args...).CombinedOutput(); err != nil {
		t.Fatalf("%s %s: %v\n%s", name, strings.Join(args, " "), err, out)
	}
}

// openTUN makes the interface and returns its other end: every read is one IP
// packet the kernel sent to it, every write one it receives from it.
func openTUN(t *testing.T, name string) *os.File {
	t.Helper()
	f, err := tunNamed(name)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { f.Close() })
	return f
}

// tunNamed makes the TUN named name and returns its other end.
func tunNamed(name string) (*os.File, error) {
	if _, err := os.Stat("/dev/net/tun"); err != nil {
		os.MkdirAll("/dev/net", 0o755)
		if err := unix.Mknod("/dev/net/tun", unix.S_IFCHR|0o600, int(unix.Mkdev(10, 200))); err != nil {
			return nil, fmt.Errorf("no /dev/net/tun, and making it: %w", err)
		}
	}
	fd, err := unix.Open("/dev/net/tun", unix.O_RDWR|unix.O_CLOEXEC, 0)
	if err != nil {
		return nil, fmt.Errorf("/dev/net/tun: %w", err)
	}
	ifr, err := unix.NewIfreq(name)
	if err != nil {
		return nil, err
	}
	ifr.SetUint16(unix.IFF_TUN | unix.IFF_NO_PI)
	if err := unix.IoctlIfreq(fd, unix.TUNSETIFF, ifr); err != nil {
		return nil, fmt.Errorf("TUNSETIFF %s: %w", name, err)
	}
	if err := unix.SetNonblock(fd, true); err != nil {
		return nil, err
	}
	return os.NewFile(uintptr(fd), "/dev/net/tun"), nil
}

// answer accepts on at and says word to whoever connects.
func answer(t *testing.T, at netip.AddrPort, word string) {
	t.Helper()
	ln, err := net.Listen("tcp6", at.String())
	if err != nil {
		t.Fatalf("listening on %s: %v", at, err)
	}
	t.Cleanup(func() { ln.Close() })
	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			io.WriteString(conn, word)
			conn.Close()
		}
	}()
}

type datagram struct {
	payload string
	from    netip.Addr
}

// hear receives on at and reports each datagram, sending it back if echo.
func hear(t *testing.T, at netip.AddrPort, echo bool) <-chan datagram {
	t.Helper()
	conn, err := net.ListenUDP("udp6", net.UDPAddrFromAddrPort(at))
	if err != nil {
		t.Fatalf("listening on %s: %v", at, err)
	}
	t.Cleanup(func() { conn.Close() })
	ch := make(chan datagram, 64)
	go func() {
		b := make([]byte, 8192)
		for {
			n, from, err := conn.ReadFromUDPAddrPort(b)
			if err != nil {
				return
			}
			ch <- datagram{string(b[:n]), from.Addr()}
			if echo {
				conn.WriteToUDPAddrPort(b[:n], from)
			}
		}
	}()
	return ch
}

// heard waits for the datagram that says payload, and says who sent it.
func heard(ch <-chan datagram, payload string, within time.Duration) (netip.Addr, bool) {
	deadline := time.After(within)
	for {
		select {
		case d := <-ch:
			if d.payload == payload {
				return d.from, true
			}
		case <-deadline:
			return netip.Addr{}, false
		}
	}
}

// seen waits for a packet into the overlay that carries marker.
func seen(packets <-chan []byte, marker string, within time.Duration) bool {
	return seenTo(packets, marker, netip.Addr{}, within)
}

// seenTo is seen, for a packet addressed to dst.
func seenTo(packets <-chan []byte, marker string, dst netip.Addr, within time.Duration) bool {
	deadline := time.After(within)
	for {
		select {
		case p := <-packets:
			if len(p) < 40 || !bytes.Contains(p, []byte(marker)) {
				continue
			}
			if to, _ := netip.AddrFromSlice(p[24:40]); !dst.IsValid() || to == dst {
				return true
			}
		case <-deadline:
			return false
		}
	}
}

// fromNeighbour runs one probe in the neighbour's namespace: this binary
// again, told what to send. For tcp it returns what the far end said.
func fromNeighbour(t *testing.T, kind, from, to, payload string) (string, bool) {
	t.Helper()
	cmd := exec.Command("ip", "netns", "exec", os.Getenv(neighbourEnv), os.Args[0])
	cmd.Env = append(os.Environ(), probeEnv+"="+strings.Join([]string{kind, from, to, payload}, " "))
	out, err := cmd.Output()
	if exit, ok := err.(*exec.ExitError); ok && len(exit.Stderr) > 0 {
		t.Logf("%s from %s to %s: %s", kind, from, to, bytes.TrimSpace(exit.Stderr))
	}
	return string(out), err == nil
}

// bigSize is a datagram that takes three packets on the link.
const bigSize = 3000

// big is what a udp-big probe sends for marker.
func big(marker string) string { return marker + strings.Repeat(".", bigSize-len(marker)) }

// probe is the neighbour's side: "<kind> <source> <destination> <payload>".
// It exits 0 when TCP connected and was answered, or the packet was sent.
//
//	tcp       connect, and print what the far end says
//	udp       one datagram
//	udp-big   one datagram of bigSize bytes, which goes in fragments
//	udp-hbh   one datagram behind a hop-by-hop options header
//	udp-dst   one datagram behind a destination options header
//	raw       whole packets, IPv6 header and all, as they are given: in hex,
//	          with commas between them; the destination may name its
//	          interface, as ff02::1%eth0
//	hear      receive on the destination for as many milliseconds as the
//	          payload says, printing "ready" and then each datagram on a
//	          line of its own
//	icmp      an ICMPv6 error; the payload is "<type> <code> <mtu> <quoted
//	          source> <quoted destination>", the last two with ports, and
//	          the error quotes a UDP packet between them
//	icmp-cut  the same, in two fragments: the ICMPv6 header, then the packet
//	          it quotes
func probe(spec string) int {
	parts := strings.SplitN(spec, " ", 4)
	if len(parts) != 4 {
		return 2
	}
	kind, from, to, payload := parts[0], parts[1], parts[2], parts[3]
	fail := func(err error) int {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	switch kind {
	case "tcp":
		got, err := dialTCP(from, to)
		if err != nil {
			return fail(err)
		}
		fmt.Print(got)
		return 0
	case "udp", "udp-big", "udp-hbh", "udp-dst":
		local := &net.UDPAddr{}
		if from != "" {
			local.IP = net.ParseIP(from)
		}
		conn, err := net.ListenUDP("udp6", local)
		if err != nil {
			return fail(err)
		}
		defer conn.Close()
		if option := map[string]int{"udp-hbh": unix.IPV6_HOPOPTS, "udp-dst": unix.IPV6_DSTOPTS}[kind]; option != 0 {
			// Eight bytes: the next header and length, which the kernel
			// fills in, and one option that pads the rest.
			header := string([]byte{0, 0, 1, 4, 0, 0, 0, 0})
			raw, err := conn.SyscallConn()
			if err != nil {
				return fail(err)
			}
			var set error
			raw.Control(func(fd uintptr) {
				set = unix.SetsockoptString(int(fd), unix.IPPROTO_IPV6, option, header)
			})
			if set != nil {
				return fail(fmt.Errorf("setting the extension header: %w", set))
			}
		}
		if kind == "udp-big" {
			payload = big(payload)
		}
		if _, err := conn.WriteToUDPAddrPort([]byte(payload), netip.MustParseAddrPort(to)); err != nil {
			return fail(err)
		}
		return 0
	case "raw":
		target, zone, _ := strings.Cut(to, "%")
		sa := &unix.SockaddrInet6{Addr: netip.MustParseAddr(target).As16()}
		if zone != "" {
			ifc, err := net.InterfaceByName(zone)
			if err != nil {
				return fail(err)
			}
			sa.ZoneId = uint32(ifc.Index)
		}
		fd, err := unix.Socket(unix.AF_INET6, unix.SOCK_RAW, unix.IPPROTO_RAW)
		if err != nil {
			return fail(err)
		}
		defer unix.Close(fd)
		for _, h := range strings.Split(payload, ",") {
			packet, err := hex.DecodeString(h)
			if err != nil {
				return fail(err)
			}
			if err := unix.Sendto(fd, packet, 0, sa); err != nil {
				return fail(err)
			}
		}
		return 0
	case "record":
		return recordProbe(from, to, payload)
	case "stream":
		// Datagrams to one address, as fast as they go, for so long.
		millis, err := time.ParseDuration(payload + "ms")
		if err != nil {
			return fail(err)
		}
		conn, err := net.DialUDP("udp6", &net.UDPAddr{IP: net.ParseIP(from)}, net.UDPAddrFromAddrPort(netip.MustParseAddrPort(to)))
		if err != nil {
			return fail(err)
		}
		defer conn.Close()
		sent := 0
		for until := time.Now().Add(millis); time.Now().Before(until); {
			for range 256 {
				// Refused by the far end now and then, which is no reason to stop.
				if _, err := conn.Write([]byte("stream")); err == nil {
					sent++
				}
			}
		}
		fmt.Print(sent)
		return 0
	case "keeper":
		// A node, as far as the kernel sees one: the filter first, then the
		// overlay interface with its address and its route, held until this
		// process is killed, and the filter given the interface's file to
		// keep as a node gives it (Filter.Hold). With "bare", the interface
		// and no filter.
		//
		// The rest are the orders in which a process can come to hold the
		// two, told by their descriptors' numbers, since an ending process is
		// let go of from its highest number down. "kept" is a node's own
		// order. With "late" the interface's file is opened before the
		// filter's socket and so is numbered below it. With "low" the filter
		// is first, and the interface's file then takes a number that was
		// freed below the socket's, with others left free beside it: a second
		// descriptor given the lowest free number would be below the socket
		// too. With "reopened" the socket is opened anew, as after a request
		// the kernel refused, at a number above the one the filter was
		// keeping the interface's file at. "-unheld" on any of them leaves
		// Hold out.
		//
		// It prints the numbers, "descriptors <interface> <owning socket>
		// <kept above it>", and then "ready".
		how, unheld := strings.CutSuffix(payload, "-unheld")
		var tun *os.File
		var spare []*os.File
		var filter *Filter
		var err error
		if how == "late" || how == "reopened" {
			if tun, err = tunNamed(tunName); err != nil {
				return fail(err)
			}
		}
		if how == "low" {
			// The four lowest free numbers, which are below the socket's to
			// come. The interface's file takes one of them and what the
			// filter opens to hear of changes may take another, which
			// leaves two.
			for range 4 {
				f, err := os.Open("/dev/null")
				if err != nil {
					return fail(err)
				}
				spare = append(spare, f)
			}
		}
		if how != "bare" {
			if filter, err = Install(tunName, range48, nil); err != nil {
				return fail(err)
			}
		}
		for _, f := range spare {
			f.Close()
		}
		if tun == nil {
			if tun, err = tunNamed(tunName); err != nil {
				return fail(err)
			}
		}
		if filter != nil && !unheld {
			if err := filter.Hold(tun); err != nil {
				return fail(err)
			}
		}
		if how == "reopened" {
			// Before the interface has an address: the second table goes
			// with the socket, and is put back from another.
			filter.mu.Lock()
			if filter.held.sock == nil {
				filter.mu.Unlock()
				return fail(errors.New("the filter has no socket to open anew: this kernel has no table owners"))
			}
			filter.held.drop()
			filter.mu.Unlock()
			// The number the socket had, taken, and those up to the one the
			// interface's file is kept at: the next socket is above it.
			for range 2 {
				if _, err := os.Open("/dev/null"); err != nil {
					return fail(err)
				}
			}
			filter.reconcile()
			if state := filter.State(); !state.Installed {
				return fail(fmt.Errorf("the filter was not put back from a socket opened anew: %+v", state))
			}
		}
		fmt.Println("descriptors", fmt.Sprint(filter.Descriptors()))
		// Held for as long as the process lives: the interface goes when
		// this is closed.
		defer tun.Close()
		for _, args := range [][]string{
			{"link", "set", tunName, "up"},
			{"addr", "add", nodeOverlay.String() + "/128", "dev", tunName, "nodad"},
			{"-6", "route", "add", range48.String(), "dev", tunName},
		} {
			if out, err := exec.Command("ip", args...).CombinedOutput(); err != nil {
				return fail(fmt.Errorf("ip %s: %v\n%s", strings.Join(args, " "), err, out))
			}
		}
		fmt.Println("ready")
		// Until it is killed. Not a wait on nothing, which the runtime ends.
		for {
			time.Sleep(time.Hour)
		}
	case "hear":
		millis, err := time.ParseDuration(payload + "ms")
		if err != nil {
			return fail(err)
		}
		conn, err := net.ListenUDP("udp6", net.UDPAddrFromAddrPort(netip.MustParseAddrPort(to)))
		if err != nil {
			return fail(err)
		}
		defer conn.Close()
		conn.SetReadDeadline(time.Now().Add(millis))
		fmt.Println("ready")
		for b := make([]byte, 2048); ; {
			n, err := conn.Read(b)
			if err != nil {
				return 0
			}
			fmt.Println(string(b[:n]))
		}
	case "icmp", "icmp-cut":
		var kindOf, code uint8
		var mtu uint32
		var quotedFrom, quotedTo string
		if _, err := fmt.Sscan(payload, &kindOf, &code, &mtu, &quotedFrom, &quotedTo); err != nil {
			return fail(err)
		}
		src, dst := netip.MustParseAddr(from), netip.MustParseAddrPort(to).Addr()
		message := icmpError(src, dst, kindOf, code, mtu,
			udp6(netip.MustParseAddrPort(quotedFrom), netip.MustParseAddrPort(quotedTo), nil))
		// A socket that is given whole packets, IPv6 header and all.
		fd, err := unix.Socket(unix.AF_INET6, unix.SOCK_RAW, unix.IPPROTO_RAW)
		if err != nil {
			return fail(err)
		}
		defer unix.Close(fd)
		packets := [][]byte{ip6(src, dst, unix.IPPROTO_ICMPV6, message)}
		if kind == "icmp-cut" {
			id := newID()
			packets = [][]byte{
				ip6(src, dst, unix.IPPROTO_FRAGMENT, fragment(id, unix.IPPROTO_ICMPV6, 0, true, message[:8])),
				ip6(src, dst, unix.IPPROTO_FRAGMENT, fragment(id, unix.IPPROTO_ICMPV6, 8, false, message[8:])),
			}
		}
		for _, packet := range packets {
			if err := unix.Sendto(fd, packet, 0, &unix.SockaddrInet6{Addr: dst.As16()}); err != nil {
				return fail(err)
			}
		}
		return 0
	}
	return 2
}

// icmpError is an ICMPv6 error from src to dst about the packet quoted.
func icmpError(src, dst netip.Addr, kind, code uint8, mtu uint32, quoted []byte) []byte {
	b := make([]byte, 8+len(quoted))
	b[0], b[1] = kind, code
	binary.BigEndian.PutUint32(b[4:], mtu)
	copy(b[8:], quoted)
	binary.BigEndian.PutUint16(b[2:], checksum(src, dst, unix.IPPROTO_ICMPV6, b))
	return b
}

// ip6 is body behind an IPv6 header.
func ip6(src, dst netip.Addr, next uint8, body []byte) []byte {
	b := make([]byte, 40+len(body))
	b[0] = 0x60
	binary.BigEndian.PutUint16(b[4:], uint16(len(body)))
	b[6], b[7] = next, 64
	s, d := src.As16(), dst.As16()
	copy(b[8:], s[:])
	copy(b[24:], d[:])
	copy(b[40:], body)
	return b
}

// newID is an identification for one packet's fragments that no packet sent
// before has: the kernel keeps what it has of an unfinished packet for a
// minute, and would put a later packet's pieces with it if they shared one.
func newID() uint32 { return uint32(time.Now().UnixNano()) ^ uint32(os.Getpid())<<16 }

// fragment is part of the packet identified by id, behind a fragment header:
// the bytes from offset on, of what follows the headers every fragment
// repeats.
func fragment(id uint32, next uint8, offset uint16, more bool, part []byte) []byte {
	b := make([]byte, 8+len(part))
	b[0] = next
	field := offset &^ 7
	if more {
		field |= 1
	}
	binary.BigEndian.PutUint16(b[2:], field)
	binary.BigEndian.PutUint32(b[4:], id)
	copy(b[8:], part)
	return b
}

// checksum is the Internet checksum of an IPv6 upper-layer packet, which
// covers the addresses, the length and the protocol as well as the body.
func checksum(src, dst netip.Addr, proto uint8, body []byte) uint16 {
	var sum uint32
	add := func(p []byte) {
		for i := 0; i+1 < len(p); i += 2 {
			sum += uint32(binary.BigEndian.Uint16(p[i:]))
		}
		if len(p)%2 == 1 {
			sum += uint32(p[len(p)-1]) << 8
		}
	}
	s, d := src.As16(), dst.As16()
	add(s[:])
	add(d[:])
	sum += uint32(len(body)) + uint32(proto)
	add(body)
	for sum>>16 != 0 {
		sum = sum&0xffff + sum>>16
	}
	return ^uint16(sum)
}

func dialTCP(from, to string) (string, error) {
	dialer := net.Dialer{Timeout: 2 * time.Second}
	if from != "" {
		dialer.LocalAddr = &net.TCPAddr{IP: net.ParseIP(from)}
	}
	conn, err := dialer.Dial("tcp6", to)
	if err != nil {
		return "", err
	}
	defer conn.Close()
	conn.SetDeadline(time.Now().Add(2 * time.Second))
	got, err := io.ReadAll(conn)
	return string(got), err
}

// udp6 is one IPv6 UDP packet, as a peer's would come out of the engine.
func udp6(src, dst netip.AddrPort, payload []byte) []byte {
	udp := make([]byte, 8+len(payload))
	binary.BigEndian.PutUint16(udp[0:], src.Port())
	binary.BigEndian.PutUint16(udp[2:], dst.Port())
	binary.BigEndian.PutUint16(udp[4:], uint16(len(udp)))
	copy(udp[8:], payload)
	check := checksum(src.Addr(), dst.Addr(), unix.IPPROTO_UDP, udp)
	if check == 0 {
		check = 0xffff
	}
	binary.BigEndian.PutUint16(udp[6:], check)
	return ip6(src.Addr(), dst.Addr(), unix.IPPROTO_UDP, udp)
}
