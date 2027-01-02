package tsnode

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"sync"
	"time"

	"gvisor.dev/gvisor/pkg/tcpip/stack"
	"tailscale.com/ipn/ipnstate"
	"tailscale.com/tailcfg"
	"tailscale.com/types/netmap"
	"tailscale.com/wgengine/filter"
)

// errNoEngine is what a seamed node that was given no engine says.
var errNoEngine = errors.New("tsnode: a node with no engine")

// noEngine is the status of such a node: it does not know it.
func noEngine(context.Context) (*ipnstate.Status, error) { return nil, errNoEngine }

// Seamed is a Node whose engine is the two functions given, as Up would have
// left it: holding its connections to its rules unless opts says not to. It
// is for the tests of the packages that are handed a Node and cannot make one
// from outside this package; nothing that runs uses it.
func Seamed(
	dial func(ctx context.Context, src netip.Addr, dst netip.AddrPort) (net.Conn, error),
	listen func(network, addr string) (net.Listener, error),
	opts Options,
) *Node {
	n := &Node{dial: dial, listen: listen, status: noEngine, listeners: map[netip.Addr]net.Listener{}}
	n.holdToRules(opts)
	return n
}

// SeamedNaming has n, a seamed node, read a network map in which its own addresses
// are own and 6net's gateway is named at each address that named answers.
func SeamedNaming(n *Node, own []netip.Addr, named func() []netip.Addr) *Node {
	n.peerMap = func(context.Context) (*netmap.NetworkMap, error) {
		self := &tailcfg.Node{}
		for _, a := range own {
			self.Addresses = append(self.Addresses, netip.PrefixFrom(a, a.BitLen()))
		}
		nm := &netmap.NetworkMap{SelfNode: self.View()}
		nm.DNS.Domains = []string{"acme.mesh.example"}
		for _, a := range named() {
			nm.DNS.ExtraRecords = append(nm.DNS.ExtraRecords, tailcfg.DNSRecord{Name: "control.example", Value: a.String()})
		}
		return nm, nil
	}
	return n
}

// SeamedClosing is a Seamed node whose engine takes closeEngine to close, and
// whose Close waits no longer than within for that. It reaches nobody, and does
// not know its status.
func SeamedClosing(closeEngine func(), within time.Duration) *Node {
	n := &Node{
		dial:      func(context.Context, netip.Addr, netip.AddrPort) (net.Conn, error) { return nil, errNoEngine },
		listen:    func(string, string) (net.Listener, error) { return nil, errNoEngine },
		status:    noEngine,
		listeners: map[netip.Addr]net.Listener{},
		close:     closeEngine, closeWithin: within,
	}
	n.holdToRules(Options{})
	return n
}

// SeamedPlaceless has n, a seamed node, know its status: it has no address.
func SeamedPlaceless(n *Node) *Node {
	n.status = func(context.Context) (*ipnstate.Status, error) {
		return &ipnstate.Status{Self: &ipnstate.PeerStatus{}}, nil
	}
	return n
}

// SeamedGivenUp is the error of a join that ended with err, whose engine takes
// closeEngine to close and was waited for no longer than within.
func SeamedGivenUp(err error, closeEngine func(), within time.Duration) error {
	return whileClosing(err, giveUpOn(closeEngine, within, nil))
}

// SeamedPanic panics with what as Up does where a panic passes through it, in dir, with
// an engine that takes closeEngine to close and is waited for no longer than within.
func SeamedPanic(what any, dir string, closeEngine func(), within time.Duration) {
	giveUpIn(dir, closeEngine, within, nil)
	panic(what)
}

// SeamedRule is one rule a SeamedRuled node is given: TCP from the one
// address to the one port of the other. It is this package's own, so that a
// test elsewhere says a rule without the engine's types.
type SeamedRule struct {
	From, To netip.Addr
	Port     uint16
}

// SeamedRuled is Seamed with rules the caller gives it. What it answers
// second gives the node other rules, as a map from its head would, and the
// node reads them as it reads an engine's: when its stamp changes. It starts
// with no rules at all.
func SeamedRuled(
	dial func(ctx context.Context, src netip.Addr, dst netip.AddrPort) (net.Conn, error),
	listen func(network, addr string) (net.Listener, error),
	opts Options,
) (*Node, func(rules []SeamedRule) error) {
	// One of these for each set of rules given, so its address is the stamp.
	type given struct{ nm *netmap.NetworkMap }

	var mu sync.Mutex
	now := &given{nm: &netmap.NetworkMap{}}

	n := &Node{
		dial:      dial,
		listen:    listen,
		status:    noEngine,
		listeners: map[netip.Addr]net.Listener{},
		peerMap: func(context.Context) (*netmap.NetworkMap, error) {
			mu.Lock()
			defer mu.Unlock()
			return now.nm, nil
		},
		stamp: func() any {
			mu.Lock()
			defer mu.Unlock()
			return now
		},
	}
	n.holdToRules(opts)

	return n, func(rules []SeamedRule) error {
		engines := make([]tailcfg.FilterRule, 0, len(rules))
		for _, r := range rules {
			engines = append(engines, tailcfg.FilterRule{
				SrcIPs: []string{netip.PrefixFrom(r.From, r.From.BitLen()).String()},
				DstPorts: []tailcfg.NetPortRange{{
					IP:    netip.PrefixFrom(r.To, r.To.BitLen()).String(),
					Ports: tailcfg.PortRange{First: r.Port, Last: r.Port},
				}},
				IPProto: []int{6},
			})
		}
		matches, err := filter.MatchesFromFilterRules(engines)
		if err != nil {
			return err
		}
		mu.Lock()
		defer mu.Unlock()
		now = &given{nm: &netmap.NetworkMap{PacketFilter: matches}}
		return nil
	}
}

// Held says whether conn is a connection a node holds to its rules
// (standing.go): one its DialBound, DialInOrg or a listener of its Listen
// gave, on a node that holds them at all.
func Held(conn net.Conn) bool {
	switch conn.(type) {
	case *held, halfHeld:
		return true
	}
	return false
}

// EndpointOf is the endpoint, in its node's gVisor stack, of a connection
// that one of the node's dials or its Listen gave and that is open: for a test
// that looks at what the stack holds for the connection. It is nil for any
// other.
func EndpointOf(conn net.Conn) stack.TransportEndpoint {
	switch c := conn.(type) {
	case halfHeld:
		conn = c.Conn
	case *held:
		conn = c.Conn
	}
	if c, ok := conn.(*resettable); ok {
		return c.endpoint(c.stack.FindTransportEndpoint)
	}
	return nil
}
