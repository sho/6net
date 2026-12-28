package serve

import (
	"context"
	"errors"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/overlayhttp"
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
		done <- runDaemon(ctx, Options{Interface: true}, attendance, t.Logf, always(gateway.Dial), reportTicks{})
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

	g := &liveGateway{dialTo: always(gateway.Dial)}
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
	if len(polls) != 1 || polls[0].Trust != rotationtest.Says(root) || polls[0].From != "" {
		t.Fatalf("the probe said %v, want it to name the root it was verified with, and no document", polls)
	}

	// And the gateway in use names its own, which the daemon was started
	// with: they are from no document.
	g.publish(ep)
	if got, from := g.Trust(); got != rotationtest.Says(root) || from != overlayhttp.NoDocument {
		t.Fatalf("the gateway in use names %s from revision %d", got, from)
	}

	// A document is applied: its gateway is published, and then its revision
	// is what the roots are from.
	if err := g.Install(root.PEM, 7); err != nil {
		t.Fatal(err)
	}
	if got, from := g.Trust(); got != rotationtest.Says(root) || from != 7 {
		t.Fatalf("after a document the gateway in use names %s from revision %d, want revision 7", got, from)
	}
	// Roots that are not the ones in use are not what is being named.
	other := rotationtest.NewRoot(t, "other")
	for _, not := range []string{"", other.PEM} {
		if err := g.Install(not, 8); err != nil {
			t.Fatal(err)
		}
		if _, from := g.Trust(); from != 7 {
			t.Fatalf("installing %q moved the document the roots are from to revision %d", not, from)
		}
	}

	// A probe of another address is verified with the same roots, so it
	// speaks for the same document.
	elsewhere, err := g.prepare(config.Gateway{Address: "fd06:6e7:0:3::1", Port: 443, CAPEM: root.PEM})
	if err != nil {
		t.Fatal(err)
	}
	defer elsewhere.client.CloseIdleConnections()
	if got, from := elsewhere.Trust(); got != rotationtest.Says(root) || from != 7 {
		t.Fatalf("a probe of another address names %s from revision %d, want revision 7", got, from)
	}
	// And one with other roots speaks for none.
	foreign, err := g.prepare(config.Gateway{Address: "fd06:6e7:0:3::1", Port: 443, CAPEM: other.PEM})
	if err != nil {
		t.Fatal(err)
	}
	defer foreign.client.CloseIdleConnections()
	if _, from := foreign.Trust(); from != overlayhttp.NoDocument {
		t.Fatalf("an endpoint with roots from no document names revision %d", from)
	}
}
