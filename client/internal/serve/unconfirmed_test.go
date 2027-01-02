package serve

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/netip"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/overlayhttp"
	"github.com/sho/6net/client/internal/state"
	reading "github.com/sho/6net/client/internal/status"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
)

// A node's own address, the one of another machine that its organization has a link
// to, and one that nobody has.
const (
	ownAt     = "fd06:6e7:0:1::a"
	machineAt = "fd06:6e7:0:1::b"
	nobodyAt  = "fd06:6e7:0:1::c"
)

// answeringMachine is another machine on the network of a node, which answers over TLS as 6net's gateway does,
// with a certificate of its own.
type answeringMachine struct {
	node *tsnode.Node
	own  []netip.Addr
	// name is what the node's network map names as 6net's gateway: nothing to
	// begin with.
	name func(gateways ...string)
	// gateway is this machine with the roots it is verified by.
	gateway config.Gateway
	// enrollments is what the daemon is given to say of them (Options.Enrollments).
	enrollments *state.EnrollmentsStatus
	// document is what it answers the first poll with.
	document config.Document
	// refuses has it answer every poll that the device has no place behind it.
	refuses atomic.Bool
	// revoked has it say that the device was revoked.
	revoked atomic.Bool
	// gone are gateways whose every dial fails at once, for a daemon that has applied a
	// document. Without it a dial to an address nobody has takes its whole time. With
	// holds only the first dial of all does, and each one after it gets no answer.
	gone  []string
	holds bool

	opened atomic.Int32
	mu     sync.Mutex
	asked  []string
}

func answeringOne(t *testing.T, ctx context.Context) *answeringMachine {
	t.Helper()
	m := &answeringMachine{}
	node, other, name := tsnodetest.PairNaming(t, ctx, netip.MustParseAddr(ownAt), netip.MustParseAddr(machineAt))
	m.node, m.name = node, name
	own, err := node.AdoptAddresses(ctx)
	if err != nil {
		t.Fatal(err)
	}
	m.own = own
	gateway, server := testGateway(t, machineAt, 443, m.answer)
	m.gateway = gateway
	m.document = config.Document{RendererVersion: config.RendererVersion, Revision: 7, Gateway: gateway,
		Grants: []tsnode.ConfigGrant{{Org: "acme", Address: ownAt}}}
	ln, err := other.Listen(netip.MustParseAddr(machineAt), 443)
	if err != nil {
		t.Fatal(err)
	}
	over := &http.Server{Handler: server.Config.Handler, TLSConfig: server.TLS, ErrorLog: log.New(io.Discard, "", 0)}
	go over.ServeTLS(counting{ln, &m.opened}, "", "")
	t.Cleanup(func() { over.Close() })
	return m
}

type counting struct {
	net.Listener
	n *atomic.Int32
}

func (c counting) Accept() (net.Conn, error) {
	conn, err := c.Listener.Accept()
	if err == nil {
		c.n.Add(1)
	}
	return conn, err
}

func (m *answeringMachine) answer(w http.ResponseWriter, r *http.Request) {
	m.mu.Lock()
	m.asked = append(m.asked, r.URL.Path)
	m.mu.Unlock()
	switch {
	case r.URL.Path == enroll.Path:
		_ = json.NewEncoder(w).Encode(map[string]string{"node_id": "node-1", "node_credential": "cred"})
	case r.URL.Path == config.Path && m.revoked.Load():
		http.Error(w, `{"error":"node_revoked"}`, http.StatusUnauthorized)
	case r.URL.Path == config.Path && m.refuses.Load():
		http.Error(w, `{"error":"unknown_peer"}`, http.StatusForbidden)
	case r.URL.Path == config.Path && !r.URL.Query().Has("since"):
		_ = json.NewEncoder(w).Encode(m.document)
	case r.URL.Path == config.Path:
		<-r.Context().Done()
	default:
		w.WriteHeader(http.StatusNoContent)
	}
}

func (m *answeringMachine) heard(path string) bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	return slices.Contains(m.asked, path)
}

// silent fails the test if the machine was spoken to at all.
func (m *answeringMachine) silent(t *testing.T) {
	t.Helper()
	if n := m.opened.Load(); n != 0 {
		t.Errorf("%d connections were made to a machine that the network does not name as the gateway", n)
	}
}

