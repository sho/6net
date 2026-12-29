package serve

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/egress"
	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/report"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
	"github.com/sho/6net/client/internal/version"
)

// A node can be the exit of more than one organization, with a listener for
// each. What a document changes about one of them is that one's business:
// the tunnels open through the others were not withdrawn by anybody, and
// carry on.
func TestAListenerThatDidNotChangeKeepsItsTunnels(t *testing.T) {
	rig := exits(t)
	acme := service{kind: "egress", state: "approved", port: 8443}
	beta := service{kind: "egress", state: "approved", org: "beta", address: inBeta, port: 8443}

	rig.apply(document(acme))
	first := rig.tunnel(inAcme, 8443, "example.test:443")
	first.flows("through the one exit there is")

	// A second organization's service is approved.
	rig.apply(document(acme, beta))
	first.flows("after a second organization's exit was approved")
	second := rig.tunnel(inBeta, 8443, "example.test:443")
	second.flows("through the second organization's exit")

	// The second organization's service moves to another port: its listener
	// is another one, and the tunnel through the old one ends with it.
	moved := beta
	moved.port = 9443
	rig.apply(document(acme, moved))
	second.ends("after its exit moved to another port")
	first.flows("after the other organization's exit moved to another port")
	rig.refuses(inBeta, 8443, "the port the exit moved away from")
	rig.tunnel(inBeta, 9443, "example.test:443").flows("through the port the exit moved to")

	if binds := rig.binds(inAcme, 8443); binds != 1 {
		t.Errorf("the exit nothing changed about was bound %d times, want once", binds)
	}
}

// An organization's exit that is no longer approved is closed, with the
// tunnels open through it; another organization's, on the same node, is not.
func TestWithdrawingOneExitClosesItsTunnelsAndNoOthers(t *testing.T) {
	rig := exits(t)
	acme := service{kind: "egress", state: "approved", port: 8443}
	beta := service{kind: "egress", state: "approved", org: "beta", address: inBeta, port: 8443}

	rig.apply(document(acme, beta))
	first := rig.tunnel(inAcme, 8443, "example.test:443")
	second := rig.tunnel(inBeta, 8443, "example.test:443")
	first.flows("through the first exit")
	second.flows("through the second exit")

	withdrawn := acme
	withdrawn.state = "declared"
	rig.apply(document(withdrawn, beta))
	first.ends("after its exit's approval was withdrawn")
	rig.refuses(inAcme, 8443, "the exit whose approval was withdrawn")
	second.flows("after the other organization's exit was withdrawn")
	if rig.said("egress: closed acme ["+inAcme+"]:8443 and the tunnels open through it: this node's document no longer names it") != 1 {
		t.Errorf("the node did not say once which exit it closed and why: %q", rig.lines)
	}
	if rig.said("closed beta") != 0 {
		t.Errorf("the node said it closed an exit it left alone: %q", rig.lines)
	}

	rig.apply(document())
	second.ends("after the last exit left the document")
	if serving := rig.relay.serving(); len(serving) != 0 {
		t.Errorf("with no exit approved the node still serves %s", bound(serving))
	}
}

