package serve

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/netip"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/report"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
)

// A gateway the test can take away, with the connections made to it counted
// and what the poll was told written down.
type droppable struct {
	g     *liveGateway
	dials atomic.Int32
	away  atomic.Bool

	mu   sync.Mutex
	told []time.Time
}

func (d *droppable) dropped() []time.Time {
	d.mu.Lock()
	defer d.mu.Unlock()
	return append([]time.Time(nil), d.told...)
}

func gatewayTo(t *testing.T, h http.HandlerFunc) *droppable {
	t.Helper()

	target, server := testGateway(t, "fd06:6e7:0:1::1", 443, h)
	d := &droppable{}
	d.g = &liveGateway{
		dialTo: always(func(ctx context.Context, network, _ string) (net.Conn, error) {
			if d.away.Load() {
				return nil, errors.New("connection refused")
			}
			d.dials.Add(1)
			return (&net.Dialer{}).DialContext(ctx, network, server.Listener.Addr().String())
		}),
		dropped: func(before time.Time) {
			d.mu.Lock()
			defer d.mu.Unlock()
			d.told = append(d.told, before)
		},
	}

	ep, err := d.g.prepare(target)
	if err != nil {
		t.Fatal(err)
	}
	d.g.publish(ep)
	t.Cleanup(func() { d.g.current.Load().client.CloseIdleConnections() })
	return d
}

// post is one request a reporter makes: a POST, which the transport will not
// repeat by itself on a connection that turned out to be dead.
func post(ctx context.Context, g *liveGateway, path string) error {
	request, err := http.NewRequestWithContext(ctx, http.MethodPost, "https://ignored"+path, strings.NewReader("{}"))
	if err != nil {
		return err
	}
	response, err := g.Do(request)
	if err != nil {
		return err
	}
	_, _ = io.Copy(io.Discard, response.Body)
	return response.Body.Close()
}

// cut ends a request the way a gateway that has restarted ends one on a
// connection it has never heard of: the connection goes, with no answer.
func cut(t *testing.T, w http.ResponseWriter) {
	t.Helper()

	conn, _, err := w.(http.Hijacker).Hijack()
	if err != nil {
		t.Error(err)
		return
	}
	_ = conn.Close()
}

// hold keeps a request unanswered until whoever sent it goes away, which the
// server only notices once the request's body has been read, and then ends it
// with no answer. A handler that returned would answer, and a caller that has
// given up can still be given an answer for as long as its connection is open.
func hold(r *http.Request) {
	_, _ = io.Copy(io.Discard, r.Body)
	<-r.Context().Done()
	panic(http.ErrAbortHandler)
}

func TestAReportCutOnAKeptConnectionSaysTheGatewayDroppedItsConnections(t *testing.T) {
	var cutting atomic.Bool
	d := gatewayTo(t, func(w http.ResponseWriter, r *http.Request) {
		if cutting.Load() {
			// A while after it was sent, so the two moments can be told apart.
			time.Sleep(200 * time.Millisecond)
			cut(t, w)
		}
	})

	if err := post(t.Context(), d.g, "/overlay/self/presence"); err != nil {
		t.Fatal(err)
	}
	if told := d.dropped(); len(told) != 0 {
		t.Fatalf("an answered report said the gateway dropped its connections: %v", told)
	}

	cutting.Store(true)
	before := time.Now()
	if err := post(t.Context(), d.g, "/overlay/self/presence"); err == nil {
		t.Fatal("a report on a cut connection was answered")
	}

	// The moment the report was sent, and not the one it failed at: a poll
	// sent in between is not waiting on a connection from before.
	told := d.dropped()
	if len(told) != 1 || told[0].Before(before) || told[0].After(before.Add(100*time.Millisecond)) {
		t.Fatalf("told %v, want once, with the moment the report was sent (%s)", told, before)
	}
	if got := d.dials.Load(); got != 1 {
		t.Fatalf("%d connections made, want the one kept from the first report", got)
	}
}

