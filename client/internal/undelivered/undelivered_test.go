package undelivered

import (
	"errors"
	"io"
	"net"
	"os"
	"runtime"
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

// owes writes more to near than far's system takes unread, so that a part of it
// is held for far until far reads, and answers how much was written.
func owes(t *testing.T, far, near *net.TCPConn) int64 {
	t.Helper()
	// macOS keeps a window of some hundreds of kilobytes whatever read buffer
	// it is asked for.
	long := 200 << 10
	if runtime.GOOS == "darwin" {
		long = 1 << 20
	}
	_ = far.SetReadBuffer(32 << 10)
	_ = near.SetWriteBuffer(1 << 20)
	_ = near.SetWriteDeadline(time.Now().Add(10 * time.Second))
	if _, err := near.Write(make([]byte, long)); err != nil {
		t.Fatal(err)
	}
	if n, known := Bytes(near); n <= 0 || !known {
		t.Fatalf("%d bytes are undelivered, %v, with a far side that does not read", n, known)
	}
	return int64(long)
}

// over waits until near's connection is over, by what its system says.
func over(t *testing.T, near *net.TCPConn) {
	t.Helper()
	raw, err := near.SyscallConn()
	if err != nil {
		t.Fatal(err)
	}
	for until := time.Now().Add(10 * time.Second); ; time.Sleep(time.Millisecond) {
		gone := false
		if err := raw.Control(func(fd uintptr) { gone = isOver(int(fd)) }); err != nil {
			t.Fatal(err)
		}
		if gone {
			return
		}
		if time.Now().After(until) {
			t.Fatal("the system does not say that the connection is over")
		}
	}
}

// A far side that is gone is not waited for, though nobody has read of near
// that it is: not where it broke, and not where it had ended its stream first.
func TestAFarSideThatIsGoneIsNotWaitedFor(t *testing.T) {
	for name, goes := range map[string]func(far *net.TCPConn){
		"it broke": func(far *net.TCPConn) { _ = far.SetLinger(0); _ = far.Close() },
		"it ended its stream and then broke": func(far *net.TCPConn) {
			_ = far.CloseWrite()
			_ = far.SetLinger(0)
			_ = far.Close()
		},
		"it ended its stream and hung up with something unread": func(far *net.TCPConn) {
			_ = far.CloseWrite()
			_ = far.Close()
		},
	} {
		t.Run(name, func(t *testing.T) {
			far, near := pair(t)
			owes(t, far, near)
			waited := make(chan bool, 1)
			go func() { waited <- Wait(near, time.Minute, time.Time{}, nil) }()

			goes(far)
			select {
			case all := <-waited:
				if all {
					t.Error("said to have delivered everything")
				}
			case <-time.After(20 * time.Second):
				t.Fatal("a far side that is gone is still waited for")
			}
			if n, known := Bytes(near); n != 0 || known {
				t.Errorf("%d bytes are undelivered, %v, want none and that it cannot be told", n, known)
			}
		})
	}
}

// One that has ended its stream and is there is waited for as any other is.
func TestAFarSideThatOnlyEndedItsStreamIsWaitedFor(t *testing.T) {
	far, near := pair(t)
	wrote := owes(t, far, near)
	if err := far.CloseWrite(); err != nil {
		t.Fatal(err)
	}
	_ = near.SetReadDeadline(time.Now().Add(10 * time.Second))
	if _, err := near.Read(make([]byte, 1)); err != io.EOF {
		t.Fatalf("read %v, want the end of the stream", err)
	}

	if began := time.Now(); Wait(near, 300*time.Millisecond, time.Time{}, nil) || time.Since(began) < 300*time.Millisecond {
		t.Errorf("waited %s for a far side that takes nothing, or was told it has everything", time.Since(began))
	}
	got := make(chan int64, 1)
	go func() {
		_ = far.SetReadDeadline(time.Now().Add(20 * time.Second))
		n, _ := io.CopyN(io.Discard, far, wrote)
		got <- n
	}()
	if !Wait(near, 10*time.Second, time.Time{}, nil) {
		t.Error("a far side that reads was not waited for")
	}
	if n := <-got; n != wrote {
		t.Errorf("the far side read %d of %d bytes", n, wrote)
	}
}

// A connection that is over because both sides ended had everything delivered,
// and that is still told.
func TestAConnectionThatIsOverHadEverything(t *testing.T) {
	far, near := pair(t)
	if _, err := near.Write([]byte("all of it")); err != nil {
		t.Fatal(err)
	}
	_ = far.CloseWrite()
	_ = near.SetReadDeadline(time.Now().Add(10 * time.Second))
	if _, err := near.Read(make([]byte, 1)); err != io.EOF {
		t.Fatalf("read %v, want the end of the stream", err)
	}
	_ = near.CloseWrite()
	_ = far.SetReadDeadline(time.Now().Add(10 * time.Second))
	if got, err := io.ReadAll(far); string(got) != "all of it" || err != nil {
		t.Fatalf("the far side read %q and %v", got, err)
	}
	over(t, near)
	if n, known := Bytes(near); n != 0 || !known {
		t.Errorf("%d bytes are undelivered, %v, want none and that it is known", n, known)
	}
	if !Wait(near, time.Minute, time.Time{}, nil) {
		t.Error("said not to have delivered everything")
	}
}

// One that is owed something when this side has ended too, whichever ended
// first, is waited for until it has it: the connection is closing and not over.
func TestAFarSideIsWaitedForWhileItsConnectionCloses(t *testing.T) {
	for name, farFirst := range map[string]bool{"the far side ended first": true, "this side ended first": false} {
		t.Run(name, func(t *testing.T) {
			far, near := pair(t)
			wrote := owes(t, far, near)
			first, second := near, far
			if farFirst {
				first, second = far, near
			}
			if err := first.CloseWrite(); err != nil {
				t.Fatal(err)
			}
			if farFirst {
				_ = near.SetReadDeadline(time.Now().Add(10 * time.Second))
				if _, err := near.Read(make([]byte, 1)); err != io.EOF {
					t.Fatalf("read %v, want the end of the stream", err)
				}
			}
			if Wait(near, 100*time.Millisecond, time.Time{}, nil) {
				t.Error("said to have everything with one side ended, and it has read nothing")
			}
			if err := second.CloseWrite(); err != nil {
				t.Fatal(err)
			}

			if began := time.Now(); Wait(near, 300*time.Millisecond, time.Time{}, nil) || time.Since(began) < 300*time.Millisecond {
				t.Errorf("waited %s for a far side that takes nothing, or was told it has everything", time.Since(began))
			}
			got := make(chan int64, 1)
			go func() {
				_ = far.SetReadDeadline(time.Now().Add(20 * time.Second))
				n, _ := io.Copy(io.Discard, far)
				got <- n
			}()
			if !Wait(near, 10*time.Second, time.Time{}, nil) {
				t.Error("a far side that reads was not waited for")
			}
			if n := <-got; n != wrote {
				t.Errorf("the far side read %d of %d bytes", n, wrote)
			}
		})
	}
}
