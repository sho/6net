//go:build linux

package tsnode

import (
	"errors"
	"net"
	"net/netip"
	"syscall"
	"testing"

	"golang.org/x/sys/unix"
)

// boundTo is the interface a listener's socket is bound to, "" for none.
func boundTo(t *testing.T, ln net.Listener) string {
	t.Helper()
	raw, err := ln.(syscall.Conn).SyscallConn()
	if err != nil {
		t.Fatal(err)
	}
	var (
		name string
		got  error
	)
	if err := raw.Control(func(fd uintptr) {
		name, got = unix.GetsockoptString(int(fd), unix.SOL_SOCKET, unix.SO_BINDTODEVICE)
	}); err != nil {
		t.Fatal(err)
	}
	if got != nil {
		t.Fatalf("reading the interface the listener is bound to: %v", got)
	}
	return name
}

// A node in interface mode opens its listeners bound to its interface as well
// as to their address.
func TestAnInterfaceNodesListenersAreBoundToItsInterface(t *testing.T) {
	const iface = "lo"
	node := interfaceNode(nil, iface, func() {})

	ln, err := node.Listen(netip.MustParseAddr("::1"), 0)
	if errors.Is(err, unix.EPERM) {
		t.Skipf("this kernel binds to an interface for root only (before Linux 5.7): %v", err)
	}
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	if got := boundTo(t, ln); got != iface {
		t.Fatalf("the listener is bound to %q, want %q", got, iface)
	}

	opened, err := node.ListenAll([]netip.Addr{netip.MustParseAddr("::1")}, 0)
	if err != nil {
		t.Fatal(err)
	}
	for addr, ln := range opened {
		defer ln.Close()
		if got := boundTo(t, ln); got != iface {
			t.Fatalf("the listener on %s is bound to %q, want %q", addr, got, iface)
		}
	}

	// An interface that is not there is a listen that fails, not one that
	// is opened on the address alone.
	if ln, err := interfaceNode(nil, "nosuch0", func() {}).Listen(netip.MustParseAddr("::1"), 0); err == nil {
		ln.Close()
		t.Fatal("a listener was opened though its interface is not there")
	}
}