// A report that runs out of its own time on a kept connection may be a gateway
// that is gone or a mothership that is slow, and ends no poll. It does close
// the connections kept beside it.
func TestAReportOutOfTimeEndsNoPollAndClosesTheKeptConnections(t *testing.T) {
	var holding atomic.Bool
	both := make(chan struct{})
	var arrived atomic.Int32

	d := gatewayTo(t, func(w http.ResponseWriter, r *http.Request) {
		switch {
		case holding.Load():
			hold(r)
		case arrived.Add(1) == 2:
			close(both)
		default:
			// The first of two waits for the second, so the two are on two
			// connections and both are kept afterwards.
			<-both
		}
	})

	var pair sync.WaitGroup
	for range 2 {
		pair.Go(func() {
			if err := post(t.Context(), d.g, "/overlay/self/presence"); err != nil {
				t.Error(err)
			}
		})
	}
	pair.Wait()
	if got := d.dials.Load(); got != 2 {
		t.Fatalf("%d connections made, want two kept", got)
	}

	holding.Store(true)
	ctx, cancel := context.WithTimeout(t.Context(), 100*time.Millisecond)
	defer cancel()
	if err := post(ctx, d.g, "/overlay/self/traffic"); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("report = %v, want it out of time", err)
	}
	if told := d.dropped(); len(told) != 0 {
		t.Fatalf("a report out of time said the gateway dropped its connections: %v", told)
	}

	// The other kept connection is not handed to the next request.
	holding.Store(false)
	arrived.Store(2)
	if err := post(t.Context(), d.g, "/overlay/self/presence"); err != nil {
		t.Fatal(err)
	}
	if got := d.dials.Load(); got != 3 {
		t.Fatalf("%d connections made, want a third: the one kept beside the failure was to be closed", got)
	}

	// Nor does the answer that follows, on a new connection: the connections
	// that went were closed by this side, and that is not the gateway going.
	if told := d.dropped(); len(told) != 0 {
		t.Fatalf("an answer after a report out of time said the gateway dropped its connections: %v", told)
	}
}

func TestAGatewayThatWasAwayAndIsBackDroppedTheConnectionsFromBefore(t *testing.T) {
	d := gatewayTo(t, func(http.ResponseWriter, *http.Request) {})

	d.away.Store(true)
	before := time.Now()
	if err := post(t.Context(), d.g, "/overlay/self/presence"); err == nil {
		t.Fatal("a report was answered by a gateway that is away")
	}
	after := time.Now()

	// A second failure does not move the moment: the first is when the
	// gateway was first seen to be away.
	time.Sleep(5 * time.Millisecond)
	if err := post(t.Context(), d.g, "/overlay/self/traffic"); err == nil {
		t.Fatal("a report was answered by a gateway that is away")
	}
	if told := d.dropped(); len(told) != 0 {
		t.Fatalf("a gateway that is away said it dropped its connections before it was back: %v", told)
	}

	d.away.Store(false)
	if err := post(t.Context(), d.g, "/overlay/self/presence"); err != nil {
		t.Fatal(err)
	}
	told := d.dropped()
	if len(told) != 1 || told[0].Before(before) || told[0].After(after) {
		t.Fatalf("told %v, want once, with the moment the first report it did not answer was sent (%s to %s)", told, before, after)
	}

	// Said once: the next answer, on the connection kept since, says nothing.
	if err := post(t.Context(), d.g, "/overlay/self/presence"); err != nil {
		t.Fatal(err)
	}
	if told := d.dropped(); len(told) != 1 {
		t.Fatalf("told %d times, want once", len(told))
	}
}

// until waits for something the node does on its own time.
func until(t *testing.T, ok func() bool, otherwise string) {
	t.Helper()

	deadline := time.Now().Add(5 * time.Second)
	for !ok() {
		if time.Now().After(deadline) {
			t.Fatal(otherwise)
		}
		time.Sleep(time.Millisecond)
	}
}

// closing is a connection that says when this side closed it.
type closing struct {
	net.Conn
	closed chan struct{}
	once   sync.Once
}

func (c *closing) Close() error {
	c.once.Do(func() { close(c.closed) })
	return c.Conn.Close()
}

