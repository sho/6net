package serve

import (
	"context"
	"errors"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/rotationtest"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
)

// The daemon has always taken a document's roots on as it runs. What it did
// not do is say so: 6net counts a node on the roots it names, and this is the
// daemon naming the ones its gateway in use is verified with, at every step of
// a root being replaced under it.
func TestARootIsReplacedUnderTheDaemon(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
	defer cancel()

	const ownAddr, gwAddr = "fd06:6e7:0:1::a", "fd06:6e7:0:1::1"
	node := tsnodetest.GatewayNode(t, ctx, []string{ownAddr}, []string{gwAddr})
	defer node.Close()
	if _, err := node.AdoptAddresses(ctx); err != nil {
		t.Fatal(err)
	}

	old, next := rotationtest.NewRoot(t, "old"), rotationtest.NewRoot(t, "next")
	gateway := rotationtest.NewGateway(t, "["+gwAddr+"]:443",
		[]tsnode.ConfigGrant{{Org: "acme", OrgID: "org-acme", Address: ownAddr, Label: "box"}}, old)

	store := &state.Store{Dir: t.TempDir()}
	identity := state.Node{NodeID: "device", NodeCredential: "key", GatewayAddr: gwAddr, GatewayPort: 443, CAPEM: old.PEM}
	if err := store.SaveNode(identity); err != nil {
		t.Fatal(err)
	}
	attendance := Attendance{
		Session: Session{Node: node}, Store: store, Identity: identity,
		Env: enroll.Env{GatewayAddr: gateway.Address},
	}

	done := make(chan error, 1)
	go func() {
		done <- runDaemon(ctx, Options{Interface: true}, attendance, t.Logf, gateway.Dial, reportTicks{})
	}()

	gateway.Walk(t, old, next)

	cancel()
	if err := <-done; !errors.Is(err, context.Canceled) {
		t.Fatalf("the daemon ended with %v", err)
	}
	if held, err := store.LoadNode(); err != nil || held.CAPEM != next.PEM {
		t.Fatalf("the node's state holds %q (%v), want the new root alone", held.CAPEM, err)
	}
}

// A probe of another gateway is a config poll like any other to 6net, which
// keeps the last thing a node said. So a probe names the roots it is verified
// with: one that named none would have 6net forget that this node trusts
// anything, and hold a rotation up on a node that is ready for it.
func TestAFailoverProbeNamesTheRootsItIsVerifiedWith(t *testing.T) {
	root := rotationtest.NewRoot(t, "root")
	gateway := rotationtest.NewGateway(t, "[fd06:6e7:0:2::1]:443", nil, root)

	g := &liveGateway{dial: gateway.Dial}
	ep, err := g.prepare(config.Gateway{Address: gateway.Address.Addr().String(), Port: 443, CAPEM: root.PEM})
	if err != nil {
		t.Fatal(err)
	}
	defer ep.client.CloseIdleConnections()

	// What failover does with an endpoint it has prepared and not published.
	probe := config.New(ep.base.String(), state.Node{NodeCredential: "key"}, &state.Store{Dir: t.TempDir()}, ep)
	if _, err := probe.Pull(t.Context()); err != nil {
		t.Fatal(err)
	}

	polls := gateway.Polls()
	if len(polls) != 1 || polls[0].Trust != rotationtest.Says(root) {
		t.Fatalf("the probe said %v, want it to name the root it was verified with", polls)
	}

	// And the gateway in use names its own.
	g.publish(ep)
	if got := g.Trust(); got != rotationtest.Says(root) {
		t.Fatalf("the gateway in use names %s", got)
	}
}
