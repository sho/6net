package egress

import (
	"bufio"
	"context"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

type fakePeers struct{ addr netip.Addr }

func (f fakePeers) WhoIs(_ context.Context, _ net.Addr) (netip.Addr, error) { return f.addr, nil }

// invalidPeers models a buggy or hostile WhoIs that answers no error but a
// zero/invalid address — the fail-open FIX 1(b) closes.
type invalidPeers struct{}

func (invalidPeers) WhoIs(_ context.Context, _ net.Addr) (netip.Addr, error) {
	return netip.Addr{}, nil
}

// A relay under test speaks plain TCP; only its peer attribution and its
// outbound dialler are swapped.
func newTestRelay(t *testing.T, admitBody string) (*Relay, *closeRecorder, net.Listener) {
	t.Helper()

	rec := &closeRecorder{}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if strings.HasSuffix(r.URL.Path, "/close") {
			rec.record(r)
			w.WriteHeader(http.StatusNoContent)
			return
		}
		_, _ = w.Write([]byte(admitBody))
	}))
	t.Cleanup(srv.Close)

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = ln.Close() })

	relay := &Relay{
		Peers: fakePeers{addr: netip.MustParseAddr("fd06:6e7:0:1::b")},
		Admit: NewAdmitClient(srv.Client(), srv.URL, "cred"),
		Dial:  func(ctx context.Context, network, addr string) (net.Conn, error) { return net.Dial(network, addr) },
		Lookup: func(_ context.Context, _ string) ([]netip.Addr, error) {
			return []netip.Addr{netip.MustParseAddr("127.0.0.1")}, nil
		},
	}
	return relay, rec, ln
}

type closeRecorder struct {
	mu   sync.Mutex
	body string
}

func (c *closeRecorder) record(r *http.Request) {
	c.mu.Lock()
	defer c.mu.Unlock()
	b, _ := io.ReadAll(r.Body)
	c.body = string(b)
}

func (c *closeRecorder) seen() string {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.body
}

