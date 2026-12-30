package forward

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/config"
)

// shared is Shares over loopback: Listen binds 127.0.0.1 and remembers which
// overlay address and port it stands for, Attribute answers what the test
// says, and the port on this machine is a listener that says each line back
// in upper case, with the port it was reached on in front.
type shared struct {
	t      *testing.T
	shares *Shares
	refuse error

	mu     sync.Mutex
	bound  map[netip.AddrPort]net.Listener
	asked  []netip.AddrPort
	dialed []uint16
	lines  []string
	down   bool
	// whose is each question Attribute was asked: the peer, and the address
	// of the listener it reached.
	whose []attributed
	// program, when set, is what answers on this machine in place of the
	// one that says lines back.
	program func(port uint16) (net.Conn, error)
	// from is the peer a connection is said to come from, by the port it
	// left: otherAddress, for one that is not here.
	from map[uint16]string
	// own is the addresses Self says are this node's, unsure what it fails
	// with, and selves what it was asked about.
	own    []string
	unsure error
	selves []netip.Addr
}

type attributed struct {
	peer     netip.AddrPort
	listener netip.Addr
}

// overlaid is a loopback listener whose connections say what a connection on
// the overlay says: that they reached the address the listener was bound for,
// from a peer's address. Over loopback both ends are 127.0.0.1, and a check
// that mixed the two up would pass.
type overlaid struct {
	net.Listener
	at netip.AddrPort
	// peer is the address a connection from that port is said to come from.
	peer func(port uint16) string
}

func (l overlaid) Accept() (net.Conn, error) {
	conn, err := l.Listener.Accept()
	if err != nil {
		return nil, err
	}
	from := netip.MustParseAddrPort(conn.RemoteAddr().String())
	return fromPeer{
		Conn:   conn,
		local:  net.TCPAddrFromAddrPort(l.at),
		remote: net.TCPAddrFromAddrPort(netip.AddrPortFrom(netip.MustParseAddr(l.peer(from.Port())), from.Port())),
	}, nil
}

type fromPeer struct {
	net.Conn
	local, remote net.Addr
}

func (c fromPeer) LocalAddr() net.Addr  { return c.local }
func (c fromPeer) RemoteAddr() net.Addr { return c.remote }

// CloseWrite ends the sending half, as a connection on the overlay can.
func (c fromPeer) CloseWrite() error { return c.Conn.(*net.TCPConn).CloseWrite() }

// Reset closes it with a reset, as a connection on the overlay can.
func (c fromPeer) Reset() error {
	_ = c.Conn.(*net.TCPConn).SetLinger(0)
	return c.Conn.Close()
}

func newShared(t *testing.T) *shared {
	t.Helper()
	h := &shared{t: t, bound: map[netip.AddrPort]net.Listener{}, from: map[uint16]string{}}
	h.shares = &Shares{
		Listen: func(addr netip.Addr, port uint16) (net.Listener, error) {
			loopback, err := net.Listen("tcp", "127.0.0.1:0")
			if err != nil {
				return nil, err
			}
			ln := overlaid{Listener: loopback, at: netip.AddrPortFrom(addr, port), peer: h.peerAt}
			h.mu.Lock()
			defer h.mu.Unlock()
			h.asked = append(h.asked, netip.AddrPortFrom(addr, port))
			h.bound[netip.AddrPortFrom(addr, port)] = ln
			return ln, nil
		},
		Attribute: func(_ context.Context, peer netip.AddrPort, listener netip.Addr) (netip.Addr, error) {
			h.mu.Lock()
			defer h.mu.Unlock()
			h.whose = append(h.whose, attributed{peer, listener})
			return peer.Addr(), h.refuse
		},
		Self: func(_ context.Context, addr netip.Addr) (bool, error) {
			h.mu.Lock()
			defer h.mu.Unlock()
			h.selves = append(h.selves, addr)
			return slices.Contains(h.own, addr.String()), h.unsure
		},
		Dial: func(_ context.Context, port uint16) (net.Conn, error) {
			h.mu.Lock()
			program := h.program
			h.dialed = append(h.dialed, port)
			down := h.down
			h.mu.Unlock()
			if down {
				return nil, errors.New("connection refused")
			}
			if program != nil {
				return program(port)
			}
			near, far := net.Pipe()
			go func() {
				defer far.Close()
				lines := bufio.NewScanner(far)
				for lines.Scan() {
					if _, err := fmt.Fprintf(far, "%d %s\n", port, strings.ToUpper(lines.Text())); err != nil {
						return
					}
				}
			}()
			return near, nil
		},
		Log: func(format string, args ...any) {
			h.mu.Lock()
			defer h.mu.Unlock()
			h.lines = append(h.lines, fmt.Sprintf(format, args...))
		},
	}
	t.Cleanup(h.shares.Stop)
	return h
}

