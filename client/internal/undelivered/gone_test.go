package undelivered

import (
	"net"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"
)

// A far side that has only ended its stream is there, on either kind of
// connection, and one that broke, or closed a Unix socket, is not.
func TestAFarSideThatIsGoneIsToldFromOneThatHasFinished(t *testing.T) {
	dir, err := os.MkdirTemp("", "gone")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	ln, err := net.Listen("unix", filepath.Join(dir, "s"))
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	socket := func(t *testing.T) (far, near net.Conn) {
		far, err := net.Dial("unix", ln.Addr().String())
		if err != nil {
			t.Fatal(err)
		}
		if near, err = ln.Accept(); err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { far.Close(); near.Close() })
		return far, near
	}
	port := func(t *testing.T) (far, near net.Conn) { return pair(t) }
	for name, c := range map[string]struct {
		open func(*testing.T) (far, near net.Conn)
		goes func(far net.Conn)
	}{
		"a port, and it breaks": {port, func(far net.Conn) { _ = far.(*net.TCPConn).SetLinger(0); _ = far.Close() }},
		"a socket":              {socket, func(far net.Conn) { _ = far.Close() }},
	} {
		t.Run(name, func(t *testing.T) {
			far, near := c.open(t)
			if Gone(near) {
				t.Error("a far side that is there is said to be gone")
			}
			_ = far.(interface{ CloseWrite() error }).CloseWrite()
			_ = near.SetReadDeadline(time.Now().Add(10 * time.Second))
			if n, _ := near.Read(make([]byte, 1)); n != 0 {
				t.Fatal("something was read")
			}
			if Gone(near) {
				t.Error("a far side that has only finished is said to be gone")
			}
			c.goes(far)
			for deadline := time.Now().Add(10 * time.Second); !Gone(near); time.Sleep(time.Millisecond) {
				if time.Now().After(deadline) {
					t.Fatal("a far side that is gone is not said to be")
				}
			}
		})
	}
	near, far := net.Pipe()
	defer near.Close()
	_ = far.Close()
	if Gone(near) {
		t.Error("a pipe cannot tell, and says that its far side is gone")
	}
}

// told keeps what it was told of keep-alive, and how it answers for itself.
type told struct {
	net.Conn
	config net.KeepAliveConfig
	gone   atomic.Bool
}

func (c *told) SetKeepAliveConfig(config net.KeepAliveConfig) error {
	c.config = config
	return nil
}
func (c *told) Gone() bool { return c.gone.Load() }

// A far side is asked every two seconds, and its answer looked at as often, until
// it is gone or nobody wants to know.
func TestAFarSideIsAskedEveryTwoSeconds(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		conn := &told{}
		Ask(conn)
		if want := (net.KeepAliveConfig{Enable: true, Idle: 2 * time.Second, Interval: 2 * time.Second, Count: 3}); conn.config != want {
			t.Errorf("it was told %+v, want %+v", conn.config, want)
		}
		began := time.Now()
		time.AfterFunc(5*time.Second, func() { conn.gone.Store(true) })
		if !UntilGone(conn, nil) || time.Since(began) != 6*time.Second {
			t.Errorf("a far side gone after five seconds was found so after %s, want six", time.Since(began))
		}
		conn.gone.Store(false)
		over := make(chan struct{})
		began = time.Now()
		time.AfterFunc(5*time.Second, func() { close(over) })
		if UntilGone(conn, over) || time.Since(began) != 5*time.Second {
			t.Errorf("a far side that is there was given up after %s", time.Since(began))
		}
	})
}