// connect writes one CONNECT request to a dialled relay and returns the reader
// positioned right after the status line, plus that status line.
func connect(t *testing.T, ln net.Listener, target string) (*bufio.Reader, net.Conn, string) {
	t.Helper()
	c, err := net.Dial("tcp", ln.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	_, _ = io.WriteString(c, "CONNECT "+target+" HTTP/1.1\r\nHost: "+target+"\r\n\r\n")
	br := bufio.NewReader(c)
	status, _ := br.ReadString('\n')
	return br, c, status
}

func TestRelayRefusesWhenAdmitRefuses(t *testing.T) {
	dialled := false
	relay, _, ln := newTestRelay(t, `{"decision":"refuse","reason":"not_allowlisted","fact_id":"f"}`)
	relay.Dial = func(context.Context, string, string) (net.Conn, error) {
		dialled = true
		return nil, nil
	}
	go relay.Serve(ln)

	_, c, status := connect(t, ln, "evil.example:443")
	defer c.Close()

	if !strings.Contains(status, "403") {
		t.Fatalf("refused CONNECT status = %q, want 403", status)
	}
	if dialled {
		t.Fatal("a CONNECT refused by admit must never be dialled")
	}
}

func TestRelayRefusesWhenAdmitIsUnreachable(t *testing.T) {
	relay, _, ln := newTestRelay(t, "")
	relay.Admit = NewAdmitClient(http.DefaultClient, "http://127.0.0.1:1", "cred")
	go relay.Serve(ln)

	_, c, status := connect(t, ln, "example.com:443")
	defer c.Close()

	if !strings.Contains(status, "502") {
		t.Fatalf("unreachable-mothership status = %q, want 502", status)
	}
}

// An IP-literal target no org allowlisted is refused by CheckTarget before the
// mothership is asked. Admit points at an unreachable address on purpose: were
// CheckTarget skipped, the admit call would fail and this would be a 502, so a
// 403 is proof the literal was refused first — and Dial is never reached.
func TestRelayRefusesAnUnallowlistedLiteralBeforeAdmit(t *testing.T) {
	dialled := false
	relay, _, ln := newTestRelay(t, "")
	relay.Admit = NewAdmitClient(http.DefaultClient, "http://127.0.0.1:1", "cred")
	relay.Dial = func(context.Context, string, string) (net.Conn, error) {
		dialled = true
		return nil, nil
	}
	go relay.Serve(ln)

	_, c, status := connect(t, ln, "93.184.216.34:443")
	defer c.Close()

	if !strings.Contains(status, "403") {
		t.Fatalf("unallowlisted literal status = %q, want 403 (not 502)", status)
	}
	if dialled {
		t.Fatal("a literal refused by CheckTarget must never be dialled")
	}
}

// The literals a relay may be asked for change while it serves. The list it
// is given then judges the next request, whatever the caller does with its
// own copy afterwards. Admit refuses everything here, so a request that got
// as far as being asked is told apart from one the list stopped by its reason.
func TestALiteralListGivenToAServingRelayJudgesTheNextRequest(t *testing.T) {
	relay, _, ln := newTestRelay(t, `{"decision":"refuse","reason":"asked"}`)
	go relay.Serve(ln)

	reason := func(target string) string {
		t.Helper()
		reader, conn, status := connect(t, ln, target)
		defer conn.Close()
		if !strings.Contains(status, "403") {
			t.Fatalf("%s was answered %q, want 403", target, status)
		}
		line, _ := reader.ReadString('\n')
		return line
	}
	stoppedByTheList := func(target, when string) {
		t.Helper()
		if got := reason(target); !strings.Contains(got, "not allowlisted as a literal") {
			t.Errorf("%s: %s was not stopped by the list: %q", when, target, got)
		}
	}
	asked := func(target, when string) {
		t.Helper()
		if got := reason(target); !strings.Contains(got, "refused: asked") {
			t.Errorf("%s: %s did not get as far as being asked: %q", when, target, got)
		}
	}

	stoppedByTheList("93.184.216.34:443", "with no list")

	given := []string{"93.184.216.34"}
	relay.SetLiteralAllow(given)
	asked("93.184.216.34:443", "with the literal on the list")

	given[0] = "93.184.216.35"
	asked("93.184.216.34:443", "after the caller changed its own copy")
	stoppedByTheList("93.184.216.35:443", "after the caller changed its own copy")

	relay.SetLiteralAllow(nil)
	stoppedByTheList("93.184.216.34:443", "with the list taken away")
}

// The list is given to a relay while it answers requests, and each request
// reads it: the two do not meet unguarded. Run under the race detector, which
// is what says so.
func TestTheLiteralListIsReadAndReplacedUnderOneLock(t *testing.T) {
	relay, _, ln := newTestRelay(t, `{"decision":"refuse","reason":"asked"}`)
	go relay.Serve(ln)

	// The list is replaced for as long as requests are being answered, so a
	// read and a replacement are under way together.
	answered, done := make(chan struct{}), make(chan struct{})
	go func() {
		defer close(done)
		for i := 0; ; i++ {
			select {
			case <-answered:
				return
			default:
			}
			relay.SetLiteralAllow([]string{"93.184.216.34", "93.184.216.35"}[:1+i%2])
		}
	}()
	for range 20 {
		_, conn, status := connect(t, ln, "93.184.216.34:443")
		conn.Close()
		if !strings.Contains(status, "403") {
			close(answered)
			<-done
			t.Fatalf("a literal on the list was answered %q, want the 403 of having been asked about", status)
		}
	}
	close(answered)
	<-done
}

// held is one step of a request that does not answer: it says it was reached,
// and waits for the context it was given to end.
type held struct {
	reached chan struct{}
	once    sync.Once
}

func newHeld() *held { return &held{reached: make(chan struct{})} }

func (h *held) wait(ctx context.Context) error {
	h.once.Do(func() { close(h.reached) })
	<-ctx.Done()
	return ctx.Err()
}

type heldPeers struct{ *held }

func (h heldPeers) WhoIs(ctx context.Context, _ net.Addr) (netip.Addr, error) {
	return netip.Addr{}, h.wait(ctx)
}

// A relay's onward work ends when the relay is shut. A request that is still
// being attributed, asked about, looked up or dialled is given up at once,
// whichever of the four it had reached, so a shutdown is not kept waiting by
// a step that has no answer yet. Its client is reset, and is not told that a
// step failed.
func TestARelayThatIsShutGivesUpWhatARequestWasWaitingFor(t *testing.T) {
	for step, hold := range map[string]func(t *testing.T, relay *Relay, h *held){
		"who the peer is": func(_ *testing.T, relay *Relay, h *held) {
			relay.Peers = heldPeers{h}
		},
		"the question to 6net": func(t *testing.T, relay *Relay, h *held) {
			// The question is held at 6net's end until the test is over. What
			// ends it for the relay is the relay's own giving up.
			over := make(chan struct{})
			server := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) {
				h.once.Do(func() { close(h.reached) })
				<-over
			}))
			t.Cleanup(server.Close)
			t.Cleanup(func() { close(over) })
			relay.Admit = NewAdmitClient(server.Client(), server.URL, "cred")
			// Longer than the test, so it is the relay being shut that ends
			// the question and not the question's own time limit.
			relay.Admit.Timeout = time.Minute
		},
		"the lookup": func(_ *testing.T, relay *Relay, h *held) {
			relay.Lookup = func(ctx context.Context, _ string) ([]netip.Addr, error) { return nil, h.wait(ctx) }
		},
		"the dial": func(t *testing.T, relay *Relay, h *held) {
			// Two addresses, and the relay is shut during the dial of the
			// first: the second is not dialled.
			var dials atomic.Int32
			relay.DialTimeout = time.Minute
			relay.Lookup = func(context.Context, string) ([]netip.Addr, error) {
				return []netip.Addr{netip.MustParseAddr("2606:4700::1111"), netip.MustParseAddr("2606:4700::2222")}, nil
			}
			relay.Dial = func(ctx context.Context, _, _ string) (net.Conn, error) {
				dials.Add(1)
				return nil, h.wait(ctx)
			}
			t.Cleanup(func() {
				if n := dials.Load(); n != 1 {
					t.Errorf("a relay shut during its first dial made %d dials, want 1: no address is dialled once the relay is shut", n)
				}
			})
		},
	} {
		t.Run(step, func(t *testing.T) {
			relay, _, ln := newTestRelay(t, `{"decision":"admit","fact_id":"f-1"}`)
			relay.Hygiene = func([]netip.Addr) error { return nil }
			h := newHeld()
			hold(t, relay, h)
			go relay.Serve(ln)

			conn, err := net.Dial("tcp", ln.Addr().String())
			if err != nil {
				t.Fatal(err)
			}
			defer conn.Close()
			_, _ = io.WriteString(conn, "CONNECT example.test:443 HTTP/1.1\r\nHost: example.test:443\r\n\r\n")
			select {
			case <-h.reached:
			case <-time.After(5 * time.Second):
				t.Fatalf("the request never reached %s", step)
			}

			began := time.Now()
			ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
			defer cancel()
			if err := relay.Shutdown(ctx); err != nil {
				t.Fatalf("the relay was still waiting on %s three seconds after it was shut: %v", step, err)
			}
			if took := time.Since(began); took > 2*time.Second {
				t.Errorf("the shutdown took %s with a request waiting on %s", took.Round(time.Millisecond), step)
			}
			readsAReset(t, conn)
		})
	}
}

