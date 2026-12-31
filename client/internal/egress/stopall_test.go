package egress_test

import (
	"context"
	"errors"
	"io"
	"net"
	"net/netip"
	"sync"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/egress"
	"github.com/sho/6net/client/internal/egress/egresstest"
	"github.com/sho/6net/client/internal/parting"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
)

// asked is an Ask whose questions a test answers, one at a time.
type asked struct{ came, on chan struct{} }

func newAsked() asked { return asked{make(chan struct{}, 100), make(chan struct{})} }

func (a asked) ask(ctx context.Context, _, _ netip.Addr) bool {
	a.came <- struct{}{}
	select {
	case <-a.on:
		return true
	case <-ctx.Done():
		return false
	}
}

func within(t *testing.T, what string, done <-chan struct{}) {
	t.Helper()
	select {
	case <-done:
	case <-time.After(10 * time.Second):
		t.Fatalf("never: %s", what)
	}
}

// The exits of a node that stops take nothing new, and end what they carry a few
// at a time, over all of them together, with the clients' nodes asked before the
// first and after each few. The tunnels flow until it is their turn. The reports
// go beside that, two at a time, and hold nothing up.
func TestAStopTellsTheClientsAFewAtATime(t *testing.T) {
	rig, a := egresstest.New(t), newAsked()
	rig.Relays.Ask = a.ask
	rig.Relays.Apply(document(acme, beta))
	var open []*egresstest.Tunnel
	for i := range 20 {
		exit := inAcme
		if i >= 10 {
			exit = inBeta
		}
		open = append(open, rig.Open(exit, 8443, "example.test:443"))
	}
	rig.MuteReports()

	over := make(chan struct{})
	go func() { defer close(over); rig.Relays.StopAll() }()
	within(t, "the clients' node was asked", a.came)
	rig.Gone(inAcme, 8443, "the first exit of a node that stops")
	rig.Gone(inBeta, 8443, "the second exit of a node that stops")
	for _, tunnel := range open {
		tunnel.Flows("before its node had answered")
	}

	a.on <- struct{}{}
	within(t, "the node was asked after the first few", a.came)
	for i, tunnel := range open {
		if i < 16 {
			tunnel.Ends("once its node had answered")
		} else {
			tunnel.Flows("before the first few were answered for")
		}
	}
	for deadline := time.Now().Add(5 * time.Second); rig.Reports() < 2 && time.Now().Before(deadline); {
		time.Sleep(time.Millisecond)
	}
	time.Sleep(50 * time.Millisecond) // for one too many to show
	if n := rig.Reports(); n != 2 {
		t.Errorf("%d tunnels were being reported beside the resets, want 2", n)
	}

	a.on <- struct{}{}
	within(t, "the node was asked after the last", a.came)
	for _, tunnel := range open[16:] {
		tunnel.Ends("once the first few were answered for")
	}
	a.on <- struct{}{}
	within(t, "the stop was over", over)
	if n := rig.Reports(); n != len(open) {
		t.Errorf("%d tunnels were reported, want all %d", n, len(open))
	}
}

// An exit that a document takes away is ended at once: the node goes on, and
// nobody is asked. So is one that is moved.
func TestAnExitThatADocumentTakesAwayEndsAtOnce(t *testing.T) {
	moved := acme
	moved.Port = 9443
	for name, then := range map[string]*config.Document{"it is withdrawn": document(beta), "it is moved": document(moved, beta)} {
		t.Run(name, func(t *testing.T) {
			rig, a := egresstest.New(t), newAsked()
			rig.Relays.Ask = a.ask
			t.Cleanup(func() { rig.Relays.Ask = nil }) // for the rig's own stop
			rig.Relays.Apply(document(acme, beta))
			tunnel, other := rig.Open(inAcme, 8443, "example.test:443"), rig.Open(inBeta, 8443, "example.test:443")
			rig.Relays.Apply(then)
			tunnel.Ends("once its exit was taken away")
			other.Flows("through an exit that stays")
			if len(a.came) != 0 {
				t.Error("a node was asked")
			}
			if rig.Reports() != 1 {
				t.Errorf("%d tunnels were reported, want the one that ended", rig.Reports())
			}
		})
	}
}

