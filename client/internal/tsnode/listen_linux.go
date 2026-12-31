//go:build linux

package tsnode

import (
	"context"
	"fmt"
	"net"
	"syscall"

	"golang.org/x/sys/unix"
)

// overlayListen is interface mode's listen on Linux: a kernel socket bound to
// the overlay interface as well as to the overlay address, on plain TCP as
// every listener here is (package undelivered).
//
// A socket bound to the interface takes what came in by it, and what this
// machine sends to its own overlay address, which the kernel counts as
// arriving on the interface that holds the address. It does so with the
// overlay ingress filter (internal/overlayingress) or without it.
//
// A local program that connects to the node's own overlay address does so
// from the source the kernel chooses, which is the overlay address. One that
// binds another address of the machine's first gets no answer: the answer
// leaves by the interface the socket is bound to, and that address is not
// there.
//
// A bind the kernel refuses fails the listen. It needs no privilege on Linux
// 5.7 and later, and CAP_NET_RAW before that, which root has.
func overlayListen(iface string) func(network, addr string) (net.Listener, error) {
	config := net.ListenConfig{
		Control: func(_, _ string, conn syscall.RawConn) error {
			var bound error
			if err := conn.Control(func(fd uintptr) {
				bound = unix.SetsockoptString(int(fd), unix.SOL_SOCKET, unix.SO_BINDTODEVICE, iface)
			}); err != nil {
				return err
			}
			if bound != nil {
				return fmt.Errorf("binding the listener to the overlay interface %s: %w", iface, bound)
			}
			return nil
		},
	}
	config.SetMultipathTCP(false)
	return func(network, addr string) (net.Listener, error) {
		return config.Listen(context.Background(), network, addr)
	}
}
