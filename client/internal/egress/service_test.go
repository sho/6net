package egress

import (
	"context"
	"errors"
	"io"
	"net"
	"net/netip"
	"os"
	"strings"
	"sync"
	"testing"
	"time"
)

// blockingListener is a fake overlay listener: Accept blocks until Close, the
// way a real listener with no callers does, so a relay's Serve loop parks
// instead of spinning. Closing it once is enough — a second Close is a no-op,
// matching net.Listener.
type blockingListener struct {
	once   sync.Once
	closed chan struct{}
}

func newBlockingListener() *blockingListener {
	return &blockingListener{closed: make(chan struct{})}
}

func (l *blockingListener) Accept() (net.Conn, error) {
	<-l.closed
	return nil, net.ErrClosed
}

func (l *blockingListener) Close() error {
	l.once.Do(func() { close(l.closed) })
	return nil
}

func (l *blockingListener) Addr() net.Addr { return &net.TCPAddr{} }

// fakeListenerFactory records the one address+port a relay was bound to. It is
// the seam that lets the wiring be proved without a head, a netstack and ninety
// seconds — the point of ListenerFactory.
type fakeListenerFactory struct {
	listened string
	ln       *blockingListener
}

func (f *fakeListenerFactory) Listen(addr netip.Addr, port uint16) (net.Listener, error) {
	f.listened = netip.AddrPortFrom(addr, port).String()
	f.ln = newBlockingListener()
	return f.ln, nil
}

// The relay listens on the node's OWN overlay address in the org that hosts the
// service, per grant — not on a wildcard. A wildcard tsnet listener knows only
// the primary address, so a node with two grants would silently
// refuse the second org's peers. This asserts an explicit address is passed.
func TestServiceListensOnTheDeclaredAddressAndPort(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	fake := &fakeListenerFactory{}
	cfg := Config{
		Services:  []ServiceConfig{{Kind: "egress", Org: "acme", Port: 8443, State: "approved"}},
		Addresses: map[string]string{"acme": "fd06:6e7:0:1::a"},
	}

	relays, err := StartServices(ctx, cfg, fake)
	if err != nil {
		t.Fatal(err)
	}
	if len(relays) != 1 {
		t.Fatalf("started %d relays, want 1", len(relays))
	}
	if want := "[fd06:6e7:0:1::a]:8443"; fake.listened != want {
		t.Fatalf("listened on %q, want the granted address %q", fake.listened, want)
	}
}

func TestServiceIgnoresAnUnapprovedDeclaration(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	fake := &fakeListenerFactory{}
	cfg := Config{
		Services:  []ServiceConfig{{Kind: "egress", Org: "acme", Port: 8443, State: "declared"}},
		Addresses: map[string]string{"acme": "fd06:6e7:0:1::a"},
	}

	relays, err := StartServices(ctx, cfg, fake)
	if err != nil {
		t.Fatal(err)
	}
	if len(relays) != 0 || fake.listened != "" {
		t.Fatal("a declared-but-unapproved service must not be served")
	}
}

// A kind that is not egress is not this wiring's to serve.
func TestServiceIgnoresNonEgressServices(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	fake := &fakeListenerFactory{}
	cfg := Config{
		Services:  []ServiceConfig{{Kind: "preview", Org: "acme", Port: 3000, State: "approved"}},
		Addresses: map[string]string{"acme": "fd06:6e7:0:1::a"},
	}

	if _, err := StartServices(ctx, cfg, fake); err != nil {
		t.Fatal(err)
	}
	if fake.listened != "" {
		t.Fatal("a preview service must not be served by the egress wiring")
	}
}

// An approved egress service the node holds no address for is a document that
// cannot be served, not a relay bound to a guessed address.
func TestServiceRefusesAnApprovedServiceWithNoAddress(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	fake := &fakeListenerFactory{}
	cfg := Config{
		Services:  []ServiceConfig{{Kind: "egress", Org: "acme", Port: 8443, State: "approved"}},
		Addresses: map[string]string{},
	}

	if _, err := StartServices(ctx, cfg, fake); err == nil {
		t.Fatal("an approved service with no granted address was served anyway")
	}
}

