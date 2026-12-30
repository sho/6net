package undeliveredtest

import (
	"net"
	"testing"

	"golang.org/x/sys/unix"
)

// HangsUp has a program close its connection, whose system then forgets it
// after a second and not after a minute.
func HangsUp(t *testing.T, program net.Conn) {
	t.Helper()
	raw, err := program.(*net.TCPConn).SyscallConn()
	if err != nil {
		t.Fatal(err)
	}
	var failed error
	if err := raw.Control(func(fd uintptr) {
		failed = unix.SetsockoptInt(int(fd), unix.IPPROTO_TCP, unix.TCP_LINGER2, 1)
	}); err != nil || failed != nil {
		t.Fatal(err, failed)
	}
	_ = program.Close()
}
