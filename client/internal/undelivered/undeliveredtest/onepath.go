// Package undeliveredtest is what the tests of several packages share about
// connections: that a listener accepts what undelivered.Listen does, and a
// program that hangs up.
package undeliveredtest

import (
	"context"
	"net"
	"testing"
	"time"
)

// OnePath has a caller offer Multipath TCP to the listener at address, and
// holds that the connection is one of plain TCP. It is skipped, as a subtest of
// its own, on a system that has no Multipath TCP to offer.
func OnePath(t *testing.T, address string) {
	t.Helper()
	t.Run("a caller that offers Multipath TCP has plain TCP", func(t *testing.T) {
		var config net.ListenConfig
		config.SetMultipathTCP(true)
		takes, err := config.Listen(t.Context(), "tcp", "127.0.0.1:0")
		if err != nil {
			t.Fatal(err)
		}
		defer takes.Close()
		if !offers(t, takes.Addr().String()) {
			t.Skip("this system has no Multipath TCP")
		}
		if offers(t, address) {
			t.Error("its connection is of Multipath TCP")
		}
	})
}

// offers has a caller offer Multipath TCP to address, and answers whether that
// is what it got.
func offers(t *testing.T, address string) bool {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
	defer cancel()
	var dialer net.Dialer
	dialer.SetMultipathTCP(true)
	conn, err := dialer.DialContext(ctx, "tcp", address)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	several, err := conn.(*net.TCPConn).MultipathTCP()
	if err != nil {
		t.Fatal(err)
	}
	return several
}
