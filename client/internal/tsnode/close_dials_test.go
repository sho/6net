package tsnode

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"testing"
	"time"

	"tailscale.com/ipn/ipnstate"
)

// Close ends the dials that are under way before it waits for the engine, whose
// close waits for them, and a dial that begins later does not reach the engine.
// Each says that the node is closed, and not that its caller's context is over.
func TestCloseEndsTheNodesDials(t *testing.T) {
	src, dst := netip.MustParseAddr("fd06:6e7:0:1::a"), netip.MustParseAddrPort("[fd06:6e7:0:1::b]:80")
	dialing, ended := make(chan struct{}, 2), make(chan struct{})
	n := testNode(nil)
	n.SetGrants([]Grant{{Org: "one", Address: src}})
	n.dial = func(ctx context.Context, _ netip.Addr, _ netip.AddrPort) (net.Conn, error) {
		dialing <- struct{}{}
		<-ctx.Done()
		close(ended)
		return nil, ctx.Err()
	}
	n.close = func() { <-ended }
	n.closeWithin = 10 * time.Second
	n.SayClosed(func(format string, args ...any) { t.Errorf("Close said "+format, args...) })

	said := make(chan error, 1)
	go func() {
		_, err := n.DialBound(context.Background(), src, dst)
		said <- err
	}()
	<-dialing
	n.Close()
	select {
	case err := <-said:
		saysClosed(t, "a dial that was under way", err)
	case <-time.After(10 * time.Second):
		t.Fatal("a dial that was under way did not end with the node")
	}
	_, err := n.DialGateway(context.Background(), dst)
	saysClosed(t, "a dial after the close", err)
	if len(dialing) != 0 {
		t.Error("a dial after the close reached the engine")
	}
}

// DialPeer asks the engine whether the address is the node's own before it
// dials. An engine that is closed cannot say, and the caller still reads that
// the node is closed.
func TestDialPeerSaysThatTheNodeIsClosed(t *testing.T) {
	n := testNode(nil)
	n.SetGrants([]Grant{{Org: "one", Address: netip.MustParseAddr("fd06:6e7:0:1::a")}})
	n.close = func() {}
	n.status = func(ctx context.Context) (*ipnstate.Status, error) {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		return nil, errors.New("the engine does not answer")
	}
	n.Close()

	peer := netip.MustParseAddrPort("[fd06:6e7:0:1::b]:80")
	_, err := n.DialPeer(context.Background(), peer)
	saysClosed(t, "DialPeer after the close", err)

	over, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err := n.DialPeer(over, peer); !errors.Is(err, context.Canceled) || errors.Is(err, net.ErrClosed) {
		t.Errorf("DialPeer whose caller has given up: %v, want context.Canceled", err)
	}
}

// A caller that ends its own dial reads its own context's error. A node whose
// engine is somebody else's goes on dialling after Close, as that engine goes on.
func TestADialIsItsCallersToEndToo(t *testing.T) {
	src, dst := netip.MustParseAddr("fd06:6e7:0:1::a"), netip.MustParseAddrPort("[fd06:6e7:0:1::b]:80")
	n := testNode(nil)
	n.SetGrants([]Grant{{Org: "one", Address: src}})
	n.dial = func(ctx context.Context, _ netip.Addr, _ netip.AddrPort) (net.Conn, error) {
		<-ctx.Done()
		return nil, ctx.Err()
	}
	n.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Millisecond)
	defer cancel()
	if _, err := n.DialBound(ctx, src, dst); !errors.Is(err, context.DeadlineExceeded) || errors.Is(err, net.ErrClosed) {
		t.Errorf("a dial whose caller's time is up: %v, want context.DeadlineExceeded", err)
	}
}

func saysClosed(t *testing.T, what string, err error) {
	t.Helper()
	if !errors.Is(err, net.ErrClosed) || errors.Is(err, context.Canceled) {
		t.Errorf("%s: %v, want net.ErrClosed and not context.Canceled", what, err)
	}
}
