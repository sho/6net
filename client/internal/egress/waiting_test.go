package egress

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/tsnode"
)

// arrived is a connection as the overlay has it: it says which client's it is.
type arrived struct {
	*net.TCPConn
	from netip.Addr
}

func (c arrived) RemoteAddr() net.Addr {
	return &net.TCPAddr{IP: c.from.AsSlice(), Port: c.TCPConn.RemoteAddr().(*net.TCPAddr).Port}
}

// itsOwn has each client be who its connection says.
type itsOwn struct{}

func (itsOwn) WhoIs(_ context.Context, remote net.Addr) (netip.Addr, error) {
	at, err := tsnode.AddrPort(remote)
	return at.Addr(), err
}

// door is an exit whose clients come from addresses of their own.
type door struct {
	*exit
	hands accepts
	ln    net.Listener
	mu    sync.Mutex
	lines []string
}

func newDoor(t *testing.T, most, each int) *door {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close() })
	d := &door{exit: newExit(t, 0, 0), hands: make(accepts), ln: ln}
	d.Peers, d.maxWaiting, d.eachWaiting = itsOwn{}, most, each
	d.Log = func(format string, args ...any) {
		d.mu.Lock()
		defer d.mu.Unlock()
		d.lines = append(d.lines, fmt.Sprintf(format, args...))
	}
	t.Cleanup(func() { close(d.hands) })
	return d
}

// comes is a connection from a client, and its other end, which the relay has
// not been handed. Both are open by then, whatever the relay does with it.
func (d *door) comes(from netip.Addr) (client *net.TCPConn, here net.Conn) {
	d.t.Helper()
	conn, err := net.Dial("tcp", d.ln.Addr().String())
	if err != nil {
		d.t.Fatal(err)
	}
	d.t.Cleanup(func() { conn.Close() })
	there, err := d.ln.Accept()
	if err != nil {
		d.t.Fatal(err)
	}
	d.t.Cleanup(func() { there.Close() })
	return conn.(*net.TCPConn), arrived{there.(*net.TCPConn), from}
}

// client is a connection the relay has accepted, or reset.
func (d *door) client(from netip.Addr) *net.TCPConn {
	d.t.Helper()
	client, here := d.comes(from)
	d.hands <- here
	return client
}

// waits is how many connections wait, by both of the counts there are.
func (d *door) waits() (all int, from map[netip.Addr]int) {
	d.Relay.mu.Lock()
	defer d.Relay.mu.Unlock()
	from = map[netip.Addr]int{}
	for client, waiting := range d.waitingFrom {
		from[client] = waiting.Len()
	}
	return len(d.waiting), from
}

func (d *door) nobodyWaits(when string) {
	d.t.Helper()
	if all, from := d.waits(); all != 0 || len(from) != 0 {
		d.t.Errorf("%s: %d connections wait, from %v, want none", when, all, from)
	}
}

// wasReset fails the test unless the connection was reset, with nothing said.
func wasReset(t *testing.T, client net.Conn, what string) {
	t.Helper()
	if got, err := heard(t, client); err == nil || got != "" {
		t.Errorf("%s read %q and then %v (nil is the end of the stream), want a reset", what, got, err)
	}
}

// The figures the README gives, on a relay nobody set others on. A client that
// opens every tunnel it may have at once, and asks on none before the last is
// open, is given them all.
func TestAClientMayHaveAllItsTunnelsWaitAtOnceAndNoMore(t *testing.T) {
	d := newDoor(t, 0, 0)
	go d.Serve(d.hands)
	var clients []*net.TCPConn
	for range 256 {
		clients = append(clients, d.client(clientAt(0)))
	}
	wasReset(t, d.client(clientAt(0)), "a 257th connection that waits")
	d.mu.Lock()
	if want := []string{"refused " + clientAt(0).String() + " before its request: this address has 256 connections waiting already, which is the most one has at once"}; !slices.Equal(d.lines, want) {
		t.Errorf("the node said %q, want %q", d.lines, want)
	}
	d.mu.Unlock()
	if asked := d.admits.Load(); asked != 0 {
		t.Errorf("6net was asked %d times about connections that asked for nothing", asked)
	}

	for _, client := range clients {
		say(t, client, asks)
		if got := answer(client); !strings.HasPrefix(got, "HTTP/1.1 200 ") {
			t.Fatalf("one of 256 tunnels opened at once was answered %q, want 200", got)
		}
	}
	d.nobodyWaits("with every tunnel open")

	if MaxWaiting != 1024 || MaxClientWaiting != 256 {
		t.Errorf("%d connections may wait, and %d from one address, and the README says 1024 and 256", MaxWaiting, MaxClientWaiting)
	}
}