// Exits that leave are closed, with nothing left to try again, and carry their
// tunnels until they are stopped.
func TestExitsThatLeaveCarryTheirTunnelsUntilTheyAreStopped(t *testing.T) {
	rig := egresstest.New(t)
	rig.Unbindable(inBeta, 8443, "not up")
	rig.Relays.Apply(document(acme, beta))
	tunnel := rig.Open(inAcme, 8443, "example.test:443")
	rig.Relays.Leave()
	rig.Gone(inAcme, 8443, "an exit that is leaving")
	rig.Unbindable(inBeta, 8443, "")
	rig.Relays.Retry()
	if rig.Binds(inBeta, 8443) != 0 {
		t.Error("an exit was bound after the node had begun to stop")
	}
	tunnel.Flows("through an exit that is leaving")
	rig.Relays.StopAll()
	tunnel.Ends("once the exits were stopped")
}

// A stop does not wait for what is still under way once the reports have had their
// time: here a dial that does not hear that it was given up.
func TestAStopOfTheExitsEndsAtItsLimit(t *testing.T) {
	rig := egresstest.New(t)
	dialling, release := make(chan struct{}), make(chan struct{})
	defer close(release)
	wire := rig.Relays.Wire
	rig.Relays.Wire = func(document *config.Document) egress.Config {
		cfg := wire(document)
		cfg.Dial = func(context.Context, string, string) (net.Conn, error) {
			close(dialling)
			<-release
			return nil, errors.New("released")
		}
		return cfg
	}
	rig.Relays.Apply(document(acme))
	client := rig.Dial(inAcme, 8443)
	_, _ = io.WriteString(client, "CONNECT example.test:443 HTTP/1.1\r\nHost: example.test:443\r\n\r\n")
	within(t, "the dial", dialling)

	began := time.Now()
	rig.Relays.StopAll()
	if took := time.Since(began); took < egress.LastReports || took > egress.LastReports+time.Second {
		t.Errorf("the stop took %s, want the time that the reports have, %s", took, egress.LastReports)
	}
	_ = client.SetReadDeadline(time.Now().Add(5 * time.Second))
	var late net.Error
	if n, err := client.Read(make([]byte, 1)); n != 0 || err == nil || err == io.EOF || errors.As(err, &late) && late.Timeout() {
		t.Errorf("its client read %d bytes and then %v, want a reset", n, err)
	}
}

// The reports that are left go once the last tunnel is reset, and do not wait for a
// client's node that has gone quiet.
func TestTheReportsDoNotWaitForANodeThatGoesQuiet(t *testing.T) {
	rig := egresstest.New(t)
	began := time.Now()
	// It answers until half of the limit is over, and nothing after that.
	rig.Relays.Ask = func(ctx context.Context, _, _ netip.Addr) bool {
		if time.Since(began) < parting.Limit/2 {
			select {
			case <-time.After(400 * time.Millisecond):
				return true
			case <-ctx.Done():
				return false
			}
		}
		<-ctx.Done()
		return false
	}
	rig.Relays.Apply(document(acme))
	const open = 100
	for range open {
		rig.Open(inAcme, 8443, "example.test:443")
	}
	rig.MuteReports()
	began = time.Now()
	over := make(chan struct{})
	go func() { defer close(over); rig.Relays.StopAll() }()
	for rig.Reports() < open {
		select {
		case <-over:
			t.Fatalf("%d of %d tunnels were reported when the stop was over", rig.Reports(), open)
		case <-time.After(time.Millisecond):
		}
	}
	if at := time.Since(began); at > parting.Limit-parting.Limit/5+300*time.Millisecond {
		t.Errorf("the last report went out %s after the stop began, want it as the last tunnel is reset", at)
	}
	<-over
}

