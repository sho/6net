package gateway

import "golang.org/x/sys/unix"

// The states of a TCP connection in which nothing it sent is still to be
// acknowledged, its end of the stream included (netinet/tcp_fsm.h).
const (
	tcpsClosed   = 0
	tcpsFinWait2 = 9
	tcpsTimeWait = 10
)

// acknowledged reports whether a TCP socket whose sending half is closed has
// had its end of the stream acknowledged, and so all it sent before it.
func acknowledged(fd int) bool {
	info, err := unix.GetsockoptTCPConnectionInfo(fd, unix.IPPROTO_TCP, unix.TCP_CONNECTION_INFO)
	if err != nil {
		return false
	}
	switch info.State {
	case tcpsClosed, tcpsFinWait2, tcpsTimeWait:
		return true
	}
	return false
}
