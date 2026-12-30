package gateway

import (
	"context"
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
// one that now resolves to another address, port or source, or to none
// because this gateway holds no grant in its organization. The time is
// counted from when the service left, whether the lease's caller has
// connected by then or not: a lease is in the gateway's hands from the
// moment it is asked for, and one whose caller comes after the time is over
// is not dialled. An entry that comes back inside that time closes nothing,
// which is what the node's own rule does with a rule that is taken away and
// put back (tsnode.Grace), and the two are the same length so that neither
// closes what the other keeps.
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

// carried is one lease, from the moment it is asked for.
type carried struct {
	id     string
	target Target

	// listener is where the lease's caller connects. It is closed when the
	// caller has connected, when the lease's time is up, and when the gateway
	// closes the lease.
	listener net.Listener

	// What follows is the Lease's, under its mu.

	// client is the caller's connection, once the caller has connected, and
	// stop ends the onward dial made for it, if it is still being made.
	client net.Conn
	stop   context.CancelFunc
	// upstream is the onward connection, once there is one.
	upstream net.Conn
	// gone is when the directory was first found not to keep this lease,
	// and zero while it keeps it.
	gone time.Time
	// closed says the gateway closed this lease itself.
	closed bool
}

// awaits puts a lease that was asked for in the gateway's hands, with the
// listener its caller is to connect to. It answers false when the gateway is
// stopping, and the lease is then not held at all.
//
// The lease is held to the directory from here on, connected or not, so the
// grace of a lease whose service leaves before its caller connects is counted
// from when the service left.
func (l *Lease) awaits(id string, target Target, listener net.Listener) (*carried, bool) {
	c := &carried{id: id, target: target, listener: listener}

	l.mu.Lock()
	if l.stopped {
		l.mu.Unlock()
		return nil, false
	}
	if l.leases == nil {
		l.leases = map[*carried]struct{}{}
	}
	l.leases[c] = struct{}{}
	l.mu.Unlock()

	// A lease whose first look at the directory ends in a panic was never
	// answered, so it is not left here for every later look to meet.
	held := false
	defer func() {
		if !held {
			l.drop(c)
		}
	}()

	// The directory may have changed since it was asked about this lease.
	l.settle()
	held = true

	return c, true
}

// carry gives a lease its caller's connection. It answers false when the
// lease is not to be carried: the gateway is stopping, or the gateway closed
// the lease before its caller connected, or its service has been out of the
// directory for the whole of the grace by now. Nothing is dialled for it then.
func (l *Lease) carry(c *carried, client net.Conn, stop context.CancelFunc) bool {
	l.mu.Lock()
	if l.stopped || c.closed {
		l.mu.Unlock()
		return false
	}
	c.client, c.stop = client, stop
	l.mu.Unlock()

	// The timer looks at the moment a grace is over and not before, and a
	// caller may connect in between.
	l.settle()

	return !l.closedByGateway(c)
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
	delete(l.leases, c)
}

// closedByGateway reports whether the gateway closed this lease itself.
func (l *Lease) closedByGateway(c *carried) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	return c.closed
}

// settle holds every lease to the directory as it is now, whether its caller
// has connected or not: a lease the directory keeps is kept, one it has not
// kept for the whole of Grace is closed, and one in between is looked at
// again when its time is up.
//
// It is called when the directory changes, when a lease is asked for, when
// its caller connects, and by its own timer, and it is the same whichever
// called it.
func (l *Lease) settle() {
	keeper, ok := l.directory.(Keeper)
	if !ok || l.LeaveWithdrawnOpen {
		return
	}

	for _, c := range l.left(keeper, time.Now()) {
		closed, connected := l.sever(c, cut)
		if !closed {
			continue
		}
		// Which lease, and why: this line is the only place the reason is
		// said. The caller and the service of a lease the gateway closes each
		// read a reset, and nothing more, and a caller that comes for a lease
		// closed before it connected finds nothing listening.
		which := "the lease"
		if !connected {
			which = "a lease nobody had connected to yet,"
		}
		l.logf("gateway: closed %s to %s from %s in %s (node service %s): the service was withdrawn, "+
			"and has been out of this gateway's directory for %s",
			which, c.target.Dest, c.target.Source, c.target.Org, c.id, l.Grace)
	}
}

