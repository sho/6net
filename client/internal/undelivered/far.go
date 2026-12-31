package undelivered

import (
	"errors"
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
	// Closed: the connection is over, and whether the far side had finished
	// before that cannot be told. So it is with a Unix socket, where a program
	// that was killed looks the same as one that hung up, and with a TCP
	// connection on macOS, which says the same of one that broke as of one that
	// finished and was reset later. Whoever saw that it was Finished remembers it.
	Closed
	// Broke: the connection is over, and the far side had not finished. A TCP
	// connection whose two sides both finished can say it too. So whoever asks
	// once this end's stream has ended has looked before that as well, and
	// remembers a far side that was Finished then.
	//
	// Linux says it once, to whoever meets it first: a look, a read or a write.
	// After that a look answers There, a read says the end of the stream, and a
	// write says what it says of a side that had finished. Whoever is told
	// remembers it.
	Broke
)

// Look is what has become of conn's far side by now. It only looks, and waits
// for nothing. A connection of the node's own netstack answers for itself (Far).
// There is also what any other connection answers, and what is left to say of one
// that is over once a write or a read has been told how.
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

// Refused is what had become of conn's far side where the system refused a write
// with err, which is the first that a write on conn was told. A connection that
// answers for itself does so here too. There is the answer where err does not
// say, as for one that was closed here.
func Refused(conn net.Conn, err error) Far {
	switch c := conn.(type) {
	case interface{ Refused(err error) Far }:
		return c.Refused(err)
	case interface{ Far() Far }:
		return c.Far()
	}
	var why syscall.Errno
	if !errors.As(err, &why) {
		return There
	}
	switch conn.(type) {
	case *net.TCPConn:
		return refusedByPort(why)
	case *net.UnixConn:
		return Closed
	}
	return There
}