// An address that has all it may have waiting is refused one more. Where as many
// wait as may at all, it gives way to one that has none, with its oldest.
func TestAnAddressWithAllItMayHaveWaitingLeavesTheRestToOthers(t *testing.T) {
	d := newDoor(t, 3, 2)
	go d.Serve(d.hands)
	a, b, c := clientAt(0), clientAt(1), clientAt(2)
	oldest, next := d.client(a), d.client(a)
	wasReset(t, d.client(a), "a third connection from an address that may have two wait")
	other := d.client(b)
	last := d.client(c)
	wasReset(t, oldest, "the oldest of the address that had the most waiting")
	for _, client := range []*net.TCPConn{next, other, last} {
		say(t, client, asks)
		if got := answer(client); !strings.HasPrefix(got, "HTTP/1.1 200 ") {
			t.Errorf("a connection that waited was answered %q, want 200", got)
		}
	}
}

// A connection waits no more once its request has a place, or a refusal, which
// is before the client can read it, and once it is over.
func TestAConnectionWaitsNoMoreHoweverItsWaitEnds(t *testing.T) {
	const connect = "CONNECT "
	answered := map[string]struct {
		asks, want string
		set        func(*door)
	}{
		"it has a place":           {asks, " 200 ", nil},
		"it is no CONNECT":         {"GET / HTTP/1.1\r\nHost: h\r\n\r\n", " 405 ", nil},
		"it asks for no host":      {connect + "nowhere HTTP/1.1\r\nHost: nowhere\r\n\r\n", " 400 ", nil},
		"it asks for a literal":    {connect + "192.0.2.1:443 HTTP/1.1\r\nHost: 192.0.2.1:443\r\n\r\n", " 403 ", nil},
		"it is nobody's":           {asks, " 403 ", func(d *door) { d.Peers = invalidPeers{} }},
		"there is no place for it": {asks, " 429 ", func(d *door) { d.max = 1; place(d.Relay, clientAt(9)) }},
		"its host has no address":  {asks, " 502 ", func(d *door) { d.Lookup = noLookup }},
	}
	for name, c := range answered {
		t.Run(name, func(t *testing.T) {
			d := newDoor(t, 1, 1)
			if c.set != nil {
				c.set(d)
			}
			go d.Serve(d.hands)
			client := d.client(clientAt(0))
			say(t, client, c.asks)
			if got := answer(client); !strings.Contains(got, c.want) {
				t.Fatalf("the client was answered %q, want%s", got, c.want)
			}
			d.nobodyWaits("once the client has its answer")
		})
	}

	over := map[string]struct {
		does func(*net.TCPConn, *door)
		set  func(*door)
	}{
		"it says nothing until the deadline": {func(*net.TCPConn, *door) {}, func(d *door) { d.HeaderDeadline = 500 * time.Millisecond }},
		"it closes":                          {func(c *net.TCPConn, _ *door) { _ = c.Close() }, nil},
		"it breaks":                          {func(c *net.TCPConn, _ *door) { _ = c.SetLinger(0); _ = c.Close() }, nil},
		"it closes part of the way through":  {func(c *net.TCPConn, _ *door) { _, _ = io.WriteString(c, connect); _ = c.Close() }, nil},
		"it says what is no request":         {func(c *net.TCPConn, _ *door) { _, _ = io.WriteString(c, "\r\n\r\n\r\n") }, nil},
		"the relay is shut":                  {func(_ *net.TCPConn, d *door) { _ = d.Shutdown(context.Background()) }, nil},
	}
	for name, c := range over {
		t.Run(name, func(t *testing.T) {
			d := newDoor(t, 1, 1)
			if c.set != nil {
				c.set(d)
			}
			go d.Serve(d.hands)
			client := d.client(clientAt(0))
			eventually(t, "the connection to wait", func() bool { all, _ := d.waits(); return all == 1 })
			c.does(client, d)
			eventually(t, "a connection that is over", func() bool { all, from := d.waits(); return all == 0 && len(from) == 0 })
		})
	}
}

