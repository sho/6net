package tsnode_test

import (
	"bytes"
	"context"
	"errors"
	"io"
	"net"
	"net/netip"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/carry"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
	"github.com/sho/6net/client/internal/undelivered"
)

// What package carry promises a peer, over a real engine and with the node's
// record of open connections, as a share, a forward and an exit relay have it.
func TestAPeerCarriedOverANode(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 90*time.Second)
	defer cancel()
	node, _ := tsnodetest.RuledNode(t, ctx, []string{ownFirst, ownSecond})
	defer node.Close()
	node.HoldToRules(tsnode.Options{Logf: t.Logf})
	first, second := netip.MustParseAddr(ownFirst), netip.MustParseAddr(ownSecond)
	node.SetGrants([]tsnode.Grant{{Org: "first", Address: first}, {Org: "second", Address: second}})

	// carried is a peer, and the program it is carried to.
	carried := func(t *testing.T) (peer ends, program *net.TCPConn, stop func(), done <-chan struct{}) {
		t.Helper()
		peer, there := connectedOver(t, ctx, node, first, second)
		program, here := loopbackPair(t)
		carrying, stop := context.WithCancel(ctx)
		over := make(chan struct{})
		go func() { defer close(over); carry.Both(carrying, here, there, nil, carry.Linger) }()
		return peer, program, stop, over
	}
	soon := func(t *testing.T, done <-chan struct{}) {
		t.Helper()
		select {
		case <-done:
		case <-time.After(5 * time.Second):
			t.Fatal("the peer is still carried")
		}
	}
	rest := func(t *testing.T, conn net.Conn) ([]byte, error) {
		t.Helper()
		_ = conn.SetReadDeadline(time.Now().Add(20 * time.Second))
		got, err := io.ReadAll(conn)
		if isTimeout(err) {
			t.Fatalf("nothing ended the stream after %d bytes", len(got))
		}
		return got, err
	}

	// A program answers and hangs up with the request unread. Linux makes that a
	// reset, and here it is one on every system. The answer is delivered, and
	// then the peer is reset.
	t.Run("an answer whose request is unread", func(t *testing.T) {
		for _, size := range []int{700, 60 << 10, 24 << 20} {
			peer, program, _, done := carried(t)
			if _, err := peer.Write([]byte("a request")); err != nil {
				t.Fatal(err)
			}
			waitsUnread(t, program)
			answer := bytes.Repeat([]byte("0123456789"), size/10)
			answered := make(chan error, 1)
			go func() {
				_, err := program.Write(answer)
				// A program loses what its own system has not passed on when it
				// hangs up so, and that is not the carrier's.
				if err == nil && !undelivered.Wait(program, 10*time.Second, time.Time{}, nil) {
					err = errors.New("the answer never left the program")
				}
				_ = program.SetLinger(0)
				_ = program.Close()
				answered <- err
			}()
			// The peer is slow to read, so that much of a long answer is still
			// queued for it when the program is gone.
			if got, err := rest(t, slow{peer}); err == nil || !bytes.Equal(got, answer) {
				t.Errorf("the peer read %d bytes and then %v (nil is the end of the stream), want all %d and an error", len(got), err, len(answer))
			}
			if err := <-answered; err != nil {
				t.Error(err)
			}
			soon(t, done)
		}
	})

	// pours writes to conn until a write fails, and answers with its error. It
	// returns once nothing has been taken for a while. The stack can make room
	// after that, and what it makes is filled too.
	pours := func(conn net.Conn) <-chan error {
		var took atomic.Int64
		failed := make(chan error, 1)
		go func() {
			for block := make([]byte, 64<<10); ; {
				n, err := conn.Write(block)
				took.Add(int64(n))
				if err != nil {
					failed <- err
					return
				}
			}
		}()
		for had := int64(-1); had != took.Load(); time.Sleep(200 * time.Millisecond) {
			had = took.Load()
		}
		return failed
	}
	for name, full := range map[string]bool{"stopped while idle": false, "stopped while both ways are full": true} {
		t.Run(name, func(t *testing.T) {
			peer, program, stop, done := carried(t)
			if _, err := peer.Write([]byte("one")); err != nil {
				t.Fatal(err)
			}
			_ = program.SetReadDeadline(time.Now().Add(10 * time.Second))
			if _, err := io.ReadFull(program, make([]byte, 3)); err != nil {
				t.Fatal(err)
			}
			if full {
				pours(peer)
				pours(program)
			}
			stop()
			soon(t, done)
			if got, err := rest(t, peer); err == nil {
				t.Errorf("the peer read %d bytes and the end of the stream, which nobody ended", len(got))
			}
		})
	}

	// A write that was all taken before the connection was closed here is not
	// told of the close. The first that was not says that it was closed, whether
	// it was waiting for room or there is some.
	t.Run("a write on a connection the node closed", func(t *testing.T) {
		for _, full := range []bool{true, false} {
			near, _ := connectedOver(t, ctx, node, first, second)
			if full {
				failed := pours(near)
				_ = near.Close()
				select {
				case err := <-failed:
					if !errors.Is(err, net.ErrClosed) {
						t.Errorf("a write that was waiting said %v, want %v", err, net.ErrClosed)
					}
				case <-time.After(10 * time.Second):
					t.Fatal("the write is still waiting")
				}
			}
			_ = near.Close()
			if _, err := near.Write([]byte(".")); !errors.Is(err, net.ErrClosed) {
				t.Errorf("a write after the close, full %v, said %v, want %v", full, err, net.ErrClosed)
			}
		}
	})
}

func loopbackPair(t *testing.T) (far, near *net.TCPConn) {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	conn, err := net.Dial("tcp", ln.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	other, err := ln.Accept()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { conn.Close(); other.Close() })
	return conn.(*net.TCPConn), other.(*net.TCPConn)
}

// waitsUnread returns once something has come to conn, and leaves it there.
func waitsUnread(t *testing.T, conn *net.TCPConn) {
	t.Helper()
	raw, err := conn.SyscallConn()
	if err != nil {
		t.Fatal(err)
	}
	_ = conn.SetReadDeadline(time.Now().Add(10 * time.Second))
	// Looked at, because Read waits for what comes after it is called, and it
	// may have come before.
	if err := raw.Read(func(fd uintptr) bool {
		n, _, _ := syscall.Recvfrom(int(fd), make([]byte, 1), syscall.MSG_PEEK)
		return n > 0
	}); err != nil {
		t.Fatalf("nothing came: %v", err)
	}
}

// slow is a connection whose reader is slower than what writes to it.
type slow struct{ net.Conn }

func (c slow) Read(b []byte) (int, error) {
	n, err := io.ReadAtLeast(c.Conn, b, len(b))
	if errors.Is(err, io.ErrUnexpectedEOF) {
		err = io.EOF
	}
	time.Sleep(time.Duration(n) * time.Second / (32 << 20))
	return n, err
}
