package tsnode

import (
	"errors"
	"fmt"
	"io"
	"reflect"
	"time"

	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"

	"github.com/sho/6net/client/internal/version"
)

// Finishing with a connection the node dialled.
//
// Closing a connection the ordinary way does not end it. What is queued on it
// is still the stack's to deliver, and a far end that is there and does not
// read can have the stack keep it for ever: it answers each time it is asked
// for room, and has none. gVisor has a limit for that, the one a kernel calls
// TCP_USER_TIMEOUT, and it is off unless it is set. Finish sets it on a
// connection that is closed, and counts for itself on one that is not.
//
// It is counted from when the far end last took something, so one that is
// slow is not cut. gVisor's own limit is not counted so: it goes on counting
// while a link loses some of what is sent, though the far end takes the rest,
// and it is looked at only when gVisor next asks the far end for room, on a
// schedule the node does not set. So Finish keeps its own count for as long as
// it waits, and the limit holds whatever arrives meanwhile. A connection that
// is closed is not waited on and has gVisor's limit alone. That can be up to
// two minutes late, and over a link that loses packets it can pass though the
// far end is still taking. A far end that still sends on it is answered with a
// reset.
//
// Either way the queue is dropped and the connection is over, and a far end
// that reads again reads what had reached it and then an error.
//
// How much is queued is a field of gVisor's endpoint that it does not export,
// and it has no call that answers it. queueCount says where the field is, and
// a node asks for it as it starts (AssertNetstack) and does not run without
// it.

// finishLook is how often, at the most, Finish looks whether the far end has
// everything.
const finishLook = 100 * time.Millisecond

// queueCount is the name of the field, by way of the one that it is in. It is
// a variable for the test of a library that has no such field, and nothing
// else sets it.
var queueCount = [2]string{"sndQueueInfo", "SndBufUsed"}

// queueCountIn is where in the type t, which is that of gVisor's endpoint,
// the field is. It is an error for it to be missing or to be no int.
func queueCountIn(t reflect.Type) ([]int, error) {
	is := "is missing"
	if queue, ok := t.FieldByName(queueCount[0]); ok && queue.Type.Kind() == reflect.Struct {
		if count, ok := queue.Type.FieldByName(queueCount[1]); ok {
			if count.Type.Kind() == reflect.Int {
				return append(queue.Index, count.Index...), nil
			}
			is = "is a " + count.Type.String()
		}
	}
	return nil, fmt.Errorf(
		"tsnode: the field %s.%s of %s %s, want an int: how much is queued for a far end could not be read. "+
			"The pinned library has moved from what this was written for (genscale %s is pinned); do not ship this binary",
		queueCount[0], queueCount[1], t, is, version.Genscale,
	)
}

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

	_ = c.CloseWrite()
	queued := c.queued()
	owed, took := queued(), time.Now()
	thrown := make([]byte, 32<<10)
	for look := time.Millisecond; !c.taken() && !c.closed.Load(); look = min(2*look, finishLook) {
		if now := queued(); now != owed {
			owed, took = now, time.Now()
		} else if limit > 0 && time.Since(took) > limit {
			_ = c.Reset()
			return true
		}

		next := time.Now().Add(look)
		_ = c.SetReadDeadline(next)
		_, err := c.TCPConn.Read(thrown)
		if errors.Is(err, io.EOF) {
			time.Sleep(time.Until(next))
		}
	}
	if c.closed.Load() {
		// Nothing waits for its far end from here on.
		timeout := tcpip.TCPUserTimeoutOption(limit)
		_ = c.own.SetSockOpt(&timeout)
		return false
	}
	// The stack gives a far end up by itself where it has asked it often
	// enough.
	_, gaveUp = c.own.LastError().(*tcpip.ErrTimeout)
	_ = c.Close()
	return gaveUp
}

// queued answers how many bytes the stack holds for the far end. Where that
// cannot be read it answers the same each time, which is what it answers of a
// far end that takes nothing.
func (c *resettable) queued() func() int64 {
	at, err := queueCountIn(reflect.TypeFor[tcp.Endpoint]())
	if err != nil {
		return func() int64 { return 0 }
	}
	count := reflect.ValueOf(c.own).Elem().FieldByIndex(at)
	return func() int64 {
		c.own.LockUser()
		defer c.own.UnlockUser()
		return count.Int()
	}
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
	c.ending.Lock()
	c.ended = true
	c.ending.Unlock()
	return conn.Finish(limit)
}
