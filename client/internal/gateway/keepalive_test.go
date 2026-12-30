//go:build linux || darwin

package gateway

import (
	"context"
	"net"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

// The door asks a lease's caller whether it is still there, by keep-alive
// on the connection it accepted, with the door's own figures. That is what
// ends a lease whose caller went without a word, so it does not rest on what
// a listener does of itself: here the listener is told to leave keep-alive
// off, and the caller's connection has it all the same.
func TestTheDoorAsksACallerThatSaysNothingWhetherItIsThere(t *testing.T) {
	d := newDoor(t)
	d.lease.listen = func(network, address string) (net.Listener, error) {
		quiet := net.ListenConfig{KeepAlive: -1}
		return quiet.Listen(context.Background(), network, address)
	}
	d.open(acmeDatabase)

	d.lease.mu.Lock()
	var accepted net.Conn
	for c := range d.lease.leases {
		accepted = c.client
	}
	d.lease.mu.Unlock()
	// What is looked at is the socket under what the lease holds.
	if end, ok := accepted.(*callersEnd); ok {
		accepted = end.Conn
	}
	tcp, ok := accepted.(*net.TCPConn)
	if !ok {
		t.Fatalf("the caller's connection is a %T, want a TCP connection the gateway accepted", accepted)
	}

	raw, err := tcp.SyscallConn()
	if err != nil {
		t.Fatalf("the caller's connection cannot be looked at: %v", err)
	}
	option := func(level, name int) int {
		var value int
		var failed error
		if err := raw.Control(func(fd uintptr) { value, failed = unix.GetsockoptInt(int(fd), level, name) }); err != nil || failed != nil {
			t.Fatalf("reading a socket option of the caller's connection: %v, %v", err, failed)
		}
		return value
	}

	if on := option(unix.SOL_SOCKET, unix.SO_KEEPALIVE); on == 0 {
		t.Fatal("the connection the door accepted has keep-alive off: a caller that went without a word would never be found")
	}
	for name, c := range map[string]struct {
		option int
		want   int
	}{
		"how long it is idle before it is asked, in seconds": {keepIdleOption, 15},
		"how often it is asked, in seconds":                  {unix.TCP_KEEPINTVL, 15},
		"how many times it is asked":                         {unix.TCP_KEEPCNT, 9},
	} {
		if got := option(unix.IPPROTO_TCP, c.option); got != c.want {
			t.Errorf("%s: %d, want %d", name, got, c.want)
		}
	}

	// The figures the door was given are the ones the README gives.
	if leaseKeepAlive.Idle+time.Duration(leaseKeepAlive.Count)*leaseKeepAlive.Interval != 150*time.Second {
		t.Errorf("a caller that went without a word is found after %s, and the README says two and a half minutes",
			leaseKeepAlive.Idle+time.Duration(leaseKeepAlive.Count)*leaseKeepAlive.Interval)
	}
}