// An onward dial has a time limit, and each address a name resolved to has
// its own: one that says nothing is given up, and the next is still tried.
func TestADialThatGetsNoAnswerIsGivenUpAndTheNextAddressTried(t *testing.T) {
	upstream, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer upstream.Close()
	go func() {
		for {
			conn, err := upstream.Accept()
			if err != nil {
				return
			}
			go func() { _, _ = io.Copy(conn, conn) }()
		}
	}()

	const limit = 200 * time.Millisecond
	silent, answering := netip.MustParseAddr("2606:4700::1111"), netip.MustParseAddr("2606:4700::2222")

	serve := func(resolved ...netip.Addr) net.Listener {
		relay, _, ln := newTestRelay(t, `{"decision":"admit","fact_id":"f-1"}`)
		relay.Hygiene = func([]netip.Addr) error { return nil }
		relay.DialTimeout = limit
		relay.Lookup = func(context.Context, string) ([]netip.Addr, error) { return resolved, nil }
		relay.Dial = func(ctx context.Context, _, addr string) (net.Conn, error) {
			if netip.MustParseAddrPort(addr).Addr() == answering {
				return (&net.Dialer{}).DialContext(ctx, "tcp", upstream.Addr().String())
			}
			// Says nothing, for as long as it is let, and no longer than
			// this test would wait to say the dial had no limit.
			select {
			case <-ctx.Done():
			case <-time.After(25 * limit):
			}
			return nil, context.DeadlineExceeded
		}
		go relay.Serve(ln)
		return ln
	}

	t.Run("the next address answers", func(t *testing.T) {
		began := time.Now()
		_, conn, status := connect(t, serve(silent, answering), "example.test:443")
		defer conn.Close()
		if !strings.Contains(status, "200") {
			t.Fatalf("with a second address that answers, the request was answered %q, want 200", status)
		}
		if took := time.Since(began); took < limit || took > 20*limit {
			t.Errorf("the tunnel was open %s on, want the first address's limit of %s and little more", took.Round(time.Millisecond), limit)
		}
	})

	t.Run("no address answers", func(t *testing.T) {
		began := time.Now()
		_, conn, status := connect(t, serve(silent, silent), "example.test:443")
		defer conn.Close()
		if !strings.Contains(status, "502") {
			t.Fatalf("with no address that answers, the request was answered %q, want 502", status)
		}
		if took := time.Since(began); took < 2*limit || took > 20*limit {
			t.Errorf("the request was answered %s on, want each of two addresses given %s", took.Round(time.Millisecond), limit)
		}
	})
}

