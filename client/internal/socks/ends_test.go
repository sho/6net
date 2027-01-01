package socks

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
)

// peers stands in for the node, and for the peers it reaches: each connection
// it makes is one of the system's, and its far end is in far.
type peers struct {
	t   *testing.T
	ln  net.Listener
	far chan *net.TCPConn
}

func newPeers(t *testing.T) *peers {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	p := &peers{t: t, ln: ln, far: make(chan *net.TCPConn, 16)}
	var accepted []net.Conn
	go func() {
		defer close(p.far)
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			accepted = append(accepted, conn)
			p.far <- conn.(*net.TCPConn)
		}
	}()
	// Every far end is closed, also one that the test did not wait for.
	t.Cleanup(func() {
		ln.Close()
		for range p.far {
		}
		for _, conn := range accepted {
			conn.Close()
		}
	})
	return p
}

func (p *peers) dial(ctx context.Context, _ netip.AddrPort) (net.Conn, error) {
	return (&net.Dialer{}).DialContext(ctx, "tcp", p.ln.Addr().String())
}

// onEach has test run with the proxy on a loopback port and on a unix socket.
func onEach(t *testing.T, test func(t *testing.T, node *peers, proxy *Proxy, network, address string)) {
	for _, network := range []string{"tcp", "unix"} {
		t.Run(network, func(t *testing.T) {
			spec := Spec{Network: network, Address: "127.0.0.1:0"}
			if network == "unix" {
				spec.Address = filepath.Join(short(t), "s")
			}
			node := newPeers(t)
			proxy, err := Start(spec, node.dial, nil)
			if err != nil {
				t.Fatal(err)
			}
			t.Cleanup(proxy.Close)
			address := spec.Address
			if network == "tcp" {
				address = fmt.Sprintf("127.0.0.1:%d", proxy.Port())
			}
			test(t, node, proxy, network, address)
		})
	}
}

func tell(t *testing.T, conn net.Conn, what string) {
	t.Helper()
	if _, err := io.WriteString(conn, what); err != nil {
		t.Fatal(err)
	}
}

// takes reads exactly what is said to conn.
func takes(t *testing.T, conn net.Conn, want string) {
	t.Helper()
	_ = conn.SetReadDeadline(time.Now().Add(10 * time.Second))
	got := make([]byte, len(want))
	if _, err := io.ReadFull(conn, got); err != nil || string(got) != want {
		t.Fatalf("%q was read, and %v, want %q", got, err, want)
	}
}

// ends is all there is still to read on conn, and what it ended with: nil is
// the end of the stream.
func ends(t *testing.T, conn net.Conn) (string, error) {
	t.Helper()
	_ = conn.SetReadDeadline(time.Now().Add(10 * time.Second))
	got, err := io.ReadAll(conn)
	if errors.Is(err, os.ErrDeadlineExceeded) {
		t.Fatalf("nothing ended the stream after %q", got)
	}
	return string(got), err
}

func breaks(t *testing.T, conn net.Conn) {
	t.Helper()
	if err := conn.(*net.TCPConn).SetLinger(0); err != nil {
		t.Fatal(err)
	}
	_ = conn.Close()
}

// A program that has finished sending is still answered, and what it said with
// its request, before it was answered, comes first.
func TestAProgramCanFinishSendingAndStillBeAnswered(t *testing.T) {
	onEach(t, func(t *testing.T, node *peers, _ *Proxy, network, address string) {
		program, err := net.Dial(network, address)
		if err != nil {
			t.Fatal(err)
		}
		defer program.Close()
		request, err := asking(peer)
		if err != nil {
			t.Fatal(err)
		}
		tell(t, program, "\x05\x01\x00"+string(request)+"early, ")
		takes(t, program, "\x05\x00"+"\x05\x00\x00\x01\x7f\x00\x00\x01")
		_, _ = io.ReadFull(program, make([]byte, 2))
		far := <-node.far
		tell(t, program, "and late")
		if err := program.(interface{ CloseWrite() error }).CloseWrite(); err != nil {
			t.Fatal(err)
		}
		if got, err := ends(t, far); err != nil || got != "early, and late" {
			t.Fatalf("the peer read %q, %v", got, err)
		}
		tell(t, far, "the answer")
		_ = far.Close()
		if got, err := ends(t, program); err != nil || got != "the answer" {
			t.Errorf("the program read %q, %v", got, err)
		}
	})
}

