package tsnode

import (
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"reflect"
	"sync/atomic"
	"syscall"

	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/header"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"
	"tailscale.com/wgengine/netstack"

	"github.com/sho/6net/client/internal/undelivered"
	"github.com/sho/6net/client/internal/version"
)

// Closing a connection the node dialled or accepted with a reset.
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
			"tsnode: the field %s of %s %s, want a %s: a connection of this node's could not be reset. "+
				"The pinned library has moved from what this was written for (genscale %s is pinned); do not ship this binary",
			stackField, t, is, want, version.Genscale,
		)
	}
	return field.Index, nil
}

// resettable is a connection the node's netstack dialled or accepted, which can
// also be closed with a reset, and whose reads say the end of the stream only
// where the far end ended its side.
//
// It answers with the addresses it had when it was made, open or over. gVisor
// has a far address only for a connection that is open, and answers nil for
// one that is not.
type resettable struct {
	*gonet.TCPConn
	stack *stack.Stack
	// local and far are the connection's addresses, and neither is nil.
	local, far net.Addr
	// own is the connection's endpoint, or nil where the connection was over
	// before it could be found.
	own *tcp.Endpoint
	// closed says this end closed it.
	closed atomic.Bool
}

// newResettable is conn, which s has just dialled or accepted, between local
// and far.
func newResettable(conn *gonet.TCPConn, s *stack.Stack, local, far net.Addr) *resettable {
	c := &resettable{TCPConn: conn, stack: s, local: local, far: far}
	c.own, _ = c.endpoint(s.FindTransportEndpoint).(*tcp.Endpoint)
	return c
}

// newDialled is conn, which s has just dialled from src to dst. One that is over
// already has no far address of its own to ask for: dst is what was asked for.
func newDialled(conn *gonet.TCPConn, s *stack.Stack, src netip.Addr, dst netip.AddrPort) *resettable {
	local := conn.LocalAddr()
	if local == nil {
		local = net.TCPAddrFromAddrPort(netip.AddrPortFrom(src, 0))
	}
	return newResettable(conn, s, local, net.TCPAddrFromAddrPort(dst))
}

// LocalAddr is this end's address, open or over.
func (c *resettable) LocalAddr() net.Addr { return c.local }

// RemoteAddr is the far end's address, open or over.
func (c *resettable) RemoteAddr() net.Addr { return c.far }

// Read is the connection's read, except in what it says when there is no
// more to read.
//
// gVisor gives the error of a connection that broke to the first call that
// meets it, a read or a write. Every read after that says the end of the
// stream, which is also what a read says where the far end ended its side.
// Here the two are told apart by the endpoint's own record, so what a read
// says does not depend on which call came first. A deadline that passed is
// left as it is.
func (c *resettable) Read(b []byte) (int, error) {
	n, err := c.TCPConn.Read(b)
	var timeout net.Error
	if err == nil || errors.As(err, &timeout) && timeout.Timeout() {
		return n, err
	}
	switch {
	case c.closed.Load():
		err = c.readError(net.ErrClosed)
	case c.ended():
		err = io.EOF
	case errors.Is(err, io.EOF):
		err = c.readError(syscall.ECONNRESET)
	}
	return n, err
}

// Write is the connection's write, except that one on a connection this end
// has closed says so. gVisor's own error for that is not net.ErrClosed.
func (c *resettable) Write(b []byte) (int, error) {
	n, err := c.TCPConn.Write(b)
	if err != nil && c.closed.Load() {
		err = &net.OpError{Op: "write", Net: "tcp", Source: c.LocalAddr(), Addr: c.RemoteAddr(), Err: net.ErrClosed}
	}
	return n, err
}

// Queued answers how much of what was written the far end's system does not
// have yet (package undelivered). A connection that is over holds nothing.
func (c *resettable) Queued() (int64, bool) {
	if c.own == nil || c.closed.Load() {
		return 0, true
	}
	return c.queued()(), true
}

