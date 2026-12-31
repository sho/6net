// Package forwardtest runs a mode that forwards, whole, through a document it
// cannot use and through its stop. Import it only from _test.go files.
//
// Everything a mode does around its forwarder is the mode's own: when it applies
// a document, when it drops what is bound and when it stops. So each mode runs
// its real entry point over this and is walked the same way. What is the test's
// is what the forwarder stands on (Stand) and the server that hands out the
// documents (Control).
package forwardtest

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"path/filepath"
	"strconv"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/forward"
	"github.com/sho/6net/client/internal/tsnode"
)

const (
	// Own is the node's address and Gateway its gateway's.
	Own     = "fd06:6e7:0:1::a"
	Gateway = "fd06:6e7:0:1::1"

	greeting = "hello"
	patience = 20 * time.Second
)

// Door is a forward's surroundings.
type Door struct {
	// Socket is where a program greets whoever is carried to it.
	Socket string
	// Control is where the documents are.
	Control *httptest.Server

	asks  atomic.Int32
	bound chan string

	mu       sync.Mutex
	document *config.Document
	news     chan struct{}
}

// New is a door with its program and its server. The server has no document yet.
func New(t *testing.T) *Door {
	t.Helper()
	// Short: a unix socket path is limited to about a hundred bytes, and
	// t.TempDir is longer than that on macOS.
	dir, err := os.MkdirTemp("", "fwd")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	d := &Door{Socket: filepath.Join(dir, "door.sock"), bound: make(chan string, 16), news: make(chan struct{})}

	program, err := net.Listen("unix", d.Socket)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = program.Close() })
	go func() {
		for {
			conn, err := program.Accept()
			if err != nil {
				return
			}
			go func() {
				defer conn.Close()
				_, _ = io.WriteString(conn, greeting)
				_, _ = io.Copy(io.Discard, conn)
			}()
		}
	}()

	d.Control = httptest.NewServer(http.HandlerFunc(d.answer))
	t.Cleanup(d.Control.Close)
	t.Cleanup(d.Control.CloseClientConnections)
	return d
}

// answer is the newest document, as soon as there is one that the node has not
// applied.
func (d *Door) answer(w http.ResponseWriter, r *http.Request) {
	if r.URL.Path != config.Path {
		w.WriteHeader(http.StatusNoContent)
		return
	}
	for {
		d.mu.Lock()
		document, news := d.document, d.news
		d.mu.Unlock()
		if document != nil && r.URL.Query().Get("since") != strconv.FormatInt(document.Revision, 10) {
			_ = json.NewEncoder(w).Encode(document)
			return
		}
		select {
		case <-news:
		case <-r.Context().Done():
			return
		}
	}
}

func (d *Door) publish(document *config.Document) {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.document = document
	close(d.news)
	d.news = make(chan struct{})
}

// Stand has a forwarder listen on loopback, take whoever connects for the
// gateway, and ask the door, which counts it.
func (d *Door) Stand(f *forward.Forwarder) *forward.Forwarder {
	f.Listen = func(netip.Addr, uint16) (net.Listener, error) {
		ln, err := net.Listen("tcp", "127.0.0.1:0")
		if err == nil {
			d.bound <- ln.Addr().String()
		}
		return ln, err
	}
	f.Attribute = func(context.Context, netip.AddrPort, netip.Addr) (netip.Addr, error) {
		return netip.MustParseAddr(Gateway), nil
	}
	f.Ask = func(context.Context, netip.Addr, netip.Addr) bool {
		d.asks.Add(1)
		return true
	}
	return f
}

// Walk runs a mode that forwards service through three documents, of which the
// second cannot be used, and then stops it. The mode goes on after the second,
// so what is open then is reset at once and nobody is asked. What is open when
// the mode stops is reset too, and its peer is asked.
func (d *Door) Walk(t *testing.T, service config.Service, run func(context.Context) error) {
	t.Helper()
	ctx, stop := context.WithTimeout(t.Context(), 60*time.Second)
	defer stop()
	document := func(revision int64, gateway string) *config.Document {
		return &config.Document{
			RendererVersion: config.RendererVersion, Revision: revision,
			Gateway:  config.Gateway{Address: gateway, Port: 443},
			Grants:   []tsnode.ConfigGrant{{Org: "acme", Address: Own}},
			Services: []config.Service{service},
		}
	}

	d.publish(document(1, Gateway))
	ended := make(chan error, 1)
	go func() { ended <- run(ctx) }()

	first := d.open(t, ended)
	d.publish(document(2, "not an address"))
	wasReset(t, "when a document could not be used", first)
	if n := d.asks.Load(); n != 0 {
		t.Errorf("the node goes on, and its peer was asked %d time(s)", n)
	}

	d.publish(document(3, Gateway))
	second := d.open(t, ended)
	stop()
	if err := <-ended; err != nil && !errors.Is(err, context.Canceled) {
		t.Fatalf("the mode ended with %v", err)
	}
	wasReset(t, "once the mode had stopped", second)
	if d.asks.Load() == 0 {
		t.Error("the node stopped, and its peer was not asked")
	}
}

// open is a connection that is carried, through what the mode binds next.
func (d *Door) open(t *testing.T, ended <-chan error) net.Conn {
	t.Helper()
	var at string
	select {
	case at = <-d.bound:
	case err := <-ended:
		t.Fatalf("the mode ended with %v before it bound anything", err)
	case <-time.After(patience):
		t.Fatal("the mode bound nothing")
	}
	conn, err := net.Dial("tcp", at)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = conn.Close() })
	_ = conn.SetReadDeadline(time.Now().Add(patience))
	if _, err := io.ReadFull(conn, make([]byte, len(greeting))); err != nil {
		t.Fatalf("a connection was not carried: %v", err)
	}
	return conn
}

func wasReset(t *testing.T, when string, conn net.Conn) {
	t.Helper()
	_ = conn.SetReadDeadline(time.Now().Add(patience))
	_, err := conn.Read(make([]byte, 1))
	if err == nil || errors.Is(err, io.EOF) || errors.Is(err, os.ErrDeadlineExceeded) {
		t.Errorf("%s an open connection read %v, want a reset", when, err)
	}
}
