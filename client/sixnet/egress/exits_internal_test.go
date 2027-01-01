package egress

import (
	"context"
	"encoding/json"
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"strconv"
	"sync"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/config"
	internal "github.com/sho/6net/client/internal/egress"
	"github.com/sho/6net/client/internal/egress/egresstest"
	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
	"github.com/sho/6net/client/internal/version"
)

// RunRelay, whole, does with its documents what the daemon does with them.
func TestARelaysExitsFollowItsDocuments(t *testing.T) {
	egresstest.Follow(t, func(t *testing.T, rig *egresstest.Rig) egresstest.Runner {
		session := relaying(t, rig)
		return egresstest.Runner{Give: session.give, Unchanged: session.unchanged}
	})
}

// A relay whose first document names an exit that cannot be bound has taken
// the document on: it is serving its other exits and asks for the next one.
func TestARelayTakesOnAFirstDocumentWithAnExitItCannotBind(t *testing.T) {
	rig := egresstest.New(t)
	rig.Unbindable(egresstest.InBeta, 8443, "not up")
	session := relaying(t, rig)

	session.give(egresstest.Document(egresstest.Acme, egresstest.Beta))
	rig.Open(egresstest.InAcme, 8443, "example.test:443").Flows("through the exit that could be bound")
	if rig.Said("config rev 1 applied") != 1 {
		t.Errorf("the relay did not say it applied the document: %q", rig.Lines())
	}
}

// Below the control plane's floor a relay binds nothing and says why.
func TestARelayBelowTheFloorSaysSo(t *testing.T) {
	rig := egresstest.New(t)
	session := relaying(t, rig)

	document := egresstest.Document(egresstest.Acme)
	document.CapverFloor = version.NodeCapver + 1
	session.give(document)
	if binds := rig.Binds(egresstest.InAcme, 8443); binds != 0 {
		t.Errorf("below the floor an exit was bound %d time(s)", binds)
	}
	if rig.Said("below the mothership's capver floor") != 1 {
		t.Errorf("the relay did not say once that it is below the floor: %q", rig.Lines())
	}
}

// When RunRelay has returned, every exit is closed and every tunnel with it,
// those bound after its first document too.
func TestARelayHasClosedEveryExitWhenItReturns(t *testing.T) {
	rig := egresstest.New(t)
	session := relaying(t, rig)

	session.give(egresstest.Document(egresstest.Acme))
	session.give(egresstest.Document(egresstest.Acme, egresstest.Beta))
	first := rig.Open(egresstest.InAcme, 8443, "example.test:443")
	second := rig.Open(egresstest.InBeta, 8443, "example.test:443")
	first.Flows("through the first exit")
	second.Flows("through the second exit")

	if err := session.stop(); err != nil {
		t.Errorf("a relay that was stopped ended with %v", err)
	}
	rig.Gone(egresstest.InAcme, 8443, "the first exit of a relay that has returned")
	rig.Gone(egresstest.InBeta, 8443, "the second exit of a relay that has returned")
	first.Ends("after the relay returned")
	second.Ends("after the relay returned")
}

// session is RunRelay running over an overlay with no head behind it, a
// config channel that answers what the test hands it, and the rig's exits.
type session struct {
	t      *testing.T
	cancel context.CancelFunc
	ended  chan struct{}
	err    error

	mu       sync.Mutex
	document *config.Document
	revision int64
	// asks counts the polls that named the newest revision, each of which
	// is a word that the document was applied and that the poll before it,
	// if it found nothing new, has been acted on.
	asks int
	// changed is closed when there is something for a held poll to answer.
	changed chan struct{}
	// quiet has polls answered "nothing new" at once, and not held.
	quiet bool
}

