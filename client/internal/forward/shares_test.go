package forward

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"strings"
	"sync"
	"testing"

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
}

func newShared(t *testing.T) *shared {
	t.Helper()
	h := &shared{t: t, bound: map[netip.AddrPort]net.Listener{}}
	h.shares = &Shares{
		Listen: func(addr netip.Addr, port uint16) (net.Listener, error) {
			ln, err := net.Listen("tcp", "127.0.0.1:0")
			if err != nil {
				return nil, err
			}
			h.mu.Lock()
			defer h.mu.Unlock()
			h.asked = append(h.asked, netip.AddrPortFrom(addr, port))
			h.bound[netip.AddrPortFrom(addr, port)] = ln
			return ln, nil
		},
		Attribute: func(context.Context, netip.AddrPort, netip.Addr) (netip.Addr, error) {
			return netip.MustParseAddr(otherAddress), h.refuse
		},
		Dial: func(_ context.Context, port uint16) (net.Conn, error) {
			h.mu.Lock()
			defer h.mu.Unlock()
			h.dialed = append(h.dialed, port)
			if h.down {
				return nil, errors.New("connection refused")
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

// connect reaches the listener bound for that overlay address and port.
func (h *shared) connect(address string, port uint16) net.Conn {
	h.t.Helper()
	h.mu.Lock()
	ln := h.bound[netip.AddrPortFrom(netip.MustParseAddr(address), port)]
	h.mu.Unlock()
	if ln == nil {
		h.t.Fatalf("nothing is bound for [%s]:%d", address, port)
	}
	conn, err := net.Dial("tcp", ln.Addr().String())
	if err != nil {
		h.t.Fatal(err)
	}
	h.t.Cleanup(func() { conn.Close() })
	return conn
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