// A gateway that is stopped closes the connections it has idle and says
// nothing on the one a poll is waiting on. No report fails: the next one finds
// the connection it would have used gone, makes a new one and is answered.
func TestAGatewayThatClosedAKeptConnectionAndAnswersOnANewOneDroppedTheRest(t *testing.T) {
	target, server := testGateway(t, "fd06:6e7:0:1::1", 443, func(http.ResponseWriter, *http.Request) {})

	d := &droppable{}
	first := &closing{closed: make(chan struct{})}
	d.g = &liveGateway{
		dialTo: always(func(ctx context.Context, network, _ string) (net.Conn, error) {
			conn, err := (&net.Dialer{}).DialContext(ctx, network, server.Listener.Addr().String())
			if err != nil || d.dials.Add(1) != 1 {
				return conn, err
			}
			first.Conn = conn
			return first, nil
		}),
		dropped: func(before time.Time) {
			d.mu.Lock()
			defer d.mu.Unlock()
			d.told = append(d.told, before)
		},
	}
	ep, err := d.g.prepare(target)
	if err != nil {
		t.Fatal(err)
	}
	d.g.publish(ep)
	t.Cleanup(ep.client.CloseIdleConnections)

	if err := post(t.Context(), d.g, "/overlay/self/presence"); err != nil {
		t.Fatal(err)
	}
	until(t, func() bool {
		d.g.mu.Lock()
		defer d.g.mu.Unlock()
		return len(d.g.kept) == 1
	}, "the first report's connection was never kept")

	// The gateway goes. The node drops the connection when it sees it end,
	// and that is all that happens until it next has something to send.
	server.CloseClientConnections()
	select {
	case <-first.closed:
	case <-time.After(5 * time.Second):
		t.Fatal("the node never dropped the connection the gateway closed")
	}
	if told := d.dropped(); len(told) != 0 {
		t.Fatalf("a gateway that only went said it dropped its connections: %v", told)
	}

	before := time.Now()
	if err := post(t.Context(), d.g, "/overlay/self/presence"); err != nil {
		t.Fatal(err)
	}
	after := time.Now()

	told := d.dropped()
	if len(told) != 1 || told[0].Before(before) || told[0].After(after) {
		t.Fatalf("told %v, want once, with the moment the kept connection was found gone (%s to %s)", told, before, after)
	}
	if got := d.dials.Load(); got != 2 {
		t.Fatalf("%d connections made, want two", got)
	}
}

// What a new connection says depends on what was kept when it was made.
func TestOnlyAConnectionThatShouldHaveBeenThereIsMissed(t *testing.T) {
	start := time.Now()
	at := func(seconds int) time.Time { return start.Add(time.Duration(seconds) * time.Second) }

	for _, c := range []struct {
		name string
		do   func(g *liveGateway, ep *endpoint)
		away bool
	}{
		{"nothing was kept", func(g *liveGateway, ep *endpoint) {
			g.took(ep, false, at(1))
		}, false},
		{"one was kept and is gone ten seconds on", func(g *liveGateway, ep *endpoint) {
			g.putBack(ep, at(0))
			g.took(ep, false, at(10))
		}, true},
		{"the one kept is in use by another request", func(g *liveGateway, ep *endpoint) {
			g.putBack(ep, at(0))
			g.took(ep, true, at(10))
			g.took(ep, false, at(10))
		}, false},
		{"the one kept is old enough for this side to have closed it", func(g *liveGateway, ep *endpoint) {
			g.putBack(ep, at(0))
			g.took(ep, false, at(61))
		}, false},
		{"two were kept, the newer is in use and the older is old", func(g *liveGateway, ep *endpoint) {
			g.putBack(ep, at(0))
			g.putBack(ep, at(85))
			g.took(ep, true, at(90))
			g.took(ep, false, at(90))
		}, false},
		{"two were kept, the older is old and the newer is gone", func(g *liveGateway, ep *endpoint) {
			g.putBack(ep, at(0))
			g.putBack(ep, at(50))
			g.took(ep, false, at(70))
		}, true},
		{"the one found gone was replaced, and a second request needs another", func(g *liveGateway, ep *endpoint) {
			g.putBack(ep, at(0))
			g.took(ep, false, at(10))
			g.learn(ep, nil, newConn, nil, at(10))
			g.took(ep, false, at(11))
		}, false},
		{"this side closed what was kept, after a failure", func(g *liveGateway, ep *endpoint) {
			g.putBack(ep, at(0))
			g.learn(ep, context.DeadlineExceeded, keptConn, context.DeadlineExceeded, at(5))
			g.took(ep, false, at(6))
		}, false},
	} {
		t.Run(c.name, func(t *testing.T) {
			d := gatewayTo(t, func(http.ResponseWriter, *http.Request) {})
			c.do(d.g, d.g.current.Load())

			d.g.mu.Lock()
			defer d.g.mu.Unlock()
			if got := !d.g.away.IsZero(); got != c.away {
				t.Fatalf("the gateway seen to be away: %t, want %t", got, c.away)
			}
		})
	}
}

