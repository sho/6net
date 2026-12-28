package gateway

import (
	"context"
	"errors"
	"net"
	"time"

	"github.com/sho/6net/client/internal/tsnode"
)

// A lease that is open is held to the directory it was made from.
//
// The lease API asks the directory once, when the lease is asked for. The
// connection made on that answer can stay open for days, and the directory
// goes on changing under it: a service is removed, its approval is taken
// back, the path to it ends. The gateway's node closes a connection its own
// rules stop admitting (tsnode, "standing"), and those rules come from the
// head. The directory comes from the control plane itself, in the gateway's
// config document, and it is the list that says what a lease may be made to.
// So a lease is closed when the directory would no longer make it, whether
// or not the head has said anything yet.
//
// **A lease is closed when its service has been out of the directory for
// DirectoryGrace running**: no entry with its id, or one that is not approved, or
// one that now resolves to another address, port or source. An entry that
// comes back inside that time closes nothing, which is what the node's own
// rule does with a rule that is taken away and put back (tsnode.Grace), and
// the two are the same length so that neither closes what the other keeps.
//
// **What cannot be read is no change, never a withdrawal.** A document that
// could not be had, an error, a timeout: none of them reaches Apply, and the
// directory stays the last one read. A document with no `leasable` at all, or
// a null one, is not an empty directory: it says nothing about the directory,
// and open leases are held to the last document that did. An entry that is
// there and approved and whose address or port cannot be read keeps its
// leases too. New leases are another matter and are refused as before: to
// make one the directory has to say yes, and to close one it has to say no.

// DirectoryGrace is how long a lease's service has to have been out of the
// directory, running, before the lease is closed.
const DirectoryGrace = tsnode.Grace

// LeaseLinger is how long the gateway's node stays up after the leases were
// closed at a stop, when any was open.
//
// A lease's onward connection is closed through the node: the close is a
// packet the node has to send. A node closed in the same instant sends
// nothing, and the far end then learns that its connection is gone when its
// own timers say so, which is most of a minute. This is the time that packet
// is given to leave. It is spent only when a lease was open, and it is inside
// what the stop already waits for the inbound door.
const LeaseLinger = 300 * time.Millisecond

// Keeper is a Directory that can say of a lease made earlier whether it
// would be made now, and tell when its answer may have changed.
type Keeper interface {
	// Keeps reports whether the directory still makes a lease to the node
	// service of that id the connection it made when target was its answer.
	// It answers true where it cannot say.
	Keeps(nodeServiceID string, target Target) bool

	// Changed has f called after every change of the directory. f is called
	// with nothing of the directory's locked.
	Changed(f func())
}

// carried is one lease from its caller's connection on.
type carried struct {
	id     string
	target Target
	client net.Conn

	// stop ends the onward dial, if it is still being made.
	stop context.CancelFunc

	// What follows is the Lease's, under its mu.

	// upstream is the onward connection, once there is one.
	upstream net.Conn
	// gone is when the directory was first found not to keep this lease,
	// and zero while it keeps it.
	gone time.Time
	// closed says the gateway closed this lease itself.
	closed bool
}

// carry puts a lease's connection in the gateway's hands. It answers false
// when the gateway is stopping, and the lease is then not carried at all.
func (l *Lease) carry(id string, target Target, client net.Conn, stop context.CancelFunc) (*carried, bool) {
	c := &carried{id: id, target: target, client: client, stop: stop}

	l.mu.Lock()
	if l.stopped {
		l.mu.Unlock()
		return nil, false
	}
	if l.open == nil {
		l.open = map[*carried]struct{}{}
	}
	l.open[c] = struct{}{}
	l.mu.Unlock()

	// The directory may have changed between the lease being asked for and
	// its caller connecting, which is up to the lease's whole life apart.
	l.settle()

	return c, true
}

// onward gives a carried lease its onward connection. It answers false when
// the gateway closed the lease while it was being dialled, and the
// connection is then the caller's to close.
func (l *Lease) onward(c *carried, upstream net.Conn) bool {
	l.mu.Lock()
	defer l.mu.Unlock()

	if c.closed {
		return false
	}
	c.upstream = upstream
	return true
}

// drop takes a lease that is over out of the gateway's hands.
func (l *Lease) drop(c *carried) {
	l.mu.Lock()
	defer l.mu.Unlock()
	delete(l.open, c)
}

// closedByGateway reports whether the gateway closed this lease itself.
func (l *Lease) closedByGateway(c *carried) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	return c.closed
}