func (h *shared) apply(document *config.Document) {
	h.shares.Apply(context.Background(), document)
}

func (h *shared) said() []string {
	h.mu.Lock()
	defer h.mu.Unlock()
	return append([]string(nil), h.lines...)
}

func (h *shared) binds() []netip.AddrPort {
	h.mu.Lock()
	defer h.mu.Unlock()
	return append([]netip.AddrPort(nil), h.asked...)
}

func (h *shared) dials() []uint16 {
	h.mu.Lock()
	defer h.mu.Unlock()
	return append([]uint16(nil), h.dialed...)
}

// connect reaches the listener bound for that overlay address and port, as
// the peer at otherAddress.
func (h *shared) connect(address string, port uint16) net.Conn {
	h.t.Helper()
	return h.connectFrom(otherAddress, address, port)
}

// connectFrom is connect as the peer at that address.
func (h *shared) connectFrom(peer, address string, port uint16) net.Conn {
	h.t.Helper()
	// Held across the dial, so that the listener, which asks whose the
	// connection is under the same lock, asks after it has been written down.
	h.mu.Lock()
	defer h.mu.Unlock()
	ln := h.bound[netip.AddrPortFrom(netip.MustParseAddr(address), port)]
	if ln == nil {
		h.t.Fatalf("nothing is bound for [%s]:%d", address, port)
	}
	conn, err := net.Dial("tcp", ln.Addr().String())
	if err != nil {
		h.t.Fatal(err)
	}
	h.from[netip.MustParseAddrPort(conn.LocalAddr().String()).Port()] = peer
	h.t.Cleanup(func() { conn.Close() })
	return conn
}

func (h *shared) peerAt(port uint16) string {
	h.mu.Lock()
	defer h.mu.Unlock()
	if peer, ok := h.from[port]; ok {
		return peer
	}
	return otherAddress
}

func share(kind string, port int, state string) config.Service {
	return config.Service{ID: fmt.Sprintf("svc-%s-%d", kind, port), Kind: kind, Org: "platform", Port: port, State: state, Address: nodeAddress}
}

func TestASharedPortIsCarriedToTheSamePortOnThisMachine(t *testing.T) {
	h := newShared(t)
	h.apply(document(share("api", 8080, "approved")))

	if binds := h.binds(); len(binds) != 1 || binds[0] != netip.MustParseAddrPort("["+nodeAddress+"]:8080") {
		t.Fatalf("bound %v, want this node's address in the service's organization and its port", binds)
	}
	if got, err := roundTrip(h.connect(nodeAddress, 8080), "hello"); err != nil || got != "8080 HELLO\n" {
		t.Fatalf("through the share: %q, %v", got, err)
	}
	if said := h.said(); len(said) != 1 || said[0] != "share: carrying ["+nodeAddress+"]:8080 to port 8080 on this machine" {
		t.Fatalf("log = %q", said)
	}
}

func TestOnlyApprovedServicesOfTheNodesOwnKindsAreCarried(t *testing.T) {
	h := newShared(t)
	elsewhere := share("ssh", 22, "approved")
	elsewhere.Org = "elsewhere"
	stranger := share("api", 9000, "approved")
	stranger.Org = "an organization this node holds no address in"

	h.apply(document(
		share("api", 8080, "declared"),
		share("api", 8081, "rejected"),
		share("egress", 8443, "approved"),
		share("vmrunner", 7470, "approved"),
		share("site_runtime", 7471, "approved"),
		share("gateway", 443, "approved"),
		share("db", 5432, "approved"),
		share("preview", 3000, "approved"),
		share("a kind this client has not heard of", 4000, "approved"),
		share("api", 0, "approved"),
		share("api", 70000, "approved"),
		stranger,
		share("desk", 7000, "approved"),
		share("ssh", 22, "approved"),
		elsewhere,
		share("api", 7000, "approved"), // the same port twice is one listener
	))

	want := []netip.AddrPort{
		netip.MustParseAddrPort("[" + nodeAddress + "]:22"),
		netip.MustParseAddrPort("[" + nodeAddress + "]:7000"),
		netip.MustParseAddrPort("[fd06:6e7:0:b::5]:22"),
	}
	if binds := h.binds(); fmt.Sprint(binds) != fmt.Sprint(want) {
		t.Fatalf("bound %v, want %v", binds, want)
	}
	if got, err := roundTrip(h.connect("fd06:6e7:0:b::5", 22), "hello"); err != nil || got != "22 HELLO\n" {
		t.Fatalf("through the share in the second organization: %q, %v", got, err)
	}
}

