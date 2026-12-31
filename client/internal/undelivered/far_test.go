package undelivered

import (
	"net"
	"os"
	"path/filepath"
	"runtime"
	"syscall"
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
	// Of a port that is over macOS does not say whether it had finished.
	broke, finishedFirst := Broke, Finished
	if runtime.GOOS != "linux" {
		broke, finishedFirst = Closed, Closed
	}
	type step struct {
		does func(far net.Conn)
		want Far
	}
	for name, c := range map[string]struct {
		open  func(*testing.T) (far, near net.Conn)
		steps []step
	}{
		"a port that finishes, and is reset": {port, []step{{finishes, Finished}, {breaks, finishedFirst}}},
		"a port that is closed":              {port, []step{{closes, Finished}}},
		"a port that breaks":                 {port, []step{{breaks, broke}}},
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
				if i > 0 || s.want != Finished { // it is over then, and a look before that says what it was
					for deadline := time.Now().Add(10 * time.Second); !Gone(near); time.Sleep(time.Millisecond) {
						if time.Now().After(deadline) {
							t.Fatalf("after step %d it is not over", i)
						}
					}
				}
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

type saysOfAWrite struct{ says }

func (saysOfAWrite) Refused(error) Far { return Finished }

// A write that is refused says what had become of the far side, as far as the
// system does.
func TestARefusedWriteSaysWhatBecameOfTheFarSide(t *testing.T) {
	refused := func(t *testing.T, near net.Conn) error {
		t.Helper()
		for deadline := time.Now().Add(10 * time.Second); time.Now().Before(deadline); time.Sleep(time.Millisecond) {
			if _, err := near.Write([]byte("x")); err != nil {
				return err
			}
		}
		t.Fatal("nothing was refused")
		return nil
	}
	is := func(t *testing.T, conn net.Conn, err error, want Far) {
		t.Helper()
		if got := Refused(conn, err); got != want {
			t.Errorf("a far side that refused with %v is %v, want %v", err, got, want)
		}
	}
	broke, finished := Broke, Finished
	if runtime.GOOS != "linux" {
		broke, finished = Closed, Closed
	}
	t.Run("a port that broke", func(t *testing.T) {
		far, near := pair(t)
		_ = far.SetLinger(0)
		_ = far.Close()
		is(t, near, refused(t, near), broke)
	})
	t.Run("a port that closed", func(t *testing.T) {
		far, near := pair(t)
		_ = far.Close()
		for deadline := time.Now().Add(10 * time.Second); Look(near) != Finished; time.Sleep(time.Millisecond) {
			if time.Now().After(deadline) {
				t.Fatal("its end did not come")
			}
		}
		is(t, near, refused(t, near), finished)
	})
	t.Run("a socket", func(t *testing.T) {
		far, near := sockets(t)
		_ = far.Close()
		is(t, near, refused(t, near), Closed)
	})
	t.Run("one that was closed here", func(t *testing.T) {
		_, near := pair(t)
		_ = near.Close()
		is(t, near, refused(t, near), There)
	})
	near, far := net.Pipe()
	defer near.Close()
	defer far.Close()
	is(t, near, syscall.EPIPE, There)
	is(t, says{near}, syscall.EPIPE, Broke)
	is(t, saysOfAWrite{says{near}}, syscall.ECONNRESET, Finished)
}
