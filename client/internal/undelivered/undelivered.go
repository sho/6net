// Package undelivered asks how much of what was written to a connection its far
// side's system does not have yet, and waits until it has it.
//
// A write is done when this side's system has the bytes. Closing a connection
// the ordinary way leaves that system to deliver them; a reset drops them. So
// whoever has to reset a far side, and owes it what was said before, waits here
// first.
package undelivered

import (
	"net"
	"time"
)

// look is how often, at the most, Wait looks.
const look = 100 * time.Millisecond

// Bytes answers how much this side's system still holds for conn's far side,
// and false where it cannot tell. A connection of the node's own netstack
// answers for itself (Queued). For a kernel's TCP connection it is what the far
// side's system has not acknowledged. A Unix socket has no such count, and
// needs none: what was written to it is at the far side already.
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
		var failed error
		if err := raw.Control(func(fd uintptr) { held, failed = unacknowledged(int(fd)) }); err != nil || failed != nil {
			return 0, false
		}
		return int64(held), true
	}
	return 0, false
}

// Wait returns once conn's far side has everything, or has taken nothing for
// quiet, or it is until, or over is closed. A zero until is no such time. It
// returns at once where what is held cannot be told.
//
// It answers whether the far side has everything.
func Wait(conn net.Conn, quiet time.Duration, until time.Time, over <-chan struct{}) bool {
	held, known := Bytes(conn)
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
		if held, known = Bytes(conn); held != before {
			took = time.Now()
		}
	}
	return known
}
