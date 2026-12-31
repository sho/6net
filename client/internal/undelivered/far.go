package undelivered

import (
	"net"
	"syscall"
)

// Far is what a system knows of a connection's far side without reading.
type Far int

const (
	// There: it is there, as far as can be told, and may say more. An end that
	// has not arrived is not known: a far side can have closed the connection
	// with more still unsent than this end's system has room for.
	There Far = iota
	// Finished: it has ended its stream, and all of that has arrived. What
	// becomes of the connection afterwards does not change it.
	Finished
	// Closed: it has closed a Unix socket. Whether its program had finished or
	// was killed cannot be told.
	Closed
	// Broke: the connection is over. On a kernel's TCP connection that is also
	// what is left of one whose two sides both finished, or whose far side
	// finished first and was reset later: whoever has to tell those apart
	// remembers that it was Finished, or that this end had finished.
	Broke
)

// Look is what has become of conn's far side by now. It only looks, and waits
// for nothing. A connection of the node's own netstack answers for itself (Far).
// There is also what any other connection answers.
func Look(conn net.Conn) Far {
	var look func(fd int) Far
	switch c := conn.(type) {
	case interface{ Far() Far }:
		return c.Far()
	case *net.TCPConn:
		look = farOfPort
	case *net.UnixConn:
		look = farOfSocket
	default:
		return There
	}
	raw, err := conn.(syscall.Conn).SyscallConn()
	if err != nil {
		return There
	}
	far := There
	_ = raw.Control(func(fd uintptr) { far = look(int(fd)) })
	return far
}
