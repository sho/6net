package undelivered

import "golang.org/x/sys/unix"

// unacknowledged is how many bytes written to a TCP socket its far side has not
// acknowledged, sent or not.
func unacknowledged(fd int) (int, error) { return unix.IoctlGetInt(fd, unix.SIOCOUTQ) }

// isOver reports whether a TCP socket's connection is over: its far side reset
// it, or stopped answering, or both sides ended and have everything. Which of
// them it was the state does not say.
func isOver(fd int) bool {
	info, err := unix.GetsockoptTCPInfo(fd, unix.IPPROTO_TCP, unix.TCP_INFO)
	return err == nil && info.State == unix.BPF_TCP_CLOSE
}
