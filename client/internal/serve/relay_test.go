package serve

import (
	"bufio"
	"context"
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
	"github.com/sho/6net/client/internal/report"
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
