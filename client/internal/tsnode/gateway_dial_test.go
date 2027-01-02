package tsnode

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"strings"
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"

	"tailscale.com/ipn/ipnstate"
)

// A node's channel to the platform goes to another machine, whatever the node was
// told: an address that a grant names or that the engine holds is not dialled.
func TestANodesGatewayIsNotAtItsOwnAddress(t *testing.T) {
	n, asked := dialled(t, Grant{Org: "acme", Address: addr(t, "fd06:6e7:0:1::1")})
	n.status = engineHolds(addr(t, "fd06:6e7:0:1::1"), addr(t, "fd06:6e7:0:1::5"))

	for _, own := range []string{"[fd06:6e7:0:1::1]:443", "[fd06:6e7:0:1::1]:8443", "[fd06:6e7:0:1::5]:443",
		"[fd06:6e7:0:1::1%eth0]:443", "[fd06:6e7:0:1::5%eth0]:443"} {
		_, err := n.DialGateway(t.Context(), netip.MustParseAddrPort(own))
		if !errors.Is(err, ErrOwnAddress) || !strings.Contains(err.Error(), "enroll this node again") {
			t.Errorf("DialGateway(%s), the node's own = %v, want ErrOwnAddress and what to do", own, err)
		}
	}
	if len(*asked) != 0 {
		t.Fatalf("the node's own address was dialled: %v", *asked)
	}

	gateway := netip.MustParseAddrPort("[fd06:6e7:0:1::2]:443")
	if _, err := n.DialGateway(t.Context(), gateway); errors.Is(err, ErrOwnAddress) || len(*asked) != 1 || (*asked)[0] != gateway {
		t.Errorf("DialGateway to another machine = %v, and dialled %v", err, *asked)
	}
}

// An engine that does not say what it holds keeps no node from its gateway, which
// is where a node learns what is wrong. What a grant names needs no engine.
func TestANodeDialsItsGatewayWhenTheEngineDoesNotSayWhatItHolds(t *testing.T) {
	own, gateway := netip.MustParseAddrPort("[fd06:6e7:0:1::1]:443"), netip.MustParseAddrPort("[fd06:6e7:0:1::2]:443")
	for _, tc := range []struct {
		name   string
		status func(over <-chan struct{}) (*ipnstate.Status, error)
		waits  time.Duration
	}{
		{"an error", func(<-chan struct{}) (*ipnstate.Status, error) { return nil, errors.New("the engine is not up") }, 0},
		{"no self", func(<-chan struct{}) (*ipnstate.Status, error) { return &ipnstate.Status{}, nil }, 0},
		// As one does that holds its lock: it does not look at the context.
		{"no answer", func(over <-chan struct{}) (*ipnstate.Status, error) { <-over; return nil, errors.New("late") }, 2 * time.Second},
	} {
		t.Run(tc.name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				over := make(chan struct{})
				defer close(over)
				n, asked := dialled(t, Grant{Org: "acme", Address: own.Addr()})
				n.status = func(context.Context) (*ipnstate.Status, error) { return tc.status(over) }

				started := time.Now()
				if _, err := n.DialGateway(t.Context(), gateway); errors.Is(err, ErrOwnAddress) || len(*asked) != 1 || (*asked)[0] != gateway {
					t.Errorf("DialGateway = %v, and dialled %v, want one dial to %s", err, *asked, gateway)
				}
				if waited := time.Since(started); waited != tc.waits {
					t.Errorf("the dial waited %s for the engine, want %s", waited, tc.waits)
				}
				if _, err := n.DialGateway(t.Context(), own); !errors.Is(err, ErrOwnAddress) || len(*asked) != 1 {
					t.Errorf("DialGateway to a granted address = %v, and dialled %v, want ErrOwnAddress", err, *asked)
				}
			})
		})
	}
}

