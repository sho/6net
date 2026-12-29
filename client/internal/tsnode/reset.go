package tsnode

import (
	"fmt"
	"net"
	"reflect"

	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/header"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"
	"tailscale.com/wgengine/netstack"

	"github.com/sho/6net/client/internal/version"
)

// Closing a connection the node dialled with a reset.
//
// A connection that is closed the ordinary way delivers what is queued on it
// and then the end of the stream. One that is reset keeps nothing, and its
// far end reads an error. The kernel's connections offer the choice
// (SetLinger). A gonet.TCPConn does not, and neither does anything
// netstack.Impl exports: gVisor itself has it, as Abort on the connection's
// endpoint, and the endpoint is found through the gVisor stack that
// netstack.Impl keeps in a field it does not export.
//
// gvisorStack reads that field, and nothing else does. It is to be replaced
// by an exported way to reset a connection in genscale, our fork of the
// library, when the pin next moves; until then a node asks for the field as
// it starts (AssertNetstack) and does not run without it.

// stackField is the field of netstack.Impl that holds its gVisor stack. It is
// a variable for the test of a library that has no such field, and nothing
// else sets it.
var stackField = "ipstack"

// gvisorStack is the gVisor stack under impl.
func gvisorStack(impl *netstack.Impl) (*stack.Stack, error) {
	at, err := stackFieldIn(reflect.TypeOf(impl).Elem())
	if err != nil {
		return nil, err
	}
	s := (*stack.Stack)(reflect.ValueOf(impl).Elem().FieldByIndex(at).UnsafePointer())
	if s == nil {
		return nil, fmt.Errorf("tsnode: the %s field of this node's netstack is nil: it was not made by netstack.Create", stackField)
	}
	return s, nil
}

// stackFieldIn is where in the type t, which is netstack.Impl's, the field
// is. It is an error for the field to be missing or to hold another type.
func stackFieldIn(t reflect.Type) ([]int, error) {
	want := reflect.TypeFor[*stack.Stack]()
	field, ok := t.FieldByName(stackField)
	is := "is missing"
	if ok {
		is = "is a " + field.Type.String()
	}
	if !ok || field.Type != want {
		return nil, fmt.Errorf(
			"tsnode: the field %s of %s %s, want a %s: a connection this node dialled could not be reset. "+
				"The pinned library has moved from what this was written for (genscale %s is pinned); do not ship this binary",
			stackField, t, is, want, version.Genscale,
		)
	}
	return field.Index, nil
}

// resettable is a connection the node's netstack dialled, which can also be
// closed with a reset.
type resettable struct {
	*gonet.TCPConn
	stack *stack.Stack
}

// Reset closes the connection with a reset: nothing queued on it is kept or
// delivered, and its far end reads an error and not the end of the stream.
// One that is over already is only closed.
func (c resettable) Reset() error {
	if ep := c.endpoint(c.stack.FindTransportEndpoint); ep != nil {
		ep.Abort()
	}
	return c.TCPConn.Close()
}

// find is stack.Stack's FindTransportEndpoint.
type find func(tcpip.NetworkProtocolNumber, tcpip.TransportProtocolNumber, stack.TransportEndpointID, tcpip.NICID) stack.TransportEndpoint

// endpoint is the connection's own endpoint, or nil where the connection is
// over.
//
// It is looked up by the connection's addresses and ports, and what is found
// under those is not always this connection: once it is over they can be
// another's, and a lookup that has no exact match answers a listener on the
// same port. So the connection is asked again after the lookup whether it is
// open. An open connection is in the stack under its own addresses, alone:
// if it is open after the lookup it was open during it, and what was found is
// its own.
func (c resettable) endpoint(find find) stack.TransportEndpoint {
	local, localOK := c.LocalAddr().(*net.TCPAddr)
	remote, open := c.remote()
	if !localOK || !open {
		return nil
	}

	proto := header.IPv6ProtocolNumber
	if len(remote.IP) == net.IPv4len {
		proto = header.IPv4ProtocolNumber
	}
	// No NIC, because a connection the node dials is bound to an address and
	// not to a NIC, and that is what it is registered under.
	found := find(proto, tcp.ProtocolNumber, stack.TransportEndpointID{
		LocalAddress:  tcpip.AddrFromSlice(local.IP),
		LocalPort:     uint16(local.Port),
		RemoteAddress: tcpip.AddrFromSlice(remote.IP),
		RemotePort:    uint16(remote.Port),
	}, 0)

	if _, open := c.remote(); !open {
		return nil
	}
	return found
}

// remote is the connection's far address, and whether the connection is
// open: a gonet.TCPConn has a far address for as long as it is.
func (c resettable) remote() (*net.TCPAddr, bool) {
	remote, ok := c.RemoteAddr().(*net.TCPAddr)
	return remote, ok
}

// Reset closes the connection as resettable's does, where the connection
// under it can be reset, and closes it the ordinary way where it cannot.
func (c *held) Reset() error {
	c.set.forget(c)
	switch conn := c.Conn.(type) {
	case interface{ Reset() error }:
		return conn.Reset()
	case interface{ SetLinger(sec int) error }:
		_ = conn.SetLinger(0)
	}
	return c.Conn.Close()
}
