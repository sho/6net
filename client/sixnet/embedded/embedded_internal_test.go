package embedded

import (
	"context"
	"encoding/json"
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"sync/atomic"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/report"
	"github.com/sho/6net/client/internal/rotationtest"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
)

func TestStartNodeLifecycleAndUnexpectedEnd(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 15*time.Second)
	defer cancel()

	const ownAddr = "fd06:6e7:0:1::a"
	const gwAddr = "fd06:6e7:0:1::1"
	tsNode := tsnodetest.GatewayNode(t, ctx, []string{ownAddr}, []string{gwAddr})
	defer tsNode.Close()

	store := &state.Store{Dir: t.TempDir()}
	stored := state.Node{
		NodeID:         "phone-1",
		NodeCredential: "cred",
		HeadURL:        "https://head.example",
		Hostname:       "iphone",
		LastRevision:   state.NoRevision,
		GatewayAddr:    gwAddr,
		GatewayPort:    443,
	}
	if err := store.SaveNode(stored); err != nil {
		t.Fatal(err)
	}

	revokeNext := make(chan struct{})
	var polls atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case report.Path:
			w.WriteHeader(http.StatusNoContent)
		case config.Path:
			if polls.Add(1) == 1 {
				json.NewEncoder(w).Encode(config.Document{
					RendererVersion: config.RendererVersion,
					Revision:        1,
					NodeID:          "phone-1",
					Gateway:         config.Gateway{Address: gwAddr, Port: 443},
					Grants: []tsnode.ConfigGrant{
						{OrgID: "org-1", Org: "acme", Address: ownAddr, Label: "iphone"},
					},
				})
				return
			}
			select {
			case <-revokeNext:
				http.Error(w, `{"error":"node_revoked"}`, http.StatusUnauthorized)
			case <-r.Context().Done():
			}
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer srv.Close()
	base, hop := plaintextHop(t, srv)

	endedCallback := make(chan error, 1)
	var n *Node
	n, metrics, err := startNode(
		ctx,
		tsNode,
		[]netip.Addr{netip.MustParseAddr(ownAddr)},
		stored,
		store,
		base,
		hop,
		time.Now(),
		10*time.Millisecond,
		20*time.Millisecond,
		5*time.Second,
		t.Logf,
		func(err error) {
			// Verify calling Close inside OnEnded never deadlocks.
			n.Close()
			endedCallback <- err
		},
	)
	if err != nil {
		t.Fatalf("startNode: %v", err)
	}
	defer n.Close()
	// What waits for the engine to be down asks the node that was started.
	if n.downFn == nil {
		t.Error("the node would let its state directory go without asking whether its engine is down")
	}

	if n.NodeID() != "phone-1" || !n.Ready() || n.Revision() != 1 || metrics.NodeID != "phone-1" {
		t.Fatalf("unexpected started state: id=%s ready=%v rev=%d metrics=%+v", n.NodeID(), n.Ready(), n.Revision(), metrics)
	}
	grants := n.Grants()
	if len(grants) != 1 || grants[0].Org != "acme" || grants[0].Address != ownAddr {
		t.Fatalf("unexpected grants: %+v", grants)
	}
	if rep, err := n.Status(ctx); err != nil || len(rep.Addresses) == 0 {
		t.Fatalf("Status: (%+v, %v)", rep, err)
	}
	// Dialing an ungranted org returns ErrNoGrant.
	if _, err := n.DialInOrg(ctx, netip.MustParseAddrPort("[fd06:6e7:0:99::1]:443")); err == nil {
		t.Fatal("expected ErrNoGrant for ungranted org")
	}
	// The node's own address is refused, whether or not something listens on it.
	listener, err := tsNode.Listen(netip.MustParseAddr(ownAddr), 8443)
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	for _, own := range []string{"[" + ownAddr + "]:8443", "[" + ownAddr + "]:1"} {
		if _, err := n.DialInOrg(ctx, netip.MustParseAddrPort(own)); !errors.Is(err, ErrOwnAddress) {
			t.Fatalf("dialling the node's own %s = %v, want ErrOwnAddress", own, err)
		}
	}

	// Trigger revocation on the config channel and confirm Ended + OnEnded both fire.
	close(revokeNext)
	select {
	case endErr := <-n.Ended():
		if code, fatal := exitcodes.Of(endErr); !fatal || code != exitcodes.EnrollRefused {
			t.Fatalf("expected EnrollRefused on Ended, got code=%d fatal=%v err=%v", code, fatal, endErr)
		}
		if !errors.Is(endErr, ErrNodeRevoked) {
			t.Fatalf("expected ErrNodeRevoked on Ended, got %v", endErr)
		}
	case <-ctx.Done():
		t.Fatal("timed out waiting for Ended")
	}
	select {
	case cbErr := <-endedCallback:
		if code, fatal := exitcodes.Of(cbErr); !fatal || code != exitcodes.EnrollRefused {
			t.Fatalf("expected EnrollRefused on OnEnded, got code=%d fatal=%v err=%v", code, fatal, cbErr)
		}
	case <-ctx.Done():
		t.Fatal("timed out waiting for OnEnded")
	}
}

