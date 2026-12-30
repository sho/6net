package forward

import (
	"net"
	"net/netip"
	"strings"
	"testing"
)

// addressless is a connection that lacks one of its addresses.
type addressless struct {
	net.Conn
	noLocal bool
}

func (c addressless) LocalAddr() net.Addr {
	if c.noLocal {
		return nil
	}
	return c.Conn.LocalAddr()
}

func (c addressless) RemoteAddr() net.Addr {
	if !c.noLocal {
		return nil
	}
	return c.Conn.RemoteAddr()
}

func (c addressless) CloseWrite() error {
	return c.Conn.(interface{ CloseWrite() error }).CloseWrite()
}

// firstAddressless is a listener whose first connection has no far address, and
// whose second has none of its own.
type firstAddressless struct {
	net.Listener
	accepted int
}

func (l *firstAddressless) Accept() (net.Conn, error) {
	conn, err := l.Listener.Accept()
	if l.accepted++; err != nil || l.accepted > 2 {
		return conn, err
	}
	return addressless{Conn: conn, noLocal: l.accepted == 2}, nil
}

type listens = func(netip.Addr, uint16) (net.Listener, error)

func withoutAddresses(listen listens) listens {
	return func(addr netip.Addr, port uint16) (net.Listener, error) {
		ln, err := listen(addr, port)
		if err != nil {
			return nil, err
		}
		return &firstAddressless{Listener: ln}, nil
	}
}

// Whose a connection is and where it came to are both asked of its addresses,
// so one that lacks either is closed before anything is dialled for it, and
// the listener carries the next.
func TestAConnectionWithoutAnAddressIsClosedAndTheForwardCarriesTheNext(t *testing.T) {
	h := newHarness(t)
	h.echo()
	h.forwarder.Listen = withoutAddresses(h.forwarder.Listen)
	h.apply(document(vmrunner("approved", true)))

	for range 2 {
		if !closed(h.connect()) {
			t.Fatal("a connection that lacks an address was left open")
		}
	}
	if n := h.dials.Load(); n != 0 {
		t.Errorf("the socket was dialled %d times for connections that lack an address", n)
	}
	if got, err := roundTrip(h.connect(), "hello"); err != nil || got != "HELLO\n" {
		t.Errorf("the next connection was answered %q, %v", got, err)
	}
	both := strings.Join(h.said(), "\n")
	for _, want := range []string{`the peer "<nil>" is not`, `the listener "<nil>" is not`} {
		if !strings.Contains(both, want) {
			t.Errorf("the log does not say %q: %s", want, both)
		}
	}
}

func TestAConnectionWithoutAnAddressIsClosedAndTheShareCarriesTheNext(t *testing.T) {
	h := newShared(t)
	h.shares.Listen = withoutAddresses(h.shares.Listen)
	h.apply(document(share("api", 8080, "approved")))

	for range 2 {
		if !closed(h.connect(nodeAddress, 8080)) {
			t.Fatal("a connection that lacks an address was left open")
		}
	}
	if dials := h.dials(); len(dials) != 0 {
		t.Errorf("the port on this machine was dialled %v for connections that lack an address", dials)
	}
	if got, err := roundTrip(h.connect(nodeAddress, 8080), "hello"); err != nil || got != "8080 HELLO\n" {
		t.Errorf("the next connection was answered %q, %v", got, err)
	}
	both := strings.Join(h.said(), "\n")
	for _, want := range []string{`the peer "<nil>" is not`, `the listener "<nil>" is not`} {
		if !strings.Contains(both, want) {
			t.Errorf("the log does not say %q: %s", want, both)
		}
	}
}
