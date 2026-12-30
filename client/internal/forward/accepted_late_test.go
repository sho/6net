package forward

import (
	"context"
	"net"
	"sync"
	"testing"
)

// acceptsLate is a listener whose one connection is accepted as it closes.
type acceptsLate struct {
	net.Listener
	closing chan struct{}
	once    sync.Once
	late    chan net.Conn
}

func (l *acceptsLate) Close() error { l.once.Do(func() { close(l.closing) }); return nil }

func (l *acceptsLate) Accept() (net.Conn, error) {
	<-l.closing
	if conn, ok := <-l.late; ok {
		return conn, nil
	}
	return nil, net.ErrClosed
}

// A peer that is accepted as what would let it in ends is reset, and not let in.
func TestAPeerThatIsAcceptedAsItsBindingEndsIsReset(t *testing.T) {
	peer := &closes{}
	ln := &acceptsLate{closing: make(chan struct{}), late: make(chan net.Conn, 1)}
	ln.late <- peer
	close(ln.late)

	b := serve(context.Background(), target{}, "", ln, nil, func(context.Context, *binding, net.Conn) {
		t.Error("it was let in")
	})
	b.stop()
	if peer.closed != 0 || peer.reset != 1 {
		t.Errorf("closed %d time(s) and reset %d, want 0 and 1", peer.closed, peer.reset)
	}
}
