//go:build linux || darwin

package undelivered

import "golang.org/x/sys/unix"

// hungUp is whether the far side of a Unix socket has closed it, and not only
// ended its stream. macOS says so only to who asks whether it can be written to.
func hungUp(fd int) bool {
	about := []unix.PollFd{{Fd: int32(fd), Events: unix.POLLOUT}}
	for {
		_, err := unix.Poll(about, 0)
		if err != unix.EINTR {
			return err == nil && about[0].Revents&(unix.POLLHUP|unix.POLLERR) != 0
		}
	}
}
