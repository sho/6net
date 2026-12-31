// Package egresstest gives a node's exit relays a rig to run on, and says
// whether a node's exits follow its config documents. Import it only from
// _test.go files.
//
// Two long-lived modes serve exits, the daemon and RunRelay, and each has a
// config loop of its own around the one set of relays (egress.Relays).
// Follow is what a document means for the exits whichever mode carries it
// out, so each mode is run through it.
package egresstest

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
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/egress"
	"github.com/sho/6net/client/internal/tsnode"
)

// The node's address in each of the organizations it can be an exit for.
const (
	InAcme = "fd06:6e7:0:1::a"
	InBeta = "fd06:6e7:0:2::a"
)

// Exit is an egress service in a document: approved, unless it says another
// state, on this node's address in its organization.
type Exit struct {
	Org     string
	Address string
	Port    int
	State   string
}

// Acme and Beta are the exits of two organizations on one node.
var (
	Acme = Exit{Org: "acme", Address: InAcme, Port: 8443}
	Beta = Exit{Org: "beta", Address: InBeta, Port: 8443}
)

// Document is a document that names these exits.
func Document(exits ...Exit) *config.Document {
	document := &config.Document{RendererVersion: config.RendererVersion, Revision: 1}
	for _, exit := range exits {
		state := exit.State
		if state == "" {
			state = "approved"
		}
		document.Services = append(document.Services, config.Service{
			ID: exit.Org + "-egress", Kind: "egress", Org: exit.Org, Port: exit.Port, State: state,
		})
		document.Grants = append(document.Grants, tsnode.ConfigGrant{Org: exit.Org, Address: exit.Address})
	}
	return document
}

// Allowing is the document with a list of the literals its exits may be
// asked for.
func Allowing(document *config.Document, literals ...string) *config.Document {
	document.Egress = &config.Egress{Org: "acme", LiteralAllow: literals}
	return document
}

// Runner is a mode that is running, as its config channel sees it.
type Runner struct {
	// Give hands the mode a document and returns once it is applied. A
	// document that is not is a failed test.
	Give func(*config.Document)
	// Unchanged returns once the mode has heard, after the call, that there
	// is no newer document.
	Unchanged func()
}