// started is a daemon on a directory that has an identity, or an enrollment, with
// the gateway and roots given.
type started struct {
	store *state.Store
	// file is the one that gives the gateway, and was what it held.
	file string
	was  []byte
	stop func() error
	// ended has what the daemon ended with.
	ended chan error

	mu   sync.Mutex
	said []string
}

const identified, enrolling = "an identity", "an enrollment"

// starting has Run go on m's node, as Default does everything but the join.
func starting(t *testing.T, ctx context.Context, m *answeringMachine, with, at, roots string, revision int64) *started {
	t.Helper()
	s := &started{store: &state.Store{Dir: t.TempDir()}, ended: make(chan error, 1)}
	if with == enrolling {
		e := enrollment()
		e.GatewayAddr, e.GatewayCA = at, roots
		if err := s.store.SaveEnrollment(e); err != nil {
			t.Fatal(err)
		}
		s.file = "enrollment.json"
	} else {
		if err := s.store.SaveNode(state.Node{NodeID: "node-1", NodeCredential: "cred", LastRevision: revision, HeadURL: "https://head.example",
			Hostname: "relay-1", GatewayAddr: at, GatewayPort: 443, CAPEM: roots}); err != nil {
			t.Fatal(err)
		}
		s.file = "node.json"
	}
	s.was = s.holds(t)
	deps := Default(func(format string, args ...any) {
		s.mu.Lock()
		defer s.mu.Unlock()
		s.said = append(s.said, fmt.Sprintf(format, args...))
	})
	deps.Join = func(context.Context, enroll.Env, func(context.Context) bool) (Session, error) {
		return Session{Node: m.node, Addresses: m.own}, nil
	}
	if m.gone != nil {
		var dials atomic.Int32
		deps.Attend = func(ctx context.Context, opts Options, a Attendance) error {
			return runDaemon(ctx, opts, a, deps.Log, func(gateway netip.AddrPort) dialFunc {
				if slices.Contains(m.gone, gateway.Addr().String()) {
					return func(ctx context.Context, _, _ string) (net.Conn, error) {
						if dials.Add(1) > 1 && m.holds {
							<-ctx.Done()
							return nil, ctx.Err()
						}
						return nil, errors.New("connection refused")
					}
				}
				return gatewayDial(m.node)(gateway)
			}, reportTicks{})
		}
	}
	run, cancel := context.WithCancel(ctx)
	go func() { s.ended <- Run(run, Options{StateDir: s.store.Dir, Enrollments: m.enrollments}, deps) }()
	var once sync.Once
	var ended error
	s.stop = func() error {
		once.Do(func() { cancel(); ended = <-s.ended })
		return ended
	}
	t.Cleanup(func() { s.stop() })
	return s
}

func (s *started) holds(t *testing.T) []byte {
	t.Helper()
	held, err := os.ReadFile(filepath.Join(s.store.Dir, s.file))
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		t.Fatal(err)
	}
	return held
}

// unchanged fails the test if the file that gave the gateway is not what it was.
func (s *started) unchanged(t *testing.T) {
	t.Helper()
	if got := s.holds(t); string(got) != string(s.was) {
		t.Errorf("%s is now\n%s\nand was\n%s", s.file, got, s.was)
	}
}

// times is how often a line of the log held words.
func (s *started) times(words string) int {
	s.mu.Lock()
	defer s.mu.Unlock()
	n := 0
	for _, line := range s.said {
		if strings.Contains(line, words) {
			n++
		}
	}
	return n
}

// shows waits for what `6net status` is to show.
func (s *started) shows(t *testing.T, ctx context.Context, what string, ok func(reading.Snapshot) bool) {
	t.Helper()
	var last reading.Snapshot
	for {
		got, err := reading.Load(s.store, time.Now())
		if err != nil {
			t.Fatal(err)
		}
		if last = got; ok(got) {
			return
		}
		select {
		case <-ctx.Done():
			s.mu.Lock()
			defer s.mu.Unlock()
			t.Fatalf("status never said %s, and last was %+v; the log:\n%s", what, last, strings.Join(s.said, "\n"))
		case <-time.After(10 * time.Millisecond):
		}
	}
}

func unconfirmedFor(reason string) func(reading.Snapshot) bool {
	return func(s reading.Snapshot) bool {
		return s.State == reading.GatewayUnconfirmed && s.GatewayReason == reason && !s.Stale
	}
}

func live(s reading.Snapshot) bool { return s.State == reading.Live && s.Revision == 7 }