// However often a node dials its gateway while the engine does not answer, it has one
// question waiting there, and what the engine then says is for every dial that waits.
func TestANodeAsksAStuckEngineOnceWhatItHolds(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		own, gateway := netip.MustParseAddrPort("[fd06:6e7:0:1::5]:443"), netip.MustParseAddrPort("[fd06:6e7:0:1::2]:443")
		n, _ := dialled(t, Grant{Org: "acme", Address: addr(t, "fd06:6e7:0:1::1")})
		var dials, asks atomic.Int32
		n.dial = func(context.Context, netip.Addr, netip.AddrPort) (net.Conn, error) {
			dials.Add(1)
			return nil, errors.New("nothing answers in a test")
		}
		free := make(chan struct{})
		n.status = func(ctx context.Context) (*ipnstate.Status, error) {
			asks.Add(1)
			<-free
			return engineHolds(own.Addr())(ctx)
		}

		for range 5 {
			if _, err := n.DialGateway(t.Context(), gateway); errors.Is(err, ErrOwnAddress) {
				t.Errorf("DialGateway to another machine = %v", err)
			}
		}
		if asks.Load() != 1 || dials.Load() != 5 {
			t.Errorf("five dials asked a stuck engine %d times and dialled %d, want 1 and 5", asks.Load(), dials.Load())
		}

		said := make(chan error, 3)
		for range 3 {
			go func() {
				_, err := n.DialGateway(t.Context(), own)
				said <- err
			}()
		}
		synctest.Wait()
		close(free)
		for range 3 {
			if err := <-said; !errors.Is(err, ErrOwnAddress) {
				t.Errorf("a dial that waited as the engine answered = %v, want ErrOwnAddress", err)
			}
		}
		if asks.Load() != 1 || dials.Load() != 5 {
			t.Errorf("with three more the engine was asked %d times and dialled %d, want 1 and 5", asks.Load(), dials.Load())
		}
		// The next dial asks for itself: what the engine holds may have changed.
		synctest.Wait()
		if _, err := n.DialGateway(t.Context(), own); !errors.Is(err, ErrOwnAddress) || asks.Load() != 2 {
			t.Errorf("the next dial = %v, and the engine was asked %d times, want ErrOwnAddress and 2", err, asks.Load())
		}
	})
}

// A dial that shares another's question does not end with that other, or with the
// time that the question had.
func TestADialThatSharesAQuestionHasItsOwnTime(t *testing.T) {
	own := netip.MustParseAddrPort("[fd06:6e7:0:1::5]:443")
	for _, tc := range []struct {
		name string
		// answers is how long the engine takes, each time it is asked.
		answers []time.Duration
		// gone is when the first dial's caller gives up.
		gone time.Duration
	}{
		{"the first caller gives up", []time.Duration{1500 * time.Millisecond}, 500 * time.Millisecond},
		{"the question runs out of time", []time.Duration{time.Hour, 100 * time.Millisecond}, time.Hour},
	} {
		t.Run(tc.name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				n, _ := dialled(t, Grant{Org: "acme", Address: addr(t, "fd06:6e7:0:1::1")})
				n.dial = func(context.Context, netip.Addr, netip.AddrPort) (net.Conn, error) {
					return nil, errors.New("nothing answers in a test")
				}
				var asks atomic.Int32
				n.status = func(ctx context.Context) (*ipnstate.Status, error) {
					select {
					case <-time.After(tc.answers[asks.Add(1)-1]):
						return engineHolds(own.Addr())(ctx)
					case <-ctx.Done():
						return nil, ctx.Err()
					}
				}
				first, giveUp := context.WithTimeout(t.Context(), tc.gone)
				defer giveUp()
				started, waited := time.Now(), make(chan time.Duration, 1)
				go func() {
					n.DialGateway(first, own)
					waited <- time.Since(started)
				}()
				time.Sleep(time.Second)
				if _, err := n.DialGateway(t.Context(), own); !errors.Is(err, ErrOwnAddress) {
					t.Errorf("the second dial = %v, want ErrOwnAddress", err)
				}
				if got := int(asks.Load()); got != len(tc.answers) {
					t.Errorf("the engine was asked %d times, want %d", got, len(tc.answers))
				}
				if got, want := <-waited, min(tc.gone, ownWait); got != want {
					t.Errorf("the first dial waited %s, want %s", got, want)
				}
			})
		})
	}
}

// Close ends a dial that waits for the engine to say what it holds, as it ends one
// that is under way, and the engine of a closed node is not asked.
func TestCloseEndsADialThatWaitsForWhatTheEngineHolds(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		gateway := netip.MustParseAddrPort("[fd06:6e7:0:1::2]:443")
		n, asked := dialled(t, Grant{Org: "acme", Address: addr(t, "fd06:6e7:0:1::1")})
		n.close = func() {}
		free := make(chan struct{})
		defer close(free)
		var asks atomic.Int32
		n.status = func(context.Context) (*ipnstate.Status, error) {
			asks.Add(1)
			<-free
			return nil, errors.New("late")
		}

		started, said := time.Now(), make(chan error, 1)
		go func() {
			_, err := n.DialGateway(t.Context(), gateway)
			said <- err
		}()
		synctest.Wait()
		n.Close()
		saysClosed(t, "a dial that waited for the engine", <-said)
		_, err := n.DialGateway(t.Context(), gateway)
		saysClosed(t, "a dial after the close", err)
		if waited := time.Since(started); waited != 0 {
			t.Errorf("the two dials of a closed node waited %s for its engine, want no time", waited)
		}
		if asks.Load() != 1 || len(*asked) != 0 {
			t.Errorf("the engine was asked %d times and dialled %v, want 1 and none", asks.Load(), *asked)
		}
	})
}
