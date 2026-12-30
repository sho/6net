package undelivered

import (
	"net"
	"syscall"
	"time"
)

// Gone reports whether conn's far side is known to be gone, as against having
// ended its stream and waiting to be answered. The two read the same.
//
// On a Unix socket the system tells them apart at once. On a kernel's TCP
// connection it finds out by asking, so whoever wants to know turns keep-alive
// on: a far side that is there answers, and one whose system no longer knows
// the connection has it reset. A system goes on answering for a program that has
// closed its connection for a while, a minute on Linux and on macOS as they
// come. A connection of the node's own netstack answers for itself (Gone). False
// is also what any other connection answers.
func Gone(conn net.Conn) (gone bool) {
	var asks func(fd int) bool
	switch c := conn.(type) {
	case interface{ Gone() bool }:
		return c.Gone()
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

// Often is how often a far side that has ended its stream is asked whether it is
// there (Ask), and how often the answer is looked at (UntilGone).
const Often = 2 * time.Second

// Ask has the system ask conn's far side whether it is there, where that is what
// it takes to find out. It is for a far side on this machine: one that is a
// network away is asked less often, and is given longer to answer.
func Ask(conn net.Conn) {
	if c, ok := conn.(interface {
		SetKeepAliveConfig(net.KeepAliveConfig) error
	}); ok {
		_ = c.SetKeepAliveConfig(net.KeepAliveConfig{Enable: true, Idle: Often, Interval: Often, Count: 3})
	}
}

// UntilGone waits until conn's far side is found to be gone, and answers true,
// or until over is closed. It only looks: whoever calls it has the far side
// asked.
func UntilGone(conn net.Conn, over <-chan struct{}) bool {
	tick := time.NewTicker(Often)
	defer tick.Stop()
	for {
		select {
		case <-over:
			return false
		case <-tick.C:
		}
		if Gone(conn) {
			return true
		}
	}
}