// A daemon that was given the address of another machine on its network, with that
// machine's own roots, sends it nothing. It says that it waits, and a stop is a clean
// one that leaves the directory as it was. When the network names the gateway it goes
// on by itself.
func TestADaemonSendsNothingToAMachineTheNetworkDoesNotNameAsItsGateway(t *testing.T) {
	for _, with := range []string{identified, enrolling} {
		t.Run(with, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
			defer cancel()
			m := answeringOne(t, ctx)
			m.enrollments = &state.EnrollmentsStatus{Reason: state.EnrollmentsLeftOver}
			s := starting(t, ctx, m, with, machineAt, m.gateway.CAPEM, state.NoRevision)
			s.shows(t, ctx, "that it waits", unconfirmedFor(""))
			if last, err := s.store.LoadStatus(); err != nil || last.Enrollments == nil || *last.Enrollments != *m.enrollments {
				t.Errorf("the status of the wait says %+v of enrollments, %v, want %+v", last.Enrollments, err, *m.enrollments)
			}
			// It looks more than once, and sends nothing for that.
			time.Sleep(time.Second)
			if err := s.stop(); err != nil {
				t.Errorf("Run = %v after a stop, want nil", err)
			}
			m.silent(t)
			s.unchanged(t)
			if _, err := s.store.LoadStatus(); !state.IsNoStatus(err) {
				t.Errorf("a status is left after the wait: %v", err)
			}
			if n := s.times(overlayhttp.WaitingForGateway); n != 1 {
				t.Errorf("the log said %d times that it waits, want once", n)
			}
		})
	}
}

func TestADaemonGoesOnOnceTheNetworkNamesItsGateway(t *testing.T) {
	for _, c := range []struct{ with, at string }{
		{identified, machineAt}, {enrolling, machineAt},
		// What was written down is out of date, and the roots are good.
		{identified, nobodyAt}, {enrolling, nobodyAt},
	} {
		t.Run(c.with+" with "+c.at, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
			defer cancel()
			m := answeringOne(t, ctx)
			s := starting(t, ctx, m, c.with, c.at, m.gateway.CAPEM, state.NoRevision)
			s.shows(t, ctx, "that it waits", unconfirmedFor(""))
			m.silent(t)
			s.unchanged(t)

			m.name(machineAt)
			s.shows(t, ctx, "that it is live", live)
			if err := s.stop(); err != nil {
				t.Errorf("Run = %v", err)
			}
			node, err := s.store.LoadNode()
			if err != nil || node.GatewayAddr != machineAt || node.LastRevision != 7 {
				t.Errorf("node.json has %s at revision %d, %v, want %s at 7", node.GatewayAddr, node.LastRevision, err, machineAt)
			}
			if said := s.times("the network names its gateway at"); said != map[bool]int{true: 1}[c.at != machineAt] {
				t.Errorf("the log said %d times that the gateway is at another address", said)
			}
		})
	}
}

// A gateway that the network names and the roots do not vouch for is sent nothing, and
// what is written down stays. The log and the status say what there is to do, and the
// daemon goes on trying.
func TestADaemonSaysThatTheGatewayIsNotOneItWasToldToTrust(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
	defer cancel()
	m := answeringOne(t, ctx)
	m.name(machineAt)
	others, _ := testGateway(t, machineAt, 443, nil)
	s := starting(t, ctx, m, identified, machineAt, others.CAPEM, state.NoRevision)
	s.shows(t, ctx, "what the matter is", unconfirmedFor(state.GatewayUntrustedCertificate))
	for before := m.opened.Load(); m.opened.Load() <= before; time.Sleep(10 * time.Millisecond) {
		if ctx.Err() != nil {
			t.Fatal("the daemon does not go on trying")
		}
	}
	s.shows(t, ctx, "what the matter is, still", unconfirmedFor(state.GatewayUntrustedCertificate))
	if err := s.stop(); err != nil {
		t.Errorf("Run = %v after a stop, want nil", err)
	}
	if s.times(overlayhttp.UntrustedGateway) == 0 {
		t.Error("the log does not say what the matter is")
	}
	if m.mu.Lock(); len(m.asked) != 0 {
		t.Errorf("the gateway was asked %v", m.asked)
	}
	m.mu.Unlock()
	s.unchanged(t)
	if _, err := s.store.LoadStatus(); !state.IsNoStatus(err) {
		t.Errorf("the word is left after the daemon ended: %v", err)
	}
}