// The literals an organization allows are a permission the relay acts on, and
// they change while it runs. A document that changes them and nothing else
// reaches the relay that is running: the next request is judged by the new
// list, and nothing is rebound to do it.
func TestAChangedLiteralAllowlistReachesARunningRelay(t *testing.T) {
	rig := exits(t)
	const one, other = "2606:4700::1111", "2606:4700::2222"

	allowing := func(literals ...string) *config.Document {
		d := document(service{kind: "egress", state: "approved", port: 8443})
		d.Egress = &config.Egress{Org: "acme", LiteralAllow: literals}
		return d
	}

	rig.apply(allowing(one))
	held := rig.tunnel(inAcme, 8443, "example.test:443")
	held.flows("through the exit")
	rig.tunnel(inAcme, 8443, "["+one+"]:443").flows("to a literal the document allows")
	rig.refused(inAcme, 8443, "["+other+"]:443", "a literal the document does not allow")

	rig.apply(allowing())
	rig.refused(inAcme, 8443, "["+one+"]:443", "a literal the document no longer allows")

	rig.apply(allowing(other))
	rig.tunnel(inAcme, 8443, "["+other+"]:443").flows("to a literal the document now allows")
	rig.refused(inAcme, 8443, "["+one+"]:443", "the literal that was taken off")

	// A document with no egress block allows no literal.
	rig.apply(document(service{kind: "egress", state: "approved", port: 8443}))
	rig.refused(inAcme, 8443, "["+other+"]:443", "a literal, with no list in the document")

	held.flows("after the list changed three times")

	// The same document again changes nothing, and nothing is said.
	rig.apply(document(service{kind: "egress", state: "approved", port: 8443}))
	if said := rig.said("the literals this node's exits may be asked for changed"); said != 3 {
		t.Errorf("the node said %d times that the list changed, and it changed three times: %q", said, rig.lines)
	}
	if binds := rig.binds(inAcme, 8443); binds != 1 {
		t.Errorf("the exit was bound %d times for a change of its list, want once", binds)
	}
}

// A changed list reaches every running relay, and a list is changed when what
// is on it is, however many that is: with two exits serving, a document that
// swaps one literal for another has both refuse the old and let the new by.
func TestAChangedLiteralAllowlistReachesEveryRunningRelay(t *testing.T) {
	rig := exits(t)
	const one, other = "2606:4700::1111", "2606:4700::2222"

	allowing := func(literal string) *config.Document {
		d := document(
			service{kind: "egress", state: "approved", port: 8443},
			service{kind: "egress", state: "approved", org: "beta", address: inBeta, port: 8443},
		)
		d.Egress = &config.Egress{Org: "acme", LiteralAllow: []string{literal}}
		return d
	}
	both := []string{inAcme, inBeta}

	rig.apply(allowing(one))
	for _, exit := range both {
		rig.tunnel(exit, 8443, "["+one+"]:443").flows("to the literal the document allows, through " + exit)
		rig.refused(exit, 8443, "["+other+"]:443", "a literal the document does not allow, through "+exit)
	}

	rig.apply(allowing(other))
	for _, exit := range both {
		rig.refused(exit, 8443, "["+one+"]:443", "the literal that was swapped out, through "+exit)
		rig.tunnel(exit, 8443, "["+other+"]:443").flows("to the literal that was swapped in, through " + exit)
	}
	if said := rig.said("the literals this node's exits may be asked for changed"); said != 1 {
		t.Errorf("the node said %d times that the list changed, and it changed once after the exits were up: %q", said, rig.lines)
	}
	for _, exit := range both {
		if binds := rig.binds(exit, 8443); binds != 1 {
			t.Errorf("the exit on %s was bound %d times for a change of its list, want once", exit, binds)
		}
	}
}

