package tsnode

import (
	"context"
	"net"
	"net/netip"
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