// Follow runs a mode through what documents mean for its exits. start runs
// the mode with the rig's Relays as its exits, for one test.
func Follow(t *testing.T, start func(t *testing.T, rig *Rig) Runner) {
	// A node can be the exit of more than one organization, with a listener
	// for each. What a document changes about one of them is that one's
	// business: the tunnels open through the others were not withdrawn by
	// anybody, and carry on.
	t.Run("a listener that did not change keeps its tunnels", func(t *testing.T) {
		rig := New(t)
		mode := start(t, rig)

		mode.Give(Document(Acme))
		first := rig.Open(InAcme, 8443, "example.test:443")
		first.Flows("through the one exit there is")

		// A second organization's service is approved.
		mode.Give(Document(Acme, Beta))
		first.Flows("after a second organization's exit was approved")
		second := rig.Open(InBeta, 8443, "example.test:443")
		second.Flows("through the second organization's exit")

		// The second organization's service moves to another port: its
		// listener is another one, and the tunnel through the old one ends
		// with it.
		moved := Beta
		moved.Port = 9443
		mode.Give(Document(Acme, moved))
		second.Ends("after its exit moved to another port")
		first.Flows("after the other organization's exit moved to another port")
		rig.Gone(InBeta, 8443, "the port the exit moved away from")
		rig.Open(InBeta, 9443, "example.test:443").Flows("through the port the exit moved to")

		if binds := rig.Binds(InAcme, 8443); binds != 1 {
			t.Errorf("the exit that did not change was bound %d times, want once", binds)
		}
	})

	// An organization's exit that is no longer approved is closed, with the
	// tunnels open through it; another organization's, on the same node, is
	// not.
	t.Run("withdrawing one exit closes its tunnels and no others", func(t *testing.T) {
		rig := New(t)
		mode := start(t, rig)

		mode.Give(Document(Acme, Beta))
		first := rig.Open(InAcme, 8443, "example.test:443")
		second := rig.Open(InBeta, 8443, "example.test:443")
		first.Flows("through the first exit")
		second.Flows("through the second exit")

		withdrawn := Acme
		withdrawn.State = "declared"
		mode.Give(Document(withdrawn, Beta))
		first.Ends("after its exit's approval was withdrawn")
		rig.Gone(InAcme, 8443, "the exit whose approval was withdrawn")
		second.Flows("after the other organization's exit was withdrawn")
		if rig.Said("egress: closed acme ["+InAcme+"]:8443 and the tunnels open through it: this node's document no longer names it") != 1 {
			t.Errorf("the node did not say once which exit it closed and why: %q", rig.Lines())
		}
		if rig.Said("closed beta") != 0 {
			t.Errorf("the node said it closed an exit it left alone: %q", rig.Lines())
		}

		// Neither is approved now. The node keeps its addresses.
		other := Beta
		other.State = "declared"
		mode.Give(Document(withdrawn, other))
		second.Ends("after the last exit was withdrawn")
		rig.Gone(InBeta, 8443, "the last exit, withdrawn")
	})

	// The literals an organization allows are a permission the relay acts
	// on, and they change while it runs. A document that changes them and
	// nothing else reaches the relay that is running: the next request is
	// judged by the new list, and nothing is rebound to do it.
	t.Run("a changed list of literals reaches a running relay", func(t *testing.T) {
		rig := New(t)
		mode := start(t, rig)
		const one, other = "2606:4700::1111", "2606:4700::2222"

		mode.Give(Allowing(Document(Acme), one))
		held := rig.Open(InAcme, 8443, "example.test:443")
		held.Flows("through the exit")
		rig.Open(InAcme, 8443, "["+one+"]:443").Flows("to a literal the document allows")
		rig.Refused(InAcme, 8443, "["+other+"]:443", "a literal the document does not allow")

		mode.Give(Allowing(Document(Acme)))
		rig.Refused(InAcme, 8443, "["+one+"]:443", "a literal the document no longer allows")

		mode.Give(Allowing(Document(Acme), other))
		rig.Open(InAcme, 8443, "["+other+"]:443").Flows("to a literal the document now allows")
		rig.Refused(InAcme, 8443, "["+one+"]:443", "the literal that was taken off")

		// A document with no egress block allows no literal.
		mode.Give(Document(Acme))
		rig.Refused(InAcme, 8443, "["+other+"]:443", "a literal, with no list in the document")

		held.Flows("after the list changed three times")

		// The same document again changes nothing, and nothing is said.
		mode.Give(Document(Acme))
		if said := rig.Said("the literals this node's exits may be asked for changed"); said != 3 {
			t.Errorf("the node said %d times that the list changed, and it changed three times: %q", said, rig.Lines())
		}
		if binds := rig.Binds(InAcme, 8443); binds != 1 {
			t.Errorf("the exit was bound %d times for a change of its list, want once", binds)
		}
	})

	// A listener that cannot be bound is that listener's failure. The
	// document is applied, the node says which exit is not bound and why,
	// and the exits that are serving go on serving. The missing one, and no
	// other, is bound on a poll that finds nothing new, once it can be.
	t.Run("a listener that cannot be bound leaves the others serving and is tried again", func(t *testing.T) {
		rig := New(t)
		mode := start(t, rig)

		mode.Give(Document(Acme))
		first := rig.Open(InAcme, 8443, "example.test:443")
		first.Flows("through the one exit there is")

		rig.Unbindable(InBeta, 8443, "the address is not up yet")
		mode.Give(Document(Acme, Beta))
		first.Flows("after another organization's exit could not be bound")
		rig.Open(InAcme, 8443, "example.test:443").Flows("a new tunnel, after another organization's exit could not be bound")
		mode.Unchanged()
		if said := rig.Said("egress: beta [" + InBeta + "]:8443 is not bound"); said != 1 {
			t.Errorf("the node said %d times that the exit is not bound, want once: %q", said, rig.Lines())
		}
		if rig.Said("the address is not up yet") != 1 {
			t.Errorf("the node did not say once why the exit is not bound: %q", rig.Lines())
		}

		rig.Unbindable(InBeta, 8443, "")
		mode.Unchanged()
		rig.Open(InBeta, 8443, "example.test:443").Flows("through the exit that could be bound later")
		first.Flows("after the other exit was bound")
		if binds := rig.Binds(InAcme, 8443); binds != 1 {
			t.Errorf("the exit that was serving all along was bound %d times, want once", binds)
		}
	})
}