// Once a document has been applied the roots are the ones it names, and a certificate
// that those do not vouch for is no doubt about what the device was enrolled with.
func TestTheWordOfAnUntrustedGatewayIsNotSaidAfterTheFirstDocument(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
	defer cancel()
	m := answeringOne(t, ctx)
	m.name(machineAt)
	others, _ := testGateway(t, machineAt, 443, nil)
	m.document.Gateway.CAPEM = others.CAPEM
	s := starting(t, ctx, m, identified, machineAt, m.gateway.CAPEM, state.NoRevision)
	s.shows(t, ctx, "that it is live", live)
	// Every status from here on is one of a device that is live: one that is not is
	// written over by the next heartbeat.
	for s.times("signed by unknown authority") < 3 {
		if last, err := s.store.LoadStatus(); err != nil || last.State != "" {
			t.Fatalf("the status = %+v, %v, want no word of the gateway", last, err)
		}
		if ctx.Err() != nil {
			t.Fatal("no request failed on the roots of the document")
		}
		time.Sleep(time.Millisecond)
	}
}

// For an enrollment that is the error the start ends with, and nothing is spent.
func TestAnEnrollmentIsNotHandedToAGatewayItWasNotToldToTrust(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
	defer cancel()
	m := answeringOne(t, ctx)
	m.name(machineAt)
	others, _ := testGateway(t, machineAt, 443, nil)
	s := starting(t, ctx, m, enrolling, machineAt, others.CAPEM, state.NoRevision)
	for m.opened.Load() == 0 && ctx.Err() == nil {
		time.Sleep(10 * time.Millisecond)
	}
	time.Sleep(200 * time.Millisecond)
	if err := s.stop(); err == nil || !strings.Contains(err.Error(), overlayhttp.UntrustedGateway) {
		t.Errorf("Run = %v, want it to say %q", err, overlayhttp.UntrustedGateway)
	}
	if m.heard(enroll.Path) {
		t.Error("the enrollment was presented")
	}
	s.unchanged(t)
}

// The roots that a first document names are the ones the node has from then on, and
// one more that it was started with is gone.
func TestTheFirstDocumentLeavesOnlyTheRootsItNames(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
	defer cancel()
	m := answeringOne(t, ctx)
	m.name(machineAt)
	others, _ := testGateway(t, machineAt, 443, nil)
	s := starting(t, ctx, m, identified, machineAt, others.CAPEM+m.gateway.CAPEM, state.NoRevision)
	s.shows(t, ctx, "that it is live", live)
	s.stop()
	if node, err := s.store.LoadNode(); err != nil || node.CAPEM != m.gateway.CAPEM {
		t.Errorf("node.json has the roots\n%s, %v, want only the document's", node.CAPEM, err)
	}
}

// A node that has applied a document goes to the address it has from that, whatever
// its map names.
func TestADaemonThatHasADocumentGoesByIt(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
	defer cancel()
	m := answeringOne(t, ctx)
	s := starting(t, ctx, m, identified, machineAt, m.gateway.CAPEM, 3)
	s.shows(t, ctx, "that it is live", live)
	s.stop()
	if s.times(overlayhttp.WaitingForGateway) != 0 {
		t.Error("it waited for the network to name its gateway")
	}
}

