package forward

import (
	"errors"
	"io"
	"net"
	"net/netip"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/config"
)

// programs is what answers on this machine in these tests: a real listener,
// so that a connection to it can end one direction and keep the other.
func (h *shared) programs(serve func(conn *net.TCPConn)) {
	h.t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		h.t.Fatal(err)
	}
	h.t.Cleanup(func() { ln.Close() })
	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			go serve(conn.(*net.TCPConn))
		}
	}()
	h.mu.Lock()
	defer h.mu.Unlock()
	h.program = func(uint16) (net.Conn, error) { return net.Dial("tcp", ln.Addr().String()) }
}

// none waits for no connection to be carried.
func (h *shared) none() {
	h.t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for h.shares.open.Load() != 0 {
		if time.Now().After(deadline) {
			h.t.Fatalf("%d connection(s) are still carried", h.shares.open.Load())
		}
		time.Sleep(10 * time.Millisecond)
	}
}

// A peer that says nothing and never closes has its connection for as long as
// the program on this machine keeps it, and then for the linger. With two
// places and two such peers, a third is turned away only until then.
func TestAPeerKeepsItsPlaceOnlySoLongAfterTheProgramHasHungUp(t *testing.T) {
	if Linger != 30*time.Second {
		t.Fatalf("a peer has %s once the program has finished, want 30s", Linger)
	}
	h := newShared(t)
	h.shares.max = 2
	h.shares.linger = time.Second
	// A program that hangs up on everybody at once.
	h.programs(func(conn *net.TCPConn) { conn.Close() })
	h.apply(document(share("ssh", 22, "approved")))

	began := time.Now()
	silent := []net.Conn{h.connect(nodeAddress, 22), h.connect(nodeAddress, 22)}
	// Each is told that the program has finished, and is not closed yet.
	for _, conn := range silent {
		_ = conn.SetReadDeadline(time.Now().Add(5 * time.Second))
		if _, err := conn.Read(make([]byte, 1)); err != io.EOF {
			t.Fatalf("a peer of a program that hung up read %v, want the end of what the program sent", err)
		}
	}
	// Inside the linger both still have their places. (Not looked at on a
	// machine too busy to have got here in half of it.)
	if open, took := h.shares.open.Load(), time.Since(began); took < 500*time.Millisecond && open != 2 {
		t.Fatalf("%d connection(s) carried %s after the program hung up, want both inside the linger", open, took)
	}

	// Past the linger both are closed, though neither peer did anything, and
	// their places are free.
	h.none()
	if waited := time.Since(began); waited < time.Second {
		t.Fatalf("the places were given back after %s, before the linger had passed", waited)
	}
	for _, conn := range silent {
		if _, err := conn.Write([]byte("late\n")); err == nil {
			// The first write after a close can be taken; the next is not.
			time.Sleep(50 * time.Millisecond)
			_, err = conn.Write([]byte("late\n"))
			if err == nil {
				t.Fatal("a peer still writes to a connection that was closed after the linger")
			}
		}
	}
	h.mu.Lock()
	h.program = nil
	h.mu.Unlock()
	if got, err := roundTrip(h.connect(nodeAddress, 22), "room"); err != nil || got != "22 ROOM\n" {
		t.Fatalf("a third peer once the two silent ones were closed: %q, %v", got, err)
	}
}

