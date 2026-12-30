package forward

import (
	"errors"
	"io"
	"net"
	"os"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/carry"
)

// half is a connection that can end its sending half alone.
type half interface {
	net.Conn
	CloseWrite() error
}

// pair is two ends of one TCP connection over loopback.
func pair(t *testing.T) (*net.TCPConn, *net.TCPConn) {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	near, err := net.Dial("tcp", ln.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	far, err := ln.Accept()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { near.Close(); far.Close() })
	return near.(*net.TCPConn), far.(*net.TCPConn)
}

// all reads conn to its end, and gives up after a while with what it has.
func all(t *testing.T, conn net.Conn) string {
	t.Helper()
	_ = conn.SetReadDeadline(time.Now().Add(5 * time.Second))
	got, err := io.ReadAll(conn)
	if err != nil {
		t.Fatalf("reading to the end: %q, then %v", got, err)
	}
	return string(got)
}

// asksThenListens is the exchange that needs one direction to end alone: the
// first side says all it has, ends its sending half, and only then is it
// answered. `ssh host command < file` is the first side being the peer; a
// program that announces itself and then only listens is the first side being
// the one on this machine.
func asksThenListens(t *testing.T, first, second half) {
	t.Helper()
	if _, err := io.WriteString(first, "all there is to ask"); err != nil {
		t.Fatal(err)
	}
	if err := first.CloseWrite(); err != nil {
		t.Fatal(err)
	}
	if got := all(t, second); got != "all there is to ask" {
		t.Fatalf("the other side read %q", got)
	}
	// The other side answers only now, having read to the end.
	if _, err := io.WriteString(second, "the answer"); err != nil {
		t.Fatalf("answering after the asker finished: %v", err)
	}
	if err := second.Close(); err != nil {
		t.Fatal(err)
	}
	if got := all(t, first); got != "the answer" {
		t.Fatalf("the side that finished sending first read %q, want the answer", got)
	}
}

func ended(t *testing.T, done <-chan struct{}) {
	t.Helper()
	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Fatal("the copy did not end")
	}
}

func TestASideThatHasFinishedSendingStillGetsTheReply(t *testing.T) {
	for name, peerFirst := range map[string]bool{
		"the peer finishes first":                    true,
		"the program on this machine finishes first": false,
	} {
		t.Run(name, func(t *testing.T) {
			peer, peerHere := pair(t)
			program, localHere := pair(t)
			done := make(chan struct{})
			go func() { carry.Both(t.Context(), localHere, peerHere, nil, time.Minute); close(done) }()

			if peerFirst {
				asksThenListens(t, peer, program)
			} else {
				asksThenListens(t, program, peer)
			}
			ended(t, done)
			// Both are closed once both directions have ended.
			for what, conn := range map[string]net.Conn{"the peer's": peerHere, "this machine's": localHere} {
				if _, err := conn.Write([]byte("x")); !errors.Is(err, net.ErrClosed) {
					t.Fatalf("%s connection after both directions ended: %v, want it closed", what, err)
				}
			}
		})
	}
}

// broken is a connection whose reads fail.
type broken struct{ net.Conn }

func (broken) Read([]byte) (int, error) { return 0, errors.New("connection reset by peer") }

// A direction that ends with an error is not one side having finished: the
// other direction is not waited for.
func TestADirectionThatFailsEndsBoth(t *testing.T) {
	for name, peerFails := range map[string]bool{"the peer's fails": true, "this machine's fails": false} {
		t.Run(name, func(t *testing.T) {
			idle, here := pair(t)
			_, other := pair(t)
			failing := broken{other}

			done := make(chan struct{})
			go func() {
				if peerFails {
					carry.Both(t.Context(), here, failing, nil, time.Minute)
				} else {
					carry.Both(t.Context(), failing, here, nil, time.Minute)
				}
				close(done)
			}()
			ended(t, done)
			// The side that did nothing wrong, and has said nothing, is
			// closed in both directions, and not told that there is no more.
			wasReset(t, idle)
			if _, err := here.Write([]byte("x")); !errors.Is(err, net.ErrClosed) {
				t.Fatalf("the other connection: %v, want it closed", err)
			}
		})
	}
}

// wasReset fails the test unless all there is to read on conn is an error.
func wasReset(t *testing.T, conn net.Conn) {
	t.Helper()
	_ = conn.SetReadDeadline(time.Now().Add(5 * time.Second))
	got, err := io.ReadAll(conn)
	if err == nil || errors.Is(err, os.ErrDeadlineExceeded) || len(got) != 0 {
		t.Fatalf("read %q and then %v (nil is the end of the stream), want a reset", got, err)
	}
}

// breaks closes conn with a reset.
func breaks(t *testing.T, conn net.Conn) {
	t.Helper()
	if err := conn.(*net.TCPConn).SetLinger(0); err != nil {
		t.Fatal(err)
	}
	_ = conn.Close()
}

// Through a share, the peer of a program that breaks is reset, and so is the
// program of a peer that does.
func TestASideOfAShareWhoseOtherSideBreaksIsReset(t *testing.T) {
	for name, programBreaks := range map[string]bool{"the program breaks": true, "the peer breaks": false} {
		t.Run(name, func(t *testing.T) {
			h := newShared(t)
			programs := make(chan *net.TCPConn, 1)
			h.programs(func(conn *net.TCPConn) { programs <- conn })
			h.apply(document(share("api", 8080, "approved")))

			peer := h.connect(nodeAddress, 8080)
			program := <-programs
			defer program.Close()
			for _, way := range [][2]net.Conn{{peer, program}, {program, peer}} {
				if _, err := io.WriteString(way[0], "part"); err != nil {
					t.Fatal(err)
				}
				_ = way[1].SetReadDeadline(time.Now().Add(5 * time.Second))
				if _, err := io.ReadFull(way[1], make([]byte, 4)); err != nil {
					t.Fatal(err)
				}
			}
			if programBreaks {
				breaks(t, program)
				wasReset(t, peer)
			} else {
				breaks(t, peer)
				wasReset(t, program)
			}
			h.none()
		})
	}
}

