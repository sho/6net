package forward

import (
	"errors"
	"io"
	"net"
	"os"
	"testing"
	"time"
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
			go func() { both(localHere, peerHere, time.Minute); close(done) }()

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
					both(here, failing, time.Minute)
				} else {
					both(failing, here, time.Minute)
				}
				close(done)
			}()
			ended(t, done)
			// The side that did nothing wrong, and has said nothing, is
			// closed in both directions, not only told there is no more.
			if got := all(t, idle); got != "" {
				t.Fatalf("the other side read %q", got)
			}
			if _, err := here.Write([]byte("x")); !errors.Is(err, net.ErrClosed) {
				t.Fatalf("the other connection: %v, want it closed", err)
			}
		})
	}
}

// A connection that cannot end one direction alone (net.Pipe cannot) ends
// both when either does, as before.
func TestAConnectionThatCannotEndOneDirectionEndsBoth(t *testing.T) {
	peer, peerHere := pair(t)
	program, localHere := net.Pipe()
	defer program.Close()
	done := make(chan struct{})
	go func() { both(localHere, peerHere, time.Minute); close(done) }()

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