// A WhoIs that answers an invalid/zero address is an unattributable peer: the
// relay refuses it before asking Admit, so an invalid src can never be judged
// against — and misattributed to — an org's egress policy. Admit points at an
// unreachable address on purpose: were the IsValid check skipped, the zero src
// would flow into an admit call that fails as a 502, so a 403 is proof the
// connection was refused before Admit, and Dial is never reached.
func TestRelayRefusesAnUnattributablePeer(t *testing.T) {
	dialled := false
	relay, _, ln := newTestRelay(t, "")
	relay.Peers = invalidPeers{}
	relay.Admit = NewAdmitClient(http.DefaultClient, "http://127.0.0.1:1", "cred")
	relay.Dial = func(context.Context, string, string) (net.Conn, error) {
		dialled = true
		return nil, nil
	}
	go relay.Serve(ln)

	_, c, status := connect(t, ln, "example.com:443")
	defer c.Close()

	if !strings.Contains(status, "403") {
		t.Fatalf("unattributable-peer status = %q, want 403 (not 502)", status)
	}
	if dialled {
		t.Fatal("a connection from an invalid src must never be dialled")
	}
}

// An open, idle tunnel — neither direction ever reaching EOF — must not make
// WaitIdle hang. Shutdown force-closes it so the copy loops return, the close
// report drains, and WaitIdle completes. The upstream accepts and holds its
// conn open, the client sends nothing after CONNECT: both io.Copy loops block
// until Shutdown closes the conns.
func TestRelayShutdownForceClosesAnOpenTunnel(t *testing.T) {
	upstream, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer upstream.Close()
	accepted := make(chan net.Conn, 1)
	go func() {
		c, err := upstream.Accept()
		if err != nil {
			return
		}
		accepted <- c
	}()

	relay, rec, ln := newTestRelay(t, `{"decision":"admit","fact_id":"open-1"}`)
	relay.Hygiene = func([]netip.Addr) error { return nil }
	_, portStr, _ := net.SplitHostPort(upstream.Addr().String())
	go relay.Serve(ln)

	_, c, status := connect(t, ln, "localhost:"+portStr)
	defer c.Close()
	if !strings.Contains(status, "200") {
		t.Fatalf("admitted CONNECT status = %q, want 200", status)
	}
	// The tunnel is established once the upstream side is accepted; now it is
	// open and idle, so neither copy loop will ever return on its own.
	up := <-accepted
	defer up.Close()

	done := make(chan error, 1)
	go func() { done <- relay.Shutdown(context.Background()) }()
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("Shutdown returned %v", err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("Shutdown hung on an open, idle tunnel")
	}

	// WaitIdle now completes because Shutdown force-closed the tunnel, and the
	// close report was not lost.
	relay.WaitIdle()
	if body := rec.seen(); !strings.Contains(body, `"fact_id":"open-1"`) {
		t.Fatalf("open tunnel force-closed but no close report: %s", body)
	}
}

