package undelivered

import "golang.org/x/sys/unix"

// unacknowledged is how many bytes written to a TCP socket its far side has not
// acknowledged, sent or not.
func unacknowledged(fd int) (int, error) {
	return unix.GetsockoptInt(fd, unix.SOL_SOCKET, unix.SO_NWRITE)
}
