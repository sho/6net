package tsnode

import (
	"net"
	"net/netip"
	"time"
)

// What the tests outside this package (tsnode_test), which bring a real
// engine up, need of a node's record.

// HoldsToRules says whether the node holds its connections to its rules.
func (n *Node) HoldsToRules() bool { return n.standing != nil }

// CloseWithin is how long Close waits for the node's engine, or zero for as long
// as it takes.
func (n *Node) CloseWithin() time.Duration { return n.closeWithin }

// HoldToRules starts the record on a node that New made, as Up does.
func (n *Node) HoldToRules(opts Options) { n.holdToRules(opts) }

// HoldAccepted puts conn in the node's record as one a listener accepted from
// src to dst and port.
func (n *Node) HoldAccepted(conn net.Conn, src, dst netip.Addr, port uint16) net.Conn {
	return n.standing.hold(conn, flow{src: src, dst: dst, port: port})
}

// Admits asks the node's record whether its rules admit a connection now.
func (n *Node) Admits(src, dst netip.Addr, port uint16) bool {
	return n.standing.asks(flow{src: src, dst: dst, port: port})
}