// A relay's onward work ends when the relay is shut, so a request that has
// no answer yet does not keep a document from being applied: with a request
// waiting in its dial through one exit, a document that withdraws that exit
// and approves another is applied, and the other is bound and serving.
func TestARequestWithNoAnswerYetDoesNotKeepADocumentFromBeingApplied(t *testing.T) {
	rig := exits(t)
	acme := service{kind: "egress", state: "approved", port: 8443}
	beta := service{kind: "egress", state: "approved", org: "beta", address: inBeta, port: 8443}

	rig.apply(document(acme))
	reached := rig.holdDials()

	// Answered when the exit is closed under it, and not before.
	answered := make(chan int, 1)
	go func() {
		_, status := rig.asked(inAcme, 8443, "example.test:443")
		answered <- status
	}()
	select {
	case <-reached:
	case <-time.After(5 * time.Second):
		t.Fatal("the request never reached its dial")
	}

	applied := make(chan error, 1)
	began := time.Now()
	go func() { applied <- rig.tried(document(beta)) }()
	select {
	case err := <-applied:
		if err != nil {
			t.Fatalf("the document was not applied: %v", err)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("the document was not applied three seconds on, with a request waiting in its dial through the exit it withdraws")
	}
	if took := time.Since(began); took > 2*time.Second {
		t.Errorf("the document took %s to apply with a request waiting in its dial", took.Round(time.Millisecond))
	}

	rig.releaseDials()
	if binds := rig.binds(inBeta, 8443); binds != 1 {
		t.Errorf("the newly approved exit was bound %d times, want once", binds)
	}
	rig.tunnel(inBeta, 8443, "example.test:443").flows("through the newly approved exit")
	rig.refuses(inAcme, 8443, "the exit the document withdrew")
	select {
	case status := <-answered:
		if status == http.StatusOK {
			t.Error("the request that was waiting in its dial was let through an exit that was closed")
		}
	case <-time.After(5 * time.Second):
		t.Error("the request that was waiting in its dial was never answered or closed")
	}
}

// Every listener that could not be bound is in what the document is refused
// with, not the last one only.
func TestEveryListenerThatCouldNotBeBoundIsSaid(t *testing.T) {
	rig := exits(t)
	rig.unbindable(inAcme, 8443, true)
	rig.unbindable(inBeta, 8443, true)

	err := rig.tried(document(
		service{kind: "egress", state: "approved", port: 8443},
		service{kind: "egress", state: "approved", org: "beta", address: inBeta, port: 8443},
	))
	if err == nil {
		t.Fatal("a document with two exits that cannot be bound was applied")
	}
	for _, exit := range []string{inAcme, inBeta} {
		if !strings.Contains(err.Error(), "["+exit+"]:8443") {
			t.Errorf("the refusal does not name the exit on %s: %v", exit, err)
		}
	}
}

// A listener that cannot be bound is that listener's failure. The document is
// refused, so it is offered again, and the exits that are serving go on
// serving meanwhile; when the bind works, only the missing one is bound.
func TestAListenerThatCannotBeBoundLeavesTheOthersServing(t *testing.T) {
	rig := exits(t)
	acme := service{kind: "egress", state: "approved", port: 8443}
	beta := service{kind: "egress", state: "approved", org: "beta", address: inBeta, port: 8443}

	rig.apply(document(acme))
	first := rig.tunnel(inAcme, 8443, "example.test:443")
	first.flows("through the one exit there is")

	rig.unbindable(inBeta, 8443, true)
	if err := rig.tried(document(acme, beta)); err == nil {
		t.Fatal("a document whose second exit could not be bound was applied without an error")
	}
	first.flows("after another organization's exit could not be bound")
	rig.tunnel(inAcme, 8443, "example.test:443").flows("a new tunnel, after another organization's exit could not be bound")

	rig.unbindable(inBeta, 8443, false)
	rig.apply(document(acme, beta))
	rig.tunnel(inBeta, 8443, "example.test:443").flows("through the exit that could be bound the second time")
	first.flows("after the other exit was bound")
	if binds := rig.binds(inAcme, 8443); binds != 1 {
		t.Errorf("the exit that was serving all along was bound %d times, want once", binds)
	}
}

// Of two exits a document newly names, the one that cannot be bound does not
// keep the other from being bound, whichever comes first.
func TestAListenerThatCannotBeBoundDoesNotKeepAnotherFromBeingBound(t *testing.T) {
	acme := service{kind: "egress", state: "approved", port: 8443}
	beta := service{kind: "egress", state: "approved", org: "beta", address: inBeta, port: 8443}

	for _, c := range []struct{ failing, working string }{{inAcme, inBeta}, {inBeta, inAcme}} {
		rig := exits(t)
		rig.unbindable(c.failing, 8443, true)

		err := rig.tried(document(acme, beta))
		if err == nil || !strings.Contains(err.Error(), c.failing) {
			t.Fatalf("with [%s]:8443 unbindable the document was applied with: %v", c.failing, err)
		}
		rig.tunnel(c.working, 8443, "example.test:443").flows("through the exit that could be bound")
		rig.refuses(c.failing, 8443, "the exit that could not be bound")
	}
}

// A listener is closed before another is bound: the address and port one
// gives up may be the very ones another takes, as when an organization is
// given another name and keeps its address.
func TestAnExitGivenUpIsClosedBeforeTheOneThatTakesItsAddressIsBound(t *testing.T) {
	rig := exits(t)

	rig.apply(document(service{kind: "egress", state: "approved", port: 8443}))
	held := rig.tunnel(inAcme, 8443, "example.test:443")
	held.flows("through the exit under the organization's first name")

	rig.apply(document(service{kind: "egress", state: "approved", org: "acme-renamed", address: inAcme, port: 8443}))
	held.ends("after its exit was given up for one under the organization's new name")
	rig.tunnel(inAcme, 8443, "example.test:443").flows("through the exit under the organization's new name")
	if binds := rig.binds(inAcme, 8443); binds != 2 {
		t.Errorf("the address and port were bound %d times, want once under each name", binds)
	}
}

// A node below the control plane's floor takes on nothing new and gives up
// nothing it carries: no listener is bound and none is closed, whatever the
// document says of them, and it stops offering. The literals follow the
// document all the same. When the floor is met again the document is carried
// out.
func TestBelowTheFloorTheExitsAreLeftAsTheyAre(t *testing.T) {
	rig := exits(t)
	const literal = "2606:4700::1111"
	acme := service{kind: "egress", state: "approved", port: 8443}
	beta := service{kind: "egress", state: "approved", org: "beta", address: inBeta, port: 8443}

	rig.apply(document(acme))
	held := rig.tunnel(inAcme, 8443, "example.test:443")
	held.flows("through the one exit there is")

	withdrawn := acme
	withdrawn.state = "declared"
	asked := document(withdrawn, beta)
	asked.Egress = &config.Egress{Org: "acme", LiteralAllow: []string{literal}}
	asked.CapverFloor = version.NodeCapver + 1

	rig.apply(asked)
	held.flows("below the floor, after its exit's approval was withdrawn")
	if binds := rig.binds(inBeta, 8443); binds != 0 {
		t.Errorf("below the floor a newly approved exit was bound %d time(s)", binds)
	}
	if offered := rig.advertised.offered(); offered != nil {
		t.Errorf("below the floor the node still offers %v", offered)
	}
	rig.tunnel(inAcme, 8443, "["+literal+"]:443").flows("below the floor, to a literal the document now allows")

	asked.CapverFloor = 0
	rig.apply(asked)
	held.ends("with the floor met again, after its exit's approval was withdrawn")
	rig.tunnel(inBeta, 8443, "example.test:443").flows("with the floor met again, through the newly approved exit")
	if offered := rig.advertised.offered(); len(offered) != 1 {
		t.Errorf("with the floor met again the node offers %v, want its exit", offered)
	}
}

// When the node stops, every exit is closed, and every tunnel.
func TestStoppingClosesEveryExit(t *testing.T) {
	rig := exits(t)
	rig.apply(document(
		service{kind: "egress", state: "approved", port: 8443},
		service{kind: "egress", state: "approved", org: "beta", address: inBeta, port: 8443},
	))
	first := rig.tunnel(inAcme, 8443, "example.test:443")
	second := rig.tunnel(inBeta, 8443, "example.test:443")
	first.flows("through the first exit")
	second.flows("through the second exit")

	rig.relay.stopAll()
	first.ends("after the node stopped")
	second.ends("after the node stopped")
	rig.refuses(inAcme, 8443, "an exit of a node that stopped")
	rig.refuses(inBeta, 8443, "an exit of a node that stopped")
}

// The daemon itself binds the exit its document names, on the node's own
// address, and closes it when the daemon stops: the address and port can be
// bound again as soon as the daemon has returned.
func TestTheDaemonBindsItsExitAndClosesItWhenItStops(t *testing.T) {
	const gatewayAddr, own = "fd06:6e7:0:1::1", "fd06:6e7:0:1::a"

	ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
	defer cancel()
	node := tsnodetest.GatewayNode(t, ctx, []string{own}, []string{gatewayAddr})
	defer node.Close()
	if _, err := node.AdoptAddresses(ctx); err != nil {
		t.Fatal(err)
	}

	var gateway config.Gateway
	gateway, server := testGateway(t, gatewayAddr, 443, func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case config.Path:
			if r.URL.Query().Get("since") == "" {
				json.NewEncoder(w).Encode(config.Document{RendererVersion: config.RendererVersion, Revision: 1, Gateway: gateway,
					Grants:   []tsnode.ConfigGrant{{Org: "first", Address: own}},
					Services: []config.Service{{Kind: "egress", Org: "first", Port: 8443, State: "approved"}}})
				return
			}
			<-r.Context().Done()
		default:
			w.WriteHeader(204)
		}
	})

	const device = "6f1c2d3e-4a5b-4c6d-8e7f-a1b2c3d4e5f6"
	store := &state.Store{Dir: t.TempDir()}
	identity := state.Node{NodeID: device, NodeCredential: "the-nodes-own-credential", HeadURL: "https://head.example",
		Hostname: "box", GatewayAddr: gatewayAddr, GatewayPort: 443, CAPEM: gateway.CAPEM}
	if err := store.SaveNode(identity); err != nil {
		t.Fatal(err)
	}

	var mu sync.Mutex
	var logs strings.Builder
	logf := func(format string, args ...any) {
		mu.Lock()
		defer mu.Unlock()
		fmt.Fprintf(&logs, format+"\n", args...)
	}
	said := func(what string) bool {
		mu.Lock()
		defer mu.Unlock()
		return strings.Contains(logs.String(), what)
	}
	dial := func(ctx context.Context, network, _ string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, network, server.Listener.Addr().String())
	}
	attendance := Attendance{Session: Session{Node: node}, Store: store, Identity: identity,
		Env: enroll.Env{GatewayAddr: netip.MustParseAddrPort("[" + gatewayAddr + "]:443")}}

	running, stop := context.WithCancel(ctx)
	defer stop()
	done := make(chan error, 1)
	go func() {
		done <- runDaemon(running, Options{Interface: true}, attendance, logf, always(dial), reportTicks{})
	}()

	for want := "egress: serving first [" + own + "]:8443"; !said(want); {
		select {
		case err := <-done:
			t.Fatalf("the daemon stopped before it said %q: %v", want, err)
		case <-ctx.Done():
			mu.Lock()
			defer mu.Unlock()
			t.Fatalf("the daemon never said %q:\n%s", want, logs.String())
		case <-time.After(10 * time.Millisecond):
		}
	}

	// While the daemon runs the exit holds its address and port, which is
	// what makes a second bind afterwards say anything.
	at := netip.MustParseAddr(own)
	if second, err := node.Listen(at, 8443); err == nil {
		second.Close()
		t.Fatal("the exit's address and port could be bound a second time while the daemon served on them, so nothing is learned from binding them later")
	}

	stop()
	<-done
	again, err := node.Listen(at, 8443)
	if err != nil {
		t.Fatalf("the exit was still bound after the daemon stopped: %v", err)
	}
	again.Close()
}