// A share that ends resets both sides of a connection that is open through it:
// neither has ended its stream.
func TestAShareThatEndsResetsBothSides(t *testing.T) {
	h := newShared(t)
	programs := make(chan *net.TCPConn, 1)
	h.programs(func(conn *net.TCPConn) { programs <- conn })
	h.apply(document(share("api", 8080, "approved")))

	peer := h.connect(nodeAddress, 8080)
	program := <-programs
	defer program.Close()
	// Something through it, so that it is carried and not only accepted.
	if _, err := io.WriteString(peer, "part"); err != nil {
		t.Fatal(err)
	}
	_ = program.SetReadDeadline(time.Now().Add(5 * time.Second))
	if _, err := io.ReadFull(program, make([]byte, 4)); err != nil {
		t.Fatal(err)
	}
	h.apply(document())
	wasReset(t, peer)
	wasReset(t, program)
	h.none()
}

// Through a forward, a gateway that breaks ends the program's connection. A
// Unix socket has no reset to send, so the program reads an end.
func TestAForwardWhoseGatewayBreaksEndsItsProgram(t *testing.T) {
	h := newHarness(t)
	ln, err := net.Listen("unix", h.socket)
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	defer os.Remove(h.socket)
	h.apply(document(vmrunner("approved", true)))

	gateway := h.connect()
	program, err := ln.Accept()
	if err != nil {
		t.Fatal(err)
	}
	defer program.Close()
	breaks(t, gateway)
	if !closed(program) {
		t.Fatal("the program's connection is open, and its gateway broke")
	}
}

// A connection that cannot end one direction alone (net.Pipe cannot) ends
// both when either does, as before.
func TestAConnectionThatCannotEndOneDirectionEndsBoth(t *testing.T) {
	peer, peerHere := pair(t)
	program, localHere := net.Pipe()
	defer program.Close()
	done := make(chan struct{})
	go func() { carry.Both(t.Context(), localHere, peerHere, nil, time.Minute); close(done) }()

	if err := peer.CloseWrite(); err != nil {
		t.Fatal(err)
	}
	ended(t, done)
	_ = program.SetReadDeadline(time.Now().Add(5 * time.Second))
	if _, err := program.Read(make([]byte, 1)); !errors.Is(err, io.EOF) {
		t.Fatalf("the program's connection: %v, want it ended", err)
	}
}

// The same through each carrier, where the connections are the ones it
// accepted and dialled.
func TestThePeerOfAShareCanFinishSendingAndStillBeAnswered(t *testing.T) {
	for name, peerFirst := range map[string]bool{
		"the peer finishes first":                    true,
		"the program on this machine finishes first": false,
	} {
		t.Run(name, func(t *testing.T) {
			h := newShared(t)
			ln, err := net.Listen("tcp", "127.0.0.1:0")
			if err != nil {
				t.Fatal(err)
			}
			defer ln.Close()
			h.program = func(uint16) (net.Conn, error) { return net.Dial("tcp", ln.Addr().String()) }
			h.apply(document(share("ssh", 22, "approved")))

			peer := h.connect(nodeAddress, 22).(*net.TCPConn)
			program, err := ln.Accept()
			if err != nil {
				t.Fatal(err)
			}
			defer program.Close()
			if peerFirst {
				asksThenListens(t, peer, program.(*net.TCPConn))
			} else {
				asksThenListens(t, program.(*net.TCPConn), peer)
			}
		})
	}
}

func TestTheGatewayCanFinishSendingAndStillBeAnswered(t *testing.T) {
	for name, gatewayFirst := range map[string]bool{
		"the gateway finishes first": true,
		"the socket finishes first":  false,
	} {
		t.Run(name, func(t *testing.T) {
			h := newHarness(t)
			ln, err := net.Listen("unix", h.socket)
			if err != nil {
				t.Fatal(err)
			}
			defer ln.Close()
			defer os.Remove(h.socket)
			h.apply(document(vmrunner("approved", true)))

			gateway := h.connect().(*net.TCPConn)
			socket, err := ln.Accept()
			if err != nil {
				t.Fatal(err)
			}
			defer socket.Close()
			// A unix connection ends one direction the way a TCP one does.
			if gatewayFirst {
				asksThenListens(t, gateway, socket.(half))
			} else {
				asksThenListens(t, socket.(half), gateway)
			}
		})
	}
}

// A share that ends closes what is not carried yet. What is carried is ended by
// its context, and its holder closes neither side.
func TestWhatAShareCarriesIsNotClosedByItsHolder(t *testing.T) {
	h := newShared(t)
	h.apply(document(share("api", 8080, "approved")))
	peer := h.connect(nodeAddress, 8080)
	if _, err := roundTrip(peer, "hello"); err != nil {
		t.Fatal(err)
	}
	for _, b := range h.shares.bound {
		b.closeAll()
	}
	if got, err := roundTrip(peer, "still"); err != nil || got != "8080 STILL\n" {
		t.Errorf("after its holder closed what it closes: %q, %v", got, err)
	}
}
