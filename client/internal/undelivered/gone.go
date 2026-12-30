package undelivered

import (
	"net"
	"syscall"
)

// Gone reports whether conn's far side is known to be gone, as against having
// ended its stream and waiting to be answered. The two read the same.
//
// On a Unix socket the system tells them apart at once. On a kernel's TCP
// connection it finds out by asking, so whoever wants to know turns keep-alive
// on: a far side that is there answers, and one whose system no longer knows
// the connection has it reset. A system goes on answering for a program that has
// closed its connection for a while, a minute on Linux and on macOS as they
// come. False is also what any other connection answers.
func Gone(conn net.Conn) (gone bool) {
	var asks func(fd int) bool
	switch conn.(type) {
	case *net.TCPConn:
		asks = isOver
	case *net.UnixConn:
		asks = hungUp
	default:
		return false
	}
	raw, err := conn.(syscall.Conn).SyscallConn()
	if err != nil {
		return false
	}
	_ = raw.Control(func(fd uintptr) { gone = asks(int(fd)) })
	return gone
}