// EndQueued reports whether this end has ended its side and the far end's system
// has not said yet that it has the end of the stream.
func (c *resettable) EndQueued() bool {
	if c.own == nil || c.closed.Load() {
		return false
	}
	switch tcp.EndpointState(c.own.State()) {
	case tcp.StateFinWait1, tcp.StateClosing, tcp.StateLastAck:
		return true
	}
	return false
}

// Gone reports whether the connection is over other than by this end's closing
// it: its far end reset it or stopped answering, or both ends finished and have
// everything (package undelivered). A connection whose far end has only ended
// its side is not over.
func (c *resettable) Gone() bool {
	if c.own == nil {
		return true
	}
	switch tcp.EndpointState(c.own.State()) {
	case tcp.StateError, tcp.StateClose:
		return true
	}
	return false
}

// Far is what has become of the far end by now (package undelivered). An
// endpoint that broke says whether the far end's own end of the stream had come
// before that (ended), so one that had finished is said to have.
func (c *resettable) Far() undelivered.Far {
	if c.own == nil {
		return undelivered.Broke
	}
	switch tcp.EndpointState(c.own.State()) {
	case tcp.StateCloseWait, tcp.StateClosing, tcp.StateLastAck, tcp.StateTimeWait, tcp.StateClose:
		return undelivered.Finished
	case tcp.StateError:
		if c.own.RcvClosed {
			return undelivered.Finished
		}
		return undelivered.Broke
	}
	return undelivered.There
}

// ended reports, for a connection that has no more to read, whether its far
// end ended its side.
//
// An endpoint leaves the states of an open connection for StateError when it
// breaks, by a reset or because its far end stopped answering, and RcvClosed
// says whether the far end's own end of the stream had come by then. It is
// read only in that state, which nothing leaves and in which nothing sets it.
// In every other state there is an end to read only because the far end's
// has come. A connection that was over before its endpoint was found was
// broken: an endpoint whose far end has only ended its side is still there to
// be found.
func (c *resettable) ended() bool {
	if c.own == nil {
		return false
	}
	return tcp.EndpointState(c.own.State()) != tcp.StateError || c.own.RcvClosed
}

func (c *resettable) readError(why error) error {
	return &net.OpError{Op: "read", Net: "tcp", Source: c.LocalAddr(), Addr: c.RemoteAddr(), Err: why}
}

// SetKeepAliveConfig is net.TCPConn's, for a connection of the node's
// netstack: a figure that is not positive is left as it is. gVisor asks only
// while nothing is waiting to be acknowledged, as a kernel does. One that is
// over has nobody to ask.
func (c *resettable) SetKeepAliveConfig(config net.KeepAliveConfig) error {
	if c.own == nil || c.closed.Load() {
		return &net.OpError{Op: "set", Net: "tcp", Source: c.LocalAddr(), Addr: c.RemoteAddr(), Err: net.ErrClosed}
	}
	if config.Idle > 0 {
		idle := tcpip.KeepaliveIdleOption(config.Idle)
		_ = c.own.SetSockOpt(&idle)
	}
	if config.Interval > 0 {
		interval := tcpip.KeepaliveIntervalOption(config.Interval)
		_ = c.own.SetSockOpt(&interval)
	}
	if config.Count > 0 {
		_ = c.own.SetSockOptInt(tcpip.KeepaliveCountOption, config.Count)
	}
	c.own.SocketOptions().SetKeepAlive(config.Enable)
	return nil
}

// Close closes the connection the ordinary way.
func (c *resettable) Close() error {
	c.closed.Store(true)
	return c.TCPConn.Close()
}