// What the peer sends inside the linger still arrives: a program that has
// finished sending and goes on reading is owed it.
func TestWhatAPeerSendsInsideTheLingerIsDelivered(t *testing.T) {
	h := newShared(t)
	h.shares.linger = 5 * time.Second
	heard := make(chan string, 1)
	h.programs(func(conn *net.TCPConn) {
		defer conn.Close()
		_, _ = io.WriteString(conn, "all I have to say\n")
		_ = conn.CloseWrite()
		rest, _ := io.ReadAll(conn)
		heard <- string(rest)
	})
	h.apply(document(share("api", 8080, "approved")))

	conn := h.connect(nodeAddress, 8080)
	_ = conn.SetDeadline(time.Now().Add(5 * time.Second))
	if said, err := io.ReadAll(conn); err != nil || string(said) != "all I have to say\n" {
		t.Fatalf("the peer read %q, %v", said, err)
	}
	// The program has finished. The peer answers a moment later, and closes.
	time.Sleep(200 * time.Millisecond)
	if _, err := io.WriteString(conn, "and the peer's answer\n"); err != nil {
		t.Fatal(err)
	}
	conn.Close()
	select {
	case got := <-heard:
		if got != "and the peer's answer\n" {
			t.Fatalf("the program heard %q", got)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("the program never heard what the peer sent inside the linger")
	}
	// Both ended, so nothing waits for the linger.
	began := time.Now()
	h.none()
	if time.Since(began) > 2*time.Second {
		t.Fatal("a connection both sides had ended was kept for the linger")
	}
}

// A peer that goes on past the linger is cut off, and the program is told.
func TestAPeerThatGoesOnPastTheLingerIsCutOff(t *testing.T) {
	h := newShared(t)
	h.shares.linger = 300 * time.Millisecond
	ended := make(chan time.Time, 1)
	h.programs(func(conn *net.TCPConn) {
		defer conn.Close()
		_ = conn.CloseWrite()
		_, _ = io.Copy(io.Discard, conn)
		ended <- time.Now()
	})
	h.apply(document(share("api", 8080, "approved")))

	conn := h.connect(nodeAddress, 8080)
	began := time.Now()
	stop := make(chan struct{})
	defer close(stop)
	go func() {
		for {
			select {
			case <-stop:
				return
			case <-time.After(20 * time.Millisecond):
				if _, err := io.WriteString(conn, "more\n"); err != nil {
					return
				}
			}
		}
	}()
	select {
	case at := <-ended:
		if took := at.Sub(began); took < 300*time.Millisecond || took > 3*time.Second {
			t.Fatalf("the program's side ended %s after it finished sending, want just past the linger of 300ms", took)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("a peer that kept sending kept its connection past the linger")
	}
	h.none()
}

// The linger is the peer's. The program on this machine takes as long as it
// likes over a reply to a peer that has finished sending.
func TestTheProgramIsNotHeldToTheLinger(t *testing.T) {
	h := newShared(t)
	h.shares.linger = 100 * time.Millisecond
	h.programs(func(conn *net.TCPConn) {
		defer conn.Close()
		asked, _ := io.ReadAll(conn)
		time.Sleep(600 * time.Millisecond)
		_, _ = io.WriteString(conn, "a late reply to "+string(asked))
	})
	h.apply(document(share("api", 8080, "approved")))

	conn := h.connect(nodeAddress, 8080)
	_ = conn.SetDeadline(time.Now().Add(5 * time.Second))
	if _, err := io.WriteString(conn, "a question\n"); err != nil {
		t.Fatal(err)
	}
	if err := conn.(*net.TCPConn).CloseWrite(); err != nil {
		t.Fatal(err)
	}
	if got, err := io.ReadAll(conn); err != nil || string(got) != "a late reply to a question\n" {
		t.Fatalf("the reply to a peer that had finished sending: %q, %v", got, err)
	}
}

// The gateway has the same once a runner's socket has finished: a socket that
// hangs up on a gateway that says nothing is not held open by it.
func TestTheGatewayHasOnlySoLongOnceTheSocketHasHungUp(t *testing.T) {
	h := newHarness(t)
	h.forwarder.linger = 500 * time.Millisecond
	ln, err := net.Listen("unix", h.socket)
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	defer os.Remove(h.socket)
	h.apply(document(vmrunner("approved", true)))

	gateway := h.connect()
	socket, err := ln.Accept()
	if err != nil {
		t.Fatal(err)
	}
	// The forwarder holds two connections for it: the gateway's and the
	// socket's.
	held := func() int {
		h.forwarder.mu.Lock()
		current := h.forwarder.current
		h.forwarder.mu.Unlock()
		current.mu.Lock()
		defer current.mu.Unlock()
		return len(current.conns)
	}
	began := time.Now()
	socket.Close()
	// The gateway is told that the socket has finished, and says nothing.
	_ = gateway.SetReadDeadline(time.Now().Add(5 * time.Second))
	if _, err := gateway.Read(make([]byte, 1)); err != io.EOF {
		t.Fatalf("the gateway read %v, want the end of what the socket sent", err)
	}
	// Inside the linger both are still held. (Not looked at on a machine too
	// busy to have got here in half of it.)
	if n, took := held(), time.Since(began); took < 250*time.Millisecond && n != 2 {
		t.Fatalf("%d connection(s) held %s after the socket hung up, want both inside the linger", n, took)
	}
	for held() != 0 {
		if time.Since(began) > 5*time.Second {
			t.Fatal("a silent gateway kept its connection after the socket hung up")
		}
		time.Sleep(10 * time.Millisecond)
	}
	if took := time.Since(began); took < 500*time.Millisecond {
		t.Fatalf("the gateway's connection was closed %s after the socket hung up, before the linger", took)
	}
}

// With no linger set, it is the one that is named.
func TestTheLingerIsThirtySecondsUnlessATestSetsOne(t *testing.T) {
	if lingerOr(0) != Linger || lingerOr(time.Second) != time.Second {
		t.Fatalf("no linger set gives %s, and one second gives %s", lingerOr(0), lingerOr(time.Second))
	}
	if (&Shares{}).most() != MaxSharePeerConnections || (&Shares{each: 3}).most() != 3 {
		t.Fatalf("no bound set gives each peer %d", (&Shares{}).most())
	}
}

const thirdAddress = "fd06:6e7:0:a::c"

func TestOnePeerAddressHasOnlySoManyConnections(t *testing.T) {
	if MaxSharePeerConnections != 256 || MaxSharePeerConnections*4 > MaxShareConnections {
		t.Fatalf("one peer may have %d of %d, want 256, and no more than a quarter of the whole", MaxSharePeerConnections, MaxShareConnections)
	}
	h := newShared(t)
	h.shares.each = 2
	h.apply(document(share("api", 8080, "approved"), share("ssh", 22, "approved")))

	// The count is over every port, and by the address the peer came from.
	first, second := h.connect(nodeAddress, 8080), h.connect(nodeAddress, 22)
	for _, conn := range []net.Conn{first, second} {
		if _, err := roundTrip(conn, "hello"); err != nil {
			t.Fatal(err)
		}
	}
	if !closed(h.connect(nodeAddress, 8080)) {
		t.Fatal("a third connection from one peer was held with two as the most it may have")
	}
	// Closed as it arrived: nobody was asked about it and nothing was dialled.
	if asked, dials := h.attributed(), h.dials(); len(asked) != 2 || len(dials) != 2 {
		t.Fatalf("the head was asked %d times and this machine dialled %d times, want two of each", len(asked), len(dials))
	}
	said := h.said()
	if last := said[len(said)-1]; !strings.Contains(last, "["+otherAddress+"]") ||
		!strings.Contains(last, "that address has 2 connections open already, which is the most one peer has at once") {
		t.Fatalf("log = %q", said)
	}

	// Another peer has its own two.
	for range 2 {
		if got, err := roundTrip(h.connectFrom(thirdAddress, nodeAddress, 8080), "other"); err != nil || got != "8080 OTHER\n" {
			t.Fatalf("another peer, with the first at its most: %q, %v", got, err)
		}
	}
	if !closed(h.connectFrom(thirdAddress, nodeAddress, 22)) {
		t.Fatal("the other peer was held past its own most")
	}

	// One of the first peer's ends, and it may have one more: no more than
	// that, and one that was turned away never counted.
	first.Close()
	h.carriedBy(nodeAddress, 8080)
	if !closed(h.connect(nodeAddress, 22)) {
		t.Fatal("a third connection was held after one ended and another took its place")
	}
	if got, err := roundTrip(second, "still"); err != nil || got != "22 STILL\n" {
		t.Fatalf("a connection that was open throughout: %q, %v", got, err)
	}
}

// When nothing is carried, nothing is counted against anybody.
func TestAPeerThatHasLeftIsNotCounted(t *testing.T) {
	h := newShared(t)
	h.shares.each = 1
	h.apply(document(share("api", 8080, "approved")))
	for range 5 {
		conn := h.carriedBy(nodeAddress, 8080)
		conn.Close()
	}
	h.none()
	deadline := time.Now().Add(5 * time.Second)
	for {
		h.shares.peers.Lock()
		counted := len(h.shares.from)
		h.shares.peers.Unlock()
		if counted == 0 {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("%d peer address(es) are still counted with nothing carried", counted)
		}
		time.Sleep(10 * time.Millisecond)
	}
}

func (h *shared) askedOfSelf() []netip.Addr {
	h.mu.Lock()
	defer h.mu.Unlock()
	return append([]netip.Addr(nil), h.selves...)
}

// A connection the node makes to its own address never crossed the head's
// rules, and the head attributes it to the node. It is closed before the head
// is asked and before anything is dialled.
func TestAConnectionFromThisNodesOwnAddressIsNotCarried(t *testing.T) {
	h := newShared(t)
	h.own = []string{nodeAddress, "fd06:6e7:0:b::5"}
	h.apply(document(share("api", 8080, "approved")))

	for _, own := range h.own {
		conn := h.connectFrom(own, nodeAddress, 8080)
		_, _ = io.WriteString(conn, "hello\n")
		if !closed(conn) {
			t.Fatalf("a connection from %s, this node's own address, was not closed", own)
		}
	}
	if asked, dials := h.attributed(), h.dials(); len(asked) != 0 || len(dials) != 0 {
		t.Fatalf("the head was asked %d times and this machine dialled %d times for the node itself", len(asked), len(dials))
	}
	said := h.said()
	if last := said[len(said)-1]; !strings.Contains(last, "fd06:6e7:0:b::5 is this node's own address, and a share is for its peers") {
		t.Fatalf("log = %q", said)
	}
	// It is the peer's address that is asked about, and not the listener's.
	if asked := h.askedOfSelf(); len(asked) != 2 || asked[0].String() != nodeAddress || asked[1].String() != "fd06:6e7:0:b::5" {
		t.Fatalf("the node was asked whether it holds %v", asked)
	}

	// A peer is carried as before.
	if got, err := roundTrip(h.connect(nodeAddress, 8080), "hello"); err != nil || got != "8080 HELLO\n" {
		t.Fatalf("a peer after the node itself was refused: %q, %v", got, err)
	}
}

// A node that cannot say which addresses are its own carries nothing.
func TestNothingIsCarriedWhenTheNodeCannotSayWhatItHolds(t *testing.T) {
	h := newShared(t)
	h.unsure = errors.New("the engine is not up")
	h.apply(document(share("api", 8080, "approved")))
	if !closed(h.connect(nodeAddress, 8080)) {
		t.Fatal("a connection was carried though the node could not say whether the peer is itself")
	}
	said := h.said()
	if last := said[len(said)-1]; !strings.Contains(last, "could not tell whether "+otherAddress+" is this node's own address: the engine is not up") {
		t.Fatalf("log = %q", said)
	}

	h.mu.Lock()
	h.unsure = nil
	h.mu.Unlock()
	h.shares.Self = nil
	if !closed(h.connect(nodeAddress, 8080)) {
		t.Fatal("a connection was carried with nothing to say which addresses are the node's own")
	}
	if asked, dials := h.attributed(), h.dials(); len(asked) != 0 || len(dials) != 0 {
		t.Fatalf("the head was asked %d times and this machine dialled %d times", len(asked), len(dials))
	}
}

// A share ends though the program on this machine has stopped reading. The
// carrier is then inside a write to the program that will never return on its
// own, and only closing the program's side ends it. Until it ends, Apply does
// not return, and the daemon takes no later document.
func TestAShareEndsThoughTheProgramHasStoppedReading(t *testing.T) {
	h := newShared(t)
	// A program that accepts and never reads. Its buffers are set, and small:
	// one the system sizes for itself grows while nothing is read, and lets a
	// write through after a few seconds.
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			_ = conn.(*net.TCPConn).SetReadBuffer(4 << 10)
			t.Cleanup(func() { conn.Close() })
		}
	}()
	h.program = func(uint16) (net.Conn, error) {
		conn, err := net.Dial("tcp", ln.Addr().String())
		if err == nil {
			_ = conn.(*net.TCPConn).SetWriteBuffer(4 << 10)
		}
		return conn, err
	}
	h.apply(document(share("api", 8080, "approved")))

	peer := h.connect(nodeAddress, 8080)
	block := make([]byte, 64<<10)
	// Until nothing more goes in: three writes in a row that take no byte.
	// One that takes none can be the carrier catching up.
	for stalled := 0; stalled < 3; {
		_ = peer.SetWriteDeadline(time.Now().Add(300 * time.Millisecond))
		if n, _ := peer.Write(block); n == 0 {
			stalled++
		} else {
			stalled = 0
		}
	}

	withdrawn := make(chan struct{})
	go func() { h.apply(document()); close(withdrawn) }()
	select {
	case <-withdrawn:
	case <-time.After(5 * time.Second):
		t.Fatal("the share did not finish ending while the program was not reading")
	}
	h.none()
}