// named waits until the node's map names the gateway at each of want and no other.
func (m *answeringMachine) named(t *testing.T, ctx context.Context, want ...string) {
	t.Helper()
	m.name(want...)
	for {
		got, err := m.node.NamedGateways(ctx)
		if err != nil {
			t.Fatal(err)
		}
		if slices.EqualFunc(got, want, func(a netip.Addr, b string) bool { return a.String() == b }) {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
}

// failover is a failover of m's node, which has the gateway at, with roots, and the
// revision its identity was read with.
func (m *answeringMachine) failover(t *testing.T, ctx context.Context, at, roots string, revision int64, ready bool, cause error) (*config.Document, error) {
	t.Helper()
	store := &state.Store{Dir: t.TempDir()}
	identity := state.Node{NodeID: "node-1", NodeCredential: "cred", LastRevision: revision}
	if err := store.SaveNode(identity); err != nil {
		t.Fatal(err)
	}
	g := &liveGateway{dialTo: gatewayDial(m.node)}
	ep, err := g.prepare(config.Gateway{Address: at, Port: 443, CAPEM: roots})
	if err != nil {
		t.Fatal(err)
	}
	g.publish(ep)
	return g.failover(ctx, Attendance{Session: Session{Node: m.node}, Store: store, Identity: identity}, ready, revision, time.Now(), cause)
}

// Another gateway is looked for only where the network names the platform's, whether
// a document has been applied or not. A machine that a link and a public name lead to
// is not dialled, and so is sent no credential, also where it has a certificate for its
// address that the node's roots vouch for. The same machine is the gateway once the
// platform's name leads to it, as after a move.
func TestAFailoverGoesOnlyToNamedGateways(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
	defer cancel()
	m := answeringOne(t, ctx)
	others, _ := testGateway(t, nobodyAt, 443, nil)
	began := errors.New("unreachable")
	devices := []struct {
		name     string
		revision int64
		ready    bool
	}{
		{"before the first document", state.NoRevision, false},
		{"started with a document", 3, false},
		{"applied its first since it started", state.NoRevision, true},
		{"applied another since it started", 3, true},
	}
	for _, named := range [][]string{{nobodyAt}, {}} {
		m.named(t, ctx, named...)
		for _, roots := range []string{m.gateway.CAPEM, others.CAPEM} {
			for _, d := range devices {
				if doc, err := m.failover(t, ctx, nobodyAt, roots, d.revision, d.ready, began); doc != nil || err != began {
					t.Errorf("%s, with %v named: failover = %v, %v, want the failure it began with", d.name, named, doc, err)
				}
			}
		}
	}
	m.silent(t)
	m.named(t, ctx, machineAt)
	for _, d := range devices {
		if doc, err := m.failover(t, ctx, nobodyAt, m.gateway.CAPEM, d.revision, d.ready, began); err != nil || doc.Revision != 7 {
			t.Errorf("%s, with the gateway moved: failover = %v, %v, want the document", d.name, doc, err)
		}
	}
}

// A daemon that has applied a document, and whose gateway does not answer, sends
// nothing to what else its map has, and goes to the gateway once the network names it
// at another address.
func TestADaemonWhoseGatewayIsGoneGoesOnlyToTheOneTheNetworkNames(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
	defer cancel()
	m := answeringOne(t, ctx)
	m.gone = []string{nobodyAt}
	m.named(t, ctx, nobodyAt)
	s := starting(t, ctx, m, identified, nobodyAt, m.gateway.CAPEM, 3)
	for s.times("trying again") < 2 {
		if ctx.Err() != nil {
			t.Fatal("the daemon did not try its gateway twice")
		}
		time.Sleep(20 * time.Millisecond)
	}
	m.silent(t)
	s.unchanged(t)
	m.named(t, ctx, machineAt)
	s.shows(t, ctx, "that it is live", live)
}

// A daemon whose gateway has failed it goes to another one as soon as the network first
// names it, though the ask that is under way at its own would go on for half a minute and
// the wait after that as long again. A map that names the same ones says nothing new.
func TestADaemonAsksAtAGatewayAsSoonAsTheNetworkFirstNamesIt(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
	defer cancel()
	m := answeringOne(t, ctx)
	// The lowest of the three, so the one that a failover goes to first otherwise.
	const goneToo = "fd06:6e7:0:1::9"
	m.gone, m.holds = []string{nobodyAt, goneToo}, true
	m.named(t, ctx, nobodyAt)
	s := starting(t, ctx, m, identified, nobodyAt, m.gateway.CAPEM, 3)
	const first = "the network names 6net's gateway at "
	said := func(what string) {
		t.Helper()
		for s.times(what) == 0 {
			if ctx.Err() != nil {
				t.Fatalf("the log never said %q", what)
			}
			time.Sleep(10 * time.Millisecond)
		}
	}
	said("trying again")
	m.named(t, ctx, goneToo, nobodyAt)
	said(first + goneToo)
	// The map is read more than once in this time, and names nothing new.
	time.Sleep(6 * time.Second)
	if n := s.times(first); n != 1 {
		t.Errorf("the log said %d times that the network names a gateway now, want once", n)
	}
	m.silent(t)
	m.named(t, ctx, goneToo, machineAt, nobodyAt)
	began := time.Now()
	s.shows(t, ctx, "that it is live", live)
	if took := time.Since(began); took > 10*time.Second {
		t.Errorf("the daemon was served %s after the network named a gateway that answers", took)
	}
	said(first + machineAt)
}

// unknownPeer is a gateway's refusal of a device that has no place behind it, as the
// config loop has it.
func unknownPeer() error {
	return &config.HTTPError{StatusCode: http.StatusForbidden, Reason: "unknown_peer"}
}

// That no gateway knows a place at the device's address does not say that the device was
// revoked. A failover in which each of them answers that, or in which there is nobody
// else to ask, ends with something to try again after.
func TestARefusalForWantOfAPlaceIsNeverTheLastWord(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
	defer cancel()
	m := answeringOne(t, ctx)
	m.refuses.Store(true)
	refused := func(what string) {
		t.Helper()
		doc, err := m.failover(t, ctx, nobodyAt, m.gateway.CAPEM, 3, true, unknownPeer())
		if _, ends := exitcodes.Of(err); doc != nil || !config.UnknownPeer(err) || ends {
			t.Errorf("%s: failover = %v, %v, want the refusal, and not as the end", what, doc, err)
		}
	}
	m.named(t, ctx)
	refused("no gateway named, beside other names")
	m.named(t, ctx, nobodyAt)
	refused("the gateway in use named alone")
	m.silent(t)
	m.named(t, ctx, machineAt)
	refused("another named, which refuses too")
	if !m.heard(config.Path) {
		t.Error("the other gateway was not asked")
	}
	m.node = tsnodetest.GatewayNode(t, ctx, []string{ownAt}, nil)
	refused("no name at all")
}

// Another gateway's word that the device was revoked is the last one: nobody is asked
// after it, and what the next one would have met does not stand in for it.
func TestAnotherGatewaysWordThatTheDeviceWasRevokedEndsTheFailover(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
	defer cancel()
	m := answeringOne(t, ctx)
	m.revoked.Store(true)
	m.named(t, ctx, machineAt, nobodyAt)
	doc, err := m.failover(t, ctx, "fd06:6e7:0:1::d", m.gateway.CAPEM, 3, true, errors.New("unreachable"))
	if code, _ := exitcodes.Of(err); doc != nil || !errors.Is(err, tsnode.ErrNodeRevoked) || code != exitcodes.EnrollRefused {
		t.Errorf("failover = %v, %v (exit code %d), want that the device was revoked", doc, err, code)
	}
}

// The same of the whole daemon. Refused by the one gateway the network names, it goes on,
// keeps its identity and does not say that it was revoked; and it is live once that
// gateway knows its place.
func TestADaemonThatIsRefusedForWantOfAPlaceGoesOn(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
	defer cancel()
	m := answeringOne(t, ctx)
	m.named(t, ctx, machineAt)
	m.refuses.Store(true)
	s := starting(t, ctx, m, identified, machineAt, m.gateway.CAPEM, 3)
	for s.times("403 unknown_peer; trying again") < 2 {
		select {
		case err := <-s.ended:
			s.ended <- err
			t.Fatalf("the daemon ended with %v", err)
		case <-ctx.Done():
			t.Fatal("the daemon did not try its gateway twice")
		case <-time.After(20 * time.Millisecond):
		}
	}
	s.unchanged(t)
	if got, err := reading.Load(s.store, time.Now()); err != nil || got.State == reading.Revoked {
		t.Errorf("status = %+v, %v, of a device that nobody said was revoked", got, err)
	}
	m.refuses.Store(false)
	s.shows(t, ctx, "that it is live", live)
}

// A device that has lost its last place has no organization to look for another gateway
// in. What its failover ends with is the failure it began with.
func TestAFailoverOfADeviceWithNoPlaceEndsWithTheFailureItBeganWith(t *testing.T) {
	node := tsnode.SeamedNaming(tsnode.Seamed(nil, nil, tsnode.Options{}), nil, func() []netip.Addr { return nil })
	g := &liveGateway{dialTo: gatewayDial(node)}
	gateway, _ := testGateway(t, machineAt, 443, nil)
	ep, err := g.prepare(gateway)
	if err != nil {
		t.Fatal(err)
	}
	g.publish(ep)
	began := errors.New("unreachable")
	a := Attendance{Session: Session{Node: node}, Identity: state.Node{NodeID: "node-1", NodeCredential: "cred", LastRevision: state.NoRevision}}
	if doc, err := g.failover(t.Context(), a, false, state.NoRevision, time.Now(), began); doc != nil || err != began {
		t.Errorf("failover = %v, %v, want the failure it began with", doc, err)
	}
}
