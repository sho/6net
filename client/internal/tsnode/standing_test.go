package tsnode

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"go4.org/netipx"
	"tailscale.com/tailcfg"
	"tailscale.com/types/logger"
	"tailscale.com/types/netmap"
	"tailscale.com/wgengine/filter"
)

// rules is a set of rules as the head sends one and the engine parses it: the
// same function the engine makes its own filter's matches with.
func rules(t testing.TB, each ...tailcfg.FilterRule) []filter.Match {
	t.Helper()
	parsed, err := filter.MatchesFromFilterRules(each)
	if err != nil {
		t.Fatal(err)
	}
	return parsed
}

// rule admits TCP from each source to dst on the ports first to last.
func rule(dst string, first, last uint16, srcs ...string) tailcfg.FilterRule {
	return tailcfg.FilterRule{
		SrcIPs:   srcs,
		DstPorts: []tailcfg.NetPortRange{{IP: dst, Ports: tailcfg.PortRange{First: first, Last: last}}},
		IPProto:  []int{6},
	}
}

func fl(src, dst string, port uint16) flow {
	return flow{src: netip.MustParseAddr(src), dst: netip.MustParseAddr(dst), port: port}
}

const (
	device = "fd06:6e7:0:1:1::2"
	peer   = "fd06:6e7:0:1:1::3"
	// The same two devices' addresses in another organisation.
	deviceOther = "fd06:6e7:0:1:2::2"
	peerOther   = "fd06:6e7:0:1:2::3"
)

// What the engine would admit for a new connection is what keeps an open one:
// the question is put to the engine's own filter, so a prefix, an asterisk and
// a range of ports mean here what they mean there. Every shape is asked both
// ways round, as the end that accepted (the destination is this device's) and
// as the end that dialled (the source is), because the engine's own inbound
// check answers for the first only.
func TestTheEnginesMatchingDecidesWhatIsAdmitted(t *testing.T) {
	cases := []struct {
		name  string
		rules []tailcfg.FilterRule
		flow  flow
		want  bool
	}{
		{"one address to one address and port", []tailcfg.FilterRule{rule(peer+"/128", 9301, 9301, device+"/128")}, fl(device, peer, 9301), true},
		{"the same rule, another port", []tailcfg.FilterRule{rule(peer+"/128", 9301, 9301, device+"/128")}, fl(device, peer, 9302), false},
		{"the same rule, another source", []tailcfg.FilterRule{rule(peer+"/128", 9301, 9301, device+"/128")}, fl(deviceOther, peer, 9301), false},
		{"the same rule, another destination", []tailcfg.FilterRule{rule(peer+"/128", 9301, 9301, device+"/128")}, fl(device, peerOther, 9301), false},
		{"the same rule, the other way round", []tailcfg.FilterRule{rule(peer+"/128", 9301, 9301, device+"/128")}, fl(peer, device, 9301), false},
		{"a source written as a bare address", []tailcfg.FilterRule{rule(peer, 9301, 9301, device)}, fl(device, peer, 9301), true},
		{"a source that is an organisation's /80", []tailcfg.FilterRule{rule(peer+"/128", 9301, 9301, "fd06:6e7:0:1:1::/80")}, fl(device, peer, 9301), true},
		{"a /80 that is another organisation's", []tailcfg.FilterRule{rule(peer+"/128", 9301, 9301, "fd06:6e7:0:1:2::/80")}, fl(device, peer, 9301), false},
		{"a wider source than an organisation", []tailcfg.FilterRule{rule(peer+"/128", 9301, 9301, "fd06:6e7::/32")}, fl(device, peer, 9301), true},
		{"any source", []tailcfg.FilterRule{rule(peer+"/128", 9301, 9301, "*")}, fl(device, peer, 9301), true},
		{"a destination that is a prefix", []tailcfg.FilterRule{rule("fd06:6e7:0:1:1::/80", 9301, 9301, device+"/128")}, fl(device, peer, 9301), true},
		{"any destination", []tailcfg.FilterRule{rule("*", 9301, 9301, device+"/128")}, fl(device, peer, 9301), true},
		{"a range of ports, its first", []tailcfg.FilterRule{rule(peer+"/128", 9000, 9400, device+"/128")}, fl(device, peer, 9000), true},
		{"a range of ports, inside it", []tailcfg.FilterRule{rule(peer+"/128", 9000, 9400, device+"/128")}, fl(device, peer, 9301), true},
		{"a range of ports, its last", []tailcfg.FilterRule{rule(peer+"/128", 9000, 9400, device+"/128")}, fl(device, peer, 9400), true},
		{"a range of ports, one past it", []tailcfg.FilterRule{rule(peer+"/128", 9000, 9400, device+"/128")}, fl(device, peer, 9401), false},
		{"every port", []tailcfg.FilterRule{rule(peer+"/128", 0, 65535, device+"/128")}, fl(device, peer, 9301), true},
		{"the second of two rules", []tailcfg.FilterRule{rule(peer+"/128", 443, 443, device+"/128"), rule(peer+"/128", 9301, 9301, device+"/128")}, fl(device, peer, 9301), true},
		{"a rule for another protocol", []tailcfg.FilterRule{{SrcIPs: []string{device + "/128"}, DstPorts: []tailcfg.NetPortRange{{IP: peer + "/128", Ports: tailcfg.PortRange{First: 9301, Last: 9301}}}, IPProto: []int{17}}}, fl(device, peer, 9301), false},
		{"a rule whose source is a capability and not an address, which the platform never writes", []tailcfg.FilterRule{rule(peer+"/128", 9301, 9301, "cap:example.com/cap/x")}, fl(device, peer, 9301), false},
		{"no rule at all", nil, fl(device, peer, 9301), false},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			if got := admitter(rules(t, c.rules...), nil)(c.flow); got != c.want {
				t.Fatalf("%s under %+v: admitted %t, want %t", c.flow, c.rules, got, c.want)
			}
		})
	}
}

// The question is the engine's. For a flow whose destination is one of the
// device's own, the engine's inbound filter, built as the engine builds it
// with the device's addresses as the only local ones, must give the answer
// the admitter gives, for every shape above.
func TestTheAdmitterAgreesWithTheEnginesInboundFilter(t *testing.T) {
	local := netip.MustParseAddr(peer)
	shapes := [][]tailcfg.FilterRule{
		{rule(peer+"/128", 9301, 9301, device+"/128")},
		{rule(peer+"/128", 9301, 9301, "fd06:6e7:0:1:1::/80")},
		{rule(peer+"/128", 9301, 9301, "*")},
		{rule("*", 9301, 9301, device+"/128")},
		{rule(peer+"/128", 9000, 9400, device+"/128")},
		{rule(peer+"/128", 443, 443, device+"/128")},
		nil,
	}
	for i, shape := range shapes {
		parsed := rules(t, shape...)
		engine := engineFilter(t, parsed, local)
		ask := admitter(parsed, nil)
		for _, src := range []string{device, deviceOther, "fd06:6e7:0:1:1::9"} {
			for _, port := range []uint16{443, 9000, 9301, 9400, 9401} {
				want := engine.CheckTCP(netip.MustParseAddr(src), local, port) == filter.Accept
				if got := ask(fl(src, peer, port)); got != want {
					t.Errorf("shape %d, from %s port %d: the admitter says %t and the engine's filter %t", i, src, port, got, want)
				}
			}
		}
	}
}

// engineFilter is a filter made the way the engine makes its own: the rules,
// and the device's own addresses as the only destinations it answers for.
func engineFilter(t testing.TB, parsed []filter.Match, local ...netip.Addr) *filter.Filter {
	t.Helper()
	var b netipx.IPSetBuilder
	for _, addr := range local {
		b.Add(addr)
	}
	own, err := b.IPSet()
	if err != nil {
		t.Fatal(err)
	}
	return filter.New(parsed, nil, own, &netipx.IPSet{}, nil, logger.Discard)
}

// stub is a connection that only knows whether it was closed.
type stub struct {
	net.Conn
	mu     sync.Mutex
	closed int
}

func (c *stub) Close() error {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.closed++
	return nil
}

func (c *stub) isClosed() bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.closed > 0
}

// clock is a time that moves only when told to.
type clock struct {
	mu sync.Mutex
	at time.Time
}

func (c *clock) now() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.at
}

func (c *clock) pass(d time.Duration) {
	c.mu.Lock()
	c.at = c.at.Add(d)
	c.mu.Unlock()
}

// learn is a reading of the map with these rules and nothing else in it.
func (s *standing) learn(rules []filter.Match) { s.take(reading{rules: rules}) }

func record() (*standing, *clock) {
	c := &clock{at: time.Unix(1_800_000_000, 0)}
	s := newStanding()
	s.now = c.now
	return s, c
}

func TestAConnectionNoRuleAdmitsIsClosedAfterTheGraceAndNotBefore(t *testing.T) {
	s, clock := record()
	conn := &stub{}
	s.hold(conn, fl(device, peer, 9301))

	s.learn(rules(t, rule(peer+"/128", 9301, 9301, device+"/128")))
	clock.pass(time.Hour)
	s.sweep()
	if conn.isClosed() {
		t.Fatal("a connection a rule admits was closed")
	}

	s.learn(rules(t)) // the rule is taken away
	if conn.isClosed() {
		t.Fatal("closed the moment the rule went, with no grace")
	}
	clock.pass(Grace - time.Millisecond)
	s.sweep()
	if conn.isClosed() {
		t.Fatalf("closed %s after the rule went, which is inside the grace of %s", Grace-time.Millisecond, Grace)
	}
	clock.pass(time.Millisecond)
	s.sweep()
	if !conn.isClosed() {
		t.Fatalf("still open %s after the rule went", Grace)
	}
	if s.count() != 0 {
		t.Fatalf("the record still holds %d connection(s) after closing its only one", s.count())
	}
}

func TestARuleThatComesBackInsideTheGraceClosesNothing(t *testing.T) {
	s, clock := record()
	conn := &stub{}
	s.hold(conn, fl(device, peer, 9301))
	with := rules(t, rule(peer+"/128", 9301, 9301, device+"/128"))

	s.learn(with)
	s.learn(rules(t))
	clock.pass(Grace - time.Second)
	s.learn(with) // back
	clock.pass(time.Hour)
	s.sweep()
	if conn.isClosed() {
		t.Fatal("a rule that was away for less than the grace closed the connection")
	}

	// And the grace is counted from the start each time: two absences that
	// are each shorter do not add up.
	s.learn(rules(t))
	clock.pass(Grace - time.Second)
	s.sweep()
	if conn.isClosed() {
		t.Fatal("the second absence was counted from the first")
	}
}