func TestAShareThatEndsIsUnboundAndItsConnectionsClosed(t *testing.T) {
	h := newShared(t)
	h.apply(document(share("api", 8080, "approved"), share("ssh", 22, "approved")))
	open, kept := h.connect(nodeAddress, 8080), h.connect(nodeAddress, 22)
	if _, err := roundTrip(open, "hello"); err != nil {
		t.Fatal(err)
	}
	if _, err := roundTrip(kept, "hello"); err != nil {
		t.Fatal(err)
	}

	h.apply(document(share("ssh", 22, "approved")))
	if !closed(open) {
		t.Fatal("a connection through a share that ended is still open")
	}
	if conn, err := net.Dial("tcp", open.RemoteAddr().String()); err == nil {
		conn.Close()
		t.Fatal("the port of a share that ended still accepts")
	}
	if got, err := roundTrip(kept, "still"); err != nil || got != "22 STILL\n" {
		t.Fatalf("the share that did not end: %q, %v", got, err)
	}
	if said := h.said(); said[len(said)-1] != "share: ["+nodeAddress+"]:8080 is no longer shared, closed" {
		t.Fatalf("log = %q", said)
	}

	// Approved again, bound again.
	h.apply(document(share("ssh", 22, "approved"), share("api", 8080, "approved")))
	if got, err := roundTrip(h.connect(nodeAddress, 8080), "again"); err != nil || got != "8080 AGAIN\n" {
		t.Fatalf("after the share came back: %q, %v", got, err)
	}

	h.shares.Stop()
	if !closed(kept) {
		t.Fatal("a connection is still open after Stop")
	}
}

func TestAPeerTheHeadDoesNotAttributeIsClosedBeforeThePortIsDialled(t *testing.T) {
	h := newShared(t)
	h.refuse = errors.New("the head does not know this peer")
	h.apply(document(share("api", 8080, "approved")))

	conn := h.connect(nodeAddress, 8080)
	_, _ = io.WriteString(conn, "hello\n")
	if !closed(conn) {
		t.Fatal("a peer the head does not attribute was not closed")
	}
	if dials := h.dials(); len(dials) != 0 {
		t.Fatalf("the port on this machine was dialled %v", dials)
	}
}

func TestNothingListeningOnThisMachineClosesTheConnection(t *testing.T) {
	h := newShared(t)
	h.down = true
	h.apply(document(share("api", 8080, "approved")))

	if !closed(h.connect(nodeAddress, 8080)) {
		t.Fatal("the connection stayed open with nothing behind it")
	}
	said := h.said()
	if last := said[len(said)-1]; !strings.Contains(last, "nothing on this machine answered on port 8080") {
		t.Fatalf("log = %q", said)
	}
}

// A peer decides how often it connects, and so how much this node writes.
func TestWhatAPeerCanMakeItWriteIsLimited(t *testing.T) {
	h := newShared(t)
	h.down = true
	h.apply(document(share("api", 8080, "approved")))
	for range 12 {
		if !closed(h.connect(nodeAddress, 8080)) {
			t.Fatal("the connection stayed open with nothing behind it")
		}
	}
	var refusals int
	for _, line := range h.said() {
		if strings.HasPrefix(line, "share: closed") {
			refusals++
		}
	}
	if refusals < 1 || refusals > 5 {
		t.Fatalf("twelve connections wrote %d lines, want at most five:\n%s", refusals, strings.Join(h.said(), "\n"))
	}
}

func TestThePortTheProxyHoldsIsNeverCarried(t *testing.T) {
	h := newShared(t)
	h.shares.Except, h.shares.Why = 1080, "it is this node's own SOCKS5 port"
	current := document(share("api", 1080, "approved"), share("api", 8080, "approved"))
	h.apply(current)
	h.apply(current)

	if binds := h.binds(); len(binds) != 1 || binds[0].Port() != 8080 {
		t.Fatalf("bound %v, want only 8080", binds)
	}
	var refusals int
	for _, line := range h.said() {
		if line == "share: ["+nodeAddress+"]:1080 is not carried, it is this node's own SOCKS5 port" {
			refusals++
		}
	}
	if refusals != 1 {
		t.Fatalf("log = %q, want the refusal said once", h.said())
	}
}