// A connection found gone, and then one kept from before that still answers:
// the gateway is the one it was, and no poll is ended when a new connection
// is next made to it.
func TestAGatewayThatStillAnswersOnAKeptConnectionDroppedNothing(t *testing.T) {
	d := gatewayTo(t, func(http.ResponseWriter, *http.Request) {})
	ep := d.g.current.Load()
	now := time.Now()

	d.g.putBack(ep, now)
	d.g.took(ep, false, now)
	if before := d.g.learn(ep, nil, keptConn, nil, now); !before.IsZero() {
		t.Fatalf("an answer on a kept connection said connections were dropped at %s", before)
	}
	if before := d.g.learn(ep, nil, newConn, nil, now); !before.IsZero() {
		t.Fatalf("the next new connection said connections were dropped at %s", before)
	}
}

// What is learnt through a gateway this node is not using is not about the
// one it is.
func TestAnotherGatewaysConnectionsSayNothing(t *testing.T) {
	d := gatewayTo(t, func(http.ResponseWriter, *http.Request) {})

	other, _ := testGateway(t, "fd06:6e7:0:2::1", 443, func(http.ResponseWriter, *http.Request) {})
	probe, err := d.g.prepare(other)
	if err != nil {
		t.Fatal(err)
	}

	// One connection is kept to the gateway the node is on. A request to the
	// other, on a new connection, is not one that found it gone.
	if err := post(t.Context(), d.g, "/overlay/self/presence"); err != nil {
		t.Fatal(err)
	}
	until(t, func() bool {
		d.g.mu.Lock()
		defer d.g.mu.Unlock()
		return len(d.g.kept) == 1
	}, "the connection to the node's own gateway was not kept")

	now := time.Now()
	d.g.putBack(probe, now)
	if kind := d.g.took(probe, false, now); kind != noConn {
		t.Fatalf("another gateway's connection counted as kind %d", kind)
	}
	d.g.mu.Lock()
	kept, away := len(d.g.kept), d.g.away
	d.g.mu.Unlock()
	if kept != 1 || !away.IsZero() {
		t.Fatalf("after another gateway's connections: %d kept and away at %s, want the 1 kept and no time", kept, away)
	}
	if before := d.g.learn(probe, nil, noConn, errors.New("refused"), now); !before.IsZero() {
		t.Fatalf("another gateway's failure said connections were dropped at %s", before)
	}
	if err := post(t.Context(), d.g, "/overlay/self/presence"); err != nil {
		t.Fatal(err)
	}

	if told := d.dropped(); len(told) != 0 {
		t.Fatalf("told %v, want nothing", told)
	}
}

// The node keeps two idle connections to a gateway and closes a third. Only
// the two are there for a later request, so only the two are counted: a third
// counted would be missed by the next request to need a new connection, and a
// gateway that never went away would be taken for one that had.
func TestAConnectionTheNodeCouldNotKeepIsNotCounted(t *testing.T) {
	arrived := make(chan struct{}, 3)
	release := make(chan struct{})
	d := gatewayTo(t, func(http.ResponseWriter, *http.Request) {
		arrived <- struct{}{}
		<-release
	})

	failed := make(chan error, 3)
	for range 3 {
		go func() { failed <- post(t.Context(), d.g, "/overlay/self/presence") }()
	}
	for range 3 {
		<-arrived
	}
	close(release)
	for range 3 {
		if err := <-failed; err != nil {
			t.Fatal(err)
		}
	}

	// A connection goes back to the pool after its request has returned.
	kept := func() int {
		d.g.mu.Lock()
		defer d.g.mu.Unlock()
		return len(d.g.kept)
	}
	until(t, func() bool { return kept() >= 2 }, "two connections were not kept")
	time.Sleep(100 * time.Millisecond)
	if got := kept(); got != 2 {
		t.Fatalf("%d connections counted as kept, want the 2 the node keeps", got)
	}
}