// A port is carried once, at the first address the document gives this node
// in the service's organization, however many services name it.
func TestAPortIsCarriedOnceAtTheFirstAddressInItsOrganization(t *testing.T) {
	h := newShared(t)
	twice := document(share("api", 8080, "approved"), share("ssh", 8080, "approved"), share("desk", 8080, "approved"))
	// A second address in the same organization, after the first.
	twice.Grants = append(twice.Grants, twice.Grants[1])
	twice.Grants[2].Address = "fd06:6e7:0:a::77"
	h.apply(twice)

	want := netip.MustParseAddrPort("[" + nodeAddress + "]:8080")
	if binds := h.binds(); len(binds) != 1 || binds[0] != want {
		t.Fatalf("bound %v, want %s once", binds, want)
	}
	if said := h.said(); len(said) != 1 {
		t.Fatalf("log = %q, want one line for one port", said)
	}
	if targets, left := h.shares.targets(twice); len(targets) != 1 || left != 0 {
		t.Fatalf("%d targets and %d left over for one port named three times", len(targets), left)
	}
}

func manyPorts(n int) *config.Document {
	services := make([]config.Service, 0, n)
	// From the top down, so that the order carried is not the order given.
	for port := n; port >= 1; port-- {
		services = append(services, share("api", port, "approved"))
	}
	return document(services...)
}

