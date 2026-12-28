package tsnode_test

import (
	"context"
	"errors"
	"net/netip"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
)

// With a real engine: an address the head gave the node and no config
// document has named is the node's own, and is not dialled.
func TestARealEngineSaysWhatItHoldsBesideTheGrants(t *testing.T) {
	const named, unnamed = "fd06:6e7:0:1::a", "fd06:6e7:0:2::b"
	ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
	defer cancel()
	node := tsnodetest.GatewayNode(t, ctx, []string{named, unnamed}, []string{"fd06:6e7:0:1::1"})
	defer node.Close()
	// The last document named one of the two.
	node.SetGrants([]tsnode.Grant{{Org: "first", Address: netip.MustParseAddr(named)}})

	// The engine's answer comes with its netmap, a moment after it is up.
	deadline := time.Now().Add(20 * time.Second)
	for {
		held, err := node.Holds(ctx, netip.MustParseAddr(unnamed))
		if err == nil && held {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("Holds(%s), which the engine holds and no grant names = %v, %v", unnamed, held, err)
		}
		time.Sleep(50 * time.Millisecond)
	}
	for in, want := range map[string]bool{named: true, unnamed: true, "fd06:6e7:0:2::c": false, "fd06:6e7:0:1::1": false} {
		if held, err := node.Holds(ctx, netip.MustParseAddr(in)); err != nil || held != want {
			t.Errorf("Holds(%s) = %v, %v, want %v", in, held, err, want)
		}
	}
	for _, own := range []string{named, unnamed} {
		_, err := node.DialPeer(ctx, netip.AddrPortFrom(netip.MustParseAddr(own), 22))
		if !errors.Is(err, tsnode.ErrOwnAddress) {
			t.Errorf("DialPeer to %s, the node's own = %v, want ErrOwnAddress", own, err)
		}
	}
}