func TestARequestItsCallerGaveUpSaysNothing(t *testing.T) {
	arrived := make(chan struct{}, 1)
	var holding atomic.Bool
	d := gatewayTo(t, func(w http.ResponseWriter, r *http.Request) {
		if holding.Load() {
			arrived <- struct{}{}
			hold(r)
		}
	})

	if err := post(t.Context(), d.g, "/overlay/self/presence"); err != nil {
		t.Fatal(err)
	}

	holding.Store(true)
	ctx, cancel := context.WithCancel(t.Context())
	go func() {
		<-arrived
		cancel()
	}()
	if err := post(ctx, d.g, "/overlay/self/presence"); !errors.Is(err, context.Canceled) {
		t.Fatalf("report = %v, want it cancelled", err)
	}
	if told := d.dropped(); len(told) != 0 {
		t.Fatalf("a cancelled request said the gateway dropped its connections: %v", told)
	}

	// Nor does one given up before it had a connection say the gateway is
	// away: the answer that follows on a new connection ends no poll.
	holding.Store(false)
	d.g.current.Load().client.CloseIdleConnections()
	d.g.mu.Lock()
	d.g.kept = nil
	d.g.mu.Unlock()

	already, stop := context.WithCancel(t.Context())
	stop()
	if err := post(already, d.g, "/overlay/self/presence"); !errors.Is(err, context.Canceled) {
		t.Fatalf("report = %v, want it cancelled", err)
	}
	if err := post(t.Context(), d.g, "/overlay/self/presence"); err != nil {
		t.Fatal(err)
	}
	if told := d.dropped(); len(told) != 0 {
		t.Fatalf("an answer after a cancelled request said the gateway dropped its connections: %v", told)
	}
}

// What was learnt about one gateway is not carried to the next.
func TestMovingToAnotherGatewayForgetsWhatWasLearnt(t *testing.T) {
	d := gatewayTo(t, func(http.ResponseWriter, *http.Request) {})

	d.away.Store(true)
	if err := post(t.Context(), d.g, "/overlay/self/presence"); err == nil {
		t.Fatal("a report was answered by a gateway that is away")
	}
	d.away.Store(false)

	other, _ := testGateway(t, "fd06:6e7:0:2::1", 443, func(http.ResponseWriter, *http.Request) {})
	next, err := d.g.prepare(other)
	if err != nil {
		t.Fatal(err)
	}
	d.g.publish(next)

	d.g.mu.Lock()
	away, kept := d.g.away, len(d.g.kept)
	d.g.mu.Unlock()
	if !away.IsZero() || kept != 0 {
		t.Fatalf("after moving: away %s and %d kept, want neither", away, kept)
	}
}

// Said once. The answer that says the gateway is back uses up what was known
// of its going, and the next new connection says nothing.
func TestTheGatewayComingBackIsSaidOnce(t *testing.T) {
	d := gatewayTo(t, func(http.ResponseWriter, *http.Request) {})
	ep := d.g.current.Load()
	now := time.Now()

	d.g.learn(ep, nil, noConn, errors.New("refused"), now)
	if before := d.g.learn(ep, nil, newConn, nil, now.Add(time.Second)); !before.Equal(now) {
		t.Fatalf("the first answer on a new connection said %s, want %s", before, now)
	}
	if before := d.g.learn(ep, nil, newConn, nil, now.Add(2*time.Second)); !before.IsZero() {
		t.Fatalf("the second said %s, want nothing", before)
	}
}