// So has a peer that has finished first.
func TestAPeerCanFinishSendingAndStillBeToldMore(t *testing.T) {
	onEach(t, func(t *testing.T, node *peers, _ *Proxy, network, address string) {
		program, err := through(t, network, address, "", peer)
		if err != nil {
			t.Fatal(err)
		}
		far := <-node.far
		tell(t, far, "all of it")
		_ = far.CloseWrite()
		if got, err := ends(t, program); err != nil || got != "all of it" {
			t.Fatalf("the program read %q, %v", got, err)
		}
		tell(t, program, "thank you")
		_ = program.Close()
		if got, err := ends(t, far); err != nil || got != "thank you" {
			t.Errorf("the peer read %q, %v", got, err)
		}
	})
}

// A side that breaks is told to the other as a break. A unix socket has none,
// and a program behind one reads the end of the stream.
func TestABreakIsToldAsABreak(t *testing.T) {
	onEach(t, func(t *testing.T, node *peers, _ *Proxy, network, address string) {
		program, err := through(t, network, address, "", peer)
		if err != nil {
			t.Fatal(err)
		}
		far := <-node.far
		tell(t, far, "a part")
		takes(t, program, "a part")
		breaks(t, far)
		got, err := ends(t, program)
		if got != "" || (err != nil) != (network == "tcp") {
			t.Errorf("the program read %q and then %v", got, err)
		}
		if network == "unix" {
			return
		}

		if program, err = through(t, network, address, "", peer); err != nil {
			t.Fatal(err)
		}
		far = <-node.far
		tell(t, program, "a part")
		takes(t, far, "a part")
		breaks(t, program)
		if got, err := ends(t, far); got != "" || err == nil {
			t.Errorf("the peer read %q and then %v, want a reset", got, err)
		}
	})
}

// When the proxy is closed, which is when the client stops, both sides of what
// it carries are reset, and so is a program that has not got that far. Close
// returns once all of it is over.
func TestClosingItResetsWhatIsOpen(t *testing.T) {
	onEach(t, func(t *testing.T, node *peers, proxy *Proxy, network, address string) {
		program, err := through(t, network, address, "", peer)
		if err != nil {
			t.Fatal(err)
		}
		far := <-node.far
		tell(t, far, "a part")
		takes(t, program, "a part")

		// One whose peer has finished has a whole stream, and keeps it.
		whole, err := through(t, network, address, "", peer)
		if err != nil {
			t.Fatal(err)
		}
		finished := <-node.far
		tell(t, finished, "all of it")
		_ = finished.CloseWrite()
		if got, err := ends(t, whole); err != nil || got != "all of it" {
			t.Fatalf("a program read %q, %v", got, err)
		}

		greeted, err := net.Dial(network, address)
		if err != nil {
			t.Fatal(err)
		}
		defer greeted.Close()
		if err := greet(greeted, ""); err != nil {
			t.Fatal(err)
		}

		began := time.Now()
		proxy.Close()
		if took := time.Since(began); took > 5*time.Second {
			t.Errorf("it took %s to close", took)
		}
		if left := count(proxy); left != 0 {
			t.Errorf("%d clients are left when it is closed", left)
		}
		for name, conn := range map[string]net.Conn{"a program": program, "one that has only greeted": greeted} {
			if got, err := ends(t, conn); got != "" || (err != nil) != (network == "tcp") {
				t.Errorf("%s read %q and then %v", name, got, err)
			}
		}
		for name, conn := range map[string]net.Conn{"the peer": far, "the one that had finished": finished} {
			if got, err := ends(t, conn); got != "" || err == nil {
				t.Errorf("%s read %q and then %v, want a reset", name, got, err)
			}
		}
	})
}

