package undelivered

import "golang.org/x/sys/unix"

// unacknowledged is how many bytes written to a TCP socket its far side has not
// acknowledged, sent or not.
func unacknowledged(fd int) (int, error) { return unix.IoctlGetInt(fd, unix.SIOCOUTQ) }

// endedEvent is what a poll says of a Unix socket whose far side has ended its
// stream.
const endedEvent = unix.POLLRDHUP

// farOfPort is what has become of the far side of a TCP socket.
func farOfPort(fd int) Far {
	info, err := unix.GetsockoptTCPInfo(fd, unix.IPPROTO_TCP, unix.TCP_INFO)
	if err != nil {
		return There
	}
	switch info.State {
	case unix.BPF_TCP_CLOSE:
		return Broke
	case unix.BPF_TCP_CLOSE_WAIT, unix.BPF_TCP_CLOSING, unix.BPF_TCP_LAST_ACK, unix.BPF_TCP_TIME_WAIT:
		return Finished
	}
	return There
}

// isOver reports whether a TCP socket's connection is over: its far side reset
// it, or stopped answering, or both sides ended and have everything. Which of
// them it was the state does not say.
func isOver(fd int) bool {
	info, err := unix.GetsockoptTCPInfo(fd, unix.IPPROTO_TCP, unix.TCP_INFO)
	return err == nil && info.State == unix.BPF_TCP_CLOSE
}
