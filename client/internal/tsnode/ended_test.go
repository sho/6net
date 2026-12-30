package tsnode

import (
	"errors"
	"io"
	"net"
	"strings"
	"syscall"
	"testing"
	"time"

	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"
)

// What the far end of a connection the node dialled does to it.
func finishes(t *testing.T, far net.Conn) {
	t.Helper()
	if err := far.(interface{ CloseWrite() error }).CloseWrite(); err != nil {
		t.Fatal(err)
	}
}

// hangsUp ends the far end as a program does that closes a connection with
// something on it that it has not read: with a reset.
func hangsUp(t *testing.T, far net.Conn) {
	t.Helper()
	if err := far.Close(); err != nil {
		t.Fatal(err)
	}
}

// reaches waits for the near end's own record of the connection to be in the
// state given.
func reaches(t *testing.T, near *resettable, want tcp.EndpointState) {
	t.Helper()
	for until := time.Now().Add(5 * time.Second); ; time.Sleep(time.Millisecond) {
		if got := tcp.EndpointState(near.own.State()); got == want {
			return
		} else if time.Now().After(until) {
			t.Fatalf("the connection is in the state %s, want %s", got, want)
		}
	}
}

// readsAll is all there is to read on conn, and what the reading ended with:
// nil is the end of the stream.
func readsAll(conn net.Conn) (string, error) {
	_ = conn.SetReadDeadline(time.Now().Add(5 * time.Second))
	got, err := io.ReadAll(conn)
	return string(got), err
}

// A read of a connection the node dialled says the end of the stream where
// the far end ended its side, and an error where the connection broke before
// it did, whatever else has met the break first and whatever came after the
// end.
func TestAReadSaysTheEndOnlyWhereTheFarEndEnded(t *testing.T) {
	for name, c := range map[string]struct {
		happens func(t *testing.T, m *inMemory, near *resettable, far net.Conn)
		broke   bool
	}{
		"the far end ended its side": {
			happens: func(t *testing.T, _ *inMemory, _ *resettable, far net.Conn) { finishes(t, far) },
		},
		"both ends ended their sides": {
			happens: func(t *testing.T, _ *inMemory, near *resettable, far net.Conn) {
				finishes(t, near)
				finishes(t, far)
			},
		},
		"the far end reset it": {
			happens: func(t *testing.T, _ *inMemory, near *resettable, far net.Conn) {
				hangsUp(t, far)
				reaches(t, near, tcp.StateError)
			},
			broke: true,
		},
		"the far end reset it, and a write was told": {
			happens: func(t *testing.T, _ *inMemory, near *resettable, far net.Conn) {
				hangsUp(t, far)
				reaches(t, near, tcp.StateError)
				if _, err := near.Write([]byte{'.'}); err == nil {
					t.Fatal("a write on a connection that was reset did not fail")
				}
			},
			broke: true,
		},
		"the far end reset it after this end had ended its side": {
			happens: func(t *testing.T, _ *inMemory, near *resettable, far net.Conn) {
				finishes(t, near)
				hangsUp(t, far)
				reaches(t, near, tcp.StateError)
			},
			broke: true,
		},
		"the far end ended its side and then reset it, and a write was told": {
			happens: func(t *testing.T, _ *inMemory, near *resettable, far net.Conn) {
				finishes(t, far)
				reaches(t, near, tcp.StateCloseWait)
				hangsUp(t, far)
				reaches(t, near, tcp.StateClose)
				if _, err := near.Write([]byte{'.'}); err == nil {
					t.Fatal("a write on a connection that was reset did not fail")
				}
			},
		},
		// What the far end sent is whole, and the reset is of what this end
		// was still sending.
		"the far end ended its side, and reset it with this end's own end on its way": {
			happens: func(t *testing.T, m *inMemory, near *resettable, far net.Conn) {
				finishes(t, far)
				reaches(t, near, tcp.StateCloseWait)
				m.link.lost.Store(true)
				finishes(t, near)
				reaches(t, near, tcp.StateLastAck)
				hangsUp(t, far)
				reaches(t, near, tcp.StateError)
			},
		},
	} {
		t.Run(name, func(t *testing.T) {
			m := newInMemory(t)
			near, far := m.dial()
			// Something each way: what the near end is to read, and what the
			// far end has not read when it closes.
			if _, err := far.Write([]byte("part")); err != nil {
				t.Fatal(err)
			}
			if _, err := near.Write([]byte("unread")); err != nil {
				t.Fatal(err)
			}
			_ = far.SetReadDeadline(time.Now().Add(5 * time.Second))
			if _, err := io.ReadFull(far, make([]byte, 1)); err != nil {
				t.Fatal(err)
			}
			c.happens(t, m, near, far)

			got, err := readsAll(near)
			if got != "part" {
				t.Errorf("the read answered %q, want what had arrived", got)
			}
			if c.broke && (err == nil || !strings.Contains(err.Error(), "reset by peer")) {
				t.Errorf("the reading ended with %v, want a reset", err)
			}
			if !c.broke && err != nil {
				t.Errorf("the reading ended with %v, want the end of the stream", err)
			}
			// And again: what a read says does not depend on how many asked.
			_, again := near.Read(make([]byte, 1))
			if c.broke == errors.Is(again, io.EOF) {
				t.Errorf("a second read said %v, and the first reading ended with %v", again, err)
			}
		})
	}
}

