package tsnode

import (
	"context"
	"errors"
	"io"
	"net"
	"strings"
	"sync"
	"testing"
	"time"

	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv6"
)

// opened is each way this node comes to hold a connection, with its far end:
// in its own stack, and over the kernel, where it dialled it and where a
// listener of its accepted it.
var opened = map[string]func(t *testing.T, s *standing) (near, far net.Conn){
	"its own stack, dialled": func(t *testing.T, s *standing) (net.Conn, net.Conn) {
		conn, far := newInMemory(t).dial()
		return s.holdDialled(conn, fl(device, peer, 9301), true), far
	},
	"its own stack, accepted": func(t *testing.T, s *standing) (net.Conn, net.Conn) {
		m := newInMemory(t)
		inner := m.listen(servicePort + 1)
		ln := accepted{Listener: resettables{Listener: inner, stack: m.stack}, set: s}
		got := make(chan net.Conn, 1)
		go func() {
			if conn, err := ln.Accept(); err == nil {
				got <- conn
			}
		}()
		ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
		defer cancel()
		far, err := gonet.DialTCPWithBind(ctx, m.stack, m.at(callersPort), m.at(servicePort+1), ipv6.ProtocolNumber)
		if err != nil {
			t.Fatal(err)
		}
		return accepts(t, got, far)
	},
	"a kernel interface, dialled": func(t *testing.T, s *standing) (net.Conn, net.Conn) {
		conn, far := pair(t)
		return s.holdDialled(conn, fl(device, peer, 9301), true), far
	},
	"a kernel interface, accepted": func(t *testing.T, s *standing) (net.Conn, net.Conn) {
		inner, err := net.Listen("tcp", "127.0.0.1:0")
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { inner.Close() })
		ln := accepted{Listener: inner, set: s}
		got := make(chan net.Conn, 1)
		go func() {
			if conn, err := ln.Accept(); err == nil {
				got <- conn
			}
		}()
		far, err := net.Dial("tcp", inner.Addr().String())
		if err != nil {
			t.Fatal(err)
		}
		return accepts(t, got, far)
	},
}

func accepts(t *testing.T, got <-chan net.Conn, far net.Conn) (net.Conn, net.Conn) {
	t.Helper()
	t.Cleanup(func() { far.Close() })
	select {
	case near := <-got:
		t.Cleanup(func() { near.Close() })
		return near, far
	case <-time.After(10 * time.Second):
		t.Fatal("the listener accepted nothing")
		return nil, nil
	}
}

// withdraw takes every rule away and lets the grace pass.
func (s *standing) withdraw(t *testing.T, clock *clock) {
	t.Helper()
	s.learn(rules(t))
	clock.pass(Grace)
	s.sweep()
	if s.count() != 0 {
		t.Fatal("the connection is still in the record")
	}
}

// has reads want from conn.
func has(t *testing.T, conn net.Conn, want string) {
	t.Helper()
	got := make([]byte, len(want))
	_ = conn.SetReadDeadline(time.Now().Add(10 * time.Second))
	if _, err := io.ReadFull(conn, got); err != nil || string(got) != want {
		t.Fatalf("read %q and %v, want %q", got, err, want)
	}
}

// A connection closed because access was withdrawn is reset, however the node
// came to hold it and whatever its far end is doing: the far end reads what
// had reached it and then an error, and never the end of a stream that nobody
// ended. The program that holds it is told why.
func TestAWithdrawalResetsAConnectionWhoseProgramHadNotEndedItsSide(t *testing.T) {
	for name, open := range opened {
		t.Run(name+", its far end reading", func(t *testing.T) {
			s, clock := record()
			near, far := open(t, s)
			// All of it has reached the far end once the first of it has: it
			// is one segment.
			if _, err := near.Write([]byte("part of an answer")); err != nil {
				t.Fatal(err)
			}
			has(t, far, "part")
			s.withdraw(t, clock)

			got, err := readsAll(far)
			if got != " of an answer" || err == nil || isATimeout(err) {
				t.Errorf("the far end read %q and then %v (nil is the end of the stream), want the rest and a reset", got, err)
			}
			if _, err := near.Read(make([]byte, 1)); !errors.Is(err, ErrWithdrawn) {
				t.Errorf("a read at this end gave %v, want %v", err, ErrWithdrawn)
			}
			if _, err := near.Write([]byte(".")); !errors.Is(err, ErrWithdrawn) {
				t.Errorf("a write at this end gave %v, want %v", err, ErrWithdrawn)
			}
		})

		t.Run(name+", its far end only writing", func(t *testing.T) {
			s, clock := record()
			near, far := open(t, s)
			if _, err := far.Write([]byte("a question")); err != nil {
				t.Fatal(err)
			}
			has(t, near, "a question")
			s.withdraw(t, clock)

			_ = far.SetWriteDeadline(time.Now().Add(10 * time.Second))
			for {
				if _, err := far.Write([]byte(".")); err != nil {
					if isATimeout(err) {
						t.Errorf("the far end's writing ended with %v, want that the connection is over", err)
					}
					return
				}
				time.Sleep(time.Millisecond)
			}
		})
	}
}

