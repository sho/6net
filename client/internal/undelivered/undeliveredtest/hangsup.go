//go:build !linux

package undeliveredtest

import (
	"net"
	"testing"
)

// HangsUp has a program close its connection, whose system then forgets it
// after a second and not after a minute. It skips the test on a system that has
// no such time for one connection.
func HangsUp(t *testing.T, _ net.Conn) {
	t.Helper()
	t.Skip("this system keeps a closed connection for a minute, and has no shorter time for one")
}