// A connection that was over before the node had its own hold of it was
// broken: nothing had been sent on it for its far end to have refused.
func TestAReadOfAConnectionTheNodeNeverHadHoldOfSaysNoEnd(t *testing.T) {
	near, far := newInMemory(t).dial()
	near.own = nil
	finishes(t, far)

	if got, err := readsAll(near); got != "" || !errors.Is(err, syscall.ECONNRESET) {
		t.Errorf("the reading answered %q and ended with %v, want nothing and a reset", got, err)
	}
}

// A connection this end has closed says so, and not that its far end ended.
func TestAReadOfAConnectionClosedHereSaysNoEnd(t *testing.T) {
	for name, closes := range map[string]func(*resettable) error{
		"closed": func(c *resettable) error { return c.Close() },
		"reset":  (*resettable).Reset,
	} {
		t.Run(name, func(t *testing.T) {
			near, _ := newInMemory(t).dial()
			waiting := make(chan error, 1)
			go func() {
				_, err := near.Read(make([]byte, 1))
				waiting <- err
			}()
			time.Sleep(20 * time.Millisecond)
			if err := closes(near); err != nil {
				t.Fatal(err)
			}
			if err := <-waiting; !errors.Is(err, net.ErrClosed) {
				t.Errorf("a read that was waiting ended with %v, want that the connection is closed", err)
			}
			if _, err := near.Read(make([]byte, 1)); !errors.Is(err, net.ErrClosed) {
				t.Errorf("a read after it ended with %v, want that the connection is closed", err)
			}
		})
	}
}

// A connection that is over holds nothing for its far end, however it ended:
// whoever waits for what is queued on it does not wait for one that is gone.
func TestAConnectionThatIsOverHoldsNothing(t *testing.T) {
	for name, ended := range map[string]bool{"the far end broke": false, "the far end ended its side and then broke": true} {
		t.Run(name, func(t *testing.T) {
			near, far := newInMemory(t).dial()
			fills(t, near)
			if n, known := near.Queued(); n == 0 || !known {
				t.Fatalf("%d bytes are queued, %t: the far end is not behind", n, known)
			}
			state := tcp.StateError
			if ended {
				finishes(t, far)
				reaches(t, near, tcp.StateCloseWait)
				state = tcp.StateClose
			}
			hangsUp(t, far)
			reaches(t, near, state)
			if n, known := near.Queued(); n != 0 || !known {
				t.Errorf("%d bytes are queued, %t, want none", n, known)
			}
		})
	}
}