// A connection whose program had ended its side is closed the ordinary way:
// what it said is whole, and its far end reads all of it and its end.
func TestAWithdrawalDoesNotCutAnAnswerThatEnded(t *testing.T) {
	answer := strings.Repeat("a whole answer. ", 1<<12)
	for name, open := range opened {
		t.Run(name, func(t *testing.T) {
			s, clock := record()
			near, far := open(t, s)
			if _, err := near.Write([]byte(answer)); err != nil {
				t.Fatal(err)
			}
			if err := near.(interface{ CloseWrite() error }).CloseWrite(); err != nil {
				t.Fatal(err)
			}
			s.withdraw(t, clock)

			if got, err := readsAll(far); got != answer || err != nil {
				t.Errorf("the far end read %d bytes and then %v, want all %d and the end of the stream", len(got), err, len(answer))
			}
			if _, err := near.Read(make([]byte, 1)); !errors.Is(err, ErrWithdrawn) {
				t.Errorf("a read at this end gave %v, want %v", err, ErrWithdrawn)
			}
		})
	}
}

// howClosed is a connection that knows how it was closed.
type howClosed struct {
	stub
	reset bool
}

func (c *howClosed) CloseWrite() error { return nil }
func (c *howClosed) CloseRead() error  { return nil }
func (c *howClosed) Finish(time.Duration) bool {
	return false
}
func (c *howClosed) Reset() error {
	c.reset = true
	return c.stub.Close()
}

// What ends this end's side, so that a cut after it is no reset: its holder
// closed the connection, or its sending half, or is finishing with it. That it
// reads no more says nothing of what it sends.
func TestWhatEndsAnEndsSide(t *testing.T) {
	for name, c := range map[string]struct {
		does  func(conn halfHeld)
		reset bool
	}{
		"nothing":                     {does: func(halfHeld) {}, reset: true},
		"it reads no more":            {does: func(conn halfHeld) { _ = conn.CloseRead() }, reset: true},
		"it closed its sending half":  {does: func(conn halfHeld) { _ = conn.CloseWrite() }},
		"it closed the connection":    {does: func(conn halfHeld) { _ = conn.Close() }},
		"it finished with it already": {does: func(conn halfHeld) { conn.Finish(time.Second) }},
	} {
		t.Run(name, func(t *testing.T) {
			s, _ := record()
			under := &howClosed{}
			conn := s.hold(under, fl(device, peer, 9301)).(halfHeld)
			c.does(conn)
			if err := conn.Cut(); err != nil {
				t.Fatal(err)
			}
			if !under.isClosed() || under.reset != c.reset {
				t.Errorf("closed: %t, with a reset: %t, want it closed and a reset: %t", under.isClosed(), under.reset, c.reset)
			}
			if s.count() != 0 {
				t.Error("a connection that was cut is still in the record")
			}
		})
	}
}

// A cut and what ends an end's side can come at once, from the node's sweep and
// from the program. What says that the side has ended is read and written under
// one lock, which is for the race detector to see.
func TestACutBesideTheEndOfAnEndsSide(t *testing.T) {
	for name, ends := range map[string]func(conn halfHeld){
		"its sending half is closed": func(conn halfHeld) { _ = conn.CloseWrite() },
		"it is finished with":        func(conn halfHeld) { conn.Finish(time.Second) },
	} {
		t.Run(name, func(t *testing.T) {
			for range 100 {
				s, _ := record()
				under := &howClosed{}
				conn := s.hold(under, fl(device, peer, 9301)).(halfHeld)
				var both sync.WaitGroup
				both.Go(func() { ends(conn) })
				both.Go(func() { _ = conn.Cut() })
				both.Wait()
				if !under.isClosed() {
					t.Fatal("a connection that was cut is open")
				}
			}
		})
	}
}

func isATimeout(err error) bool {
	var timeout net.Error
	return errors.As(err, &timeout) && timeout.Timeout()
}
