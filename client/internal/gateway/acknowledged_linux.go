package gateway

import "golang.org/x/sys/unix"

// acknowledged reports whether a TCP socket whose sending half is closed has
// had its end of the stream acknowledged, and so all it sent before it.
func acknowledged(fd int) bool {
	info, err := unix.GetsockoptTCPInfo(fd, unix.IPPROTO_TCP, unix.TCP_INFO)
	if err != nil {
		return false
	}
	switch info.State {
	case unix.BPF_TCP_FIN_WAIT2, unix.BPF_TCP_TIME_WAIT, unix.BPF_TCP_CLOSE:
		return true
	}
	return false
}