// Cancelling ctx closes the relay's listener so its accept loop returns.
func TestServiceStopsOnContextCancel(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())

	fake := &fakeListenerFactory{}
	cfg := Config{
		Services:  []ServiceConfig{{Kind: "egress", Org: "acme", Port: 8443, State: "approved"}},
		Addresses: map[string]string{"acme": "fd06:6e7:0:1::a"},
	}

	relays, err := StartServices(ctx, cfg, fake)
	if err != nil {
		t.Fatal(err)
	}

	cancel()

	select {
	case <-fake.ln.closed:
	case <-time.After(2 * time.Second):
		t.Fatal("the listener was still open two seconds after ctx was cancelled")
	}

	done := make(chan struct{})
	go func() {
		for _, r := range relays {
			r.WaitIdle()
		}
		close(done)
	}()
	select {
	case <-done:
	case <-time.After(2 * time.Second):
		t.Fatal("relays did not drain after ctx cancel")
	}
}

// One service is started by itself, and only if the document approves it:
// the caller names an organization and a port, and a service the document
// does not hold there, holds unapproved, or holds as another kind is not
// bound. Serving it would be the node approving its own exit.
func TestStartServiceBindsOnlyAnApprovedEgressServiceOfTheDocument(t *testing.T) {
	cfg := Config{
		Services: []ServiceConfig{
			{Kind: "egress", Org: "acme", Port: 8443, State: "declared"},
			{Kind: "gateway", Org: "acme", Port: 443, State: "approved"},
			{Kind: "egress", Org: "beta", Port: 9443, State: "approved"},
			{Kind: "egress", Org: "gamma", Port: 9443, State: "approved"},
			// Approved, and not ports: each would be bound as what its low
			// sixteen bits spell, which for the first two is 8443.
			{Kind: "egress", Org: "beta", Port: 73979, State: "approved"},
			{Kind: "egress", Org: "beta", Port: -57093, State: "approved"},
			{Kind: "egress", Org: "beta", Port: 0, State: "approved"},
			{Kind: "egress", Org: "beta", Port: 65536, State: "approved"},
			// The first port and the last one.
			{Kind: "egress", Org: "beta", Port: 1, State: "approved"},
			{Kind: "egress", Org: "beta", Port: 65535, State: "approved"},
		},
		Addresses: map[string]string{"acme": "fd06:6e7:0:1::a", "beta": "fd06:6e7:0:2::a"},
		Peers: func(local netip.Addr) PeerResolver {
			return fakePeers{addr: local}
		},
	}

	for what, asked := range map[string]struct {
		org  string
		port int
	}{
		"an egress service that is only declared":        {"acme", 8443},
		"an approved service of another kind":            {"acme", 443},
		"another port than the approved service's":       {"beta", 8443},
		"the port of another organization's service":     {"acme", 9443},
		"an organization the document has no service in": {"delta", 9443},
		"an organization this node has no address in":    {"gamma", 9443},
		"a number above every port":                      {"beta", 73979},
		"a number below every port":                      {"beta", -57093},
		"port zero":                                      {"beta", 0},
		"the number after the last port":                 {"beta", 65536},
	} {
		fake := &fakeListenerFactory{}
		if serving, err := StartService(cfg, fake, asked.org, asked.port); err == nil {
			serving.Stop()
			t.Errorf("%s was served", what)
		}
		if fake.ln != nil {
			t.Errorf("%s was bound, on %s", what, fake.listened)
		}
	}

	fake := &fakeListenerFactory{}
	serving, err := StartService(cfg, fake, "beta", 9443)
	if err != nil {
		t.Fatalf("the approved service was not served: %v", err)
	}
	defer serving.Stop()
	if fake.listened != "[fd06:6e7:0:2::a]:9443" {
		t.Errorf("the approved service was bound on %q, want this node's address in its organization and its port", fake.listened)
	}

	for _, port := range []int{1, 65535} {
		fake := &fakeListenerFactory{}
		serving, err := StartService(cfg, fake, "beta", port)
		if err != nil {
			t.Errorf("an approved service on port %d was not served: %v", port, err)
			continue
		}
		serving.Stop()
		if want := netip.AddrPortFrom(netip.MustParseAddr("fd06:6e7:0:2::a"), uint16(port)).String(); fake.listened != want {
			t.Errorf("an approved service on port %d was bound on %q, want %q", port, fake.listened, want)
		}
	}

	// Who a peer is is asked for the address the listener is on: that is
	// what says which organization a connection to this listener is in.
	asked, _ := serving.Relay.Peers.WhoIs(context.Background(), nil)
	if asked != netip.MustParseAddr("fd06:6e7:0:2::a") {
		t.Errorf("the relay asks who its peers are for the address %s, want the one it listens on, fd06:6e7:0:2::a", asked)
	}
}