func TestOnlySoManyPortsAreCarried(t *testing.T) {
	if MaxSharedPorts != 256 {
		t.Fatalf("a node carries %d ports, want 256", MaxSharedPorts)
	}
	h := newShared(t)
	h.apply(manyPorts(MaxSharedPorts + 3))

	binds := h.binds()
	if len(binds) != MaxSharedPorts {
		t.Fatalf("%d ports were bound, want %d", len(binds), MaxSharedPorts)
	}
	for i, bound := range binds {
		if want := netip.AddrPortFrom(netip.MustParseAddr(nodeAddress), uint16(i+1)); bound != want {
			t.Fatalf("bind %d was %s, want %s: the first in address and port order", i, bound, want)
		}
	}
	const line = "share: 259 ports are shared, and the 256 first in address and port order are carried; the other 3 are not"
	count := func() (n int) {
		for _, said := range h.said() {
			if said == line {
				n++
			}
		}
		return n
	}
	if count() != 1 {
		t.Fatalf("the log should say once that not every port is carried:\n%s", strings.Join(h.said()[:3], "\n"))
	}

	// Said once, and not on every poll.
	h.apply(manyPorts(MaxSharedPorts + 3))
	if count() != 1 || len(h.binds()) != MaxSharedPorts {
		t.Fatalf("the same document again: said %d times, %d binds", count(), len(h.binds()))
	}
	// Said again when it changes, and not at all when everything is carried.
	h.apply(manyPorts(MaxSharedPorts + 1))
	if said := h.said(); !strings.Contains(said[len(said)-1], "257 ports are shared") || !strings.Contains(said[len(said)-1], "the other 1 are not") {
		t.Fatalf("log = %q", said[len(said)-1])
	}
	before := len(h.said())
	h.apply(manyPorts(MaxSharedPorts))
	for _, said := range h.said()[before:] {
		if strings.Contains(said, "ports are shared") {
			t.Fatalf("with every port carried the log says %q", said)
		}
	}
	if got, err := roundTrip(h.connect(nodeAddress, uint16(MaxSharedPorts)), "last"); err != nil || got != "256 LAST\n" {
		t.Fatalf("the last port carried: %q, %v", got, err)
	}
}