// Rig is a node's exits with everything outside them stood in for: listeners
// on loopback where the overlay's would be, a control plane that admits
// whatever it is asked, a name that resolves to a public address, and a dial
// that lands on a server that says back what it is told.
type Rig struct {
	// Relays is the exits.
	Relays *egress.Relays

	t testing.TB

	mu      sync.Mutex
	lines   []string
	bound   map[netip.AddrPort]*listener
	count   map[netip.AddrPort]int
	failing map[netip.AddrPort]string

	// reached is set while every onward dial is held: a dial then says it
	// was reached and waits for its context to end.
	reached     chan struct{}
	reachedOnce *sync.Once

	// reports is how many close reports have reached the control plane, and
	// mute says that it answers none of them.
	reports int
	mute    bool
}

// MuteReports has the control plane answer no close report from now on.
func (r *Rig) MuteReports() {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.mute = true
}

// Reports is how many close reports have reached the control plane.
func (r *Rig) Reports() int {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.reports
}

// reported is a close report reaching the control plane.
func (r *Rig) reported(request *http.Request) {
	// Read whole, so that the server sees whoever sent it give up.
	_, _ = io.Copy(io.Discard, request.Body)

	r.mu.Lock()
	r.reports++
	mute := r.mute
	r.mu.Unlock()
	if mute {
		<-request.Context().Done()
	}
}

// HoldDials has every onward dial from now on wait for its context to end,
// and answers a channel that is closed when the first one is reached.
func (r *Rig) HoldDials() <-chan struct{} {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.reached, r.reachedOnce = make(chan struct{}), &sync.Once{}
	return r.reached
}

// ReleaseDials lets every onward dial from now on through again.
func (r *Rig) ReleaseDials() {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.reached, r.reachedOnce = nil, nil
}

func (r *Rig) dialHeld() (chan struct{}, *sync.Once) {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.reached, r.reachedOnce
}

// New is a node with no exit bound yet.
func New(t testing.TB) *Rig {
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

	rig := &Rig{
		t:       t,
		bound:   map[netip.AddrPort]*listener{},
		count:   map[netip.AddrPort]int{},
		failing: map[netip.AddrPort]string{},
	}

	control := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/overlay/egress/admit":
			fmt.Fprint(w, `{"decision": "admit", "fact_id": "a-fact"}`)
		case "/overlay/egress/close":
			rig.reported(r)
		}
	}))
	t.Cleanup(control.Close)
	admit := egress.NewAdmitClient(control.Client(), control.URL, "a-credential")

	rig.Relays = &egress.Relays{
		Listen: rig,
		Log:    rig.Logf,
		Wire: func(document *config.Document) egress.Config {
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
	t.Cleanup(rig.Relays.StopAll)

	return rig
}

type aPeer struct{}

func (aPeer) WhoIs(context.Context, net.Addr) (netip.Addr, error) {
	return netip.MustParseAddr("fd06:6e7:0:1::7"), nil
}

// Listen stands in for the overlay's: a loopback listener kept under the
// address and port it was asked for. As on the overlay, an address and port
// that is still bound cannot be bound again.
func (r *Rig) Listen(address netip.Addr, port uint16) (net.Listener, error) {
	at := netip.AddrPortFrom(address, port)

	r.mu.Lock()
	defer r.mu.Unlock()
	if why := r.failing[at]; why != "" {
		return nil, errors.New(why)
	}
	if before, ok := r.bound[at]; ok && !before.closed() {
		return nil, fmt.Errorf("%s is already bound", at)
	}

	inner, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return nil, err
	}
	held := &listener{Listener: inner}
	r.bound[at] = held
	r.count[at]++
	return held, nil
}

type listener struct {
	net.Listener
	mu   sync.Mutex
	shut bool
}