func relaying(t *testing.T, rig *egresstest.Rig) *session {
	t.Helper()
	const gateway = "fd06:6e7:0:1::1"

	ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
	t.Cleanup(cancel)
	node := tsnodetest.GatewayNode(t, ctx, []string{egresstest.InAcme}, []string{gateway})

	s := &session{t: t, cancel: cancel, ended: make(chan struct{}), changed: make(chan struct{})}
	server := httptest.NewServer(http.HandlerFunc(s.serve))
	t.Cleanup(server.Close)

	store := &state.Store{Dir: t.TempDir()}
	if err := store.SaveNode(state.Node{
		NodeID: "node", NodeCredential: "credential", LastRevision: state.NoRevision,
		GatewayAddr: gateway, GatewayPort: 443,
	}); err != nil {
		t.Fatal(err)
	}

	join, way, exits := joinOverlay, reach, exitsOn
	t.Cleanup(func() { joinOverlay, reach, exitsOn = join, way, exits })
	joinOverlay = func(context.Context, enroll.Env, func(string, ...any), func(string, ...any)) (*tsnode.Node, []netip.Addr, error) {
		return node, []netip.Addr{netip.MustParseAddr(egresstest.InAcme)}, nil
	}
	reach = func(_ context.Context, _ enroll.Env, store *state.Store, _ *tsnode.Node, _ []netip.Addr) (state.Node, string, *enroll.Hop, error) {
		stored, err := store.LoadNode()
		if err != nil {
			return state.Node{}, "", nil, err
		}
		dial := func(ctx context.Context, network, _ string) (net.Conn, error) {
			return (&net.Dialer{}).DialContext(ctx, network, server.Listener.Addr().String())
		}
		base, hop, err := enroll.NewHop(netip.MustParseAddrPort("["+gateway+"]:443"), stored.CAPEM, true, dial, netip.Addr{})
		return stored, base, hop, err
	}
	exitsOn = func(*tsnode.Node, *internal.AdmitClient, func(string, ...any)) *internal.Relays { return rig.Relays }

	env := Env{StateDir: store.Dir, Hostname: "box", GatewayAddr: netip.MustParseAddrPort("[" + gateway + "]:443")}
	go func() {
		defer close(s.ended)
		s.err = RunRelay(ctx, RelayOptions{Env: env, Log: rig.Logf})
	}()
	t.Cleanup(func() { _ = s.stop() })
	return s
}

func (s *session) stop() error {
	s.cancel()
	<-s.ended
	if errors.Is(s.err, context.Canceled) {
		return nil
	}
	return s.err
}

func (s *session) serve(w http.ResponseWriter, r *http.Request) {
	if r.URL.Path != config.Path {
		w.WriteHeader(http.StatusNoContent)
		return
	}
	since := r.URL.Query().Get("since")

	s.mu.Lock()
	if s.revision > 0 && since == strconv.FormatInt(s.revision, 10) {
		s.asks++
	}
	for s.revision == 0 || (since == strconv.FormatInt(s.revision, 10) && !s.quiet) {
		changed := s.changed
		s.mu.Unlock()
		select {
		case <-changed:
		case <-r.Context().Done():
			return
		}
		s.mu.Lock()
	}
	document, unchanged := s.document, since == strconv.FormatInt(s.revision, 10)
	s.mu.Unlock()

	if unchanged {
		w.WriteHeader(http.StatusNotModified)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(document)
}

// give renders a document and waits for the poll that says it was applied.
func (s *session) give(document *config.Document) {
	s.t.Helper()

	s.mu.Lock()
	s.revision++
	rendered := *document
	rendered.Revision = s.revision
	rendered.Gateway = config.Gateway{Address: "fd06:6e7:0:1::1", Port: 443}
	s.document, s.asks = &rendered, 0
	s.wake()
	s.mu.Unlock()

	s.await("to apply a document", 1)
}

// unchanged has the relay's polls answered "nothing new" until one that was
// asked after the call has been acted on, which the poll after it says.
func (s *session) unchanged() {
	s.t.Helper()

	s.mu.Lock()
	s.asks, s.quiet = 0, true
	s.wake()
	s.mu.Unlock()

	s.await("to go on after a poll that found nothing new", 2)
	s.mu.Lock()
	s.quiet = false
	s.mu.Unlock()
}

// wake has every held poll look again. The caller holds the lock.
func (s *session) wake() {
	close(s.changed)
	s.changed = make(chan struct{})
}

func (s *session) await(what string, asks int) {
	s.t.Helper()

	deadline := time.After(20 * time.Second)
	for {
		s.mu.Lock()
		enough := s.asks >= asks
		s.mu.Unlock()
		if enough {
			return
		}
		select {
		case <-s.ended:
			s.t.Fatalf("the relay was expected %s, and ended with %v", what, s.err)
		case <-deadline:
			s.t.Fatalf("the relay was expected %s, and did not", what)
		case <-time.After(5 * time.Millisecond):
		}
	}
}
