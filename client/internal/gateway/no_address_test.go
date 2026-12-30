package gateway

import (
	"errors"
	"io"
	"net"
	"strconv"
	"testing"
	"time"
)

// nowhere is a connection with no far address to give.
type nowhere struct{ *net.TCPConn }

func (nowhere) RemoteAddr() net.Addr { return nil }

// firstFromNowhere is a listener whose first connection has no far address.
type firstFromNowhere struct {
	*net.TCPListener
	had bool
}

func (l *firstFromNowhere) Accept() (net.Conn, error) {
	conn, err := l.TCPListener.Accept()
	if err != nil || l.had {
		return conn, err
	}
	l.had = true
	return nowhere{conn.(*net.TCPConn)}, nil
}

// A connection with no far address is not the requester's: it is closed, and
// the lease goes on waiting for the one it was granted to.
func TestAConnectionWithNoFarAddressIsClosedAndTheLeaseWaitsForItsRequester(t *testing.T) {
	upstream := echoServer(t)
	recorder := newDialRecorder(func() (net.Conn, error) { return net.DialTimeout("tcp", upstream, time.Second) })
	lease := NewLease([][]byte{testSecret}, reachable(), recorder.dial, nil)
	lease.listen = func(network, address string) (net.Listener, error) {
		ln, err := net.Listen(network, address)
		if err != nil {
			return nil, err
		}
		return &firstFromNowhere{TCPListener: ln.(*net.TCPListener)}, nil
	}
	answer := granted(t, askForLease(t, leaseAPI(t, lease), leasedService))

	connect := func() net.Conn {
		t.Helper()
		conn, err := net.DialTimeout("tcp", net.JoinHostPort(answer.Host, strconv.Itoa(answer.Port)), time.Second)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { conn.Close() })
		_ = conn.SetDeadline(time.Now().Add(5 * time.Second))
		return conn
	}
	if _, err := connect().Read(make([]byte, 1)); !errors.Is(err, io.EOF) {
		t.Fatalf("a connection with no far address read %v, want to be closed", err)
	}
	conn := connect()
	if _, err := io.WriteString(conn, "hello"); err != nil {
		t.Fatal(err)
	}
	got := make([]byte, len("hello"))
	if _, err := io.ReadFull(conn, got); err != nil || string(got) != "hello" {
		t.Errorf("the requester's connection was answered %q, %v", got, err)
	}
}
