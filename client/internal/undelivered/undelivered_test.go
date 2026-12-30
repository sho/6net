package undelivered

import (
	"errors"
	"io"
	"net"
	"os"
	"testing"
	"time"
)

func pair(t *testing.T) (far, near *net.TCPConn) {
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

// fills writes to conn until it takes nothing for a while.
func fills(t *testing.T, conn net.Conn) (took int64) {
	t.Helper()
	for {
		_ = conn.SetWriteDeadline(time.Now().Add(200 * time.Millisecond))
		n, err := conn.Write(make([]byte, 64<<10))
		took += int64(n)
		if err != nil && !errors.Is(err, os.ErrDeadlineExceeded) {
			t.Fatal(err)
		}
		if err != nil && n == 0 {
			return took
		}
	}
}

// A kernel's TCP connection says how much its far side's system does not have,
// and Wait returns when it has all of it.
func TestAFarSideIsWaitedForUntilItHasEverything(t *testing.T) {
	far, near := pair(t)
	if n, known := Bytes(near); n != 0 || !known {
		t.Fatalf("%d bytes are undelivered, %v, before anything was written", n, known)
	}
	wrote := fills(t, near)
	if n, known := Bytes(near); n <= 0 || n > wrote || !known {
		t.Fatalf("%d of %d bytes are undelivered, %v, with a far side that does not read", n, wrote, known)
	}

	if began := time.Now(); Wait(near, 300*time.Millisecond, time.Time{}, nil) || time.Since(began) < 300*time.Millisecond {
		t.Errorf("waited %s for a far side that takes nothing, and was told it has everything", time.Since(began))
	}
	if began := time.Now(); Wait(near, time.Minute, time.Now().Add(300*time.Millisecond), nil) || time.Since(began) > 10*time.Second {
		t.Errorf("waited %s, past the time there was", time.Since(began))
	}
	over := make(chan struct{})
	close(over)
	if began := time.Now(); Wait(near, time.Minute, time.Time{}, over) || time.Since(began) > 10*time.Second {
		t.Errorf("waited %s for a connection that is over", time.Since(began))
	}

	go func() { _, _ = io.Copy(io.Discard, far) }()
	if !Wait(near, 10*time.Second, time.Time{}, nil) {
		t.Error("a far side that reads was not waited for")
	}
	if n, _ := Bytes(near); n != 0 {
		t.Errorf("%d bytes are undelivered after the wait", n)
	}
}

// A connection that is closed, or whose system cannot say, is not waited for.
func TestAConnectionThatCannotSayIsNotWaitedFor(t *testing.T) {
	_, closed := pair(t)
	_ = closed.Close()
	pipe, other := net.Pipe()
	defer other.Close()
	for name, conn := range map[string]net.Conn{"closed": closed, "a pipe": pipe} {
		if n, known := Bytes(conn); n != 0 || known {
			t.Errorf("%s: %d bytes, %v", name, n, known)
		}
		if Wait(conn, time.Minute, time.Time{}, nil) {
			t.Errorf("%s: said to have delivered everything", name)
		}
	}
}

// taking is a connection whose far side has a little more each time it is
// asked about.
type taking struct {
	net.Conn
	left int64
}

func (c *taking) Queued() (int64, bool) { c.left--; return c.left, true }

// A far side that goes on taking is waited for longer than one that takes
// nothing.
func TestAFarSideThatGoesOnTakingIsWaitedFor(t *testing.T) {
	if c := (&taking{left: 10}); !Wait(c, 50*time.Millisecond, time.Time{}, nil) {
		t.Errorf("given up with %d left, though it took some each time", c.left)
	}
}