// Stop has a limit on how long it waits. A request doing something that does
// not end when it is told to holds its own goroutine and nothing else: the
// listener is closed, and whoever stopped the relay goes on.
func TestStopDoesNotWaitForARequestThatWillNotEnd(t *testing.T) {
	relay, _, unused := newTestRelay(t, `{"decision":"admit","fact_id":"f-1"}`)
	_ = unused.Close()

	dialling, release := make(chan struct{}), make(chan struct{})
	defer close(release)
	factory := &loopbackListeners{}
	serving, err := StartService(Config{
		Services:  []ServiceConfig{{Kind: "egress", Org: "acme", Port: 8443, State: "approved"}},
		Addresses: map[string]string{"acme": "fd06:6e7:0:1::a"},
		Admit:     relay.Admit,
		Peers:     func(netip.Addr) PeerResolver { return relay.Peers },
		Lookup: func(context.Context, string) ([]netip.Addr, error) {
			return []netip.Addr{netip.MustParseAddr("2606:4700::1111")}, nil
		},
		// A dial that does not hear that it was given up.
		Dial: func(context.Context, string, string) (net.Conn, error) {
			close(dialling)
			<-release
			return nil, errors.New("released")
		},
	}, factory, "acme", 8443)
	if err != nil {
		t.Fatal(err)
	}

	serving.wait = 200 * time.Millisecond

	conn, err := net.Dial("tcp", factory.ln.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	_, _ = io.WriteString(conn, "CONNECT example.test:443 HTTP/1.1\r\nHost: example.test:443\r\n\r\n")
	<-dialling

	stopped := make(chan struct{})
	go func() {
		defer close(stopped)
		serving.Stop()
	}()
	select {
	case <-stopped:
	case <-time.After(5 * time.Second):
		t.Fatal("Stop had not returned five seconds on, with a request in a dial that does not end")
	}
	if late, err := net.DialTimeout("tcp", factory.ln.Addr().String(), time.Second); err == nil {
		late.Close()
		t.Error("the listener still takes a connection after Stop returned")
	}
}

// loopbackListeners binds on loopback where the overlay would be, and keeps
// the listener it gave.
type loopbackListeners struct{ ln net.Listener }

func (l *loopbackListeners) Listen(netip.Addr, uint16) (net.Listener, error) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	l.ln = ln
	return ln, err
}

// Stop is what lets one listener be ended while others serve, and its address
// and port be bound again at once: when it returns nothing answers there, the
// tunnel that was open is closed, and its close has been reported.
func TestStopHasClosedTheListenerAndItsTunnelsWhenItReturns(t *testing.T) {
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

	relay, reports, unused := newTestRelay(t, `{"decision":"admit","fact_id":"f-1"}`)
	_ = unused.Close()

	factory := &loopbackListeners{}
	serving, err := StartService(Config{
		Services:  []ServiceConfig{{Kind: "egress", Org: "acme", Port: 8443, State: "approved"}},
		Addresses: map[string]string{"acme": "fd06:6e7:0:1::a"},
		Admit:     relay.Admit,
		Peers:     func(netip.Addr) PeerResolver { return relay.Peers },
		Lookup: func(context.Context, string) ([]netip.Addr, error) {
			return []netip.Addr{netip.MustParseAddr("2606:4700::1111")}, nil
		},
		Dial: func(ctx context.Context, _, _ string) (net.Conn, error) {
			return (&net.Dialer{}).DialContext(ctx, "tcp", upstream.Addr().String())
		},
	}, factory, "acme", 8443)
	if err != nil {
		t.Fatal(err)
	}

	reader, tunnel, status := connect(t, factory.ln, "example.test:443")
	defer tunnel.Close()
	if !strings.Contains(status, "200") {
		t.Fatalf("the tunnel was answered %q, want 200", status)
	}

	stopped := make(chan struct{})
	go func() {
		defer close(stopped)
		serving.Stop()
	}()
	select {
	case <-stopped:
	case <-time.After(5 * time.Second):
		t.Fatal("Stop had not returned five seconds on, with one tunnel open")
	}

	if reports.seen() == "" {
		t.Error("Stop returned before the open tunnel's close was reported")
	}
	if conn, err := net.DialTimeout("tcp", factory.ln.Addr().String(), time.Second); err == nil {
		conn.Close()
		t.Error("the listener still took a connection after Stop returned")
	}
	_ = tunnel.SetReadDeadline(time.Now().Add(2 * time.Second))
	if _, err := io.ReadAll(reader); errors.Is(err, os.ErrDeadlineExceeded) {
		t.Error("the tunnel was still open after Stop returned")
	}

	// A second Stop finds nothing to do.
	serving.Stop()
}