// exitRig is a node's exits with everything outside this package stood in
// for: listeners on loopback where the overlay's would be, a control plane
// that admits whatever it is asked, a name that resolves to a public address,
// and a dial that lands on a server that says back what it is told.
type exitRig struct {
	t          *testing.T
	relay      *relays
	advertised *advertisement

	mu      sync.Mutex
	lines   []string
	bound   map[netip.AddrPort]*exitListener
	count   map[netip.AddrPort]int
	failing map[netip.AddrPort]bool

	// reached is set while every onward dial is held: a dial then says it
	// was reached and waits for its context to end.
	reached     chan struct{}
	reachedOnce *sync.Once
}

// holdDials has every onward dial from now on wait for its context to end,
// and answers a channel that is closed when the first one is reached.
func (r *exitRig) holdDials() <-chan struct{} {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.reached, r.reachedOnce = make(chan struct{}), &sync.Once{}
	return r.reached
}

func (r *exitRig) releaseDials() {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.reached, r.reachedOnce = nil, nil
}

func (r *exitRig) dialHeld() (chan struct{}, *sync.Once) {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.reached, r.reachedOnce
}

func exits(t *testing.T) *exitRig {
	t.Helper()

	upstream, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { upstream.Close() })
	go func() {
		for {
			conn, err := upstream.Accept()
			if err != nil {
				return
			}
			go func() {
				defer conn.Close()
				_, _ = io.Copy(conn, conn)
			}()
		}
	}()

	control := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/overlay/egress/admit" {
			fmt.Fprint(w, `{"decision": "admit", "fact_id": "a-fact"}`)
		}
	}))
	t.Cleanup(control.Close)
	admit := egress.NewAdmitClient(control.Client(), control.URL, "a-credential")

	rig := &exitRig{
		t:          t,
		advertised: &advertisement{services: []report.Service{{Kind: "egress", Port: 8443}}},
		bound:      map[netip.AddrPort]*exitListener{},
		count:      map[netip.AddrPort]int{},
		failing:    map[netip.AddrPort]bool{},
	}
	rig.relay = &relays{
		listen: rig,
		wire: func(document *config.Document) egress.Config {
			// The document's half is the real one. The node's half is stood
			// in for: there is no node.
			cfg := egress.NewConfig(document, nil, admit)
			cfg.Peers = func(netip.Addr) egress.PeerResolver { return aPeer{} }
			cfg.Lookup = func(context.Context, string) ([]netip.Addr, error) {
				return []netip.Addr{netip.MustParseAddr("2606:4700::1111")}, nil
			}
			cfg.Dial = func(ctx context.Context, _, _ string) (net.Conn, error) {
				if reached, once := rig.dialHeld(); reached != nil {
					once.Do(func() { close(reached) })
					<-ctx.Done()
					return nil, ctx.Err()
				}
				return (&net.Dialer{}).DialContext(ctx, "tcp", upstream.Addr().String())
			}
			return cfg
		},
	}
	t.Cleanup(rig.relay.stopAll)

	return rig
}