// The resets have their limit, and the reports a time of their own after it: the
// first take all of theirs here, and no report has an answer.
func TestTheResetsHaveTheirLimitAndTheReportsTimeOfTheirOwn(t *testing.T) {
	rig := egresstest.New(t)
	rig.Relays.Ask = func(ctx context.Context, _, _ netip.Addr) bool {
		select {
		case <-time.After(parting.Limit / 10):
			return true
		case <-ctx.Done():
			return false
		}
	}
	rig.Relays.Apply(document(acme))
	var open []*egresstest.Tunnel
	for range 200 {
		open = append(open, rig.Open(inAcme, 8443, "example.test:443"))
	}
	rig.MuteReports()
	began := time.Now()
	over := make(chan struct{})
	go func() { defer close(over); rig.Relays.StopAll() }()
	for _, tunnel := range open {
		tunnel.Ends("as the exits were stopped")
	}
	if took := time.Since(began); took > parting.Limit {
		t.Errorf("the last tunnel was reset after %s, want no more than %s", took, parting.Limit)
	}
	<-over
	if parting.Limit != 3*time.Second || egress.LastReports != 2*time.Second {
		t.Errorf("the resets have %s and the reports %s, want the three and two seconds that the README adds up", parting.Limit, egress.LastReports)
	}
	if took, most := time.Since(began), parting.Limit+egress.LastReports; took > most+time.Second/2 {
		t.Errorf("the stop took %s, want no more than %s", took, most)
	}
	if n := rig.Reports(); n != len(open) {
		t.Errorf("%d tunnels were reported, want all %d", n, len(open))
	}
}

// A stop is over as soon as the reports have their answers, however little the
// clients' nodes say, and does not take the time that it may.
func TestAStopWhoseReportsAreAnsweredEndsAtOnce(t *testing.T) {
	rig := egresstest.New(t)
	rig.Relays.Ask = func(context.Context, netip.Addr, netip.Addr) bool { return true }
	rig.Relays.Apply(document(acme))
	const open = 40
	for range open {
		rig.Open(inAcme, 8443, "example.test:443")
	}
	began := time.Now()
	rig.Relays.StopAll()
	if took := time.Since(began); took > time.Second {
		t.Errorf("the stop took %s, want it over with the last answer", took)
	}
	if n := rig.Reports(); n != open {
		t.Errorf("%d tunnels were reported, want all %d", n, open)
	}
}

// The reports that are left let the last resets leave the node before they go.
func TestTheLastReportsLetTheLastResetsOut(t *testing.T) {
	rig, a := egresstest.New(t), newAsked()
	rig.Relays.Ask = a.ask
	rig.Relays.Apply(document(acme))
	const open = 10
	var last *egresstest.Tunnel
	for range open {
		last = rig.Open(inAcme, 8443, "example.test:443")
	}
	rig.MuteReports()
	over := make(chan struct{})
	go func() { defer close(over); rig.Relays.StopAll() }()
	within(t, "the clients' node was asked", a.came)
	began := time.Now() // before the last reset, whenever that is
	a.on <- struct{}{}
	within(t, "the node was asked after the last", a.came)
	last.Ends("once its node had answered")
	for rig.Reports() < 3 {
		if time.Since(began) > 5*time.Second {
			t.Fatal("the reports waited for the clients' node")
		}
		time.Sleep(time.Millisecond)
	}
	if waited := time.Since(began); waited < parting.Leave {
		t.Errorf("a third report went %s after the last reset, want %s between them", waited, parting.Leave)
	}
	a.on <- struct{}{}
	within(t, "the stop was over", over)
}