// A program whose peer is being reached when the proxy is closed is reset, and
// so is a peer that is reached all the same.
func TestClosingItEndsADial(t *testing.T) {
	for name, reaches := range map[string]bool{"the dial is given up": false, "the peer is reached": true} {
		t.Run(name, func(t *testing.T) {
			node, dialling := newPeers(t), make(chan struct{})
			proxy, err := Start(Spec{Network: "tcp", Address: "127.0.0.1:0"}, func(ctx context.Context, dst netip.AddrPort) (net.Conn, error) {
				close(dialling)
				<-ctx.Done()
				if reaches {
					return node.dial(context.Background(), dst)
				}
				return nil, ctx.Err()
			}, nil)
			if err != nil {
				t.Fatal(err)
			}
			program := silent(t, fmt.Sprintf("127.0.0.1:%d", proxy.Port()))
			if err := greet(program, ""); err != nil {
				t.Fatal(err)
			}
			request, _ := asking(peer)
			tell(t, program, string(request))
			<-dialling
			proxy.Close()
			if got, err := ends(t, program); got != "" || err == nil {
				t.Errorf("the program read %q and then %v, want a reset", got, err)
			}
			if !reaches {
				return
			}
			if got, err := ends(t, <-node.far); got != "" || err == nil {
				t.Errorf("the peer read %q and then %v, want a reset", got, err)
			}
		})
	}
}

// Over two nodes: a peer hears the end of what a program said and answers it,
// and each side is told of the other's break, and of the proxy's closing.
func TestOverTheOverlayEachSideIsToldHowTheOtherEnded(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
	defer cancel()
	at, from := netip.MustParseAddr("fd06:6e7:0:1::a"), netip.MustParseAddr("fd06:6e7:0:1::b")
	other, here, _ := tsnodetest.Pair(t, ctx, at, from)
	here.SetGrants([]tsnode.Grant{{Org: "acme", Address: from}})
	ln, err := other.Listen(at, 8080)
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	proxy, err := Start(Spec{Network: "tcp", Address: "127.0.0.1:0"}, here.DialPeer, t.Logf)
	if err != nil {
		t.Fatal(err)
	}
	defer proxy.Close()
	open := func() (program, far net.Conn) {
		t.Helper()
		program, err := through(t, "tcp", fmt.Sprintf("127.0.0.1:%d", proxy.Port()), "", netip.AddrPortFrom(at, 8080).String())
		if err != nil {
			t.Fatal(err)
		}
		if far, err = ln.Accept(); err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { far.Close() })
		tell(t, program, "a question")
		takes(t, far, "a question")
		return program, far
	}

	program, far := open()
	_ = program.(*net.TCPConn).CloseWrite()
	if got, err := ends(t, far); err != nil || got != "" {
		t.Fatalf("the peer read %q, %v", got, err)
	}
	tell(t, far, "the answer")
	_ = far.Close()
	if got, err := ends(t, program); err != nil || got != "the answer" {
		t.Errorf("the program read %q, %v", got, err)
	}

	program, far = open()
	tell(t, far, "a part")
	takes(t, program, "a part")
	if err := far.(interface{ Reset() error }).Reset(); err != nil {
		t.Fatal(err)
	}
	if got, err := ends(t, program); got != "" || err == nil {
		t.Errorf("the program read %q and then %v, want a reset", got, err)
	}

	program, far = open()
	breaks(t, program)
	if got, err := ends(t, far); got != "" || err == nil {
		t.Errorf("the peer read %q and then %v, want a reset", got, err)
	}

	program, far = open()
	proxy.Close()
	if got, err := ends(t, program); got != "" || err == nil {
		t.Errorf("when the proxy closed the program read %q and then %v, want a reset", got, err)
	}
	if got, err := ends(t, far); got != "" || err == nil {
		t.Errorf("when the proxy closed the peer read %q and then %v, want a reset", got, err)
	}
}
