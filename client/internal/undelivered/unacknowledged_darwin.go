package undelivered

import "golang.org/x/sys/unix"

// unacknowledged is how many bytes written to a TCP socket its far side has not
// acknowledged, sent or not.
func unacknowledged(fd int) (int, error) {
	return unix.GetsockoptInt(fd, unix.SOL_SOCKET, unix.SO_NWRITE)
}

// tcpsClosed is the state of a TCP connection that is over
// (netinet/tcp_fsm.h).
const tcpsClosed = 0

// isOver reports whether a TCP socket's connection is over: its far side reset
// it, or stopped answering, or both sides ended and have everything. Which of
// them it was the state does not say.
func isOver(fd int) bool {
	info, err := unix.GetsockoptTCPConnectionInfo(fd, unix.IPPROTO_TCP, unix.TCP_CONNECTION_INFO)
	return err == nil && info.State == tcpsClosed
}