// A connection can be let in under a rule and reach its holder after the map
// that took the rule away. It is asked about as it is put in the record, and
// closed a grace later like any other.
func TestAConnectionOpenedAfterItsRuleWentIsClosedToo(t *testing.T) {
	s, clock := record()
	s.learn(rules(t, rule(peer+"/128", 9301, 9301, device+"/128")))
	s.learn(rules(t, rule(peer+"/128", 9302, 9302, device+"/128")))
	clock.pass(time.Hour) // and nothing has changed for an hour

	late, fine := &stub{}, &stub{}
	s.hold(late, fl(device, peer, 9301))
	s.hold(fine, fl(device, peer, 9302))
	s.sweep()
	if late.isClosed() {
		t.Fatal("closed at once, with no grace")
	}
	clock.pass(Grace)
	s.sweep()
	if !late.isClosed() {
		t.Fatal("a connection put in the record after its rule went was never asked about")
	}
	if fine.isClosed() {
		t.Fatal("a connection a rule admits was closed with it")
	}
}

// A map with the rules the node already has is most maps: a peer came, went
// or moved. It changes no answer, and it does not start the grace again for
// a connection that is waiting one out.
func TestAMapWithTheSameRulesChangesNothing(t *testing.T) {
	s, clock := record()
	kept, going := &stub{}, &stub{}
	s.hold(kept, fl(device, peer, 9301))
	s.hold(going, fl(device, peer, 9302))
	now := []tailcfg.FilterRule{rule(peer+"/128", 9301, 9301, device+"/128")}

	s.learn(rules(t, now...))
	for range 2 {
		clock.pass(time.Second)
		s.learn(rules(t, now...)) // parsed again: other slices, the same rules
	}
	if going.isClosed() {
		t.Fatal("closed inside the grace")
	}
	clock.pass(time.Second)
	s.learn(rules(t, now...))
	if !going.isClosed() {
		t.Fatalf("a map every second with the same rules kept a connection no rule admits open past %s", Grace)
	}
	if kept.isClosed() {
		t.Fatal("the connection the rules admit was closed")
	}
}

// What tells two sets of rules apart is everything the question depends on.
func TestRulesAreToldApartByEverythingTheQuestionDependsOn(t *testing.T) {
	base := rule(peer+"/128", 9301, 9301, device+"/128")
	same := told(rules(t, base), nil)
	if told(rules(t, base), nil) != same {
		t.Fatal("one set of rules, parsed twice, is told apart from itself")
	}
	udp := base
	udp.IPProto = []int{17}
	for name, other := range map[string][]tailcfg.FilterRule{
		"no rules":                      nil,
		"another source":                {rule(peer+"/128", 9301, 9301, deviceOther+"/128")},
		"a wider source":                {rule(peer+"/128", 9301, 9301, "fd06:6e7:0:1:1::/80")},
		"a second source":               {rule(peer+"/128", 9301, 9301, device+"/128", deviceOther+"/128")},
		"another destination":           {rule(peerOther+"/128", 9301, 9301, device+"/128")},
		"another first port":            {rule(peer+"/128", 9300, 9301, device+"/128")},
		"another last port":             {rule(peer+"/128", 9301, 9302, device+"/128")},
		"another protocol":              {udp},
		"the rule twice":                {base, base},
		"a second destination":          {{SrcIPs: base.SrcIPs, IPProto: base.IPProto, DstPorts: append(append([]tailcfg.NetPortRange{}, base.DstPorts...), tailcfg.NetPortRange{IP: peerOther + "/128", Ports: tailcfg.PortRange{First: 9301, Last: 9301}})}},
		"a source that is a capability": {rule(peer+"/128", 9301, 9301, device+"/128", "cap:example.com/cap/x")},
	} {
		if told(rules(t, other...), nil) == same {
			t.Errorf("%s: not told apart", name)
		}
	}
	// And the node's own addresses, which the question depends on too.
	own := told(rules(t, base), []netip.Addr{netip.MustParseAddr(device)})
	if own == same {
		t.Error("the same rules on a node with an address and on one with none: not told apart")
	}
	if told(rules(t, base), []netip.Addr{netip.MustParseAddr(deviceOther)}) == own {
		t.Error("the same rules on a node with another address: not told apart")
	}
	if told(rules(t, base), []netip.Addr{netip.MustParseAddr(device), netip.MustParseAddr(deviceOther)}) == own {
		t.Error("the same rules on a node with a second address: not told apart")
	}
}

// A stream is held to "would a new connection be admitted now" and to nothing
// else: a change that still admits it closes nothing.
func TestAChangeThatStillAdmitsTheConnectionClosesNothing(t *testing.T) {
	narrow := rule(peer+"/128", 9301, 9301, device+"/128")
	other := rule(peer+"/128", 9302, 9302, device+"/128")
	otherOrg := rule(peerOther+"/128", 9301, 9301, deviceOther+"/128")
	wide := rule(peer+"/128", 9000, 9400, "fd06:6e7:0:1:1::/80")

	cases := []struct {
		name          string
		before, after []tailcfg.FilterRule
	}{
		{"another port's rule between the same two devices goes", []tailcfg.FilterRule{narrow, other}, []tailcfg.FilterRule{narrow}},
		{"another organisation's rule on the same device goes", []tailcfg.FilterRule{narrow, otherOrg}, []tailcfg.FilterRule{narrow}},
		{"every other organisation's rules go and come back", []tailcfg.FilterRule{narrow, otherOrg}, []tailcfg.FilterRule{narrow}},
		{"its rule goes and a wider one admits it", []tailcfg.FilterRule{narrow}, []tailcfg.FilterRule{wide}},
		{"it was admitted by two rules and one goes", []tailcfg.FilterRule{narrow, wide}, []tailcfg.FilterRule{wide}},
		{"the rules are sent again as they were", []tailcfg.FilterRule{narrow}, []tailcfg.FilterRule{narrow}},
		{"rules are added", []tailcfg.FilterRule{narrow}, []tailcfg.FilterRule{narrow, other, otherOrg}},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			s, clock := record()
			conn := &stub{}
			s.hold(conn, fl(device, peer, 9301))
			s.learn(rules(t, c.before...))
			s.learn(rules(t, c.after...))
			clock.pass(time.Hour)
			s.sweep()
			if conn.isClosed() {
				t.Fatal("closed")
			}
		})
	}
}

// One device, two organisations: the rule of one goes, and only the
// connection it admitted is closed.
func TestOnlyTheConnectionWhoseOwnRuleWentIsClosed(t *testing.T) {
	s, clock := record()
	one, kept, two, in := &stub{}, &stub{}, &stub{}, &stub{}
	s.hold(one, fl(device, peer, 9301))
	s.hold(kept, fl(device, peer, 9302))
	s.hold(two, fl(deviceOther, peerOther, 9301))
	s.hold(in, fl(peer, device, 9301)) // one this device accepted

	all := []tailcfg.FilterRule{
		rule(peer+"/128", 9301, 9301, device+"/128"),
		rule(peer+"/128", 9302, 9302, device+"/128"),
		rule(peerOther+"/128", 9301, 9301, deviceOther+"/128"),
		rule(device+"/128", 9301, 9301, peer+"/128"),
	}
	s.learn(rules(t, all...))
	s.learn(rules(t, all[1:]...))
	clock.pass(Grace)
	s.sweep()

	if !one.isClosed() {
		t.Error("the connection whose rule went is still open")
	}
	for name, conn := range map[string]*stub{"the same pair's other port": kept, "the other organisation's": two, "the one it accepted": in} {
		if conn.isClosed() {
			t.Errorf("%s was closed with it", name)
		}
	}
}

// Nothing is closed before the head has given a map, however long that is,
// and nothing is closed for time passing with no map: while the head or the
// control plane cannot be reached the rules are the last ones given.
func TestNoMapClosesNothing(t *testing.T) {
	s, clock := record()
	early := &stub{}
	s.hold(early, fl(device, peer, 9301))
	for range 3600 {
		clock.pass(time.Second)
		s.sweep()
	}
	if early.isClosed() {
		t.Fatal("closed with no map ever given: there were no rules to hold it to")
	}

	s.learn(rules(t, rule(peer+"/128", 9301, 9301, device+"/128")))
	for range 3600 {
		clock.pass(time.Second)
		s.sweep()
	}
	if early.isClosed() {
		t.Fatal("closed after an hour in which no map came: nothing was withdrawn")
	}
}

// What a head that has lost what it knew does to a device's map, as it was
// seen on a stack with the control plane stopped: the device whose own World
// the head lacks is sent nothing and keeps the map it had, and the other is
// sent a map without that peer and with the rules that name it. A whole map
// goes through follow, as a real one does. None of the four closes anything.
func TestAHeadThatDoesNotKnowClosesNothing(t *testing.T) {
	both := rules(t,
		rule(peer+"/128", 9301, 9301, device+"/128"),
		rule("fd06:6e7:0:1:1::1/128", 443, 443, device+"/128"),
	)
	gateway := (&tailcfg.Node{ID: 1, Addresses: []netip.Prefix{netip.MustParsePrefix("fd06:6e7:0:1:1::1/128")}}).View()
	listener := (&tailcfg.Node{ID: 3, Addresses: []netip.Prefix{netip.MustParsePrefix(peer + "/128")}}).View()
	whole := &netmap.NetworkMap{PacketFilter: both, Peers: []tailcfg.NodeView{gateway, listener}}

	cases := []struct {
		name string
		maps []*netmap.NetworkMap
	}{
		{"no World for any node: no map is sent, and the device keeps the one it had", []*netmap.NetworkMap{whole}},
		{"no World for the listening device: the dialling device's map has no such peer, and its rules", []*netmap.NetworkMap{whole, {PacketFilter: both, Peers: []tailcfg.NodeView{gateway}}}},
		{"no World for the dialling device, as the listening device sees it", []*netmap.NetworkMap{whole, {PacketFilter: both, Peers: []tailcfg.NodeView{gateway}}}},
		{"no World for the gateway: no gateway peer, and the rules", []*netmap.NetworkMap{whole, {PacketFilter: both, Peers: []tailcfg.NodeView{listener}}}},
		{"no peer at all, and the rules", []*netmap.NetworkMap{whole, {PacketFilter: both}}},
		{"a map that is nothing", []*netmap.NetworkMap{whole, nil}},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			s, clock := record()
			conn := &stub{}
			s.hold(conn, fl(device, peer, 9301))

			ctx, stop := context.WithCancel(context.Background())
			defer stop()
			var mu sync.Mutex
			has := c.maps[0]
			current := func(context.Context) (*netmap.NetworkMap, error) {
				mu.Lock()
				defer mu.Unlock()
				return has, nil
			}
			go s.follow(ctx, polled(time.Millisecond, current, nil, nil))
			for _, nm := range c.maps {
				mu.Lock()
				has = nm
				mu.Unlock()
				time.Sleep(20 * time.Millisecond) // each is read and taken before the next
			}
			// The last map is learnt a moment after it is given. Whenever
			// that is, a grace later the connection is still open.
			for range 40 {
				time.Sleep(10 * time.Millisecond)
				clock.pass(Grace)
				s.sweep()
				if conn.isClosed() {
					t.Fatal("closed: a peer that is gone from the map, with its rules still there, is no withdrawal")
				}
			}

			// And the same record does close it when the rule itself goes.
			s.learn(rules(t, rule("fd06:6e7:0:1:1::1/128", 443, 443, device+"/128")))
			clock.pass(Grace)
			s.sweep()
			if !conn.isClosed() {
				t.Fatal("still open once the rule itself was gone")
			}
		})
	}
}