type aPeer struct{}

func (aPeer) WhoIs(context.Context, net.Addr) (netip.Addr, error) {
	return netip.MustParseAddr("fd06:6e7:0:1::7"), nil
}

// Listen stands in for the overlay's: a loopback listener kept under the
// address and port it was asked for. As on the overlay, an address and port
// that is still bound cannot be bound again.
func (r *exitRig) Listen(address netip.Addr, port uint16) (net.Listener, error) {
	at := netip.AddrPortFrom(address, port)

	r.mu.Lock()
	defer r.mu.Unlock()
	if r.failing[at] {
		return nil, fmt.Errorf("%s cannot be bound", at)
	}
	if held, ok := r.bound[at]; ok && !held.closed() {
		return nil, fmt.Errorf("%s is already bound", at)
	}

	inner, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return nil, err
	}
	listener := &exitListener{Listener: inner}
	r.bound[at] = listener
	r.count[at]++
	return listener, nil
}

type exitListener struct {
	net.Listener
	mu   sync.Mutex
	shut bool
}

func (l *exitListener) Close() error {
	l.mu.Lock()
	l.shut = true
	l.mu.Unlock()
	return l.Listener.Close()
}

func (l *exitListener) closed() bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.shut
}

func (r *exitRig) unbindable(address string, port uint16, failing bool) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.failing[netip.AddrPortFrom(netip.MustParseAddr(address), port)] = failing
}

