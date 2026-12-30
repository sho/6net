package undelivered

import (
	"net"
	"os"
	"path/filepath"
	"testing"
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
