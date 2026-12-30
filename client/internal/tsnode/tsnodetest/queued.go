package tsnodetest

import (
	"net"
	"reflect"
	"testing"

	"github.com/sho/6net/client/internal/tsnode"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"
)

// Queued answers how many bytes the node's netstack holds for the far end of
// conn, a connection the node dialled that is open now. What it answers with
// goes on counting the same connection's bytes once it is closed.
func Queued(t *testing.T, conn net.Conn) func() int {
	t.Helper()
	ep, ok := tsnode.EndpointOf(conn).(*tcp.Endpoint)
	if !ok {
		t.Fatalf("%T is not an open connection that a node dialled", conn)
	}
	// gVisor has no call that answers this, for TCP.
	used := reflect.ValueOf(ep).Elem().FieldByName("sndQueueInfo").FieldByName("SndBufUsed")
	if !used.IsValid() || !used.CanInt() {
		t.Fatal("gVisor's endpoint does not count its queue where this looks: the pinned library has moved")
	}
	return func() int {
		ep.LockUser()
		defer ep.UnlockUser()
		held := int(used.Int())
		// The end of the stream takes a place in the sequence and no room in
		// the queue. gVisor takes it off this count when it is acknowledged,
		// and did not add it. So one less than nothing says that the far end
		// has everything and the end after it.
		if held == -1 {
			return 0
		}
		return held
	}
}

// Ended answers whether this end of conn, a connection the node dialled that
// is open now, has ended its side, whether or not the far end knows it yet.
func Ended(t *testing.T, conn net.Conn) func() bool {
	t.Helper()
	ep, ok := tsnode.EndpointOf(conn).(*tcp.Endpoint)
	if !ok {
		t.Fatalf("%T is not an open connection that a node dialled", conn)
	}
	ended := reflect.ValueOf(ep).Elem().FieldByName("sndQueueInfo").FieldByName("SndClosed")
	if !ended.IsValid() || ended.Kind() != reflect.Bool {
		t.Fatal("gVisor's endpoint does not say that its side ended where this looks: the pinned library has moved")
	}
	return func() bool {
		ep.LockUser()
		defer ep.UnlockUser()
		return ended.Bool()
	}
}