// Reset closes the connection with a reset: nothing queued on it is kept or
// delivered, and its far end reads an error and not the end of the stream.
// One that is over already is only closed.
func (c *resettable) Reset() error {
	c.closed.Store(true)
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
func (c *resettable) endpoint(find find) stack.TransportEndpoint {
	local, localOK := c.LocalAddr().(*net.TCPAddr)
	remote, open := c.remote()
	if !localOK || !open {
		return nil
	}

	proto := header.IPv6ProtocolNumber
	if len(remote.IP) == net.IPv4len {
		proto = header.IPv4ProtocolNumber
	}
	// No NIC, because a connection the node dials or accepts is bound to an
	// address and not to a NIC, and that is what it is registered under.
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
// open: the gonet.TCPConn under it has a far address for as long as it is.
func (c *resettable) remote() (*net.TCPAddr, bool) {
	remote, ok := c.TCPConn.RemoteAddr().(*net.TCPAddr)
	return remote, ok
}

// resettables is a listener of the node's netstack whose connections are
// resettable. One that is over before it is accepted is not handed on: it has
// no far address, so nobody can say whose it was, and nothing can come of it.
type resettables struct {
	net.Listener
	stack *stack.Stack
}

func (l resettables) Accept() (net.Conn, error) {
	for {
		conn, err := l.Listener.Accept()
		if err != nil {
			return nil, err
		}
		local, far := conn.LocalAddr(), conn.RemoteAddr()
		if local == nil || far == nil {
			_ = conn.Close()
			continue
		}
		if tcp, ok := conn.(*gonet.TCPConn); ok {
			return newResettable(tcp, l.stack, local, far), nil
		}
		return conn, nil
	}
}

// AddrPort is what a connection says one of its addresses is, as an address
// and port. A connection may have none to say, and that is an error as an
// address that does not parse is.
func AddrPort(addr net.Addr) (netip.AddrPort, error) {
	if addr == nil {
		return netip.AddrPort{}, errors.New("the connection has no address")
	}
	return netip.ParseAddrPort(addr.String())
}

// Queued is what the connection under it answers.
func (c *held) Queued() (int64, bool) { return undelivered.Bytes(c.Conn) }

// EndQueued is what the connection under it answers, and false for a kernel's.
func (c *held) EndQueued() bool {
	conn, ok := c.Conn.(interface{ EndQueued() bool })
	return ok && conn.EndQueued()
}

// Gone is what the connection under it answers.
func (c *held) Gone() bool { return undelivered.Gone(c.Conn) }

// Far is what the connection under it answers.
func (c *held) Far() undelivered.Far { return undelivered.Look(c.Conn) }

// Refused is what the connection under it answers of a write that was refused.
func (c *held) Refused(err error) undelivered.Far { return undelivered.Refused(c.Conn, err) }

// SetKeepAliveConfig is what the connection under it does with it, a kernel's
// or the netstack's.
func (c *held) SetKeepAliveConfig(config net.KeepAliveConfig) error {
	if conn, ok := c.Conn.(interface {
		SetKeepAliveConfig(net.KeepAliveConfig) error
	}); ok {
		return conn.SetKeepAliveConfig(config)
	}
	return errors.ErrUnsupported
}

// Reset closes the connection as resettable's does, where the connection
// under it can be reset, and closes it the ordinary way where it cannot.
func (c *held) Reset() error {
	c.set.forget(c)
	return c.reset()
}

// Cut closes the connection because it is to carry no more: with a reset, as
// Reset does, unless its holder had ended this end's side. What the far end
// was sent is whole then, and the connection is closed the ordinary way, which
// delivers what is queued and the end of the stream.
func (c *held) Cut() error {
	c.set.forget(c)
	c.ending.Lock()
	defer c.ending.Unlock()
	if c.ended {
		return c.Conn.Close()
	}
	return c.reset()
}

func (c *held) reset() error {
	switch conn := c.Conn.(type) {
	case interface{ Reset() error }:
		return conn.Reset()
	case interface{ SetLinger(sec int) error }:
		_ = conn.SetLinger(0)
	}
	return c.Conn.Close()
}
