package tsnode

import (
	"errors"
	"io"
	"net"
	"syscall"
	"testing"
	"time"

	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"

	"github.com/sho/6net/client/internal/undelivered"
)

// A connection of the netstack says what has become of its far end while what
// that said is not read. One that had finished has finished, whatever becomes of
// the connection afterwards.
func TestAFarEndIsSeenWithoutReading(t *testing.T) {
	for name, finishes := range map[string]bool{"it finishes, and is reset": true, "it breaks": false} {
		t.Run(name, func(t *testing.T) {
			m := newInMemory(t)
			far, under := m.dial()
			near := &held{Conn: newResettable(under.(*gonet.TCPConn), m.stack, under.LocalAddr(), under.RemoteAddr())}
			is := func(when string, want undelivered.Far) {
				t.Helper()
				for deadline := time.Now().Add(10 * time.Second); undelivered.Look(near) != want; time.Sleep(time.Millisecond) {
					if time.Now().After(deadline) {
						t.Fatalf("%s it is %v, want %v", when, undelivered.Look(near), want)
					}
				}
			}
			if _, err := far.Write([]byte("something nobody reads")); err != nil {
				t.Fatal(err)
			}
			is("while it is there", undelivered.There)
			broken := undelivered.Broke
			if finishes {
				if err := far.CloseWrite(); err != nil {
					t.Fatal(err)
				}
				is("once it had finished", undelivered.Finished)
				broken = undelivered.Finished
			}
			_ = (&held{Conn: far}).reset()
			for deadline := time.Now().Add(10 * time.Second); !near.Gone(); time.Sleep(time.Millisecond) {
				if time.Now().After(deadline) {
					t.Fatal("it was not reset")
				}
			}
			is("once it was reset", broken)
			if got := undelivered.Refused(near, errors.New("endpoint is closed for send")); got != broken {
				t.Errorf("once it refuses a write it is %v, want %v", got, broken)
			}
		})
	}
	if got := (&resettable{}).Far(); got != undelivered.Broke {
		t.Errorf("a connection that was over before it was handed on is %v", got)
	}
}

// So has one that is reset while this end's own end is on its way to it.
func TestAFarEndThatFinishedHasFinishedThoughThisEndBrokeAfter(t *testing.T) {
	m := newInMemory(t)
	near, far := m.dial()
	if _, err := near.Write([]byte("unread")); err != nil {
		t.Fatal(err)
	}
	_ = far.SetReadDeadline(time.Now().Add(5 * time.Second))
	if _, err := io.ReadFull(far, make([]byte, 1)); err != nil {
		t.Fatal(err)
	}
	finishes(t, far)
	reaches(t, near, tcp.StateCloseWait)
	m.link.lost.Store(true)
	finishes(t, near)
	reaches(t, near, tcp.StateLastAck)
	hangsUp(t, far)
	reaches(t, near, tcp.StateError)
	if got := near.Far(); got != undelivered.Finished {
		t.Errorf("it is %v, want %v", got, undelivered.Finished)
	}
}

// A connection of the system's own is asked with the error of the write: it says
// of itself only what no write was told.
func TestARefusedWriteIsJudgedByTheConnectionUnderIt(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	conn, err := net.Dial("tcp", ln.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	want := undelivered.Refused(conn, syscall.EPIPE)
	if got := undelivered.Refused(&held{Conn: conn}, syscall.EPIPE); got != want || got == undelivered.There {
		t.Errorf("its far side is %v, want %v", got, want)
	}
}
