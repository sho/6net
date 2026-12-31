// Package undelivered asks how much of what was written to a connection its far
// side's system does not have yet, and waits until it has it.
//
// A write is done when this side's system has the bytes. Closing a connection
// the ordinary way leaves that system to deliver them; a reset drops them. So
// whoever has to reset a far side, and owes it what was said before, waits here
// first.
//
// A far side whose connection is over gets nothing more, and is not waited for.
package undelivered

import (
	"context"
	"net"
	"time"
)

// Listen is net.Listen for connections that Bytes and Wait are asked about:
// each it accepts is one TCP connection and not several, whatever its far side
// offers.
//
// A Multipath TCP connection is made of several, which come and go while it
// lasts. A system describes the first of them where it is asked about the whole,
// so a far side that is there could be taken for gone. One that offers it is
// answered as by a system that has none, and the two go on with plain TCP.
func Listen(network, address string) (net.Listener, error) {
	config := onePath()
	return config.Listen(context.Background(), network, address)
}

func onePath() (config net.ListenConfig) {
	config.SetMultipathTCP(false)
	return config
}

// look is how often, at the most, Wait looks.
const look = 100 * time.Millisecond

// Bytes answers how much this side's system still holds for conn's far side,
// and false where it cannot tell. A connection of the node's own netstack
// answers for itself (Queued). For a kernel's TCP connection it is what the far
// side's system has not acknowledged. A Unix socket has no such count, and
// needs none: what was written to it is at the far side already.
//
// A kernel goes on counting what a connection that broke had not delivered, for
// as long as the connection is open here. Nobody will have it, so that is
// answered as for a connection closed here: nothing, and false. One that
// had delivered everything before it was over has nothing left, and that is
// told.
func Bytes(conn net.Conn) (n int64, known bool) {
	switch c := conn.(type) {
	case interface{ Queued() (int64, bool) }:
		return c.Queued()
	case *net.TCPConn:
		raw, err := c.SyscallConn()
		if err != nil {
			return 0, false
		}
		var held int
		var gone bool
		var failed error
		if err := raw.Control(func(fd uintptr) {
			// In this order: the count of a connection that is over is its last.
			gone = isOver(int(fd))
			held, failed = unacknowledged(int(fd))
		}); err != nil || failed != nil || gone && held > 0 {
			return 0, false
		}
		return int64(held), true
	}
	return 0, false
}

// Wait returns once conn's far side has everything, or has taken nothing for
// quiet, or it is until, or over is closed. A zero until is no such time. It
// returns at once where what is held cannot be told, and where the connection
// is over.
//
// It answers whether the far side has everything. A connection of the node's own
// netstack holds nothing once it is over, and answers so however it ended.
func Wait(conn net.Conn, quiet time.Duration, until time.Time, over <-chan struct{}) bool {
	return wait(func() (int64, bool) { return Bytes(conn) }, quiet, until, over)
}

// WaitEnd is Wait for whoever has ended conn's stream and is to reset it: on a
// connection of the node's own netstack the end counts as something to come, for
// a far side that is reset without it reads that the stream broke. A kernel's
// connection is only waited for as Wait does.
func WaitEnd(conn net.Conn, quiet time.Duration, until time.Time, over <-chan struct{}) bool {
	return wait(func() (int64, bool) {
		n, known := Bytes(conn)
		if c, ok := conn.(interface{ EndQueued() bool }); ok && known && n <= 0 && c.EndQueued() {
			n = 1
		}
		return n, known
	}, quiet, until, over)
}

func wait(count func() (int64, bool), quiet time.Duration, until time.Time, over <-chan struct{}) bool {
	held, known := count()
	took := time.Now()
	for next := time.Millisecond; known && held > 0; next = min(2*next, look) {
		now := time.Now()
		if now.Sub(took) >= quiet || !until.IsZero() && !now.Before(until) {
			return false
		}
		select {
		case <-over:
			return false
		case <-time.After(next):
		}
		before := held
		if held, known = count(); held != before {
			took = time.Now()
		}
	}
	return known
}