// pair is two ends of one real TCP connection on this machine.
func pair(t *testing.T) (near, far net.Conn) {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	done := make(chan net.Conn, 1)
	go func() {
		c, _ := ln.Accept()
		done <- c
	}()
	near, err = net.Dial("tcp", ln.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	far = <-done
	t.Cleanup(func() { near.Close(); far.Close() })
	return near, far
}

// What each end's program sees. The end that closes is told why, by an error
// that is ErrWithdrawn and names the flow, on a read that was waiting and on
// every read and write after. The far end, while packets still reach it, reads
// a reset, and not the end of a stream that nobody ended. And a connection closed for a withdrawal does not come
// back when the rule does: what was written to it after is not delivered.
func TestWhatEachEndSeesAndThatAClosedConnectionDoesNotResume(t *testing.T) {
	s, clock := record()
	near, far := pair(t)
	admit := rules(t, rule(peer+"/128", 9301, 9301, device+"/128"))
	conn := s.hold(near, fl(device, peer, 9301))
	s.learn(admit)

	waiting := make(chan error, 1)
	go func() {
		_, err := conn.Read(make([]byte, 1))
		waiting <- err
	}()

	s.learn(rules(t))
	clock.pass(Grace)
	s.sweep()

	select {
	case err := <-waiting:
		if !errors.Is(err, ErrWithdrawn) {
			t.Fatalf("the read that was waiting ended with %v, which does not say access was withdrawn", err)
		}
		if want := fmt.Sprintf("from %s to %s port 9301", device, peer); !contains(err.Error(), want) {
			t.Fatalf("the error is %q and does not name the flow (%s)", err, want)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("the read that was waiting was not ended")
	}
	if _, err := conn.Write([]byte("after\n")); !errors.Is(err, ErrWithdrawn) {
		t.Fatalf("a write after the close gave %v", err)
	}

	_ = far.SetReadDeadline(time.Now().Add(5 * time.Second))
	var timeout net.Error
	if _, err := far.Read(make([]byte, 16)); err == nil || errors.Is(err, io.EOF) || errors.As(err, &timeout) && timeout.Timeout() {
		t.Fatalf("the far end read %v, and it is to read a reset", err)
	}

	// The rule comes back. The connection is not in the record, is still
	// closed, and nothing written to it since arrived.
	s.learn(admit)
	clock.pass(time.Hour)
	s.sweep()
	if s.count() != 0 {
		t.Fatal("a closed connection is back in the record")
	}
	if _, err := conn.Write([]byte("resumed\n")); !errors.Is(err, ErrWithdrawn) {
		t.Fatalf("a write after the rule came back gave %v: the connection resumed", err)
	}
}

func contains(s, sub string) bool {
	for i := 0; i+len(sub) <= len(s); i++ {
		if s[i:i+len(sub)] == sub {
			return true
		}
	}
	return false
}

func TestAConnectionItsHolderClosesLeavesTheRecordAndSaysNothingOfAWithdrawal(t *testing.T) {
	s, _ := record()
	near, _ := pair(t)
	conn := s.hold(near, fl(device, peer, 9301))
	if s.count() != 1 {
		t.Fatalf("the record holds %d", s.count())
	}
	if err := conn.Close(); err != nil {
		t.Fatal(err)
	}
	if s.count() != 0 {
		t.Fatal("a connection its holder closed is still in the record")
	}
	if _, err := conn.Write([]byte("x")); err == nil || errors.Is(err, ErrWithdrawn) {
		t.Fatalf("a write to a connection its holder closed gave %v", err)
	}
}

// A copy in each direction asks whether a connection can end one direction
// and keep the other, and is told what the connection underneath can do.
func TestAHeldConnectionEndsOneDirectionOnlyWhereTheOneUnderneathCan(t *testing.T) {
	s, _ := record()
	near, _ := pair(t)
	if _, ok := s.hold(near, fl(device, peer, 9301)).(interface{ CloseWrite() error }); !ok {
		t.Fatal("a TCP connection, held, can no longer end one direction")
	}
	if _, ok := s.hold(&stub{}, fl(device, peer, 9301)).(interface{ CloseWrite() error }); ok {
		t.Fatal("a connection that cannot end one direction says, held, that it can")
	}
}

func TestAConnectionWhoseFlowCannotBeToldIsNotHeld(t *testing.T) {
	s, _ := record()
	conn := &stub{}
	if got := s.hold(conn, flow{}); got != net.Conn(conn) || s.count() != 0 {
		t.Fatal("a connection with no source and destination was put in the record")
	}
}

// One line is said for each connection closed, naming the flow.
func TestEachCloseIsSaid(t *testing.T) {
	s, clock := record()
	var said []string
	s.say = func(format string, args ...any) { said = append(said, fmt.Sprintf(format, args...)) }
	s.hold(&stub{}, fl(device, peer, 9301))
	s.learn(rules(t))
	clock.pass(Grace)
	s.sweep()
	want := fmt.Sprintf("closed the connection from %s to %s port 9301: access to it was withdrawn", device, peer)
	if len(said) != 1 || said[0] != want {
		t.Fatalf("said %q, want one line: %q", said, want)
	}
}

// An accepted connection is a flow from whoever connected to the address and
// port it reached, and a dialled one from the source it was bound to: the
// same rule, read the same way, at both ends.
func TestAnAcceptedConnectionIsHeldAsAFlowToTheAddressItReached(t *testing.T) {
	s, clock := record()
	inner, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	ln := accepted{Listener: inner, set: s}
	defer ln.Close()
	port := uint16(inner.Addr().(*net.TCPAddr).Port)

	dialled, err := net.Dial("tcp", inner.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer dialled.Close()
	conn, err := ln.Accept()
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()

	s.learn(rules(t, rule("127.0.0.1/32", port, port, "127.0.0.1/32")))
	clock.pass(time.Hour)
	s.sweep()
	if _, err := conn.Write([]byte("x")); err != nil {
		t.Fatalf("closed under a rule from its source to the port it reached: %v", err)
	}

	// A rule for the port the far end happens to have come from is not it.
	from := uint16(dialled.LocalAddr().(*net.TCPAddr).Port)
	s.learn(rules(t, rule("127.0.0.1/32", from, from, "127.0.0.1/32")))
	clock.pass(Grace)
	s.sweep()
	if _, err := conn.Write([]byte("x")); !errors.Is(err, ErrWithdrawn) {
		t.Fatalf("kept under a rule for the far end's own port: %v", err)
	}
}

// between is a connection that only knows the two addresses it is between.
type between struct {
	stub
	local, remote net.Addr
}

func (c *between) LocalAddr() net.Addr  { return c.local }
func (c *between) RemoteAddr() net.Addr { return c.remote }

// once is a listener that accepts one connection it was given.
type once struct {
	net.Listener
	conn net.Conn
}

func (l *once) Accept() (net.Conn, error) { return l.conn, nil }

// The source of an accepted connection is whoever connected, and its
// destination the address it reached: a rule the other way round, from this
// node to that one on the same port, does not keep it.
func TestAnAcceptedConnectionsSourceIsWhoeverConnected(t *testing.T) {
	for _, c := range []struct {
		name string
		rule tailcfg.FilterRule
		kept bool
	}{
		{"a rule from the far end to this node", rule(peer+"/128", 9301, 9301, device+"/128"), true},
		{"a rule from this node to the far end", rule(device+"/128", 9301, 9301, peer+"/128"), false},
	} {
		s, clock := record()
		conn := &between{
			local:  net.TCPAddrFromAddrPort(netip.MustParseAddrPort("[" + peer + "]:9301")),
			remote: net.TCPAddrFromAddrPort(netip.MustParseAddrPort("[" + device + "]:40000")),
		}
		if _, err := (accepted{Listener: &once{conn: conn}, set: s}).Accept(); err != nil {
			t.Fatal(err)
		}
		s.learn(rules(t, c.rule))
		clock.pass(Grace)
		s.sweep()
		if conn.isClosed() == c.kept {
			t.Errorf("%s: kept %t, want %t", c.name, !conn.isClosed(), c.kept)
		}
	}
}

// A node is asked to dial before its own map has the rule: a gateway is asked
// for a lease the moment a service is approved, and the host's rules let the
// connection in while the gateway's own map is still on its way. Until this
// node's rules have once admitted a connection it dialled, their not admitting
// it closes nothing, however many maps say so and however long it lasts.
func TestADialledConnectionItsNodesRulesNeverAdmittedIsClosedByNothing(t *testing.T) {
	for _, before := range []string{"a map that does not admit it", "no map at all"} {
		t.Run("held under "+before, func(t *testing.T) {
			s, clock := record()
			if before != "no map at all" {
				s.learn(rules(t, rule(peer+"/128", 443, 443, device+"/128")))
			}
			conn := &stub{}
			s.holdDialled(conn, fl(device, peer, 9301), false)

			// Ten maps, each with other rules than the last, none of them
			// for this connection, and a second's sweep between them.
			for i := range 10 {
				port := uint16(9400 + i)
				s.learn(rules(t, rule(peer+"/128", port, port, device+"/128")))
				clock.pass(Grace)
				s.sweep()
			}
			s.learn(rules(t)) // and a map with no rule at all
			clock.pass(time.Hour)
			s.sweep()
			if conn.isClosed() {
				t.Fatal("a dialled connection this node's rules never admitted was closed for want of a rule")
			}
			if s.count() != 1 {
				t.Fatalf("the record holds %d connection(s), and it was given one", s.count())
			}
			s.mu.Lock()
			counted := len(s.waiting)
			s.mu.Unlock()
			if counted != 0 {
				t.Fatal("it is being counted towards a close")
			}
		})
	}
}

// Once its node's rules have admitted it, however late, a dialled connection
// is held to them like any other: it is closed a grace after they stop.
func TestADialledConnectionAdmittedLateIsThenHeldToTheRule(t *testing.T) {
	for _, late := range []time.Duration{0, 5 * time.Second, time.Minute} {
		t.Run(fmt.Sprintf("admitted after %s", late), func(t *testing.T) {
			s, clock := record()
			without := rules(t, rule(peer+"/128", 443, 443, device+"/128"))
			with := rules(t, rule(peer+"/128", 443, 443, device+"/128"), rule(peer+"/128", 9301, 9301, device+"/128"))
			conn := &stub{}
			if late == 0 {
				s.learn(with) // the rule is there as it is dialled
				s.holdDialled(conn, fl(device, peer, 9301), false)
			} else {
				s.learn(without)
				s.holdDialled(conn, fl(device, peer, 9301), false)
				for range int(late / time.Second) {
					clock.pass(time.Second)
					s.sweep()
				}
				s.learn(with)
			}
			clock.pass(time.Hour)
			s.sweep()
			if conn.isClosed() {
				t.Fatal("closed while a rule admits it")
			}

			s.learn(without) // the rule is taken away
			clock.pass(Grace - time.Millisecond)
			s.sweep()
			if conn.isClosed() {
				t.Fatal("closed inside the grace")
			}
			clock.pass(time.Millisecond)
			s.sweep()
			if !conn.isClosed() {
				t.Fatalf("a dialled connection that was admitted is still open %s after its rule went", Grace)
			}
		})
	}
}

// The two ends of one connection, each with its own record and its own maps.
// The far end let the connection in by its rules, and closes it by them; the
// dialling end, whose map with the rule never came, closes nothing and takes
// nothing away from that.
func TestTheListeningEndOfAConnectionClosesItByItsOwnRulesWhateverTheDiallingEndKnows(t *testing.T) {
	dialler, diallerClock := record()
	listener, listenerClock := record()
	flow := fl(device, peer, 9301)
	with := rules(t, rule(peer+"/128", 9301, 9301, device+"/128"))

	dialler.learn(rules(t)) // the dialling node has not been given the rule
	listener.learn(with)
	near, far := &stub{}, &stub{}
	dialler.holdDialled(near, flow, false)
	listener.hold(far, flow)

	listener.learn(rules(t)) // access is withdrawn, and the far end learns
	for _, c := range []*clock{diallerClock, listenerClock} {
		c.pass(Grace)
	}
	dialler.sweep()
	listener.sweep()
	if !far.isClosed() {
		t.Fatalf("the listening end is still open %s after its rules stopped admitting the connection", Grace)
	}
	if near.isClosed() {
		t.Fatal("the dialling end closed a connection its rules never admitted")
	}
}

// An accepted connection is held to the rules from the moment it is held,
// admitted yet or not: a listener's connection that no rule admits when it is
// accepted is closed a grace later.
func TestAnAcceptedConnectionNoRuleAdmitsAsItIsAcceptedIsClosedAfterTheGrace(t *testing.T) {
	s, clock := record()
	inner, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	ln := accepted{Listener: inner, set: s}
	defer ln.Close()
	s.learn(rules(t, rule("127.0.0.1/32", 1, 1, "127.0.0.1/32"))) // a rule, and not for this port

	dialled, err := net.Dial("tcp", inner.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer dialled.Close()
	conn, err := ln.Accept()
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()

	clock.pass(Grace - time.Millisecond)
	s.sweep()
	if _, err := conn.Write([]byte("x")); err != nil {
		t.Fatalf("closed inside the grace: %v", err)
	}
	clock.pass(time.Millisecond)
	s.sweep()
	if _, err := conn.Write([]byte("x")); !errors.Is(err, ErrWithdrawn) {
		t.Fatalf("an accepted connection no rule admitted was kept: %v", err)
	}
}

// A dial takes time, and a map can come while it does. The rules are asked as
// the dial begins and as it returns, and either answer is an admission: a
// connection whose dial began under a rule and returned after the map that
// took the rule away is counted from then and closed a grace later, like one
// that was open all along.
func TestADialThatBeganUnderARuleIsHeldToItThoughItReturnedAfterTheRuleWent(t *testing.T) {
	s, clock := record()
	with := rules(t, rule(peer+"/128", 9301, 9301, device+"/128"))
	flow := fl(device, peer, 9301)

	s.learn(with)
	before := s.asks(flow) // the dial begins
	if !before {
		t.Fatal("asked under a rule that admits it, and told no")
	}
	s.learn(rules(t)) // the rule goes while the dial is on its way
	conn := &stub{}
	s.holdDialled(conn, flow, before) // and the dial returns
	clock.pass(Grace - time.Millisecond)
	s.sweep()
	if conn.isClosed() {
		t.Fatal("closed inside the grace")
	}
	clock.pass(time.Millisecond)
	s.sweep()
	if !conn.isClosed() {
		t.Fatal("a connection whose dial began under a rule was left open after the rule went")
	}

	// Asked before any map: no rule has admitted anything.
	fresh, _ := record()
	if fresh.asks(flow) {
		t.Fatal("a record that has no rules yet says they admit a connection")
	}
}

// The same through a node: DialBound asks before it dials.
func TestDialBoundAsksAsTheDialBeginsAndAsItReturns(t *testing.T) {
	n, _ := heldNode(t, Options{})
	clock := &clock{at: time.Unix(1_800_000_000, 0)}
	n.standing.now = clock.now
	n.standing.learn(rules(t, rule(peer+"/128", 9301, 9301, device+"/128")))

	dial := n.dial
	n.dial = func(ctx context.Context, src netip.Addr, dst netip.AddrPort) (net.Conn, error) {
		n.standing.learn(rules(t)) // the map that takes the rule away comes while the dial is out
		return dial(ctx, src, dst)
	}
	conn, err := n.DialBound(context.Background(), netip.MustParseAddr(device), netip.MustParseAddrPort("["+peer+"]:9301"))
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	clock.pass(Grace)
	n.standing.sweep()
	if _, err := conn.Write([]byte("x")); !errors.Is(err, ErrWithdrawn) {
		t.Fatalf("a connection dialled under a rule that went while it was being dialled was left open: %v", err)
	}
}

// A dialled connection that the node's rules have not admitted is not closed
// for that, and it is not silent either: after Unadmitted it is said, once,
// with the flow and how long it has been.
func TestADialledConnectionNotAdmittedIsSaidOnceAfterAWhile(t *testing.T) {
	s, clock := record()
	var said []string
	s.say = func(format string, args ...any) { said = append(said, fmt.Sprintf(format, args...)) }
	s.learn(rules(t, rule(peer+"/128", 443, 443, device+"/128")))

	late, soon, taken, shut := &stub{}, &stub{}, &stub{}, &stub{}
	s.holdDialled(late, fl(device, peer, 9301), false)
	s.holdDialled(soon, fl(device, peer, 9302), false)
	s.hold(taken, fl(device, peer, 443))
	gone := s.holdDialled(shut, fl(device, peer, 9303), false)

	clock.pass(Unadmitted - time.Second)
	s.sweep()
	if len(said) != 0 {
		t.Fatalf("said before %s: %q", Unadmitted, said)
	}
	// One of them is admitted before the time, and one is closed by its holder.
	s.learn(rules(t, rule(peer+"/128", 443, 443, device+"/128"), rule(peer+"/128", 9302, 9302, device+"/128")))
	gone.Close()
	clock.pass(time.Second)
	s.sweep()
	if len(said) != 1 || !contains(said[0], "port 9301") || !contains(said[0], "10s") || !contains(said[0], "not admitted") {
		t.Fatalf("after %s, said %q; want one line, of the connection to port 9301 and how long", Unadmitted, said)
	}
	for range 5 {
		clock.pass(time.Minute)
		s.sweep()
	}
	if len(said) != 1 {
		t.Fatalf("said again: %q", said)
	}
	if late.isClosed() || soon.isClosed() {
		t.Fatal("a dialled connection was closed for want of an admission")
	}
}

// A connection from one of the node's own addresses to another never leaves
// the node, and the engine asks its rules nothing about it. No rule is written
// for it, and it is admitted for as long as both addresses are the node's.
func TestAConnectionBetweenTwoOfTheNodesOwnAddressesIsAdmittedWithNoRule(t *testing.T) {
	own := []netip.Addr{netip.MustParseAddr(device), netip.MustParseAddr(deviceOther)}
	none := rules(t, rule("fd06:6e7:0:1:1::1/128", 443, 443, device+"/128"))

	s, clock := record()
	s.take(reading{rules: none, own: own})
	accepted, dialled, same, outside := &stub{}, &stub{}, &stub{}, &stub{}
	s.hold(accepted, fl(deviceOther, device, 9301))
	s.holdDialled(dialled, fl(deviceOther, device, 9301), s.asks(fl(deviceOther, device, 9301)))
	s.hold(same, fl(device, device, 9301))
	s.hold(outside, fl(peer, device, 9301)) // from somebody else, and no rule
	clock.pass(time.Hour)
	s.sweep()
	for name, conn := range map[string]*stub{"accepted": accepted, "dialled": dialled, "from an address to itself": same} {
		if conn.isClosed() {
			t.Errorf("the connection between the node's own addresses (%s) was closed for want of a rule", name)
		}
	}
	if !outside.isClosed() {
		t.Fatal("a connection from another node's address, which no rule admits, was kept")
	}

	// One of the two addresses stops being the node's: the organisation it
	// was in is left. What ran between them is closed, a grace later.
	s.take(reading{rules: none, own: own[:1]})
	clock.pass(Grace - time.Millisecond)
	s.sweep()
	if accepted.isClosed() {
		t.Fatal("closed inside the grace")
	}
	clock.pass(time.Millisecond)
	s.sweep()
	if !accepted.isClosed() || !dialled.isClosed() {
		t.Fatal("a connection from an address that is no longer the node's was kept")
	}
	if same.isClosed() {
		t.Fatal("the connection on the address the node still has was closed")
	}
}

// stamped is a record whose engine says which filter it has in place, as a
// userspace node's does.
func stamped() (*standing, *clock, *any) {
	s, clock := record()
	var mark any = 1
	s.stamp = func() any { return mark }
	return s, clock, &mark
}

// The engine has rules the record has not read: its own reading of the map
// failed. The engine lets a connection in by the new rules, and the record,
// which has the old ones, must neither count nor close: a map that cannot be
// read changes nothing.
func TestNothingIsCountedOrClosedWhileTheEnginesRulesAreNewerThanTheRecords(t *testing.T) {
	old := rules(t, rule(peer+"/128", 9302, 9302, device+"/128"))
	newer := rules(t, rule(peer+"/128", 9302, 9302, device+"/128"), rule(peer+"/128", 9301, 9301, device+"/128"))
	flow := fl(device, peer, 9301)

	for _, c := range []struct {
		name   string
		then   reading // what the record reads at last, under the engine's new filter
		closed bool
	}{
		{"and the newer rules admit it", reading{rules: newer, under: 2}, false},
		{"and the newer rules, read at last, do not admit it either", reading{rules: rules(t, rule(peer+"/128", 9302, 9302, device+"/128")), under: 2}, true},
		{"and the map read at last is the one the record has, said to be the same", reading{rules: old, under: 2, same: true}, true},
	} {
		t.Run(c.name, func(t *testing.T) {
			s, clock, mark := stamped()
			s.take(reading{rules: old, under: 1})
			*mark = 2 // the engine puts a newer filter in place, and the record's read of it fails

			conn := &stub{}
			s.hold(conn, flow) // let in by the engine, by the newer rules
			for range 20 {
				clock.pass(Grace)
				s.sweep()
			}
			if conn.isClosed() {
				t.Fatal("closed by rules that are older than the engine's")
			}

			s.take(c.then) // the read succeeds
			if conn.isClosed() {
				t.Fatal("closed the moment the map was read: the time it could not be read was counted")
			}
			clock.pass(Grace - time.Millisecond)
			s.sweep()
			if conn.isClosed() {
				t.Fatal("closed inside a grace of the map being read")
			}
			clock.pass(time.Millisecond)
			s.sweep()
			if conn.isClosed() != c.closed {
				t.Fatalf("a grace after the map was read: closed %t, want %t", conn.isClosed(), c.closed)
			}
		})
	}

	// A connection that is being counted when the engine's rules move on is
	// not closed until they are read: the newer ones may admit it again.
	t.Run("a count that was running stops", func(t *testing.T) {
		s, clock, mark := stamped()
		s.take(reading{rules: newer, under: 1})
		conn := &stub{}
		s.hold(conn, flow)
		s.take(reading{rules: old, under: 1}) // the rule goes: counted
		*mark = 2                             // and comes back in a map the record cannot read
		clock.pass(time.Hour)
		s.sweep()
		if conn.isClosed() {
			t.Fatal("closed while the engine's rules were newer than the record's")
		}
		s.take(reading{rules: newer, under: 2})
		clock.pass(time.Hour)
		s.sweep()
		if conn.isClosed() {
			t.Fatal("closed though the rules that were read admit it")
		}
	})

	// And with no stamp, which is a node whose engine does not say, nothing
	// is ever behind: the record is as it was.
	t.Run("an engine that does not say is never behind", func(t *testing.T) {
		s, clock := record()
		s.learn(old)
		conn := &stub{}
		s.hold(conn, flow)
		clock.pass(Grace)
		s.sweep()
		if !conn.isClosed() {
			t.Fatal("kept")
		}
	})
}

// A reading that was never taken may have had other rules than the one before
// it. The one that takes its place is then not "the same as before" to the
// record, whatever it is the same as.
func TestAReadingThatReplacesOneNotTakenIsNotTheSameAsWhatTheRecordHas(t *testing.T) {
	first := rules(t, rule(peer+"/128", 9301, 9301, device+"/128"))
	for _, c := range []struct {
		name     string
		waiting  *reading
		offered  reading
		wantSame bool
	}{
		{"nothing waiting, the same", nil, reading{rules: first, same: true}, true},
		{"nothing waiting, changed", nil, reading{rules: first}, false},
		{"a changed one waiting, then the same", &reading{rules: first}, reading{rules: first, same: true}, false},
		{"the same waiting, then the same", &reading{rules: first, same: true}, reading{rules: first, same: true}, true},
		{"the same waiting, then changed", &reading{rules: first, same: true}, reading{rules: first}, false},
	} {
		latest := make(chan reading, 1)
		if c.waiting != nil {
			latest <- *c.waiting
		}
		offer(latest, c.offered)
		if got := <-latest; got.same != c.wantSame {
			t.Errorf("%s: same %t, want %t", c.name, got.same, c.wantSame)
		}
	}
}

// probe is a connection that says, as it is closed, what it is asked to.
type probe struct {
	stub
	closing func()
}

func (c *probe) Close() error {
	if c.closing != nil {
		c.closing()
	}
	return c.stub.Close()
}

// Whoever a close wakes is told why: the reason is set before the connection
// underneath is closed, not after.
func TestTheReasonIsThereBeforeTheConnectionIsClosed(t *testing.T) {
	s, clock := record()
	under := &probe{}
	conn := s.hold(under, fl(device, peer, 9301)).(*held)
	var known bool
	under.closing = func() { known = conn.withdrawn.Load() }
	s.learn(rules(t))
	clock.pass(Grace)
	s.sweep()
	if !under.isClosed() {
		t.Fatal("not closed")
	}
	if !known {
		t.Fatal("the connection was closed before the reason was set: a read it woke would have been told nothing")
	}
}

// A connection its holder closes while a map is being taken has left the
// record, and is not put back in it to be closed, and said, a second time.
func TestAConnectionClosedWhileAMapIsTakenIsNotCountedAgain(t *testing.T) {
	s, clock := record()
	var said []string
	s.say = func(format string, args ...any) { said = append(said, fmt.Sprintf(format, args...)) }
	under := &stub{}
	conn := s.hold(under, fl(device, peer, 9301))
	s.learn(rules(t, rule(peer+"/128", 9301, 9301, device+"/128")))

	// The record reads the time once between asking and writing the answers
	// down, with its lock let go: the holder closes there.
	closed := false
	s.now = func() time.Time {
		if !closed {
			closed = true
			conn.Close()
		}
		return clock.now()
	}
	s.learn(rules(t)) // the rule goes
	clock.pass(Grace)
	s.sweep()
	if len(said) != 0 {
		t.Fatalf("a connection its holder had closed was closed again for a withdrawal: %q", said)
	}
	s.mu.Lock()
	left := len(s.open) + len(s.waiting)
	s.mu.Unlock()
	if left != 0 {
		t.Fatalf("the record still has %d trace(s) of a connection its holder closed", left)
	}
}

// What polled passes on with each map: what the stamp was, the node's own
// addresses, and whether anything the question depends on is other than last
// time.
func TestEachReadingSaysWhatItWasReadUnderAndWhetherAnythingChanged(t *testing.T) {
	type stamp struct{ n int }
	a, b := &stamp{1}, &stamp{2}
	addr := netip.MustParsePrefix(device + "/128")
	other := netip.MustParsePrefix(deviceOther + "/128")
	node := func(addrs ...netip.Prefix) tailcfg.NodeView { return (&tailcfg.Node{ID: 9, Addresses: addrs}).View() }
	parsed := rules(t, rule(peer+"/128", 9301, 9301, device+"/128"))

	o := &source{nm: &netmap.NetworkMap{PacketFilter: parsed, SelfNode: node(addr)}, mark: a}
	o.run(t, true)
	last := func() (reading, int) {
		o.mu.Lock()
		defer o.mu.Unlock()
		if len(o.all) == 0 {
			return reading{}, 0
		}
		return o.all[len(o.all)-1], len(o.all)
	}
	settle(t, "the first reading", func() bool { _, n := last(); return n == 1 })
	if r, _ := last(); r.under != any(a) || r.same || len(r.own) != 1 || r.own[0] != addr.Addr() {
		t.Fatalf("the first reading: %+v", r)
	}

	// The stamp moves and nothing else: passed on, as the same.
	o.set(func(o *source) { o.mark = b })
	settle(t, "the second reading", func() bool { _, n := last(); return n == 2 })
	if r, _ := last(); r.under != any(b) || !r.same {
		t.Fatalf("a reading under a new stamp with the rules and addresses it had: %+v", r)
	}

	// The node has another address and the same rules: not the same.
	o.set(func(o *source) {
		o.nm, o.mark = &netmap.NetworkMap{PacketFilter: parsed, SelfNode: node(addr, other)}, &stamp{3}
	})
	settle(t, "the third reading", func() bool { _, n := last(); return n == 3 })
	if r, _ := last(); r.same || len(r.own) != 2 {
		t.Fatalf("a reading with another address: %+v", r)
	}
}

// Readings that fail are not silent for ever. After Unread of them running it
// is said, with the error; and when one succeeds, that is said too.
func TestReadingsThatFailAreSaidAfterSomeRunningAndWhenTheyStop(t *testing.T) {
	type stamp struct{ n int }
	o := &source{err: errors.New("the bus is shut"), mark: &stamp{1}}
	o.run(t, true)
	said := func() []string {
		o.mu.Lock()
		defer o.mu.Unlock()
		return append([]string(nil), o.said...)
	}
	settle(t, "it is said", func() bool { return len(said()) >= 1 })
	if reads, _ := o.seen(); reads < Unread {
		t.Fatalf("said after %d failed readings, and it is after %d", reads, Unread)
	}
	if first := said()[0]; !contains(first, fmt.Sprintf("%d times running", Unread)) || !contains(first, "the bus is shut") {
		t.Fatalf("said %q", first)
	}
	settle(t, "many more fail", func() bool { reads, _ := o.seen(); return reads > Unread+UnreadAgain/2 })
	if got := said(); len(got) != 1 {
		t.Fatalf("said again before %d more had failed: %q", UnreadAgain, got)
	}
	settle(t, "it is said again", func() bool { return len(said()) >= 2 })
	if reads, _ := o.seen(); reads < Unread+UnreadAgain {
		t.Fatalf("said again after %d failed readings, and it is after %d", reads, Unread+UnreadAgain)
	}

	o.set(func(o *source) { o.err, o.nm = nil, &netmap.NetworkMap{} })
	settle(t, "the map is read", func() bool { _, passed := o.seen(); return passed == 1 })
	got := said()
	if last := got[len(got)-1]; !contains(last, "read again") {
		t.Fatalf("when the map could be read again, the last thing said was %q", last)
	}

	// Fewer than Unread running say nothing, and no map yet is no failure.
	quiet := &source{mark: &stamp{1}}
	quiet.run(t, true)
	settle(t, "read many times with no map", func() bool { reads, _ := quiet.seen(); return reads > 3*Unread })
	quiet.mu.Lock()
	defer quiet.mu.Unlock()
	if len(quiet.said) != 0 {
		t.Fatalf("an engine with no map yet was said to be failing: %q", quiet.said)
	}
}

// Up starts the record whichever way the node comes up, and does not with the
// option that says not to.
func TestUpStartsTheRecordInInterfaceModeToo(t *testing.T) {
	real := interfaceUp
	defer func() { interfaceUp = real }()
	interfaceUp = func(context.Context, Options) (*Node, error) {
		return &Node{listeners: map[netip.Addr]net.Listener{}}, nil
	}
	for _, leave := range []bool{false, true} {
		n, err := Up(context.Background(), Options{Interface: true, LeaveWithdrawnOpen: leave})
		if err != nil {
			t.Fatal(err)
		}
		if held := n.standing != nil; held == leave {
			t.Errorf("interface mode, leave open %t: the node holds its connections to its rules: %t", leave, held)
		}
		n.Close()
	}
}

// A node the interface way up is given the map to read: without it the record
// would be started and never learn a rule.
func TestTheInterfaceNodeCanReadItsMap(t *testing.T) {
	if n := interfaceNode(nil, "6net0", nil); n.peerMap == nil {
		t.Fatal("the interface node has no way to read its map")
	}
}

// heldNode is a Node whose engine is a listener and a dialler on this machine.
func heldNode(t *testing.T, opts Options) (*Node, *[]netip.AddrPort) {
	t.Helper()
	var dialledTo []netip.AddrPort
	target, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	var mu sync.Mutex
	var far []net.Conn
	t.Cleanup(func() {
		target.Close()
		mu.Lock()
		defer mu.Unlock()
		for _, c := range far {
			c.Close()
		}
	})
	go func() {
		for {
			c, err := target.Accept()
			if err != nil {
				return
			}
			mu.Lock()
			far = append(far, c)
			mu.Unlock()
		}
	}()
	n := &Node{
		listen: func(network, addr string) (net.Listener, error) { return net.Listen("tcp", "127.0.0.1:0") },
		dial: func(ctx context.Context, src netip.Addr, dst netip.AddrPort) (net.Conn, error) {
			dialledTo = append(dialledTo, dst)
			return net.Dial("tcp", target.Addr().String())
		},
		listeners: map[netip.Addr]net.Listener{},
		status:    noEngine,
	}
	n.SetGrants([]Grant{{Address: netip.MustParseAddr(device)}})
	n.holdToRules(opts)
	t.Cleanup(n.Close)
	return n, &dialledTo
}

func TestANodeHoldsWhatItDialsAndAcceptsAndNotTheChannelToTheGatewayAtEitherEnd(t *testing.T) {
	n, _ := heldNode(t, Options{})
	if n.standing == nil {
		t.Fatal("a node that came up holds nothing to its rules")
	}
	ctx := context.Background()

	dialled, err := n.DialBound(ctx, netip.MustParseAddr(device), netip.MustParseAddrPort("["+peer+"]:9301"))
	if err != nil {
		t.Fatal(err)
	}
	defer dialled.Close()
	if n.standing.count() != 1 {
		t.Fatalf("after DialBound the record holds %d", n.standing.count())
	}

	inOrg, err := n.DialInOrg(ctx, netip.MustParseAddrPort("["+peer+"]:9302"))
	if err != nil {
		t.Fatal(err)
	}
	defer inOrg.Close()
	if n.standing.count() != 2 {
		t.Fatalf("after DialInOrg the record holds %d", n.standing.count())
	}

	channel, err := n.DialGateway(ctx, netip.MustParseAddrPort("[fd06:6e7:0:1:1::1]:443"))
	if err != nil {
		t.Fatal(err)
	}
	defer channel.Close()
	if n.standing.count() != 2 {
		t.Fatalf("the node's own channel to its gateway was put in the record (%d held)", n.standing.count())
	}

	// The node's rules admit the first of the two it dialled and have never
	// admitted the second. With no rule at all, which is what a device whose
	// claim has lapsed is given, the first is closed; the second, which only
	// the far end's rules ever let in, is the far end's to close; and the
	// channel to the gateway is not closed.
	clock := &clock{at: time.Unix(1_800_000_000, 0)}
	n.standing.now = clock.now
	n.standing.learn(rules(t, rule(peer+"/128", 9301, 9301, device+"/128")))
	n.standing.learn(nil)
	clock.pass(Grace)
	n.standing.sweep()
	if _, err := dialled.Write([]byte("x")); !errors.Is(err, ErrWithdrawn) {
		t.Fatalf("a dialled connection outlived every rule: %v", err)
	}
	if _, err := inOrg.Write([]byte("x")); err != nil {
		t.Fatalf("a dialled connection the node's rules never admitted was closed for want of a rule: %v", err)
	}
	if _, err := channel.Write([]byte("x")); err != nil {
		t.Fatalf("the channel to the gateway was closed for want of a rule: %v", err)
	}

	ln, err := n.Listen(netip.MustParseAddr(device), 9301)
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	if _, ok := ln.(accepted); !ok {
		t.Errorf("Listen gave a %T: what it accepts is not held", ln)
	}

	// The gateway's own listener is the far end of every node's channel to
	// the platform, and is no more held than the near end is.
	opened, err := n.ListenAll([]netip.Addr{netip.MustParseAddr(device)}, 443)
	if err != nil {
		t.Fatal(err)
	}
	if _, ok := opened[netip.MustParseAddr(device)].(accepted); ok {
		t.Error("ListenAll, which is the gateway's own listener, holds what it accepts to the node's rules")
	}
}

// With the option, the node is as it was before any of this: nothing is
// wrapped, nothing is recorded, and nothing is closed.
func TestLeaveWithdrawnOpenLeavesEverythingAsItWas(t *testing.T) {
	n, _ := heldNode(t, Options{LeaveWithdrawnOpen: true})
	if n.standing != nil {
		t.Fatal("the node holds its connections to its rules, with the option that says not to")
	}
	conn, err := n.DialBound(context.Background(), netip.MustParseAddr(device), netip.MustParseAddrPort("["+peer+"]:9301"))
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	if _, ok := conn.(*net.TCPConn); !ok {
		t.Fatalf("DialBound gave a %T, and it is the engine's own connection that it gave before", conn)
	}
	ln, err := n.Listen(netip.MustParseAddr(device), 9301)
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	if _, ok := ln.(*net.TCPListener); !ok {
		t.Fatalf("Listen gave a %T", ln)
	}
	n.SayClosed(t.Logf) // and this is safe to call
}

// source runs polled over a map and a stamp the test changes, and counts.
type source struct {
	mu     sync.Mutex
	nm     *netmap.NetworkMap
	err    error
	mark   any
	reads  int
	passed []reading
	all    []reading
	said   []string
}

func (o *source) set(change func(*source)) {
	o.mu.Lock()
	defer o.mu.Unlock()
	change(o)
}

func (o *source) seen() (reads, passed int) {
	o.mu.Lock()
	defer o.mu.Unlock()
	return o.reads, len(o.passed)
}

// run starts polled every millisecond, with the stamp or without one.
func (o *source) run(t *testing.T, stamped bool) {
	t.Helper()
	ctx, stop := context.WithCancel(context.Background())
	t.Cleanup(stop)
	var stamp func() any
	if stamped {
		stamp = func() any {
			o.mu.Lock()
			defer o.mu.Unlock()
			return o.mark
		}
	}
	current := func(context.Context) (*netmap.NetworkMap, error) {
		o.mu.Lock()
		defer o.mu.Unlock()
		o.reads++
		return o.nm, o.err
	}
	say := func(format string, args ...any) {
		o.mu.Lock()
		defer o.mu.Unlock()
		o.said = append(o.said, fmt.Sprintf(format, args...))
	}
	// passed is the readings with other rules or addresses than the one
	// before, and all is every reading.
	go polled(time.Millisecond, current, stamp, say)(ctx, func(r reading) {
		o.mu.Lock()
		defer o.mu.Unlock()
		o.all = append(o.all, r)
		if !r.same {
			o.passed = append(o.passed, r)
		}
	})
}

// settle waits until what was asked for is so, and fails if it never is.
func settle(t *testing.T, what string, so func() bool) {
	t.Helper()
	for deadline := time.Now().Add(10 * time.Second); time.Now().Before(deadline); time.Sleep(time.Millisecond) {
		if so() {
			return
		}
	}
	t.Fatalf("never so: %s", what)
}

// Where the map is dear to read, it is read when the engine's rules may have
// changed and left alone while they have not.
func TestADearMapIsReadWhenItsStampChangesAndNotOtherwise(t *testing.T) {
	first := &netmap.NetworkMap{PacketFilter: rules(t, rule(peer+"/128", 9301, 9301, device+"/128"))}
	second := &netmap.NetworkMap{PacketFilter: rules(t, rule(peer+"/128", 9302, 9302, device+"/128"))}
	type stamp struct{ n int }

	o := &source{nm: first, mark: &stamp{1}}
	o.run(t, true)
	settle(t, "the first map is passed on", func() bool { _, passed := o.seen(); return passed == 1 })
	time.Sleep(50 * time.Millisecond) // fifty looks
	if reads, passed := o.seen(); reads != 1 || passed != 1 {
		t.Fatalf("with the stamp unchanged the map was read %d time(s) and passed on %d, want once each", reads, passed)
	}

	// The engine puts the map in place and then changes the stamp.
	o.set(func(o *source) { o.nm, o.mark = second, &stamp{2} })
	settle(t, "the second map is passed on", func() bool { _, passed := o.seen(); return passed == 2 })
	time.Sleep(50 * time.Millisecond)
	if reads, passed := o.seen(); reads != 2 || passed != 2 {
		t.Fatalf("after one change the map was read %d time(s) and passed on %d, want twice each", reads, passed)
	}

	// A stamp that changes with the rules the same slice: read, not passed on.
	o.set(func(o *source) { o.mark = &stamp{3} })
	settle(t, "the map is read again", func() bool { reads, _ := o.seen(); return reads == 3 })
	time.Sleep(50 * time.Millisecond)
	if reads, passed := o.seen(); reads != 3 || passed != 2 {
		t.Fatalf("read %d, passed on %d, want 3 and 2", reads, passed)
	}
}

// A read that fails, or that finds no map, is tried again until it does not,
// and nothing is passed on meanwhile.
func TestAMapThatCannotBeReadIsReadAgain(t *testing.T) {
	nm := &netmap.NetworkMap{PacketFilter: rules(t, rule(peer+"/128", 9301, 9301, device+"/128"))}
	type stamp struct{ n int }

	o := &source{err: errors.New("no"), mark: &stamp{1}}
	o.run(t, true)
	settle(t, "it is read again and again", func() bool { reads, _ := o.seen(); return reads > 5 })
	if _, passed := o.seen(); passed != 0 {
		t.Fatal("a map was passed on from a read that failed")
	}
	o.set(func(o *source) { o.err = nil }) // answers, with no map yet
	before, _ := o.seen()
	settle(t, "it is read again while there is no map", func() bool { reads, _ := o.seen(); return reads > before+5 })
	if _, passed := o.seen(); passed != 0 {
		t.Fatal("no map was passed on as a map")
	}
	o.set(func(o *source) { o.nm = nm })
	settle(t, "the map is passed on once it can be read", func() bool { _, passed := o.seen(); return passed == 1 })

	// And a change of stamp whose read fails is not counted as read.
	o.set(func(o *source) { o.err, o.mark = errors.New("no"), &stamp{2} })
	before, _ = o.seen()
	settle(t, "the failed read is tried again", func() bool { reads, _ := o.seen(); return reads > before+5 })
	later := &netmap.NetworkMap{PacketFilter: rules(t)}
	o.set(func(o *source) { o.err, o.nm = nil, later })
	settle(t, "the map under the new stamp is passed on", func() bool { _, passed := o.seen(); return passed == 2 })
}

// Where the engine gives no stamp, or the stamp is nothing yet, the map is
// read every time, and passed on when its rules are another slice.
func TestAMapWithNoStampIsReadEveryTime(t *testing.T) {
	first := &netmap.NetworkMap{PacketFilter: rules(t, rule(peer+"/128", 9301, 9301, device+"/128"))}
	for name, stamped := range map[string]bool{"no stamp": false, "a stamp that is nothing": true} {
		o := &source{nm: first}
		o.run(t, stamped)
		settle(t, name+": read many times", func() bool { reads, _ := o.seen(); return reads > 20 })
		if _, passed := o.seen(); passed != 1 {
			t.Fatalf("%s: one map with the same rules was passed on %d times", name, passed)
		}
		// The same rules in another map, as a peer's coming gives: not passed on.
		o.set(func(o *source) { o.nm = &netmap.NetworkMap{PacketFilter: first.PacketFilter} })
		before, _ := o.seen()
		settle(t, name+": read on", func() bool { reads, _ := o.seen(); return reads > before+20 })
		if _, passed := o.seen(); passed != 1 {
			t.Fatalf("%s: a map with the same rules was passed on again", name)
		}
		o.set(func(o *source) { o.nm = &netmap.NetworkMap{} })
		settle(t, name+": a map with no rules is passed on", func() bool { _, passed := o.seen(); return passed == 2 })
	}
}

func TestTwoSetsOfRulesAreTheSameWhenTheyAreOneSlice(t *testing.T) {
	first := rules(t, rule(peer+"/128", 9301, 9301, device+"/128"))
	second := rules(t, rule(peer+"/128", 9302, 9302, device+"/128"))
	for _, c := range []struct {
		name string
		a, b []filter.Match
		same bool
	}{
		{"one set, twice", first, first, true},
		{"one set and another of the same length", first, second, false},
		{"one set and none", first, nil, false},
		{"none, twice", nil, nil, true},
		{"none and an empty one", nil, []filter.Match{}, true},
	} {
		if got := sameRules(c.a, c.b); got != c.same {
			t.Errorf("%s: same %t, want %t", c.name, got, c.same)
		}
	}
}

// What a map costs. Each of these is one map arriving at a node that holds
// that many connections under that many rules, one rule for each of as many
// sources, the connections spread evenly over them.
//
//	same:    a map with the rules the node has, which is most maps
//	changed: a map with other rules, every connection still admitted
//	tick:    the look once a second, with nothing waiting
func BenchmarkMap(b *testing.B) {
	for _, streams := range []int{1, 100, 10_000} {
		for _, count := range []int{10, 1_000, 10_000} {
			each := make([]tailcfg.FilterRule, 0, count+1)
			for i := range count {
				each = append(each, rule("fd06:6e7:0:1:1::1/128", 443, 443, fmt.Sprintf("fd06:6e7:0:1:1:0:%x:%x/128", i>>16, i&0xffff+16)))
			}
			one := rules(b, each...)
			other := rules(b, append(each, rule("fd06:6e7:0:1:1::1/128", 80, 80, "fd06:6e7:0:1:1::2/128"))...)
			set := func() *standing {
				s, _ := record()
				for i := range streams {
					at := i * count / streams
					s.hold(&stub{}, fl(fmt.Sprintf("fd06:6e7:0:1:1:0:%x:%x", at>>16, at&0xffff+16), "fd06:6e7:0:1:1::1", 443))
				}
				s.learn(one)
				return s
			}
			name := fmt.Sprintf("streams=%d/rules=%d", streams, count)
			b.Run("same/"+name, func(b *testing.B) {
				s := set()
				for b.Loop() {
					s.learn(one)
				}
			})
			b.Run("changed/"+name, func(b *testing.B) {
				s := set()
				i := 0
				for b.Loop() {
					if i++; i%2 == 1 {
						s.learn(other)
					} else {
						s.learn(one)
					}
				}
				if s.count() != streams {
					b.Fatalf("%d of %d connections are left", s.count(), streams)
				}
			})
			b.Run("tick/"+name, func(b *testing.B) {
				s := set()
				for b.Loop() {
					s.sweep()
				}
			})
		}
	}
}

// The worst a change of rules can cost: every connection a flow of its own,
// and the rule that admits it the last one looked at.
func BenchmarkMapChangedEveryFlowItsOwn(b *testing.B) {
	for _, count := range []int{10, 1_000, 10_000} {
		b.Run(fmt.Sprintf("streams=10000/rules=%d", count), func(b *testing.B) {
			each := make([]tailcfg.FilterRule, 0, count+1)
			for i := range count - 1 {
				each = append(each, rule("fd06:6e7:0:1:1::1/128", 443, 443, fmt.Sprintf("fd06:6e7:0:1:9:0:%x:%x/128", i>>16, i&0xffff+16)))
			}
			each = append(each, rule("fd06:6e7:0:1:1::1/128", 1, 65535, "fd06:6e7:0:1:1::/80"))
			one := rules(b, each...)
			other := rules(b, append([]tailcfg.FilterRule{rule("fd06:6e7:0:1:1::1/128", 80, 80, "fd06:6e7:0:1:9::2/128")}, each...)...)
			s, _ := record()
			for i := range 10_000 {
				s.hold(&stub{}, fl("fd06:6e7:0:1:1::2", "fd06:6e7:0:1:1::1", uint16(i+1)))
			}
			s.learn(one)
			i := 0
			for b.Loop() {
				if i++; i%2 == 1 {
					s.learn(other)
				} else {
					s.learn(one)
				}
			}
			if s.count() != 10_000 {
				b.Fatalf("%d connections are left", s.count())
			}
		})
	}
}

// A connection the node's rules admitted, as its dial began or as it was
// held, is never said to be one they have not admitted.
func TestADialledConnectionThatWasAdmittedIsNotSaidToBeUnadmitted(t *testing.T) {
	s, clock := record()
	var said []string
	s.say = func(format string, args ...any) { said = append(said, fmt.Sprintf(format, args...)) }
	s.learn(rules(t, rule(peer+"/128", 9301, 9301, device+"/128")))

	s.holdDialled(&stub{}, fl(device, peer, 9301), false) // admitted as it is held
	s.holdDialled(&stub{}, fl(device, peer, 9302), true)  // admitted as its dial began, and not since
	for range 5 {
		clock.pass(Unadmitted)
		s.sweep()
	}
	for _, line := range said {
		if contains(line, "not admitted") {
			t.Fatalf("said of a connection the rules admitted: %q", line)
		}
	}
}

// A connection its holder closed while the record's rules were older than
// the engine's has left the record: the reading that comes next asks nothing
// about it, counts nothing and says nothing.
func TestAConnectionClosedBeforeItWasAskedAboutIsNeverAsked(t *testing.T) {
	s, clock, mark := stamped()
	var said []string
	s.say = func(format string, args ...any) { said = append(said, fmt.Sprintf(format, args...)) }
	none := rules(t, rule(peer+"/128", 9302, 9302, device+"/128"))
	s.take(reading{rules: none, under: 1})
	*mark = 2

	conn := &stub{}
	held := s.hold(conn, fl(peer, device, 9301))
	held.Close()
	s.take(reading{rules: none, under: 2, same: true})
	clock.pass(Grace)
	s.sweep()
	if len(said) != 0 {
		t.Fatalf("said of a connection its holder had closed: %q", said)
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if len(s.open)+len(s.waiting)+len(s.unasked) != 0 {
		t.Fatalf("the record still has it: open %d, waiting %d, unasked %d", len(s.open), len(s.waiting), len(s.unasked))
	}
}

// A reading that succeeds ends a run of failures: a few more that fail after
// it are not said, since they are not Unread running.
func TestAReadingThatSucceedsEndsTheRunOfFailures(t *testing.T) {
	var (
		mu    sync.Mutex
		calls int
		said  []string
	)
	// Three fail and one succeeds, three times over; then there is no map,
	// which is no failure.
	current := func(context.Context) (*netmap.NetworkMap, error) {
		mu.Lock()
		defer mu.Unlock()
		calls++
		switch {
		case calls > 12:
			return nil, nil
		case calls%4 == 0:
			return &netmap.NetworkMap{}, nil
		}
		return nil, errors.New("the bus is shut")
	}
	say := func(format string, args ...any) {
		mu.Lock()
		defer mu.Unlock()
		said = append(said, fmt.Sprintf(format, args...))
	}
	ctx, stop := context.WithCancel(context.Background())
	defer stop()
	passed := 0
	go polled(time.Millisecond, current, nil, say)(ctx, func(reading) {
		mu.Lock()
		defer mu.Unlock()
		passed++
	})
	settle(t, "every reading is made", func() bool { mu.Lock(); defer mu.Unlock(); return calls > 20 })
	mu.Lock()
	defer mu.Unlock()
	if passed != 3 {
		t.Fatalf("%d readings were passed on, and three succeeded", passed)
	}
	if len(said) != 0 {
		t.Fatalf("said, though no %d readings failed running: %q", Unread, said)
	}
}

// The record of a node is given the node's stamp: a node whose engine has a
// filter newer than the rules the record read closes nothing by the older
// ones.
func TestANodesRecordKnowsWhenItsEngineHasNewerRules(t *testing.T) {
	var mark atomic.Int64
	mark.Store(1)
	var fails atomic.Bool
	none := rules(t, rule(peer+"/128", 9302, 9302, device+"/128"))
	n := &Node{
		listeners: map[netip.Addr]net.Listener{},
		stamp:     func() any { return mark.Load() },
		peerMap: func(context.Context) (*netmap.NetworkMap, error) {
			if fails.Load() {
				return nil, errors.New("the bus is shut")
			}
			return &netmap.NetworkMap{PacketFilter: none}, nil
		},
	}
	n.holdToRules(Options{})
	defer n.Close()
	settle(t, "the record reads the node's rules", func() bool {
		n.standing.mu.Lock()
		defer n.standing.mu.Unlock()
		return n.standing.admits != nil
	})

	fails.Store(true)
	mark.Store(2) // the engine has a newer filter, and the map cannot be read
	conn := &stub{}
	n.standing.hold(conn, fl(peer, device, 9301))
	time.Sleep(Grace + 1500*time.Millisecond)
	if conn.isClosed() {
		t.Fatal("closed by rules older than the engine's: the record does not know what the engine has")
	}
	fails.Store(false)
	settle(t, "closed once the rules are read and do not admit it", conn.isClosed)
}

// A node whose rules change oftener than its map can be read is behind its
// engine at every reading and at every tick: by the time a reading is taken
// the engine has put another filter in place. A connection whose rule went is
// closed all the same, by the first reading taken a grace after the one that
// first did not admit it, and by nothing sooner.
func TestRulesThatChangeOftenerThanAMapIsReadDoNotKeepAWithdrawnConnectionOpen(t *testing.T) {
	admitting := rules(t, rule(peer+"/128", 9301, 9301, device+"/128"))
	withdrawn := rules(t, rule(peer+"/128", 9302, 9302, device+"/128"))
	flow := fl(device, peer, 9301)

	// busy is a record with one connection its rules admit, and a second of
	// such a node: a map is read under the engine's filter of the moment,
	// the engine puts another in place while it is read, the reading is
	// taken, and the tick half a second on finds the engine further on again.
	busy := func() (*standing, *stub, func(reading)) {
		s, clock, mark := stamped()
		s.take(reading{rules: admitting, under: 1})
		conn := &stub{}
		s.hold(conn, flow)
		n := 1
		return s, conn, func(r reading) {
			n++
			r.under = n // what the engine had as the read began
			n++
			*mark = n // and it has another by the time the reading is taken
			s.take(r)
			n++
			*mark = n
			clock.pass(500 * time.Millisecond)
			s.sweep()
			clock.pass(500 * time.Millisecond)
		}
	}

	for _, c := range []struct {
		name string
		// then is the reading of each second after the rule went: i counts
		// them from nothing.
		then func(i int) reading
	}{
		{"and every reading has other rules than the one before", func(i int) reading {
			return reading{rules: rules(t, rule(peer+"/128", uint16(9400+i), uint16(9400+i), device+"/128"))}
		}},
		{"and every reading has the rules the record has", func(i int) reading {
			if i == 0 {
				return reading{rules: withdrawn}
			}
			return reading{rules: withdrawn, same: true}
		}},
		{"and every reading has the rules the record has, in a slice of its own", func(i int) reading {
			return reading{rules: rules(t, rule(peer+"/128", 9302, 9302, device+"/128"))}
		}},
	} {
		t.Run(c.name, func(t *testing.T) {
			_, conn, second := busy()
			for i := range int(Grace / time.Second) {
				second(c.then(i))
				if conn.isClosed() {
					t.Fatalf("closed %d s after the first reading that did not admit it, inside the grace of %s", i, Grace)
				}
			}
			second(c.then(int(Grace / time.Second)))
			if !conn.isClosed() {
				t.Fatalf("still open after the reading taken %s after the first that did not admit it: "+
					"an engine that is always ahead keeps it open for good", Grace)
			}
		})
	}

	// The close is made on the evidence of the reading just taken, and of
	// nothing the engine has done since that map was read. So a rule that
	// comes back in a reading keeps its connection, and one that comes back
	// in the engine after the last reading of the grace was read does not:
	// that is what closing without waiting for the engine gives up.
	t.Run("a rule a reading brings back inside the grace keeps the connection and starts the count again", func(t *testing.T) {
		_, conn, second := busy()
		second(reading{rules: withdrawn})
		second(reading{rules: rules(t, rule(peer+"/128", 9401, 9401, device+"/128"))})
		second(reading{rules: admitting}) // back
		for i := range int(Grace / time.Second) {
			second(reading{rules: rules(t, rule(peer+"/128", uint16(9410+i), uint16(9410+i), device+"/128"))})
			if conn.isClosed() {
				t.Fatalf("closed %d s after the rule went a second time: the first time was counted", i)
			}
		}
		second(reading{rules: withdrawn})
		if !conn.isClosed() {
			t.Fatal("still open a grace after the rule went a second time")
		}
	})
	t.Run("a rule put back in the engine after the last reading of the grace was read does not", func(t *testing.T) {
		s, conn, second := busy()
		for i := range int(Grace / time.Second) {
			second(reading{rules: rules(t, rule(peer+"/128", uint16(9400+i), uint16(9400+i), device+"/128"))})
		}
		// The engine has the rule again by now (the stamp has moved on, as
		// it does in every second here), and the record has not read it.
		second(reading{rules: withdrawn})
		if !conn.isClosed() {
			t.Fatal("kept on the strength of rules the record has not read")
		}
		// The next reading has it, and a connection opened under it stays.
		second(reading{rules: admitting})
		again := &stub{}
		s.hold(again, flow)
		for range 2 * int(Grace/time.Second) {
			second(reading{rules: admitting, same: true})
		}
		if again.isClosed() {
			t.Fatal("a connection opened after the rule came back was closed")
		}
	})

	// A tick reads nothing, and still closes nothing while the engine is
	// ahead: with no reading in a grace and more, the connection stays.
	t.Run("and a tick alone closes nothing while the engine is ahead", func(t *testing.T) {
		s, clock, mark := stamped()
		s.take(reading{rules: admitting, under: 1})
		conn := &stub{}
		s.hold(conn, flow)
		s.take(reading{rules: withdrawn, under: 1})
		*mark = 2
		for range 10 {
			clock.pass(Grace)
			s.sweep()
		}
		if conn.isClosed() {
			t.Fatal("a tick closed on rules older than the engine's")
		}
	})
}

// The same over the parts as a node runs them, in real time: the map takes
// 150 ms to read, which is what one took on a loaded machine, the engine's
// filter is another one every 50 ms, and the map is looked for once a second
// as a node looks. The connection is closed no sooner than the grace after
// its rule went and no later than Churned after that.
//
// The worst case is the grace and 2.15 s: up to a second before the record
// looks, 150 ms to read the map, and the reading that finds the grace over
// may be the fourth after the first and not the third. The rest of Churned
// is for a machine that is busy with other things: a node that did not
// close for the changes never would, so the margin costs the test nothing.
const Churned = 4 * time.Second

func TestAStreamOfRuleChangesEveryFiftyMillisecondsStillClosesInsideTheGraceAndAMargin(t *testing.T) {
	ctx, stop := context.WithCancel(context.Background())
	defer stop()
	flow := fl(device, peer, 9301)

	began := time.Now()
	var gone atomic.Bool
	var reads atomic.Int64
	current := func(ctx context.Context) (*netmap.NetworkMap, error) {
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-time.After(150 * time.Millisecond):
		}
		// Every map has a rule the one before did not, as a map does on a
		// node that other devices are being given a path to.
		port := uint16(9400 + reads.Add(1)%500)
		each := []tailcfg.FilterRule{rule(peer+"/128", port, port, device+"/128")}
		if !gone.Load() {
			each = append(each, rule(peer+"/128", 9301, 9301, device+"/128"))
		}
		return &netmap.NetworkMap{PacketFilter: rules(t, each...)}, nil
	}

	s := newStanding()
	s.stamp = func() any { return int(time.Since(began) / (50 * time.Millisecond)) }
	go s.follow(ctx, polled(time.Second, current, s.stamp, nil))

	settle(t, "the record reads a first map", func() bool { return s.asks(flow) })
	conn := &stub{}
	s.hold(conn, flow)
	time.Sleep(Grace/2 + 100*time.Millisecond)
	if conn.isClosed() {
		t.Fatal("closed under a rule that admits it")
	}

	gone.Store(true)
	went := time.Now()
	for !conn.isClosed() && time.Since(went) < Grace+Churned {
		time.Sleep(10 * time.Millisecond)
	}
	took := time.Since(went)
	switch {
	case !conn.isClosed():
		t.Fatalf("still open %s after its rule went, with the engine's filter another one every 50 ms (the map was read %d times)",
			took.Round(time.Millisecond), reads.Load())
	case took < Grace:
		t.Fatalf("closed %s after its rule went, inside the grace of %s", took.Round(time.Millisecond), Grace)
	}
	t.Logf("closed %s after its rule went, over %d readings", took.Round(time.Millisecond), reads.Load())
}
