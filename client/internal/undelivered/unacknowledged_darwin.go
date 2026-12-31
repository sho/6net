package undelivered

import "golang.org/x/sys/unix"

// unacknowledged is how many bytes written to a TCP socket its far side has not
// acknowledged, sent or not.
func unacknowledged(fd int) (int, error) {
	return unix.GetsockoptInt(fd, unix.SOL_SOCKET, unix.SO_NWRITE)
}

// The states of a TCP connection (netinet/tcp_fsm.h) that is over, and those of
// one whose far side has ended its stream.
const (
	tcpsClosed    = 0
	tcpsCloseWait = 5
	tcpsClosing   = 7
	tcpsLastAck   = 8
	tcpsTimeWait  = 10
)

// endedEvent is what a poll says of a Unix socket whose far side has ended its
// stream, where nothing else is asked.
const endedEvent = unix.POLLHUP

// farOfPort is what has become of the far side of a TCP socket.
func farOfPort(fd int) Far {
	info, err := unix.GetsockoptTCPConnectionInfo(fd, unix.IPPROTO_TCP, unix.TCP_CONNECTION_INFO)
	if err != nil {
		return There
	}
	switch info.State {
	case tcpsClosed:
		return Closed
	case tcpsCloseWait, tcpsClosing, tcpsLastAck, tcpsTimeWait:
		return Finished
	}
	return There
}

// refusedByPort is what the error of a TCP socket whose connection is over says
// of its far side. A far side that broke, and one that had finished and was reset
// later, leave the same error on the socket, and a write is told EPIPE of either.
func refusedByPort(unix.Errno) Far { return Closed }

// isOver reports whether a TCP socket's connection is over: its far side reset
// it, or stopped answering, or both sides ended and have everything. Which of
// them it was the state does not say.
func isOver(fd int) bool {
	info, err := unix.GetsockoptTCPConnectionInfo(fd, unix.IPPROTO_TCP, unix.TCP_CONNECTION_INFO)
	return err == nil && info.State == tcpsClosed
}
