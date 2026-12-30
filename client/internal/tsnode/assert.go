package tsnode

import (
	"context"
	"fmt"
	"net/netip"
	"reflect"
	"time"

	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"
	"tailscale.com/tsnet"
	"tailscale.com/wgengine/netstack"
)

// The compile-time half of the assertion. If a library bump removes or
// re-signs DialContextTCPWithBind, this method expression stops compiling and
// the build fails at the earliest possible moment — before anything ships.
//
// It is deliberately spelled with the full signature so a CHANGED signature
// fails here too, rather than compiling and misbehaving at runtime.
var _ func(*netstack.Impl, context.Context, netip.Addr, netip.AddrPort) (*gonet.TCPConn, error) = (*netstack.Impl).DialContextTCPWithBind

// AssertNetstack is the runtime half: tsnet.Server.Sys().Netstack.Get() is
// typed as a four-method interface, and the value being a *netstack.Impl is
// what makes DialBound possible. That is not promised by tsnet's API, so a
// node says so out loud at startup rather than discovering it on the first
// cross-org dial.
//
// It asks the same of the gVisor stack under the netstack, which is how a
// connection the node dialled is reset (reset.go), and of the count gVisor
// keeps of what is queued on one (finish.go).
func AssertNetstack(srv *tsnet.Server) error {
	impl, err := netstackImpl(srv)
	if err != nil {
		return err
	}
	if _, err := gvisorStack(impl); err != nil {
		return err
	}
	_, err = queueCountIn(reflect.TypeFor[tcp.Endpoint]())
	return err
}

// netstackImpl reaches the concrete netstack behind tsnet's four-method
// interface, or says why it cannot. Every path out of here names
// DialContextTCPWithBind, because that method is the first reason the reach
// exists and nothing is dialled without it.
//
// It never asks for a value that has not been set: tsnet.Server.Sys() is nil
// until the server is brought up, and tsd.SubSystem.Get panics rather than
// answering. A node that is merely not started yet must get an error it can
// report, not a stack trace.
func netstackImpl(srv *tsnet.Server) (*netstack.Impl, error) {
	sys := srv.Sys()
	if sys == nil {
		return nil, fmt.Errorf(
			"tsnode: this tsnet server has no subsystems, so DialContextTCPWithBind is " +
				"unreachable — it was never brought up",
		)
	}

	value, ok := sys.Netstack.GetOK()
	if !ok {
		return nil, fmt.Errorf(
			"tsnode: this tsnet server has no netstack, so DialContextTCPWithBind is " +
				"unreachable — it was never brought up",
		)
	}

	impl, ok := value.(*netstack.Impl)
	if !ok {
		return nil, fmt.Errorf(
			"tsnode: Sys().Netstack is %T, not *netstack.Impl — DialContextTCPWithBind is "+
				"unreachable, so every outbound connection would leave from this node's "+
				"primary address and be dropped by other orgs' filters. The pinned "+
				"tailscale version has moved; do not ship this binary",
			value,
		)
	}

	return impl, nil
}

// timeWaitHold is how long this node's netstack remembers a connection it
// closed first, in place of the library's sixty seconds.
//
// TIME-WAIT keeps a closed connection's addresses and ports so that a late
// packet from it is not taken for part of a new one. A kernel also lets a new
// SYN reopen the pair early. This netstack cannot: it takes inbound
// connections through a forwarder, so there is no listening endpoint for the
// reopened connection to be handed to, and the SYN is dropped without a reply
// until the hold runs out. A peer that pins its source address, as every dial
// in this package does, has only the source port to vary, and one that picks a
// port this node closed in the last minute waits out its whole dial for
// nothing. At a few hundred connections a minute to one service that was a
// dial in a hundred.
//
// A second is the dialler's own retransmission interval, so a SYN that meets
// a held pair is answered on its second try. It is still many times the
// round trip of any path an overlay connection runs on, which is what the
// hold exists to outlast.
const timeWaitHold = time.Second

// shortenTimeWait sets timeWaitHold on the server's netstack.
//
// Userspace mode only, which is the only mode that reaches New: in interface
// mode the connections are the kernel's and so is their TIME-WAIT.
func shortenTimeWait(srv *tsnet.Server) error {
	impl, err := netstackImpl(srv)
	if err != nil {
		return err
	}

	hold := tcpip.TCPTimeWaitTimeoutOption(timeWaitHold)
	if err := impl.SetTransportProtocolOption(tcp.ProtocolNumber, &hold); err != nil {
		return fmt.Errorf("tsnode: setting the netstack's TIME-WAIT to %s: %s", timeWaitHold, err)
	}

	return nil
}