func (r *exitRig) binds(address string, port uint16) int {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.count[netip.AddrPortFrom(netip.MustParseAddr(address), port)]
}

// tried gives the node a document, the way the config channel does.
func (r *exitRig) tried(document *config.Document) error {
	return carryOut(context.Background(), nil, document, r.relay, r.advertised, func(format string, args ...any) {
		r.mu.Lock()
		defer r.mu.Unlock()
		r.lines = append(r.lines, fmt.Sprintf(format, args...))
	})
}

// said is how many of the lines the node has said hold the words.
func (r *exitRig) said(words string) int {
	r.mu.Lock()
	defer r.mu.Unlock()

	count := 0
	for _, line := range r.lines {
		if strings.Contains(line, words) {
			count++
		}
	}
	return count
}

func (r *exitRig) apply(document *config.Document) {
	r.t.Helper()
	if err := r.tried(document); err != nil {
		r.t.Fatalf("the document was not applied: %v", err)
	}
}

// asked sends a CONNECT for the target to the exit at the address and port,
// and answers the connection and the status it was given. A connection that
// cannot be made at all answers status 0.
func (r *exitRig) asked(address string, port uint16, target string) (*exitTunnel, int) {
	r.t.Helper()

	r.mu.Lock()
	listener, ok := r.bound[netip.AddrPortFrom(netip.MustParseAddr(address), port)]
	r.mu.Unlock()
	if !ok {
		return nil, 0
	}

	conn, err := net.DialTimeout("tcp", listener.Addr().String(), 2*time.Second)
	if err != nil {
		return nil, 0
	}
	r.t.Cleanup(func() { conn.Close() })

	_ = conn.SetDeadline(time.Now().Add(5 * time.Second))
	fmt.Fprintf(conn, "CONNECT %s HTTP/1.1\r\nHost: %s\r\n\r\n", target, target)
	reader := bufio.NewReader(conn)
	response, err := http.ReadResponse(reader, nil)
	if err != nil {
		return nil, 0
	}
	_ = conn.SetDeadline(time.Time{})

	return &exitTunnel{t: r.t, conn: conn, reader: reader}, response.StatusCode
}