func TestAFailedShareBindIsTriedAgainOnTheSameDocument(t *testing.T) {
	h := newShared(t)
	listen, failures := h.shares.Listen, 2
	h.shares.Listen = func(addr netip.Addr, port uint16) (net.Listener, error) {
		if failures > 0 {
			failures--
			return nil, errors.New("the address is not up yet")
		}
		return listen(addr, port)
	}

	current := document(share("api", 8080, "approved"))
	h.apply(current)
	h.apply(current)
	if said := h.said(); len(said) != 1 || !strings.Contains(said[0], "could not bind") {
		t.Fatalf("log = %q, want the failed bind said once", said)
	}
	h.apply(current)
	if _, err := roundTrip(h.connect(nodeAddress, 8080), "bound"); err != nil {
		t.Fatalf("after the bind succeeded: %v", err)
	}
}

func TestBelowTheCapverFloorNoNewShareIsBoundAndABoundOneIsKept(t *testing.T) {
	h := newShared(t)
	h.apply(document(share("api", 8080, "approved")))
	conn := h.connect(nodeAddress, 8080)

	h.apply(belowTheFloor(share("api", 8080, "approved"), share("ssh", 22, "approved")))
	if binds := h.binds(); len(binds) != 1 {
		t.Fatalf("bound %v below the floor, want nothing new", binds)
	}
	if got, err := roundTrip(conn, "kept"); err != nil || got != "8080 KEPT\n" {
		t.Fatalf("the share bound before the floor rose: %q, %v", got, err)
	}

	h.apply(document(share("api", 8080, "approved"), share("ssh", 22, "approved")))
	if binds := h.binds(); len(binds) != 2 {
		t.Fatalf("bound %v once the floor fell again, want both", binds)
	}
}

// The real dial: 127.0.0.1, and ::1 for a program that listens only there.
func TestTheLoopbackDialFindsAProgramOnEitherLoopbackAddress(t *testing.T) {
	for _, host := range []string{"127.0.0.1", "::1"} {
		ln, err := net.Listen("tcp", net.JoinHostPort(host, "0"))
		if err != nil {
			t.Skipf("no %s on this machine: %v", host, err)
		}
		t.Cleanup(func() { ln.Close() })
		go func() {
			for {
				conn, err := ln.Accept()
				if err != nil {
					return
				}
				_, _ = io.WriteString(conn, host+"\n")
				conn.Close()
			}
		}()
		conn, err := dialLoopback(t.Context(), uint16(ln.Addr().(*net.TCPAddr).Port))
		if err != nil {
			t.Fatalf("a program on %s: %v", host, err)
		}
		got, _ := bufio.NewReader(conn).ReadString('\n')
		conn.Close()
		if got != host+"\n" {
			t.Fatalf("reached %q, want the program on %s", got, host)
		}
	}

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	port := uint16(ln.Addr().(*net.TCPAddr).Port)
	ln.Close()
	if conn, err := dialLoopback(t.Context(), port); err == nil {
		conn.Close()
		t.Fatal("a port nothing listens on answered")
	}
}

func (h *shared) attributed() []attributed {
	h.mu.Lock()
	defer h.mu.Unlock()
	return append([]attributed(nil), h.whose...)
}

// The head is asked about the peer's address and port, and about the address
// of the listener the peer reached, which is what says which organization the
// peer has to be in. Asked about the peer's address twice, it would answer
// for whichever organization the peer chose.
func TestTheHeadIsAskedAboutThePeerAndTheListenerItReached(t *testing.T) {
	h := newShared(t)
	elsewhere := share("ssh", 22, "approved")
	elsewhere.Org = "elsewhere"
	h.apply(document(share("api", 8080, "approved"), elsewhere))

	for _, listener := range []netip.AddrPort{
		netip.MustParseAddrPort("[" + nodeAddress + "]:8080"),
		netip.MustParseAddrPort("[fd06:6e7:0:b::5]:22"),
	} {
		conn := h.connect(listener.Addr().String(), listener.Port())
		if _, err := roundTrip(conn, "hello"); err != nil {
			t.Fatal(err)
		}
		asked := h.attributed()
		from := netip.MustParseAddrPort(conn.LocalAddr().String())
		want := attributed{
			peer:     netip.AddrPortFrom(netip.MustParseAddr(otherAddress), from.Port()),
			listener: listener.Addr(),
		}
		if got := asked[len(asked)-1]; got != want {
			t.Fatalf("the head was asked about %+v, want %+v", got, want)
		}
	}
}