// Every poll looks through the document's services with the lock held. A
// document with every port there is in it is looked through in the time it
// takes to read it once.
func TestADocumentThatSharesEveryPortIsReadOnce(t *testing.T) {
	everything := manyPorts(65535)
	elsewhere := share("ssh", 22, "approved")
	elsewhere.Org = "elsewhere"
	everything.Services = append(everything.Services, elsewhere)
	s := &Shares{}

	began := time.Now()
	targets, left := s.targets(everything)
	took := time.Since(began)
	if len(targets) != MaxSharedPorts || left != 65536-MaxSharedPorts {
		t.Fatalf("%d targets and %d left over, want %d and %d", len(targets), left, MaxSharedPorts, 65536-MaxSharedPorts)
	}
	// The other organization's address sorts after this one's, so its port is
	// among the ones left over, and the first carried is this address's 1.
	if first := targets[0]; first.address.String() != nodeAddress || first.port != 1 {
		t.Fatalf("the first target is [%s]:%d", first.address, first.port)
	}
	// Compared one with every other, this took four seconds.
	if took > time.Second {
		t.Fatalf("looking through 65,536 services took %s", took)
	}
}

// The port on this machine is dialled at an address, and at these two.
func TestThePortOnThisMachineIsDialledAtLoopbackAddresses(t *testing.T) {
	want := []netip.Addr{netip.MustParseAddr("127.0.0.1"), netip.MustParseAddr("::1")}
	if len(loopbacks) != len(want) {
		t.Fatalf("a port on this machine is dialled at %v, want %v", loopbacks, want)
	}
	for i, at := range loopbacks {
		if at != want[i] || !at.IsLoopback() {
			t.Fatalf("a port on this machine is dialled at %v, want %v", loopbacks, want)
		}
	}
}
