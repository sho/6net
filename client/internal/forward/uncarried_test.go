package forward

import (
	"context"
	"errors"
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

// A peer that is turned away while the share or the forward goes on is reset,
// whatever it is turned away for: an end would read as an empty answer.
func TestAPeerThatIsTurnedAwayIsReset(t *testing.T) {
	refused := errors.New("the head does not know this peer")
	for name, turnedAway := range map[string]func(t *testing.T) net.Conn{
		"a share, the head does not know it": func(t *testing.T) net.Conn {
			h := newShared(t)
			h.refuse = refused
			h.apply(document(share("api", 8080, "approved")))
			return h.connect(nodeAddress, 8080)
		},
		"a share, it is this node itself": func(t *testing.T) net.Conn {
			h := newShared(t)
			h.own = []string{otherAddress}
			h.apply(document(share("api", 8080, "approved")))
			return h.connect(nodeAddress, 8080)
		},
		"a share, every place is taken": func(t *testing.T) net.Conn {
			h := newShared(t)
			h.shares.max = 1
			h.apply(document(share("api", 8080, "approved")))
			h.carriedBy(nodeAddress, 8080)
			return h.connect(nodeAddress, 8080)
		},
		"a share, its address has every place it may": func(t *testing.T) net.Conn {
			h := newShared(t)
			h.shares.each = 1
			h.apply(document(share("api", 8080, "approved")))
			h.carriedBy(nodeAddress, 8080)
			return h.connect(nodeAddress, 8080)
		},
		"a share, nothing listens on this machine": func(t *testing.T) net.Conn {
			h := newShared(t)
			h.down = true
			h.apply(document(share("api", 8080, "approved")))
			return h.connect(nodeAddress, 8080)
		},
		"a forward, it is not the gateway": func(t *testing.T) net.Conn {
			h := newHarness(t)
			h.echo()
			h.peer.Store(netip.MustParseAddr(otherAddress))
			h.apply(document(vmrunner("approved", true)))
			return h.connect()
		},
		"a forward, the head does not know it": func(t *testing.T) net.Conn {
			h := newHarness(t)
			h.echo()
			h.forwarder.Attribute = func(context.Context, netip.AddrPort, netip.Addr) (netip.Addr, error) {
				return netip.Addr{}, refused
			}
			h.apply(document(vmrunner("approved", true)))
			return h.connect()
		},
		"a forward, its socket is missing": func(t *testing.T) net.Conn {
			h := newHarness(t)
			h.apply(document(vmrunner("approved", true)))
			return h.connect()
		},
	} {
		t.Run(name, func(t *testing.T) { wasReset(t, turnedAway(t)) })
	}
}

// closes is a connection that counts how it was closed.
type closes struct {
	net.Conn
	closed, reset int
}

func (c *closes) Close() error { c.closed++; return nil }
func (c *closes) Reset() error { c.reset++; return nil }

// A peer that was carried is not closed again when its turn is over: what
// carried it has closed it, and may still have the end of an answer on its way,
// which a reset would drop. One that was not carried is reset.
func TestHowAPeersConnectionIsClosed(t *testing.T) {
	for name, c := range map[string]struct {
		carried bool
		want    closes
	}{
		"carried":     {carried: true},
		"not carried": {want: closes{reset: 1}},
	} {
		t.Run(name, func(t *testing.T) {
			peer := &closes{}
			b := &binding{conns: map[net.Conn]bool{peer: c.carried}}
			b.done(peer)
			if peer.closed != c.want.closed || peer.reset != c.want.reset {
				t.Errorf("closed %d time(s) and reset %d, want %d and %d", peer.closed, peer.reset, c.want.closed, c.want.reset)
			}
			if len(b.conns) != 0 {
				t.Error("it is still counted as open")
			}
		})
	}
}