// A panic that passes through a start whose loops are running, here one of the
// program's own context, finds the node closed, and the loops end with it.
func TestAPanicThatPassesThroughAStartEndsItsLoops(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 15*time.Second)
	defer cancel()
	const ownAddr, gwAddr = "fd06:6e7:0:1::a", "fd06:6e7:0:1::1"
	var closed atomic.Bool
	tsNode := tsnode.SeamedClosing(func() { closed.Store(true) }, time.Minute)
	store := &state.Store{Dir: t.TempDir()}
	stored := state.Node{
		NodeID: "phone-1", NodeCredential: "cred", HeadURL: "https://head.example", Hostname: "iphone",
		LastRevision: state.NoRevision, GatewayAddr: gwAddr, GatewayPort: 443,
	}
	if err := store.SaveNode(stored); err != nil {
		t.Fatal(err)
	}
	following, left := make(chan struct{}), make(chan struct{})
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != config.Path {
			w.WriteHeader(http.StatusNoContent)
			return
		}
		close(following)
		<-r.Context().Done()
		close(left)
	}))
	defer srv.Close()
	base, hop := plaintextHop(t, srv)

	func() {
		defer func() {
			if got := recover(); got != "the program's own" {
				t.Errorf("what came through the start was %v, want the panic as it was", got)
			}
			if !closed.Load() {
				t.Error("the node was still up when the panic came through")
			}
		}()
		_, _, err := startNode(panicsInWait{ctx, following}, tsNode, []netip.Addr{netip.MustParseAddr(ownAddr)}, stored, store, base, hop,
			time.Now(), 0, 0, 5*time.Second, t.Logf, nil)
		t.Errorf("the start returned (%v)", err)
	}()
	select {
	case <-left:
	case <-ctx.Done():
		t.Error("the config channel was still followed after the panic")
	}
}

// panicsInWait is a context of the program's own, which panics as it is asked whether
// it has ended, once the start's config channel is open.
type panicsInWait struct {
	context.Context
	following <-chan struct{}
}

func (c panicsInWait) Done() <-chan struct{} {
	<-c.following
	panic("the program's own")
}

func TestStartNodeDoesNotInvokeOnEndedWhenStartupFails(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
	defer cancel()

	const ownAddr = "fd06:6e7:0:1::a"
	const gwAddr = "fd06:6e7:0:1::1"
	tsNode := tsnodetest.GatewayNode(t, ctx, []string{ownAddr}, []string{gwAddr})
	defer tsNode.Close()

	store := &state.Store{Dir: t.TempDir()}
	stored := state.Node{
		NodeID:         "phone-revoked",
		NodeCredential: "cred",
		HeadURL:        "https://head.example",
		Hostname:       "iphone",
		LastRevision:   state.NoRevision,
		GatewayAddr:    gwAddr,
		GatewayPort:    443,
	}
	if err := store.SaveNode(stored); err != nil {
		t.Fatal(err)
	}

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Error(w, `{"error":"node_revoked"}`, http.StatusUnauthorized)
	}))
	defer srv.Close()
	base, hop := plaintextHop(t, srv)

	var called atomic.Bool
	_, _, err := startNode(
		ctx,
		tsNode,
		[]netip.Addr{netip.MustParseAddr(ownAddr)},
		stored,
		store,
		base,
		hop,
		time.Now(),
		0,
		0,
		5*time.Second,
		t.Logf,
		func(error) { called.Store(true) },
	)
	if err == nil {
		t.Fatal("expected startNode to fail on immediate 401")
	}
	if code, fatal := exitcodes.Of(err); !fatal || code != exitcodes.EnrollRefused {
		t.Fatalf("expected EnrollRefused, got code=%d fatal=%v err=%v", code, fatal, err)
	}
	if called.Load() {
		t.Fatal("OnEnded must not fire when startup fails before returning *Node")
	}
}

