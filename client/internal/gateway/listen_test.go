package gateway

import (
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"sync"
	"testing"
	"time"
)

// binder stands in for tsnode.Node: it hands out real loopback listeners for
// whatever addresses it is currently holding, and closes the ones that go
// away, which is what ListenAll does for a revoked grant.
type binder struct {
	t *testing.T

	mu        sync.Mutex
	addresses []netip.Addr
	fail      error
	bound     map[netip.Addr]net.Listener
}

func newBinder(t *testing.T, addresses ...netip.Addr) *binder {
	b := &binder{t: t, addresses: addresses, bound: map[netip.Addr]net.Listener{}}
	t.Cleanup(func() {
		b.mu.Lock()
		defer b.mu.Unlock()
		for _, ln := range b.bound {
			ln.Close()
		}
	})

	return b
}

func (b *binder) hold(addresses ...netip.Addr) {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.addresses = addresses
}

func (b *binder) breaks(err error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.fail = err
}

func (b *binder) Addresses(context.Context) ([]netip.Addr, error) {
	b.mu.Lock()
	defer b.mu.Unlock()

	if b.fail != nil {
		return nil, b.fail
	}

	return append([]netip.Addr(nil), b.addresses...), nil
}

func (b *binder) ListenAll(addresses []netip.Addr, port uint16) (map[netip.Addr]net.Listener, error) {
	b.mu.Lock()
	defer b.mu.Unlock()

	if port != Port {
		b.t.Errorf("ListenAll was asked for port %d, want %d", port, Port)
	}

	want := map[netip.Addr]bool{}
	for _, address := range addresses {
		want[address] = true
	}

	for address, ln := range b.bound {
		if !want[address] {
			ln.Close()
			delete(b.bound, address)
		}
	}

	opened := map[netip.Addr]net.Listener{}
	for _, address := range addresses {
		if _, held := b.bound[address]; held {
			continue
		}

		ln, err := net.Listen("tcp", "127.0.0.1:0")
		if err != nil {
			return opened, err
		}
		b.bound[address] = ln
		opened[address] = ln
	}

	return opened, nil
}

func (b *binder) addr(address netip.Addr) (string, bool) {
	b.mu.Lock()
	defer b.mu.Unlock()

	ln, held := b.bound[address]
	if !held {
		return "", false
	}

	return ln.Addr().String(), true
}

// serving is the TLS material a node would verify against: one leaf the test
// root issued, and the pool holding that root — which is what a node's pinned
// ca_pem amounts to.
func serving(t *testing.T) (*tls.Config, *x509.CertPool) {
	t.Helper()

	leaf := mint(t, "gentility-overlay.internal", testAddresses,
		time.Now().Add(-time.Hour), time.Now().Add(time.Hour))

	certificate, err := tls.X509KeyPair([]byte(leaf.certificatePEM), []byte(leaf.privateKeyPEM))
	if err != nil {
		t.Fatalf("building the test certificate: %v", err)
	}

	return &tls.Config{
		Certificates: []tls.Certificate{certificate},
		MinVersion:   tls.VersionTLS13,
		NextProtos:   []string{"http/1.1"},
	}, pool(t)
}

func TestListenServesTLSOnEveryAddressTheNodeHolds(t *testing.T) {
	upstream := listener(t, testSecret, func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprint(w, r.Header.Get(PeerHeader))
	})

	target, err := url.Parse(upstream.URL)
	if err != nil {
		t.Fatalf("parsing the upstream: %v", err)
	}

	inbound := NewInbound(target, func(context.Context, netip.AddrPort, netip.Addr) (netip.Addr, error) {
		return netip.MustParseAddr(peerAddress), nil
	}, testSecret, nil)

	first := netip.MustParseAddr("fd06:6e7:0:1::1")
	second := netip.MustParseAddr("fd06:6e7:0:2::1")
	binder := newBinder(t, first, second)

	tlsConfig, roots := serving(t)

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	go Listen(ctx, binder, tlsConfig, inbound, nil)

	client := &http.Client{Transport: &http.Transport{
		TLSClientConfig: &tls.Config{
			RootCAs:    roots,
			ServerName: "gentility-overlay.internal",
			MinVersion: tls.VersionTLS13,
		},
	}}

	for _, address := range []netip.Addr{first, second} {
		var served string
		deadline := time.Now().Add(5 * time.Second)
		for time.Now().Before(deadline) {
			if bound, held := binder.addr(address); held {
				served = bound
				break
			}
			time.Sleep(time.Millisecond)
		}
		if served == "" {
			t.Fatalf("%s was never bound", address)
		}

		response, err := client.Get("https://" + served + "/overlay/self/config")
		if err != nil {
			t.Fatalf("dialling the listener for %s: %v", address, err)
		}
		defer response.Body.Close()

		if response.StatusCode != http.StatusOK {
			t.Errorf("the listener for %s answered %d", address, response.StatusCode)
		}
	}
}

