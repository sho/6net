package tsnode

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"sync"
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
			if got := admitter(rules(t, c.rules...))(c.flow); got != c.want {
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
		ask := admitter(parsed)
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
	same := told(rules(t, base))
	if told(rules(t, base)) != same {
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
		if told(rules(t, other...)) == same {
			t.Errorf("%s: not told apart", name)
		}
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
			given := make(chan struct{})
			go s.follow(ctx, func(ctx context.Context, each func(*netmap.NetworkMap)) error {
				for _, nm := range c.maps {
					each(nm)
					time.Sleep(20 * time.Millisecond) // each is learnt before the next, most times
				}
				close(given)
				<-ctx.Done()
				return ctx.Err()
			})
			<-given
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
// every read and write after. The far end, while packets still reach it, sees
// the connection end. And a connection closed for a withdrawal does not come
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
	if _, err := far.Read(make([]byte, 16)); !errors.Is(err, io.EOF) {
		t.Fatalf("the far end read %v, and it is to see the connection end", err)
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
			s.holdDialled(conn, fl(device, peer, 9301))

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
				s.holdDialled(conn, fl(device, peer, 9301))
			} else {
				s.learn(without)
				s.holdDialled(conn, fl(device, peer, 9301))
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
	dialler.holdDialled(near, flow)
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
	passed []*netmap.NetworkMap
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
	go polled(time.Millisecond, current, stamp)(ctx, func(nm *netmap.NetworkMap) {
		o.mu.Lock()
		defer o.mu.Unlock()
		o.passed = append(o.passed, nm)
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
