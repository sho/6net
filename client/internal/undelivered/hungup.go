//go:build linux || darwin

package undelivered

import "golang.org/x/sys/unix"

// hungUp is whether the far side of a Unix socket has closed it, and not only
// ended its stream. macOS says so only to who asks whether it can be written to.
func hungUp(fd int) bool {
	return polled(fd, unix.POLLOUT)&(unix.POLLHUP|unix.POLLERR) != 0
}

// farOfSocket is what has become of the far side of a Unix socket.
func farOfSocket(fd int) Far {
	switch {
	case hungUp(fd):
		return Closed
	case polled(fd, endedEvent)&endedEvent != 0:
		return Finished
	}
	return There
}

// polled is what the system says of fd now, asked about events.
func polled(fd int, events int16) int16 {
	about := []unix.PollFd{{Fd: int32(fd), Events: events}}
	for {
		_, err := unix.Poll(about, 0)
		switch err {
		case nil:
			return about[0].Revents
		case unix.EINTR:
		default:
			return 0
		}
	}
}