// An address that goes away takes its listener with it, and the loop carries
// on serving the ones that are left. A revoked grant must not take down the
// organizations that still hold one.
func TestListenLetsGoOfARevokedAddress(t *testing.T) {
	upstream := listener(t, testSecret, func(w http.ResponseWriter, r *http.Request) {})
	target, _ := url.Parse(upstream.URL)

	inbound := NewInbound(target, func(context.Context, netip.AddrPort, netip.Addr) (netip.Addr, error) {
		return netip.MustParseAddr(peerAddress), nil
	}, testSecret, nil)

	revoked := netip.MustParseAddr("fd06:6e7:0:2::1")
	kept := netip.MustParseAddr("fd06:6e7:0:1::1")
	binder := newBinder(t, kept, revoked)

	tlsConfig, _ := serving(t)

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	go Listen(ctx, binder, tlsConfig, inbound, nil)

	var address string
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		if bound, held := binder.addr(revoked); held {
			address = bound
			break
		}
		time.Sleep(time.Millisecond)
	}
	if address == "" {
		t.Fatal("the address to be revoked was never bound")
	}

	binder.hold(kept)

	deadline = time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		conn, err := net.DialTimeout("tcp", address, time.Second)
		if err != nil {
			if _, held := binder.addr(kept); !held {
				t.Fatal("the kept address lost its listener too")
			}
			return
		}
		conn.Close()
		time.Sleep(10 * time.Millisecond)
	}

	t.Error("the revoked address is still accepting connections")
}

// The netmap being briefly unreadable is not a reason to stop serving what is
// already bound, or to stop asking.
func TestListenSurvivesAnAddressReadThatFails(t *testing.T) {
	upstream := listener(t, testSecret, func(w http.ResponseWriter, r *http.Request) {})
	target, _ := url.Parse(upstream.URL)

	inbound := NewInbound(target, func(context.Context, netip.AddrPort, netip.Addr) (netip.Addr, error) {
		return netip.MustParseAddr(peerAddress), nil
	}, testSecret, nil)

	address := netip.MustParseAddr("fd06:6e7:0:1::1")
	binder := newBinder(t, address)
	binder.breaks(errors.New("the local API is not answering"))

	tlsConfig, _ := serving(t)

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	complaints := make(chan string, 8)
	go Listen(ctx, binder, tlsConfig, inbound, func(format string, args ...any) {
		select {
		case complaints <- fmt.Sprintf(format, args...):
		default:
		}
	})

	select {
	case <-complaints:
	case <-time.After(5 * time.Second):
		t.Fatal("the loop said nothing about an address read it could not do")
	}

	binder.breaks(nil)

	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		if _, held := binder.addr(address); held {
			return
		}
		time.Sleep(time.Millisecond)
	}

	t.Error("the loop never bound the address once the netmap could be read again")
}

// held is a connection a device holds to the gateway, read from the device's
// end: closed says whether the gateway has closed it.
type held struct {
	conn net.Conn
}

// dial opens a connection to the listener for address as a device does, and
// writes one request on it without waiting for the answer.
func dial(t *testing.T, binder *binder, address netip.Addr, roots *x509.CertPool, path string) held {
	t.Helper()

	var served string
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		if bound, ok := binder.addr(address); ok {
			served = bound
			break
		}
		time.Sleep(time.Millisecond)
	}
	if served == "" {
		t.Fatalf("%s was never bound", address)
	}

	conn, err := tls.Dial("tcp", served, &tls.Config{
		RootCAs:    roots,
		ServerName: "gentility-overlay.internal",
		MinVersion: tls.VersionTLS13,
		NextProtos: []string{"http/1.1"},
	})
	if err != nil {
		t.Fatalf("dialling the listener for %s: %v", address, err)
	}
	t.Cleanup(func() { conn.Close() })

	if _, err := fmt.Fprintf(conn, "GET %s HTTP/1.1\r\nHost: gentility-overlay.internal\r\n\r\n", path); err != nil {
		t.Fatalf("writing a request: %v", err)
	}

	return held{conn: conn}
}