// carriedBy waits until a connection can be carried: the count of open ones
// falls when the carrier has finished with one, a moment after it is closed.
func (h *shared) carriedBy(address string, port uint16) net.Conn {
	h.t.Helper()
	var err error
	for range 100 {
		conn := h.connect(address, port)
		if _, err = roundTrip(conn, "hello"); err == nil {
			return conn
		}
		conn.Close()
		time.Sleep(20 * time.Millisecond)
	}
	h.t.Fatalf("no connection was carried: %v", err)
	return nil
}

func TestOnlySoManyConnectionsAreCarriedAtOnce(t *testing.T) {
	if MaxShareConnections != 1024 {
		t.Fatalf("the most at once is %d, want 1024", MaxShareConnections)
	}
	h := newShared(t)
	h.shares.max = 2
	h.apply(document(share("api", 8080, "approved"), share("ssh", 22, "approved")))

	// The count is over every port, not each.
	first, second := h.connect(nodeAddress, 8080), h.connect(nodeAddress, 22)
	for _, conn := range []net.Conn{first, second} {
		if _, err := roundTrip(conn, "hello"); err != nil {
			t.Fatal(err)
		}
	}

	if !closed(h.connect(nodeAddress, 8080)) {
		t.Fatal("a third connection was held with two as the most")
	}
	// Closed as it arrived: the head was not asked and nothing was dialled.
	if asked, dials := h.attributed(), h.dials(); len(asked) != 2 || len(dials) != 2 {
		t.Fatalf("the head was asked %d times and this machine dialled %d times, want two of each", len(asked), len(dials))
	}
	said := h.said()
	if last := said[len(said)-1]; !strings.Contains(last, "2 connections are open already, which is the most at once") {
		t.Fatalf("log = %q", said)
	}
	// The two that were open are not disturbed.
	if got, err := roundTrip(second, "still"); err != nil || got != "22 STILL\n" {
		t.Fatalf("a connection that was open: %q, %v", got, err)
	}

	// One that ends makes room for another, and one that was turned away
	// never counted.
	first.Close()
	h.carriedBy(nodeAddress, 8080)
	if !closed(h.connect(nodeAddress, 22)) {
		t.Fatal("a third connection was held after one ended and another took its place")
	}
}

// A share can end while the port on this machine is still being dialled. The
// connection that the dial then gives is reset, and carries nothing, and the
// peer is reset without waiting for the dial.
func TestAShareThatEndsWhileItsPortIsDialledLeavesNothingOpen(t *testing.T) {
	h := newShared(t)
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	dialling, finish := make(chan struct{}), make(chan struct{})
	// Let go when the test ends, however it ends: the harness stops the shares
	// after this, and that waits for the dial.
	release := sync.OnceFunc(func() { close(finish) })
	t.Cleanup(release)
	// The program has accepted before the share is given the connection: it is
	// reset at once then, and a system need not hand over one that was reset
	// first.
	programs := make(chan net.Conn, 1)
	h.program = func(uint16) (net.Conn, error) {
		close(dialling)
		<-finish
		conn, err := net.Dial("tcp", ln.Addr().String())
		if err != nil {
			return nil, err
		}
		program, err := ln.Accept()
		if err != nil {
			conn.Close()
			return nil, err
		}
		programs <- program
		return conn, nil
	}
	h.apply(document(share("api", 8080, "approved")))

	peer := h.connect(nodeAddress, 8080)
	<-dialling
	// Ending a share waits for what it was carrying, the dial among it.
	withdrawn := make(chan struct{})
	go func() { h.apply(document()); close(withdrawn) }()
	wasReset(t, peer)
	release()

	select {
	case program := <-programs:
		defer program.Close()
		wasReset(t, program)
	case <-time.After(5 * time.Second):
		t.Fatal("this machine was never dialled")
	}
	select {
	case <-withdrawn:
	case <-time.After(5 * time.Second):
		t.Fatal("the share did not finish ending")
	}
}
