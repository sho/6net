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
		// The socket's error says which it was, once.
		why, err := unix.GetsockoptInt(fd, unix.SOL_SOCKET, unix.SO_ERROR)
		if err != nil || why == 0 {
			// A read or a write has been told, and what follows is its to do.
			return There
		}
		return refusedByPort(unix.Errno(why))
	case unix.BPF_TCP_CLOSE_WAIT, unix.BPF_TCP_CLOSING, unix.BPF_TCP_LAST_ACK, unix.BPF_TCP_TIME_WAIT:
		return Finished
	}
	return There
}

// refusedByPort is what the error of a TCP socket whose connection is over says
// of its far side: EPIPE where its end had come before the reset, and another
// where it had not. A write is told the same.
func refusedByPort(why unix.Errno) Far {
	if why == unix.EPIPE {
		return Finished
	}
	return Broke
}

// isOver reports whether a TCP socket's connection is over: its far side reset
// it, or stopped answering, or both sides ended and have everything. Which of
// them it was the state does not say.
func isOver(fd int) bool {
	info, err := unix.GetsockoptTCPInfo(fd, unix.IPPROTO_TCP, unix.TCP_INFO)
	return err == nil && info.State == unix.BPF_TCP_CLOSE
}
