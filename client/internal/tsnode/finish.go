package tsnode

import (
	"errors"
	"io"
	"net"
	"time"

	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"
)

// Finishing with a connection the node dialled.
//
// Closing a connection the ordinary way does not end it. What is queued on it
// is still the stack's to deliver, and a far end that is there and does not
// read can have the stack keep it for ever: it answers each time it is asked
// for room, and has none. gVisor has a limit for that, the one a kernel calls
// TCP_USER_TIMEOUT, and it is off unless it is set. Finish sets it.
//
// It is counted from when the far end last took something, so one that is
// slow is not cut. gVisor looks at it when it next asks the far end for room,
// which it does less and less often, and at least every two minutes: a far
// end that had stopped well before is given up that much later at the most.
// Nothing is sent when it passes. The queue is dropped and the connection is
// over, and a far end that reads again is told so by a reset, in answer to
// what its system then sends.

// finishLook is how often, at the most, Finish looks whether the far end has
// everything.
const finishLook = 100 * time.Millisecond

// Finish ends this end's side, waits until the far end's system has
// everything that was written and the end of the stream, and closes the
// connection. What the far end says meanwhile is read and thrown away,
// because a connection that is closed with something on it unread is reset,
// and its queue is lost.
//
// A far end that takes nothing for limit is given up and what is queued for
// it dropped, and Finish answers true. A limit of zero is none.
//
// A connection that has been closed, before or meanwhile, is not waited on.
// The limit holds for what is queued on it all the same.
func (c *resettable) Finish(limit time.Duration) (gaveUp bool) {
	if c.own == nil {
		_ = c.Close()
		return false
	}
	timeout := tcpip.TCPUserTimeoutOption(limit)
	_ = c.own.SetSockOpt(&timeout)
	if c.closed.Load() {
		return false
	}

	_ = c.CloseWrite()
	gone := (&tcpip.ErrTimeout{}).String()
	thrown := make([]byte, 32<<10)
	for look := time.Millisecond; !c.taken() && !c.closed.Load(); look = min(2*look, finishLook) {
		next := time.Now().Add(look)
		_ = c.SetReadDeadline(next)
		_, err := c.TCPConn.Read(thrown)
		// The stack gives the error of a connection that is over once, and
		// it may be given here.
		var why *net.OpError
		if errors.As(err, &why) && why.Err.Error() == gone {
			gaveUp = true
		}
		if errors.Is(err, io.EOF) {
			time.Sleep(time.Until(next))
		}
	}
	if _, timedOut := c.own.LastError().(*tcpip.ErrTimeout); timedOut {
		gaveUp = true
	}
	_ = c.Close()
	return gaveUp
}

// taken reports, for a connection whose own side has ended, whether nothing
// is owed to its far end any more: its system has said that it has the end of
// the stream, and so all that came before it, or the connection is over.
func (c *resettable) taken() bool {
	switch tcp.EndpointState(c.own.State()) {
	case tcp.StateEstablished, tcp.StateFinWait1, tcp.StateCloseWait, tcp.StateClosing, tcp.StateLastAck:
		return false
	}
	return true
}

// Finish finishes with the connection as resettable's does, where the
// connection under it can be, and closes it where it cannot. The connection
// is held to the node's rules until then.
func (c *held) Finish(limit time.Duration) (gaveUp bool) {
	conn, ok := c.Conn.(interface{ Finish(time.Duration) bool })
	if !ok {
		_ = c.Close()
		return false
	}
	defer c.set.forget(c)
	return conn.Finish(limit)
}