// settle holds every open lease to the directory as it is now: a lease the
// directory keeps is kept, one it has not kept for the whole of Grace is
// closed, and one in between is looked at again when its time is up.
//
// It is called when the directory changes, when a lease begins, and by its
// own timer, and it is the same whichever called it.
func (l *Lease) settle() {
	keeper, ok := l.directory.(Keeper)
	if !ok || l.LeaveWithdrawnOpen {
		return
	}

	now := time.Now()
	var (
		left []*carried
		next time.Duration = -1
	)

	l.mu.Lock()
	for c := range l.open {
		if c.closed {
			continue
		}
		if keeper.Keeps(c.id, c.target) {
			c.gone = time.Time{}
			continue
		}
		if c.gone.IsZero() {
			c.gone = now
		}
		wait := c.gone.Add(l.Grace).Sub(now)
		switch {
		case wait <= 0:
			left = append(left, c)
		case next < 0 || wait < next:
			next = wait
		}
	}
	if l.again != nil {
		l.again.Stop()
		l.again = nil
	}
	if next >= 0 {
		l.again = time.AfterFunc(next, l.settle)
	}
	l.mu.Unlock()

	for _, c := range left {
		if l.sever(c) {
			// Which lease, and why: this line is the only place the reason
			// is said. Both ends of a lease the gateway closes read the end
			// of the stream and nothing more.
			l.logf("gateway: closed the lease to %s from %s in %s (node service %s): the service was withdrawn, "+
				"and has been out of this gateway's directory for %s",
				c.target.Dest, c.target.Source, c.target.Org, c.id, l.Grace)
		}
	}
}

// sever closes a lease at both ends, the far end first. It answers whether
// this call was the one that closed it.
//
// The far end first because its close goes through the node, and at a stop
// the node is the next thing to go. The caller is told with a close of the
// gateway's writing half, which it reads as the end of the stream, and then
// the connection is closed, which also ends the copy that was reading it.
func (l *Lease) sever(c *carried) bool {
	l.mu.Lock()
	if _, open := l.open[c]; !open || c.closed {
		l.mu.Unlock()
		return false
	}
	c.closed = true
	upstream := c.upstream
	l.mu.Unlock()

	c.stop()
	if upstream != nil {
		_ = upstream.Close()
	}
	if half, ok := c.client.(interface{ CloseWrite() error }); ok {
		_ = half.CloseWrite()
	}
	_ = c.client.Close()

	return true
}

// Stop closes every lease that is open, and every listener of a lease nobody
// has connected to yet, and has every lease asked for from now on refused.
// It answers how many leases were open.
//
// It is for the gateway's stop, and it does not ask LeaveWithdrawnOpen: a
// gateway that stops takes its leases with it either way, and the only
// question is whether the far end is told now or finds out in a minute.
func (l *Lease) Stop() int {
	l.mu.Lock()
	l.stopped = true
	open := make([]*carried, 0, len(l.open))
	for c := range l.open {
		open = append(open, c)
	}
	unused := make([]net.Listener, 0, len(l.unused))
	for listener := range l.unused {
		unused = append(unused, listener)
	}
	if l.again != nil {
		l.again.Stop()
		l.again = nil
	}
	l.mu.Unlock()

	for _, listener := range unused {
		_ = listener.Close()
	}

	closed := 0
	for _, c := range open {
		if l.sever(c) {
			closed++
		}
	}
	if closed > 0 {
		l.logf("gateway: %d lease(s) were open when this gateway began to stop, and were closed at both ends", closed)
	}

	return closed
}

// awaits records the listener of a lease nobody has connected to yet, so a
// stop can close it. It answers false when the gateway is stopping.
func (l *Lease) awaits(listener net.Listener) bool {
	l.mu.Lock()
	defer l.mu.Unlock()

	if l.stopped {
		return false
	}
	if l.unused == nil {
		l.unused = map[net.Listener]struct{}{}
	}
	l.unused[listener] = struct{}{}
	return true
}

// awaited forgets a lease's listener, which has accepted or expired.
func (l *Lease) awaited(listener net.Listener) {
	l.mu.Lock()
	defer l.mu.Unlock()
	delete(l.unused, listener)
}

// withdrawn reports whether a copy ended because the gateway's node closed
// the onward connection for a withdrawal.
func withdrawn(err error) bool { return errors.Is(err, tsnode.ErrWithdrawn) }