// The daemon itself: its poll is waiting, one of its heartbeats is cut on a
// kept connection, and the poll is asked again on a new one long before its
// window would have closed.
func TestTheDaemonAsksAgainWhenAHeartbeatIsCut(t *testing.T) {
	const beta = "fd06:6e7:0:1::1"
	grant := tsnode.ConfigGrant{Org: "beta", Address: "fd06:6e7:0:1::a"}

	ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
	defer cancel()

	node := tsnodetest.GatewayNode(t, ctx, []string{grant.Address}, []string{beta})
	defer node.Close()
	if _, err := node.AdoptAddresses(ctx); err != nil {
		t.Fatal(err)
	}

	polls := make(chan string, 4)
	beats := make(chan struct{}, 4)
	var cutting atomic.Bool

	var gateway config.Gateway
	gateway, server := testGateway(t, beta, 443, func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.URL.Path == config.Path && !r.URL.Query().Has("since"):
			_ = json.NewEncoder(w).Encode(config.Document{
				RendererVersion: config.RendererVersion, Revision: 1, Gateway: gateway, Grants: []tsnode.ConfigGrant{grant},
			})
		case r.URL.Path == config.Path:
			polls <- r.RemoteAddr
			select {
			case <-r.Context().Done():
			case <-ctx.Done():
			}
		case r.URL.Path == report.Path && cutting.Load():
			cut(t, w)
			beats <- struct{}{}
		case r.URL.Path == report.Path:
			w.WriteHeader(http.StatusNoContent)
			beats <- struct{}{}
		default:
			w.WriteHeader(http.StatusNoContent)
		}
	})

	store := &state.Store{Dir: t.TempDir()}
	id := state.Node{NodeID: "device", NodeCredential: "key", GatewayAddr: beta, GatewayPort: 443, CAPEM: gateway.CAPEM, LastRevision: 1}
	if err := store.SaveNode(id); err != nil {
		t.Fatal(err)
	}
	att := Attendance{
		Session:  Session{Node: node},
		Store:    store,
		Identity: id,
		Env:      enroll.Env{GatewayAddr: netip.MustParseAddrPort("[" + beta + "]:443")},
	}
	dial := func(ctx context.Context, network, _ string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, network, server.Listener.Addr().String())
	}

	ticks := make(chan time.Time, 1)
	done := make(chan error, 1)
	go func() {
		done <- runDaemon(ctx, Options{Interface: true}, att, t.Logf, always(dial), reportTicks{presence: ticks})
	}()
	defer func() {
		cancel()
		<-done
	}()

	wait := func(why string, within time.Duration) string {
		t.Helper()
		select {
		case from := <-polls:
			return from
		case err := <-done:
			t.Fatalf("the daemon stopped: %v", err)
		case <-time.After(within):
			t.Fatalf("no poll within %s: %s", within, why)
		}
		return ""
	}
	beat := func() {
		t.Helper()
		ticks <- time.Now()
		select {
		case <-beats:
		case <-time.After(10 * time.Second):
			t.Fatal("no heartbeat")
		}
	}

	first := wait("the daemon's poll after its first document", 20*time.Second)

	// One heartbeat answered, so there is a kept connection, and the next cut
	// on it.
	beat()
	cutting.Store(true)
	beat()

	// The poll's window is thirty seconds. Five is the heartbeat's word.
	second := wait("the poll is asked again when a heartbeat is cut", 5*time.Second)
	if second == first {
		t.Fatalf("the poll was asked again on the connection it was waiting on (%s)", first)
	}
}

// A poll sent after the report that was cut is not waiting on a connection
// from before the gateway went, and is left to be answered.
func TestAPollSentAfterTheReportThatWasCutIsLeftAlone(t *testing.T) {
	polls := make(chan struct{}, 4)
	arrived := make(chan struct{}, 1)
	var cutting atomic.Bool
	now := make(chan struct{})
	release := make(chan struct{})

	d := gatewayTo(t, func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.URL.Path == config.Path:
			polls <- struct{}{}
			select {
			case <-r.Context().Done():
			case <-release:
			}
		case cutting.Load():
			arrived <- struct{}{}
			<-now
			cut(t, w)
		}
	})
	t.Cleanup(func() { close(release) })

	configs := config.New(d.g.current.Load().base.String(), state.Node{}, nil, d.g)
	configs.MinPoll = time.Hour
	d.g.dropped = configs.Abandon

	// A report on a kept connection, sent and not yet cut.
	if err := post(t.Context(), d.g, "/overlay/self/presence"); err != nil {
		t.Fatal(err)
	}
	cutting.Store(true)
	failed := make(chan error, 1)
	go func() { failed <- post(t.Context(), d.g, "/overlay/self/presence") }()
	<-arrived

	// The poll is sent after it.
	ctx, cancel := context.WithCancel(t.Context())
	done := make(chan struct{})
	go func() {
		defer close(done)
		_ = configs.Run(ctx, func(*config.Document) error { return nil })
	}()
	t.Cleanup(func() {
		cancel()
		<-done
	})
	select {
	case <-polls:
	case <-time.After(5 * time.Second):
		t.Fatal("no poll")
	}

	close(now)
	if err := <-failed; err == nil {
		t.Fatal("a report on a cut connection was answered")
	}

	select {
	case <-polls:
		t.Fatal("a poll sent after the report that was cut was ended and asked again")
	case <-time.After(300 * time.Millisecond):
	}
}