// closed reads until the gateway closes the connection or within runs out,
// and says which. Whatever the gateway wrote first is read past.
func (h held) closed(within time.Duration) bool {
	h.conn.SetReadDeadline(time.Now().Add(within))

	buffer := make([]byte, 4096)
	for {
		if _, err := h.conn.Read(buffer); err != nil {
			var timeout net.Error
			return !(errors.As(err, &timeout) && timeout.Timeout())
		}
	}
}

// The gateway closes its node as soon as Listen has returned
// (cmd/6net-gateway), and a connection the node is closed under is not
// closed: its device hears nothing more on it, and finds out when its own
// request runs out. So Listen returns only once every connection it accepted
// has been closed by this end: the one with a request in flight, which had
// the grace to finish in, and the one that was idle.
func TestListenReturnsOnlyWhenEveryConnectionItAcceptedIsClosed(t *testing.T) {
	polling := make(chan struct{})
	release := make(chan struct{})
	t.Cleanup(func() { close(release) })

	handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/poll" {
			fmt.Fprint(w, "answered")
			return
		}

		// A config poll: it is answered when something changes, and here
		// nothing does.
		close(polling)
		<-release
	})

	address := netip.MustParseAddr("fd06:6e7:0:1::1")
	binder := newBinder(t, address)
	tlsConfig, roots := serving(t)

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	returned := make(chan struct{})
	go func() {
		defer close(returned)
		Listen(ctx, binder, tlsConfig, handler, nil)
	}()

	inFlight := dial(t, binder, address, roots, "/poll")
	select {
	case <-polling:
	case <-time.After(5 * time.Second):
		t.Fatal("the poll never reached the handler")
	}

	// A connection kept after its request was answered, as a device keeps
	// the one its report went on.
	idle := dial(t, binder, address, roots, "/report")
	answer := make([]byte, 4096)
	if n, err := idle.conn.Read(answer); err != nil || !bytes.Contains(answer[:n], []byte("answered")) {
		t.Fatalf("the first request on the kept connection: %q, %v", answer[:n], err)
	}

	stopped := time.Now()
	cancel()

	select {
	case <-returned:
	case <-time.After(10 * time.Second):
		t.Fatal("Listen had not returned ten seconds after its context ended")
	}
	took := time.Since(stopped).Round(time.Millisecond)

	// The poll was still in flight, so it had the whole grace, and no more.
	if took < InboundGrace {
		t.Errorf("Listen returned %s after its context ended, with a request in flight and a grace of %s", took, InboundGrace)
	}
	if took > InboundGrace+2*time.Second {
		t.Errorf("Listen took %s to return, with a grace of %s", took, InboundGrace)
	}

	if !inFlight.closed(200 * time.Millisecond) {
		t.Errorf("Listen returned %s after its context ended, and the connection with a request in flight was still open", took)
	}
	if !idle.closed(200 * time.Millisecond) {
		t.Errorf("Listen returned %s after its context ended, and the idle connection was still open", took)
	}
}

// With nothing in flight there is nothing to wait for: an idle connection is
// closed at once, and the gateway's stop is not a second longer for it.
func TestListenReturnsAtOnceWhenNothingIsInFlight(t *testing.T) {
	handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprint(w, "answered")
	})

	address := netip.MustParseAddr("fd06:6e7:0:1::1")
	binder := newBinder(t, address)
	tlsConfig, roots := serving(t)

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	returned := make(chan struct{})
	go func() {
		defer close(returned)
		Listen(ctx, binder, tlsConfig, handler, nil)
	}()

	idle := dial(t, binder, address, roots, "/report")
	answer := make([]byte, 4096)
	if n, err := idle.conn.Read(answer); err != nil || !bytes.Contains(answer[:n], []byte("answered")) {
		t.Fatalf("the first request on the kept connection: %q, %v", answer[:n], err)
	}

	stopped := time.Now()
	cancel()

	select {
	case <-returned:
	case <-time.After(10 * time.Second):
		t.Fatal("Listen had not returned ten seconds after its context ended")
	}

	if took := time.Since(stopped); took >= InboundGrace/2 {
		t.Errorf("Listen took %s to return with no request in flight", took.Round(time.Millisecond))
	}
	if !idle.closed(200 * time.Millisecond) {
		t.Error("Listen returned and the idle connection was still open")
	}
}
