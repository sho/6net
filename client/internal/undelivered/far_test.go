package undelivered

import (
	"net"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func sockets(t *testing.T) (far, near net.Conn) {
	t.Helper()
	dir, err := os.MkdirTemp("", "far") // t.TempDir is too long a path for a socket
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	ln, err := net.Listen("unix", filepath.Join(dir, "s"))
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	if far, err = net.Dial("unix", ln.Addr().String()); err != nil {
		t.Fatal(err)
	}
	if near, err = ln.Accept(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { far.Close(); near.Close() })
	return far, near
}

// What has become of a far side is seen while what it said is not read: nobody
// reads here at all.
func TestAFarSideIsSeenWithoutReading(t *testing.T) {
	port := func(t *testing.T) (far, near net.Conn) { return pair(t) }
	finishes := func(far net.Conn) { _ = far.(interface{ CloseWrite() error }).CloseWrite() }
	closes := func(far net.Conn) { _ = far.Close() }
	breaks := func(far net.Conn) { _ = far.(*net.TCPConn).SetLinger(0); _ = far.Close() }
	type step struct {
		does func(far net.Conn)
		want Far
	}
	for name, c := range map[string]struct {
		open  func(*testing.T) (far, near net.Conn)
		steps []step
	}{
		"a port that finishes, and is reset": {port, []step{{finishes, Finished}, {breaks, Broke}}},
		"a port that is closed":              {port, []step{{closes, Finished}}},
		"a port that breaks":                 {port, []step{{breaks, Broke}}},
		"a socket that finishes, and closes": {sockets, []step{{finishes, Finished}, {closes, Closed}}},
		"a socket that is closed":            {sockets, []step{{closes, Closed}}},
	} {
		t.Run(name, func(t *testing.T) {
			far, near := c.open(t)
			if _, err := far.Write([]byte("something nobody reads")); err != nil {
				t.Fatal(err)
			}
			if got := Look(near); got != There {
				t.Fatalf("a far side that is there is %v", got)
			}
			for i, s := range c.steps {
				s.does(far)
				for deadline := time.Now().Add(10 * time.Second); Look(near) != s.want; time.Sleep(time.Millisecond) {
					if time.Now().After(deadline) {
						t.Fatalf("after step %d it is %v, want %v", i, Look(near), s.want)
					}
				}
			}
		})
	}
	near, far := net.Pipe()
	defer near.Close()
	_ = far.Close()
	if got := Look(near); got != There {
		t.Errorf("a pipe cannot tell, and says %v", got)
	}
	if got := Look(says{near}); got != Broke {
		t.Errorf("a connection that answers for itself is not asked: %v", got)
	}
}

type says struct{ net.Conn }

func (says) Far() Far { return Broke }