func (l *listener) Close() error {
	l.mu.Lock()
	l.shut = true
	l.mu.Unlock()
	return l.Listener.Close()
}

func (l *listener) closed() bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.shut
}

// Unbindable has the address and port fail to bind from now on, for a reason,
// or with none, be bindable again.
func (r *Rig) Unbindable(address string, port uint16, why string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.failing[netip.AddrPortFrom(netip.MustParseAddr(address), port)] = why
}

// Binds is how many times the address and port have been bound.
func (r *Rig) Binds(address string, port uint16) int {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.count[netip.AddrPortFrom(netip.MustParseAddr(address), port)]
}

// Logf is where the node under test says what it does.
func (r *Rig) Logf(format string, args ...any) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.lines = append(r.lines, fmt.Sprintf(format, args...))
}

// Lines is what the node has said.
func (r *Rig) Lines() []string {
	r.mu.Lock()
	defer r.mu.Unlock()
	return slices.Clone(r.lines)
}

// Said is how many of the lines the node has said hold the words.
func (r *Rig) Said(words string) int {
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

// Asked sends a CONNECT for the target to the exit at the address and port,
// and answers the connection and the status it was given. A connection that
// cannot be made at all answers status 0, and so does an exit whose listener is
// closed: its loopback port is anybody's by then, and whatever answers there is
// not the exit.
func (r *Rig) Asked(address string, port uint16, target string) (*Tunnel, int) {
	r.t.Helper()

	r.mu.Lock()
	at, ok := r.bound[netip.AddrPortFrom(netip.MustParseAddr(address), port)]
	r.mu.Unlock()
	if !ok || at.closed() {
		return nil, 0
	}

	conn, err := net.DialTimeout("tcp", at.Addr().String(), 2*time.Second)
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

	return &Tunnel{t: r.t, conn: conn, reader: reader}, response.StatusCode
}

// Dial is a connection to the exit at the address and port, on which nothing has
// been said.
func (r *Rig) Dial(address string, port uint16) net.Conn {
	r.t.Helper()
	r.mu.Lock()
	at := r.bound[netip.AddrPortFrom(netip.MustParseAddr(address), port)]
	r.mu.Unlock()
	conn, err := net.DialTimeout("tcp", at.Addr().String(), 2*time.Second)
	if err != nil {
		r.t.Fatal(err)
	}
	r.t.Cleanup(func() { conn.Close() })
	return conn
}

// Open opens a tunnel that must be let through.
func (r *Rig) Open(address string, port uint16, target string) *Tunnel {
	r.t.Helper()
	tunnel, status := r.Asked(address, port, target)
	if status != http.StatusOK {
		r.t.Fatalf("a tunnel to %s through [%s]:%d was answered %d, want 200", target, address, port, status)
	}
	return tunnel
}

// Refused is a request the exit answers, and does not let through.
func (r *Rig) Refused(address string, port uint16, target, what string) {
	r.t.Helper()
	if _, status := r.Asked(address, port, target); status != http.StatusForbidden {
		r.t.Errorf("%s (%s) was answered %d, want 403", what, target, status)
	}
}

// Gone is an exit that is not there: its listener is closed, and nothing answers
// at its address and port.
func (r *Rig) Gone(address string, port uint16, what string) {
	r.t.Helper()
	r.mu.Lock()
	held := r.bound[netip.AddrPortFrom(netip.MustParseAddr(address), port)]
	r.mu.Unlock()
	if held != nil && !held.closed() {
		r.t.Errorf("%s is still bound", what)
	}
	if _, status := r.Asked(address, port, "example.test:443"); status != 0 {
		r.t.Errorf("%s still answers: a request to it was answered %d", what, status)
	}
}

// Tunnel is one tunnel open through an exit.
type Tunnel struct {
	t      testing.TB
	conn   net.Conn
	reader *bufio.Reader
}

// Flows says a line into the tunnel and reads it back.
func (e *Tunnel) Flows(when string) {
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

// Close is the client going, with the tunnel open.
func (e *Tunnel) Close() { _ = e.conn.Close() }

// Ends reads the tunnel until it is closed, and fails if it is still open
// five seconds on.
func (e *Tunnel) Ends(when string) {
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