// The head's answer ends a running node once, with the config channel still
// open and silent, and no outage does. The node then closes itself.
func TestNodeEndsOnceWhenTheHeadNoLongerHoldsIt(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
	defer cancel()
	head := tsnodetest.NewHead(t)
	tsNode := head.Up(t, ctx, t.TempDir(), nil)
	addresses, err := tsNode.AdoptAddresses(ctx)
	if err != nil {
		t.Fatal(err)
	}

	store := &state.Store{Dir: t.TempDir()}
	stored := state.Node{NodeID: "phone-1", NodeCredential: "cred", LastRevision: state.NoRevision}
	if err := store.SaveNode(stored); err != nil {
		t.Fatal(err)
	}
	// Left by an earlier revocation that was undone: a served node clears it.
	if err := store.MarkRevoked(time.Now(), "test"); err != nil {
		t.Fatal(err)
	}

	var polls atomic.Int32
	refused := make(chan struct{}, 1) // asked again after every refusal
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != config.Path {
			w.WriteHeader(http.StatusNoContent)
			return
		}
		if polls.Add(1) == 1 {
			json.NewEncoder(w).Encode(config.Document{
				RendererVersion: config.RendererVersion, Revision: 1, NodeID: "phone-1",
				Gateway: config.Gateway{Address: addresses[0].Next().String(), Port: 443},
				Grants:  []tsnode.ConfigGrant{{Org: "acme", Address: addresses[0].String()}},
			})
			return
		}
		if polls.Load() <= 3 {
			// About the node's address, and no word that it was revoked.
			http.Error(w, `{"error":"unknown_peer"}`, http.StatusForbidden)
			return
		}
		select {
		case refused <- struct{}{}:
		default:
		}
		<-r.Context().Done()
	}))
	defer srv.Close()
	base, hop := plaintextHop(t, srv)

	var calls atomic.Int32
	called := make(chan error, 2)
	n, _, err := startNode(ctx, tsNode, addresses, stored, store, base, hop, time.Now(),
		0, 0, 10*time.Second, t.Logf, func(err error) { calls.Add(1); called <- err })
	if err != nil {
		t.Fatalf("startNode: %v", err)
	}
	defer n.Close()
	if _, err := store.LoadStatus(); !state.IsNoStatus(err) {
		t.Fatalf("a served node kept the mark of a revocation: %v", err)
	}

	select {
	case <-refused:
	case err := <-n.Ended():
		t.Fatalf("a gateway that knows no place at its address ended the node: %v", err)
	case <-ctx.Done():
		t.Fatal("the node did not ask again after it was refused")
	}
	for name, outage := range tsnodetest.Outages() {
		head.Fails(t, 2, outage)
		if len(n.Ended()) != 0 {
			t.Fatalf("%s ended the node: %v", name, <-n.Ended())
		}
	}

	head.Answer(tsnodetest.NodeNotFound)
	for what, ended := range map[string]<-chan error{"Ended": n.Ended(), "OnEnded": called} {
		select {
		case err := <-ended:
			if code, _ := exitcodes.Of(err); !errors.Is(err, ErrNodeRevoked) || code != exitcodes.EnrollRefused {
				t.Fatalf("%s got %v, want ErrNodeRevoked as EnrollRefused", what, err)
			}
		case <-ctx.Done():
			t.Fatalf("%s never fired", what)
		}
	}
	if last, err := store.LoadStatus(); err != nil || last.State != state.StateRevoked {
		t.Fatalf("status = %+v, %v", last, err)
	}
	if _, err := store.LoadNode(); err != nil {
		t.Fatalf("the identity is gone: %v", err)
	}
	for {
		if _, err := tsNode.Status(ctx); err != nil {
			break
		}
		select {
		case <-ctx.Done():
			t.Fatal("the node did not close itself")
		case <-time.After(10 * time.Millisecond):
		}
	}
	if len(n.Ended()) != 0 || calls.Load() != 1 {
		t.Fatalf("the node ended more than once: %d callbacks", calls.Load())
	}
}