// watchedListener hands out conns that announce their first Read, which is the
// read inside http.ReadRequest: once it has fired, the relay's goroutine is
// counted in the wait group and is blocked reading headers. That is the exact
// state the shutdown test needs, and waiting for it beats guessing at a sleep.
type watchedListener struct {
	net.Listener
	reading chan struct{}
	once    sync.Once
}

func (l *watchedListener) Accept() (net.Conn, error) {
	c, err := l.Listener.Accept()
	if err != nil {
		return c, err
	}
	return &watchedConn{Conn: c, listener: l}, nil
}

type watchedConn struct {
	net.Conn
	listener *watchedListener
}

func (c *watchedConn) SetLinger(sec int) error { return c.Conn.(*net.TCPConn).SetLinger(sec) }

func (c *watchedConn) Read(b []byte) (int, error) {
	c.listener.once.Do(func() { close(c.listener.reading) })
	return c.Conn.Read(b)
}

// A peer that connects and sends no headers at all is still an accepted
// connection the relay must close on shutdown. It is not a tunnel, so `track`
// has never seen it — yet Serve has already counted it in the wait group, so a
// Shutdown that closes only tracked tunnels leaves this goroutine blocked in
// http.ReadRequest forever and WaitIdle never returns. That hangs `serve`'s
// reconcile drain on withdraw or rebind: one silent peer stalls the node.
func TestShutdownClosesAConnectionStillReadingHeaders(t *testing.T) {
	relay, _, raw := newTestRelay(t, "")
	ln := &watchedListener{Listener: raw, reading: make(chan struct{})}
	go relay.Serve(ln)

	c, err := net.Dial("tcp", ln.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()

	// Say nothing. Wait until the relay is actually blocked reading our headers.
	select {
	case <-ln.reading:
	case <-time.After(3 * time.Second):
		t.Fatal("the relay never started reading the connection's headers")
	}

	// Exactly what serve does on withdraw or rebind: close the listener, then
	// Shutdown, then WaitIdle. Off the test goroutine, because on the unfixed
	// relay it never comes back.
	drained := make(chan error, 1)
	go func() {
		_ = raw.Close()
		err := relay.Shutdown(context.Background())
		relay.WaitIdle()
		drained <- err
	}()
	select {
	case err := <-drained:
		if err != nil {
			t.Fatalf("Shutdown returned %v", err)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("the shutdown drain hung on a connection still reading headers")
	}
	readsAReset(t, c)
}

// readsAReset fails the test unless a client whose request has no answer reads
// an error, with nothing before it.
func readsAReset(t *testing.T, conn net.Conn) {
	t.Helper()
	_ = conn.SetReadDeadline(time.Now().Add(5 * time.Second))
	got, err := io.ReadAll(conn)
	if len(got) != 0 || err == nil || errors.Is(err, os.ErrDeadlineExceeded) {
		t.Errorf("the client read %q and then %v (nil is the end of the stream), want a reset and nothing before it", got, err)
	}
}

// A connection that is accepted once the relay is shut is reset. The relay
// accepts nothing until the dial has returned: a reset that came first is what
// the dial would fail with.
func TestAConnectionToARelayThatIsShutIsReset(t *testing.T) {
	relay, _, ln := newTestRelay(t, "")
	if err := relay.Shutdown(t.Context()); err != nil {
		t.Fatal(err)
	}
	conn, err := net.Dial("tcp", ln.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	go relay.Serve(ln)
	readsAReset(t, conn)
}

// A refusal that was given is a whole answer, and its client reads all of it
// and the end of the stream, though the relay is shut while the refusal is
// still being reported.
func TestARefusalIsReadWholeThoughTheRelayIsShut(t *testing.T) {
	relay, _, ln := newTestRelay(t, "")
	reporting, reported := make(chan struct{}), make(chan struct{})
	control := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !strings.HasSuffix(r.URL.Path, "/close") {
			_, _ = io.WriteString(w, `{"decision":"admit","fact_id":"f-1"}`)
			return
		}
		close(reporting)
		<-reported
		w.WriteHeader(http.StatusNoContent)
	}))
	t.Cleanup(control.Close)
	release := sync.OnceFunc(func() { close(reported) })
	t.Cleanup(release)
	relay.Admit = NewAdmitClient(control.Client(), control.URL, "cred")
	relay.Hygiene = func([]netip.Addr) error { return errors.New("not to be dialled") }
	go relay.Serve(ln)

	conn, err := net.Dial("tcp", ln.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	_, _ = io.WriteString(conn, "CONNECT example.test:443 HTTP/1.1\r\nHost: example.test:443\r\n\r\n")
	select {
	case <-reporting:
	case <-time.After(5 * time.Second):
		t.Fatal("the refusal was never reported")
	}
	shut := make(chan error, 1)
	go func() { shut <- relay.Shutdown(t.Context()) }()
	<-relay.life().Done()
	release()

	_ = conn.SetReadDeadline(time.Now().Add(5 * time.Second))
	got, err := io.ReadAll(conn)
	if err != nil || !strings.HasPrefix(string(got), "HTTP/1.1 403 ") || !strings.HasSuffix(string(got), "\r\n\r\n") {
		t.Errorf("the client read %q and then %v, want the whole refusal and the end of the stream", got, err)
	}
	if err := <-shut; err != nil {
		t.Error(err)
	}
}

// Defence in depth: even with no shutdown, a peer that connects and then says
// nothing is dropped once the header deadline passes, so a slow loris cannot
// accumulate goroutines against the relay.
func TestASilentPeerIsDroppedByTheHeaderDeadline(t *testing.T) {
	relay, _, ln := newTestRelay(t, "")
	relay.HeaderDeadline = 100 * time.Millisecond
	go relay.Serve(ln)

	c, err := net.Dial("tcp", ln.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()

	// Say nothing, and read: the relay closing on us is the EOF we want.
	_ = c.SetReadDeadline(time.Now().Add(3 * time.Second))
	if _, err := c.Read(make([]byte, 1)); err == nil || errors.Is(err, os.ErrDeadlineExceeded) {
		t.Fatalf("a silent peer's connection was not dropped by the header deadline (read err = %v)", err)
	}

	relay.WaitIdle()
}

func TestRelayRefusesAPrivateResolution(t *testing.T) {
	dialled := false
	relay, _, ln := newTestRelay(t, `{"decision":"admit","fact_id":"f"}`)
	relay.Lookup = func(_ context.Context, _ string) ([]netip.Addr, error) {
		return []netip.Addr{netip.MustParseAddr("192.168.1.1")}, nil
	}
	relay.Dial = func(context.Context, string, string) (net.Conn, error) {
		dialled = true
		return nil, nil
	}
	go relay.Serve(ln)

	_, c, status := connect(t, ln, "router.local:443")
	defer c.Close()

	if !strings.Contains(status, "403") {
		t.Fatalf("private-resolution status = %q, want 403", status)
	}
	if dialled {
		t.Fatal("a resolution refused by CheckResolved must never be tunnelled")
	}
}

// Pinned resolution: the relay dials the exact addresses CheckResolved cleared,
// never a re-resolution of the hostname. The hostname would resolve to nothing
// dialable here — Dial is fed the pinned addr, and the test asserts it is the
// one Lookup returned.
func TestRelayDialsThePinnedResolvedAddresses(t *testing.T) {
	pinned := netip.MustParseAddr("93.184.216.34")

	var dialledAddr string
	relay, _, ln := newTestRelay(t, `{"decision":"admit","fact_id":"f"}`)
	relay.Hygiene = func([]netip.Addr) error { return nil }
	relay.Lookup = func(_ context.Context, host string) ([]netip.Addr, error) {
		if host != "example.com" {
			t.Errorf("Lookup asked for %q, not the CONNECT host", host)
		}
		return []netip.Addr{pinned}, nil
	}
	relay.Dial = func(_ context.Context, _, addr string) (net.Conn, error) {
		dialledAddr = addr
		return nil, io.EOF // fail the dial: we only care what address it tried
	}
	go relay.Serve(ln)

	_, c, _ := connect(t, ln, "example.com:443")
	defer c.Close()
	relay.WaitIdle()

	if want := net.JoinHostPort(pinned.String(), "443"); dialledAddr != want {
		t.Fatalf("dialled %q, want the pinned %q", dialledAddr, want)
	}
}

func TestRelayTunnelsAndCountsBytes(t *testing.T) {
	// An upstream that echoes, so both directions have a count.
	upstream, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer upstream.Close()
	go func() {
		c, err := upstream.Accept()
		if err != nil {
			return
		}
		defer c.Close()
		buf := make([]byte, 5)
		_, _ = io.ReadFull(c, buf)
		_, _ = c.Write([]byte("PONGPONG"))
	}()

	relay, rec, ln := newTestRelay(t, `{"decision":"admit","fact_id":"f-42"}`)
	// The echo upstream lives on 127.0.0.1, which CheckResolved rightly refuses.
	// A seam the production path never takes is cheaper than weakening `refused`:
	// only this tunnelling test disarms hygiene; every refusal test keeps it.
	relay.Hygiene = func([]netip.Addr) error { return nil }
	_, portStr, _ := net.SplitHostPort(upstream.Addr().String())
	go relay.Serve(ln)

	c, _ := net.Dial("tcp", ln.Addr().String())
	defer c.Close()

	_, _ = io.WriteString(c, "CONNECT localhost:"+portStr+" HTTP/1.1\r\nHost: localhost:"+portStr+"\r\n\r\n")
	br := bufio.NewReader(c)
	status, _ := br.ReadString('\n')
	if !strings.Contains(status, "200") {
		t.Fatalf("admitted CONNECT status = %q, want 200", status)
	}
	for {
		line, _ := br.ReadString('\n')
		if line == "\r\n" || line == "" {
			break
		}
	}

	_, _ = c.Write([]byte("PING!"))
	out := make([]byte, 8)
	_, _ = io.ReadFull(br, out)
	if string(out) != "PONGPONG" {
		t.Fatalf("tunnelled reply = %q", out)
	}
	_ = c.Close()

	relay.WaitIdle()
	if body := rec.seen(); !strings.Contains(body, `"fact_id":"f-42"`) ||
		!strings.Contains(body, `"bytes_to_host":5`) ||
		!strings.Contains(body, `"bytes_from_host":8`) {
		t.Fatalf("close report = %s", body)
	}
}
