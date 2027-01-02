package tsnode_test

import (
	"context"
	"slices"
	"testing"
	"time"

	"tailscale.com/ipn/ipnlocal"
	"tailscale.com/tsnet"
	"tailscale.com/types/logger"

	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
)

// What a node asks its engine before it dials its gateway is the node's own addresses,
// and says nothing of its peers: an engine of many is slow to say what it knows of
// them. It is so in either mode.
func TestANodeIsAskedForNoPeersBeforeItDialsItsGateway(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
	defer cancel()
	head := tsnodetest.NewHead(t)
	var srv *tsnet.Server
	for _, name := range []string{"peer", "device"} {
		srv = &tsnet.Server{Dir: t.TempDir(), Hostname: name, ControlURL: head.URL, AuthKey: "test", Logf: logger.Discard}
		defer srv.Close()
		if _, err := srv.Up(ctx); err != nil {
			t.Fatal(err)
		}
	}
	userspace, err := tsnode.New(srv)
	if err != nil {
		t.Fatal(err)
	}
	defer userspace.Close()
	for mode, node := range map[string]*tsnode.Node{
		"userspace mode": userspace,
		"interface mode": tsnode.InterfaceNode(*unexported[*ipnlocal.LocalBackend](t, srv, "lb")),
	} {
		for {
			self, whole, err := node.AskSelf(ctx)
			if err != nil {
				t.Fatalf("%s: %v", mode, err)
			}
			// The peer comes with the map, a moment after the node is up.
			if len(whole.Peer) == 0 || len(whole.Self.TailscaleIPs) == 0 {
				select {
				case <-ctx.Done():
					t.Fatalf("%s: the engine has no peer: %+v", mode, whole)
				case <-time.After(20 * time.Millisecond):
				}
				continue
			}
			if len(self.Peer) != 0 || !slices.Equal(self.Self.TailscaleIPs, whole.Self.TailscaleIPs) {
				t.Errorf("%s: it was told of %d peers and that the node has %v, want none and %v",
					mode, len(self.Peer), self.Self.TailscaleIPs, whole.Self.TailscaleIPs)
			}
			break
		}
	}
}