// A refusal gives the connection's wait back before it is written.
func TestAConnectionThatIsRefusedWaitsNoMore(t *testing.T) {
	d := newDoor(t, 1, 1)
	_, here := d.comes(clientAt(0))
	if !d.accept(here) {
		t.Fatal("the only connection there is was not accepted")
	}
	defer d.unaccept(here)
	d.refuse(here, 403, "for the test")
	d.nobodyWaits("once it is refused, and still open")
}

// inquiry is who a client is, once told: asked is closed when the relay asks.
type inquiry struct{ asked, told chan struct{} }

func (i inquiry) WhoIs(ctx context.Context, remote net.Addr) (netip.Addr, error) {
	close(i.asked)
	<-i.told
	return itsOwn{}.WhoIs(ctx, remote)
}

func noLookup(context.Context, string) ([]netip.Addr, error) { return nil, errors.New("no such host") }

// A connection whose request is read and has no place yet still waits, so there
// is no moment at which it is counted as neither.
func TestAConnectionWaitsUntilItsRequestHasAPlace(t *testing.T) {
	d := newDoor(t, 0, 1)
	who := inquiry{asked: make(chan struct{}), told: make(chan struct{})}
	d.Peers = who
	go d.Serve(d.hands)
	first := d.client(clientAt(0))
	say(t, first, asks)
	<-who.asked
	wasReset(t, d.client(clientAt(0)), "a second connection while the first is being asked who it is")
	close(who.told)
	if got := answer(first); !strings.HasPrefix(got, "HTTP/1.1 200 ") {
		t.Errorf("the first was answered %q, want 200", got)
	}
	d.nobodyWaits("with the tunnel open")
}

// Connections that arrive together wait up to the limit exactly, and none is
// counted once all are over.
func TestManyConnectionsAtOnceWaitUpToTheLimitExactly(t *testing.T) {
	const come, limit, ways = 120, 20, 6
	for name, c := range map[string]struct {
		most, each int
		from       func(int) netip.Addr
	}{
		"in all, each from its own address": {limit, come, clientAt},
		"from one address":                  {come, limit, func(int) netip.Addr { return clientAt(0) }},
	} {
		t.Run(name, func(t *testing.T) {
			d := newDoor(t, c.most, c.each)
			var clients []*net.TCPConn
			var here []net.Conn
			for i := range come {
				client, conn := d.comes(c.from(i))
				clients, here = append(clients, client), append(here, conn)
			}
			for range ways {
				go d.Serve(d.hands)
			}
			for _, conn := range here {
				go func() { d.hands <- conn }()
			}

			var reset atomic.Int32
			for _, client := range clients {
				go func() {
					if _, err := client.Read(make([]byte, 1)); err != nil && !errors.Is(err, io.EOF) && !errors.Is(err, net.ErrClosed) {
						reset.Add(1)
					}
				}()
			}
			eventually(t, "every connection to wait or be reset", func() bool { return reset.Load() >= come-limit })
			if all, _ := d.waits(); all != limit || reset.Load() != come-limit {
				t.Errorf("%d connections at once: %d wait and %d were reset, want %d and %d", come, all, reset.Load(), limit, come-limit)
			}
			for _, client := range clients {
				_ = client.Close()
			}
			eventually(t, "nothing to be counted", func() bool { all, from := d.waits(); return all == 0 && len(from) == 0 })
		})
	}
}
