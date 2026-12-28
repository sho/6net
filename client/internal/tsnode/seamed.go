package tsnode

import (
	"context"
	"net"
	"net/netip"
	"sync"

	"tailscale.com/tailcfg"
	"tailscale.com/types/netmap"
	"tailscale.com/wgengine/filter"
)

// Seamed is a Node whose engine is the two functions given, as Up would have
// left it: holding its connections to its rules unless opts says not to. It
// is for the tests of the packages that are handed a Node and cannot make one
// from outside this package; nothing that runs uses it.
func Seamed(
	dial func(ctx context.Context, src netip.Addr, dst netip.AddrPort) (net.Conn, error),
	listen func(network, addr string) (net.Listener, error),
	opts Options,
) *Node {
	n := &Node{dial: dial, listen: listen, listeners: map[netip.Addr]net.Listener{}}
	n.holdToRules(opts)
	return n
}

// SeamedRuled is Seamed with rules the caller gives it. What it answers
// second gives the node other rules, as a map from its head would, and the
// node reads them as it reads an engine's: when its stamp changes. It starts
// with no rules at all.
func SeamedRuled(
	dial func(ctx context.Context, src netip.Addr, dst netip.AddrPort) (net.Conn, error),
	listen func(network, addr string) (net.Listener, error),
	opts Options,
) (*Node, func(rules []tailcfg.FilterRule) error) {
	// One of these for each set of rules given, so its address is the stamp.
	type given struct{ nm *netmap.NetworkMap }

	var mu sync.Mutex
	now := &given{nm: &netmap.NetworkMap{}}

	n := &Node{
		dial:      dial,
		listen:    listen,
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

	return n, func(rules []tailcfg.FilterRule) error {
		matches, err := filter.MatchesFromFilterRules(rules)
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
