package tsnode

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"time"

	"tailscale.com/ipn/ipnlocal"
	"tailscale.com/ipn/ipnstate"
	"tailscale.com/tsnet"
)

// What the tests outside this package (tsnode_test), which bring a real
// engine up, need of a node's record.

// HoldsToRules says whether the node holds its connections to its rules.
func (n *Node) HoldsToRules() bool { return n.standing != nil }

// CloseWithin is how long Close waits for the node's engine, or zero for as long
// as it takes.
func (n *Node) CloseWithin() time.Duration { return n.closeWithin }

// Says is whether the node has somewhere to say that it did not wait for a close.
func (n *Node) Says() bool { return n.say != nil }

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

// WatchClosing has look called with each server that a node is closed with, and
// with what closes it, in place of that. What it returns puts that back.
func WatchClosing(look func(srv *tsnet.Server, closes func())) (restore func()) {
	was := closeServer
	closeServer = func(srv *tsnet.Server) { look(srv, func() { was(srv) }) }
	return func() { closeServer = was }
}

// ShutDown closes an engine as interface mode does.
func ShutDown(lb *ipnlocal.LocalBackend, ephemeral bool) { shutDown(lb, ephemeral) }

// ReadyEngineState does to the engine's directory what a start in interface mode
// does before its engine reads it.
func ReadyEngineState(opts Options) error { return readyEngineState(opts) }

// InterfaceNode is the node of interface mode on an engine.
func InterfaceNode(lb *ipnlocal.LocalBackend) *Node { return interfaceNode(lb, "", func() {}) }

// AskSelf is what the engine answers the question that DialGateway asks it, and what
// it says of itself and its peers.
func (n *Node) AskSelf(ctx context.Context) (self, whole *ipnstate.Status, err error) {
	asked, _ := n.askSelf()
	<-asked.done
	whole, err = n.status(ctx)
	return asked.status, whole, errors.Join(asked.err, err)
}