// The poll's own answer, on a new connection after the gateway was away, is
// not a reason to end it: it is the poll, and it has its answer.
func TestThePollsOwnAnswerEndsNoPoll(t *testing.T) {
	d := gatewayTo(t, func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusNotModified)
	})
	configs := config.New(d.g.current.Load().base.String(), state.Node{}, nil, d.g)

	d.away.Store(true)
	if _, err := configs.Pull(t.Context()); err == nil {
		t.Fatal("a poll was answered by a gateway that is away")
	}

	d.away.Store(false)
	if _, err := configs.Pull(t.Context()); !errors.Is(err, config.ErrUnchanged) {
		t.Fatalf("Pull = %v, want the gateway's answer", err)
	}
	if told := d.dropped(); len(told) != 0 {
		t.Fatalf("the poll's own answer said to end the poll: %v", told)
	}

	// And what it learnt was used up: the next report, on the connection the
	// poll left, says nothing either.
	if err := post(t.Context(), d.g, "/overlay/self/presence"); err != nil {
		t.Fatal(err)
	}
	if told := d.dropped(); len(told) != 0 {
		t.Fatalf("told %v, want nothing", told)
	}
}

// The whole of it, as the daemon wires it: a poll waiting on one connection, a
// report cut on another, and the poll asked again on a third without waiting
// and without a probe of any other gateway.
func TestAPollWaitingOnADroppedGatewayIsAskedAgainWhenAReportIsCut(t *testing.T) {
	polls := make(chan string, 4)
	var cutting atomic.Bool
	release := make(chan struct{})

	d := gatewayTo(t, func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.URL.Path == config.Path:
			polls <- r.RemoteAddr
			select {
			case <-r.Context().Done():
			case <-release:
			}
		case cutting.Load():
			cut(t, w)
		}
	})
	t.Cleanup(func() { close(release) })

	configs := config.New(d.g.current.Load().base.String(), state.Node{}, nil, d.g)
	// Neither of the loop's own waits is short enough to pass for "at once".
	configs.MinPoll = time.Hour
	var probes atomic.Int32
	configs.Failover = func(context.Context, error) (*config.Document, error) {
		probes.Add(1)
		return nil, errors.New("no other gateway")
	}
	d.g.dropped = configs.Abandon

	ctx, cancel := context.WithCancel(t.Context())
	done := make(chan struct{})
	go func() {
		defer close(done)
		_ = configs.Run(ctx, func(*config.Document) error { return nil })
	}()
	t.Cleanup(func() {
		cancel()
		<-done
	})

	wait := func(why string) string {
		t.Helper()
		select {
		case from := <-polls:
			return from
		case <-time.After(5 * time.Second):
			t.Fatalf("no poll: %s", why)
			return ""
		}
	}

	first := wait("the loop's first poll")
	if err := post(t.Context(), d.g, "/overlay/self/presence"); err != nil {
		t.Fatal(err)
	}

	cutting.Store(true)
	if err := post(t.Context(), d.g, "/overlay/self/presence"); err == nil {
		t.Fatal("a report on a cut connection was answered")
	}

	second := wait("the poll is asked again when a report is cut")
	if second == first {
		t.Fatalf("the poll was asked again on the connection it was waiting on (%s)", first)
	}
	if got := probes.Load(); got != 0 {
		t.Fatalf("%d probes of another gateway, want none", got)
	}
	if got := d.dials.Load(); got != 3 {
		t.Fatalf("%d connections made, want three: the poll's, the report's and the poll's new one", got)
	}
}
