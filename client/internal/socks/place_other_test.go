//go:build !linux

package socks

import (
	"net"
	"testing"
)

func hangsUp(t *testing.T, _ net.Conn) {
	t.Skip("this system keeps a closed connection for a minute, and has no shorter time for one")
}