// plaintextHop is a hop to a test server that verifies nothing, for the tests
// that are about something other than what a node trusts.
func plaintextHop(t *testing.T, srv *httptest.Server) (string, *enroll.Hop) {
	t.Helper()
	dial := func(ctx context.Context, network, _ string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, network, srv.Listener.Addr().String())
	}
	base, hop, err := enroll.NewHop(netip.MustParseAddrPort("[fd06:6e7:0:1::1]:443"), "", true, dial, netip.Addr{})
	if err != nil {
		t.Fatal(err)
	}
	return base, hop
}

// An embedded node is started once and lives as long as the program that
// embeds it. So it has to take a new root on while it runs: one that kept the
// roots it started with would lose the gateway when 6net retired them, and
// nothing short of the program restarting would bring it back.
func TestARootIsReplacedUnderAnEmbeddedNode(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
	defer cancel()

	const ownAddr = "fd06:6e7:0:1::a"
	const gwAddr = "fd06:6e7:0:1::1"
	tsNode := tsnodetest.GatewayNode(t, ctx, []string{ownAddr}, []string{gwAddr})
	defer tsNode.Close()

	old, next := rotationtest.NewRoot(t, "old"), rotationtest.NewRoot(t, "next")
	gateway := rotationtest.NewGateway(t, "["+gwAddr+"]:443",
		[]tsnode.ConfigGrant{{Org: "acme", OrgID: "org-acme", Address: ownAddr, Label: "phone"}}, old)

	store := &state.Store{Dir: t.TempDir()}
	stored := state.Node{
		NodeID: "phone-1", NodeCredential: "cred", HeadURL: "https://head.example", Hostname: "iphone",
		LastRevision: state.NoRevision, GatewayAddr: gwAddr, GatewayPort: 443, CAPEM: old.PEM,
	}
	if err := store.SaveNode(stored); err != nil {
		t.Fatal(err)
	}

	// A `6net serve` that once ran this device and was stopped left its last
	// word on its last snapshot. What serves the device now takes the word
	// out with its first document, and leaves the snapshot: `status` must
	// not say the daemon stopped of a device that is being run.
	written := time.Now().Add(-time.Hour).UTC().Truncate(time.Second)
	if err := store.SaveStatus(state.Status{WrittenAt: written, Revision: 3, Connector: "0.3.5", PeerPaths: []state.PeerPath{}}); err != nil {
		t.Fatal(err)
	}
	if err := store.MarkStopped("0.3.5", state.Stopped{At: written.Add(time.Minute), Reason: state.StoppedAsked}); err != nil {
		t.Fatal(err)
	}
	if last, err := store.LoadStatus(); err != nil || last.Stopped == nil {
		t.Fatalf("the status before = %+v, %v; want a last word", last, err)
	}

	base, hop, err := enroll.NewHop(gateway.Address, stored.CAPEM, false, gateway.Dial, netip.Addr{})
	if err != nil {
		t.Fatal(err)
	}

	n, _, err := startNode(ctx, tsNode, []netip.Addr{netip.MustParseAddr(ownAddr)}, stored, store, base, hop,
		time.Now(), 0, 0, 10*time.Second, t.Logf, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer n.Close()

	gateway.Walk(t, old, next)

	if last, err := store.LoadStatus(); err != nil || last.Stopped != nil || !last.WrittenAt.Equal(written) || last.Revision != 3 {
		t.Fatalf("the status of a device that is being served = %+v, %v; want the last word taken out and the snapshot left", last, err)
	}

	// What a restart of the program would start from.
	if held, err := store.LoadNode(); err != nil || held.CAPEM != next.PEM {
		t.Fatalf("the node's state holds %q (%v), want the new root alone", held.CAPEM, err)
	}
}