// The reports of exits that have left take turns with those of the stop that
// follows: there are two at a time over both.
func TestTheTurnsAreTheSameFromTheFirst(t *testing.T) {
	rig, a := egresstest.New(t), newAsked()
	rig.Relays.Ask = a.ask
	rig.Relays.Apply(document(acme))
	var open []*egresstest.Tunnel
	for range 20 {
		open = append(open, rig.Open(inAcme, 8443, "example.test:443"))
	}
	rig.MuteReports()
	rig.Relays.Leave()
	for _, tunnel := range open[:2] {
		tunnel.Close()
	}
	for deadline := time.Now().Add(5 * time.Second); rig.Reports() < 2 && time.Now().Before(deadline); {
		time.Sleep(time.Millisecond)
	}
	over := make(chan struct{})
	go func() { defer close(over); rig.Relays.StopAll() }()
	within(t, "the clients' node was asked", a.came)
	a.on <- struct{}{}
	within(t, "the node was asked after the first few", a.came)
	time.Sleep(50 * time.Millisecond) // for one too many to show
	if n := rig.Reports(); n != 2 {
		t.Errorf("%d tunnels were being reported beside the resets, want 2", n)
	}
	a.on <- struct{}{}
	a.on <- struct{}{}
	within(t, "the stop was over", over)
}

// Between nodes: a client's node has tunnels open through an exit and only reads.
// The exit's node is closed as soon as the exits are stopped, and each tunnel ends
// with an error, and is reported.
func TestAClientHearsThatItsExitStops(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), time.Minute)
	defer cancel()
	exit, client := netip.MustParseAddr(inAcme), netip.MustParseAddr("fd06:6e7:0:1::c")
	nodes, stop := tsnodetest.Among(t, ctx,
		tsnodetest.Member{At: []netip.Addr{exit}, Lets: []tsnodetest.Rule{{From: client, To: exit, Port: 8443}}},
		tsnodetest.Member{At: []netip.Addr{client}},
	)
	rig := egresstest.New(t)
	rig.Relays.Listen = egress.OverlayListeners{Node: nodes[0]}
	var mu sync.Mutex
	var answers []bool
	rig.Relays.Ask = func(ctx context.Context, local, far netip.Addr) bool {
		answered := nodes[0].Ask(ctx, local, far)
		mu.Lock()
		defer mu.Unlock()
		answers = append(answers, answered)
		return answered
	}
	rig.Relays.Apply(document(acme))

	const open = 40
	conns := make([]net.Conn, open)
	var opening sync.WaitGroup
	for i := range conns {
		opening.Go(func() {
			conn, err := nodes[1].DialInOrg(ctx, netip.AddrPortFrom(exit, 8443))
			if err != nil {
				t.Error(err)
				return
			}
			t.Cleanup(func() { conn.Close() })
			_, _ = io.WriteString(conn, "CONNECT example.test:443 HTTP/1.1\r\nHost: example.test:443\r\n\r\n")
			head := make([]byte, len("HTTP/1.1 200 OK\r\n\r\n"))
			if _, err := io.ReadFull(conn, head); err != nil || string(head) != "HTTP/1.1 200 OK\r\n\r\n" {
				t.Errorf("a tunnel was answered %q, %v", head, err)
			}
			conns[i] = conn
		})
	}
	opening.Wait()
	if t.Failed() {
		return
	}
	rig.Relays.StopAll()
	stop(0)

	if len(answers) != 4 {
		t.Errorf("the client's node was asked %d times, want 4: before the first few and after each", len(answers))
	}
	for _, answered := range answers {
		if !answered {
			t.Error("a question had no answer")
		}
	}
	for _, conn := range conns {
		_ = conn.SetReadDeadline(time.Now().Add(10 * time.Second))
		_, err := conn.Read(make([]byte, 1))
		var late net.Error
		if err == nil || err == io.EOF || errors.As(err, &late) && late.Timeout() {
			t.Errorf("a client that only reads was told %v, want a reset", err)
		}
	}
	if n := rig.Reports(); n != open {
		t.Errorf("%d tunnels were reported, want all %d", n, open)
	}
}
