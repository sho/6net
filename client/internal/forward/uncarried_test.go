package forward

import (
	"context"
	"errors"
	"io"
	"net"
	"net/netip"
	"sync"
	"testing"
	"time"
)

// A peer that was let in and is not carried yet, because the head has not said
// whose connection it is or nothing on this machine has answered, is reset when
// what let it in ends: nobody has told it anything, and nobody has said that
// there is no more. That is so for a share and for a forward, for one the
// document takes away and for a node that stops.
func TestAPeerThatIsNotCarriedYetIsResetWhenItsBindingEnds(t *testing.T) {
	// held waits as a question or a dial does, until it is given up.
	held := func(reached func()) func(context.Context) error {
		return func(ctx context.Context) error {
			reached()
			<-ctx.Done()
			return ctx.Err()
		}
	}
	type rig struct {
		connect    func() net.Conn
		ends, stop func()
	}
	kinds := map[string]func(t *testing.T, attribute, dial func(context.Context) error) rig{
		"a share": func(t *testing.T, attribute, dial func(context.Context) error) rig {
			h := newShared(t)
			h.shares.Attribute = func(ctx context.Context, peer netip.AddrPort, _ netip.Addr) (netip.Addr, error) {
				return peer.Addr(), attribute(ctx)
			}
			h.shares.Dial = func(ctx context.Context, _ uint16) (net.Conn, error) { return nil, dial(ctx) }
			h.apply(document(share("api", 8080, "approved")))
			return rig{
				connect: func() net.Conn { return h.connect(nodeAddress, 8080) },
				ends:    func() { h.apply(document()) }, stop: h.shares.Stop,
			}
		},
		"a forward": func(t *testing.T, attribute, dial func(context.Context) error) rig {
			h := newHarness(t)
			h.forwarder.Attribute = func(ctx context.Context, _ netip.AddrPort, _ netip.Addr) (netip.Addr, error) {
				return h.peer.Load().(netip.Addr), attribute(ctx)
			}
			h.forwarder.Dial = func(ctx context.Context, _ string) (net.Conn, error) { return nil, dial(ctx) }
			h.apply(document(vmrunner("approved", true)))
			return rig{connect: h.connect, ends: func() { h.apply(document()) }, stop: h.forwarder.Stop}
		},
	}
	atOnce := func(context.Context) error { return nil }

	for kind, start := range kinds {
		for step, dialling := range map[string]bool{"the head is asked whose it is": false, "this machine is dialled": true} {
			for how, stops := range map[string]bool{"the document takes it away": false, "the node stops": true} {
				t.Run(kind+", while "+step+", "+how, func(t *testing.T) {
					waiting := make(chan struct{})
					waits := held(sync.OnceFunc(func() { close(waiting) }))
					var r rig
					if dialling {
						r = start(t, atOnce, waits)
					} else {
						r = start(t, waits, atOnce)
					}
					peer := r.connect()
					select {
					case <-waiting:
					case <-time.After(5 * time.Second):
						t.Fatal("the connection never got as far")
					}
					if stops {
						r.stop()
					} else {
						r.ends()
					}
					wasReset(t, peer)
				})
			}
		}
	}
}

// A peer that is turned away while its share goes on is closed the ordinary
// way.
func TestAPeerThatIsTurnedAwayReadsAnEnd(t *testing.T) {
	h := newShared(t)
	h.refuse = errors.New("the head does not know this peer")
	h.apply(document(share("api", 8080, "approved")))

	peer := h.connect(nodeAddress, 8080)
	_ = peer.SetReadDeadline(time.Now().Add(5 * time.Second))
	if n, err := peer.Read(make([]byte, 1)); n != 0 || err != io.EOF {
		t.Fatalf("it read %d bytes and %v, want the end of the stream", n, err)
	}
}

// closes is a connection that counts how it was closed.
type closes struct {
	net.Conn
	closed, reset int
}

func (c *closes) Close() error { c.closed++; return nil }
func (c *closes) Reset() error { c.reset++; return nil }

// How a peer's connection is closed when its turn is over: not at all where it
// was carried, because what carried it has closed it and may still have the end
// of an answer on its way.
func TestHowAPeersConnectionIsClosed(t *testing.T) {
	for name, c := range map[string]struct {
		carried, over bool
		want          closes
	}{
		"carried":                              {carried: true},
		"carried, and the binding is over":     {carried: true, over: true},
		"turned away":                          {want: closes{closed: 1}},
		"not carried, and the binding is over": {over: true, want: closes{reset: 1}},
	} {
		t.Run(name, func(t *testing.T) {
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			if c.over {
				cancel()
			}
			peer := &closes{}
			b := &binding{conns: map[net.Conn]bool{peer: c.carried}}
			b.done(ctx, peer)
			if peer.closed != c.want.closed || peer.reset != c.want.reset {
				t.Errorf("closed %d time(s) and reset %d, want %d and %d", peer.closed, peer.reset, c.want.closed, c.want.reset)
			}
			if len(b.conns) != 0 {
				t.Error("it is still counted as open")
			}
		})
	}
}