// tunnel opens a tunnel that must be let through.
func (r *exitRig) tunnel(address string, port uint16, target string) *exitTunnel {
	r.t.Helper()
	tunnel, status := r.asked(address, port, target)
	if status != http.StatusOK {
		r.t.Fatalf("a tunnel to %s through [%s]:%d was answered %d, want 200", target, address, port, status)
	}
	return tunnel
}

// refused is a request the exit answers, and does not let through.
func (r *exitRig) refused(address string, port uint16, target, what string) {
	r.t.Helper()
	if _, status := r.asked(address, port, target); status != http.StatusForbidden {
		r.t.Errorf("%s (%s) was answered %d, want 403", what, target, status)
	}
}

// refuses is an exit that is not there: nothing answers at its address and port.
func (r *exitRig) refuses(address string, port uint16, what string) {
	r.t.Helper()
	if _, status := r.asked(address, port, "example.test:443"); status != 0 {
		r.t.Errorf("%s still answers: a request to it was answered %d", what, status)
	}
}

type exitTunnel struct {
	t      *testing.T
	conn   net.Conn
	reader *bufio.Reader
}

// flows says a line into the tunnel and reads it back.
func (e *exitTunnel) flows(when string) {
	e.t.Helper()

	_ = e.conn.SetDeadline(time.Now().Add(5 * time.Second))
	defer e.conn.SetDeadline(time.Time{})

	if _, err := io.WriteString(e.conn, "a line\n"); err != nil {
		e.t.Fatalf("%s: the tunnel does not flow, writing to it: %v", when, err)
	}
	line, err := e.reader.ReadString('\n')
	if err != nil || strings.TrimSpace(line) != "a line" {
		e.t.Fatalf("%s: the tunnel does not flow, reading from it: %q, %v", when, line, err)
	}
}

// ends reads the tunnel until it is closed, and fails if it is still open
// five seconds on.
func (e *exitTunnel) ends(when string) {
	e.t.Helper()

	_ = e.conn.SetReadDeadline(time.Now().Add(5 * time.Second))
	_, err := e.reader.ReadByte()

	var timeout net.Error
	switch {
	case err == nil:
		e.t.Fatalf("%s: the tunnel carried a byte nobody sent", when)
	case errors.As(err, &timeout) && timeout.Timeout():
		e.t.Fatalf("%s: the tunnel was still open five seconds on", when)
	}
}