// left asks the directory about every lease, and answers the ones it has not
// kept for the whole of Grace. It sets the timer for the next one whose
// grace will be over.
//
// The door's lock is held while the directory is asked, and it is let go by
// whatever ends this, a panic in the directory included: a request that
// panicked here is recovered from by the server, and with the lock still
// held every lease after it would wait for ever.
func (l *Lease) left(keeper Keeper, now time.Time) []*carried {
	var (
		left []*carried
		next time.Duration = -1
	)

	l.mu.Lock()
	defer l.mu.Unlock()

	for c := range l.leases {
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
	return left
}

// sever closes a lease: its listener, and both ends of its connection if its
// caller has connected, the far end first. It answers whether this call was
// the one that closed it, and whether its caller had connected.
//
// The far end first because its close goes through the node, and at a stop
// the node is the next thing to go. The caller is closed with a reset, so that
// an answer that was cut does not read as a whole one, unless its answer had
// ended already (release). Closing it also ends the copy that was reading it.
//
// How the service's end is closed is towards's to say: cut for a lease whose
// service was withdrawn, and net.Conn's Close at a stop. A connection that is
// closed the ordinary way delivers what is queued for a service that reads it,
// and keeps it no longer than Silence for one that does not. The lease does not
// hold its slot for that. It does hold it for a caller that is still to have
// the rest of an answer that ended (release).
func (l *Lease) sever(c *carried, towards func(net.Conn) error) (closed, connected bool) {
	l.mu.Lock()
	if _, held := l.leases[c]; !held || c.closed {
		l.mu.Unlock()
		return false, false
	}
	c.closed = true
	client, stop, upstream := c.client, c.stop, c.upstream
	l.mu.Unlock()

	_ = c.listener.Close()
	if client == nil {
		return true, false
	}

	stop()
	if upstream != nil {
		_ = towards(upstream)
	}
	l.release(client)

	return true, true
}

// cut closes the onward connection of a lease whose service was withdrawn, as
// the gateway's node closes one that its rules stop admitting: with a reset,
// and nothing that was queued is kept, unless the service had been told that
// its caller's side had ended. Its request is whole then, and it is given all
// of it and the end of the stream. A connection of the node's says which it is
// itself (tsnode, Cut).
func cut(upstream net.Conn) error {
	if c, ok := upstream.(interface{ Cut() error }); ok {
		return c.Cut()
	}
	reset(upstream)
	return nil
}

// release closes a lease towards its caller. A caller whose answer had not
// ended is reset at once. One whose answer had is closed once it has all of
// it, and has Silence for that: it is what every end of a lease has to take
// something in before it counts as one that is not reading, and what a caller
// has to end its side in where its service hung up first (pipe.go). The lease
// holds its slot until then.
func (l *Lease) release(client net.Conn) {
	end, ok := client.(*callersEnd)
	if !ok {
		reset(client)
		return
	}
	l.mu.Lock()
	l.releasing++
	l.mu.Unlock()
	end.Release(l.Silence, func() {
		l.mu.Lock()
		l.releasing--
		l.mu.Unlock()
	})
}

// Released waits until every caller the gateway is releasing has been, and
// for limit at most. It is for the gateway's stop, after Stop: a caller still
// being released when the process ends can lose what is left of its answer.
func (l *Lease) Released(limit time.Duration) {
	for until := time.Now().Add(limit); time.Now().Before(until); time.Sleep(5 * time.Millisecond) {
		l.mu.Lock()
		left := l.releasing
		l.mu.Unlock()
		if left == 0 {
			return
		}
	}
}

// abandon closes a lease that is going nowhere (pipe.go), at both ends, and
// says which lease and why.
//
// Each end is closed with a reset where its connection can send one, and not
// as the end of the stream: what was on its way to it has been cut short, and
// an answer or a request cut short must not read as a whole one. A caller
// whose answer had ended is closed the ordinary way (release). The copy
// says nothing to either end from when the lease is given up (piped.over), so
// the reset is what the give-up tells each. Nothing that was queued for either
// end is kept.
//
// A lease closed because its service was withdrawn is closed at both ends in
// much the same way (sever); the two are told apart by the gateway's log.
func (l *Lease) abandon(c *carried, why stall) {
	l.mu.Lock()
	if _, held := l.leases[c]; !held || c.closed {
		// Being closed already, for another reason, by what said so.
		l.mu.Unlock()
		return
	}
	c.closed = true
	client, upstream := c.client, c.upstream
	l.mu.Unlock()

	l.release(client)
	if upstream != nil {
		reset(upstream)
	}

	var said string
	switch why {
	case serviceSilent:
		said = "its caller had ended its side, and the service said nothing"
	case serviceTookNothing:
		said = "the service took nothing of what its caller sent"
	case callerTookNothing:
		said = "its caller took nothing of what the service sent"
	case callerWentOn:
		said = "the service had ended its answer and took no more, and its caller did not end its side"
	}
	l.logf("gateway: closed the lease to %s from %s in %s (node service %s): %s for %s",
		c.target.Dest, c.target.Source, c.target.Org, c.id, said, l.Silence)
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
	held := make([]*carried, 0, len(l.leases))
	for c := range l.leases {
		held = append(held, c)
	}
	l.mu.Unlock()

	open := 0
	for _, c := range held {
		if closed, connected := l.sever(c, net.Conn.Close); closed && connected {
			open++
		}
	}
	if open > 0 {
		l.logf("gateway: %d lease(s) were open when this gateway began to stop, and were closed at both ends", open)
	}

	return open
}
