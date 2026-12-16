package serve

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"encoding/pem"
	"errors"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/egress"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/refusal"
	"github.com/sho/6net/client/internal/report"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/traffic"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
)

// Each server has an independent trust anchor and a certificate for its
// overlay IP. Only TCP routing is substituted. TLS still verifies the IP.
func testGateway(t *testing.T, ip string, port int, h http.HandlerFunc) (config.Gateway, *httptest.Server) {
	t.Helper()
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	cert := &x509.Certificate{SerialNumber: big.NewInt(1), IsCA: true, BasicConstraintsValid: true,
		IPAddresses: []net.IP{net.ParseIP(ip)}, NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour),
		KeyUsage: x509.KeyUsageCertSign | x509.KeyUsageDigitalSignature}
	der, err := x509.CreateCertificate(rand.Reader, cert, cert, pub, priv)
	if err != nil {
		t.Fatal(err)
	}
	s := httptest.NewUnstartedServer(h)
	s.TLS = &tls.Config{Certificates: []tls.Certificate{{Certificate: [][]byte{der}, PrivateKey: priv}}}
	s.StartTLS()
	t.Cleanup(s.Close)
	return config.Gateway{Address: ip, Port: port, CAPEM: string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}))}, s
}

type rotationHook struct {
	rotated chan struct{}
	resume  chan struct{}
	closed  bool
}

func (h *rotationHook) Update(ctx context.Context, b Binding) error {
	if b.Organization == "beta" && !h.closed {
		h.closed = true
		close(h.rotated)
		select {
		case <-h.resume:
		case <-ctx.Done():
			return ctx.Err()
		}
	}
	return nil
}
func (h *rotationHook) Close() {}

func TestLiveGatewayRotation(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
	defer cancel()
	node, _, _, key := tsnodetest.PeerNodeWithKey(t, ctx)
	defer node.Close()
	before := key()
	hook := &rotationHook{rotated: make(chan struct{}), resume: make(chan struct{})}
	firstBeat := make(chan struct{}, 1)
	received := make(chan string, 20)
	confirmed := make(chan string, 4)
	logf := func(format string, args ...any) {
		t.Logf(format, args...)
		if format == "traffic ok" || strings.HasPrefix(format, "reported %d refused") {
			confirmed <- format
		}
	}
	var a, b config.Gateway
	const first = "[fd06:6e7:0:2::1]:443"
	const second = "[fd06:6e7:0:1::1]:8443"
	grantA := tsnode.ConfigGrant{Org: "acme", Address: "fd06:6e7:0:2::a"}
	grantB := tsnode.ConfigGrant{Org: "beta", Address: "fd06:6e7:0:1::a"}
	check := func(r *http.Request, host string) {
		if r.Host != host || r.Header.Get("Authorization") != "Bearer node-key" {
			t.Errorf("wrong host or credential for %s", r.URL.Path)
		}
	}
	var s1, s2 *httptest.Server
	a, s1 = testGateway(t, "fd06:6e7:0:2::1", 443, func(w http.ResponseWriter, r *http.Request) {
		check(r, first)
		if r.URL.Path == report.Path {
			w.WriteHeader(204)
			firstBeat <- struct{}{}
			return
		}
		if r.URL.Path != config.Path {
			t.Errorf("unexpected %s at A", r.URL.Path)
			return
		}
		doc := config.Document{RendererVersion: config.RendererVersion, Revision: 1, NodeID: "device", Gateway: a, Grants: []tsnode.ConfigGrant{grantA}}
		if r.URL.Query().Get("since") == "1" {
			select {
			case <-firstBeat:
			case <-ctx.Done():
				return
			}
			doc.Revision, doc.Gateway, doc.Grants = 2, b, []tsnode.ConfigGrant{grantA, grantB}
		}
		json.NewEncoder(w).Encode(doc)
	})
	b, s2 = testGateway(t, "fd06:6e7:0:1::1", 8443, func(w http.ResponseWriter, r *http.Request) {
		check(r, second)
		switch r.URL.Path {
		case config.Path:
			if r.URL.Query().Get("since") == "2" {
				// Acme goes away. A further poll must carry the adopted revision.
				json.NewEncoder(w).Encode(config.Document{RendererVersion: config.RendererVersion, Revision: 3, NodeID: "device", Gateway: b, Grants: []tsnode.ConfigGrant{grantB}})
				return
			}
			if r.URL.Query().Get("since") != "3" {
				t.Error("lost revision")
			}
			w.WriteHeader(304)
		case traffic.Path:
			w.Write([]byte(`{"next_interval_ms":10000}`))
		case report.Path, refusal.Path:
			w.WriteHeader(204)
		default:
			t.Errorf("unexpected %s", r.URL.Path)
		}
		received <- r.URL.Path
	})
	routes := map[string]string{first: s1.Listener.Addr().String(), second: s2.Listener.Addr().String()}
	dial := func(ctx context.Context, network, addr string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, network, routes[addr])
	}
	store := &state.Store{Dir: t.TempDir()}
	id := state.Node{NodeID: "device", NodeCredential: "node-key", GatewayAddr: a.Address, GatewayPort: a.Port, CAPEM: a.CAPEM}
	if err := store.SaveNode(id); err != nil {
		t.Fatal(err)
	}
	attendance := Attendance{Session: Session{Node: node}, Store: store, Identity: id, Env: enroll.Env{GatewayAddr: netip.MustParseAddrPort(first)}}
	beat, flush, batch := make(chan time.Time, 1), make(chan time.Time, 1), make(chan time.Time, 1)
	attempts := make(chan refusal.Attempt)
	done := make(chan error, 1)
	go func() {
		done <- runDaemon(ctx, Options{Interface: true, Lifecycle: hook}, attendance, logf, dial, reportTicks{beat, flush, batch, attempts})
	}()
	defer func() {
		cancel()
		if err := <-done; !errors.Is(err, context.Canceled) {
			t.Errorf("daemon exit: %v", err)
		}
	}()
	select {
	case <-hook.rotated:
	case <-ctx.Done():
		t.Fatal("no handoff")
	}
	s1.Close()
	close(hook.resume)
	select {
	case attempts <- refusal.Attempt{Side: refusal.Source, Src: netip.MustParseAddr(grantB.Address), Dst: netip.MustParseAddr(b.Address), Port: 443}:
	case <-ctx.Done():
		t.Fatal("no refusal reader")
	}
	beat <- time.Now()
	flush <- time.Now()
	batch <- time.Now()
	pending := map[string]bool{config.Path: true, report.Path: true, refusal.Path: true, traffic.Path: true}
	for len(pending) > 0 {
		select {
		case path := <-received:
			delete(pending, path)
		case <-ctx.Done():
			t.Fatalf("missing at B: %v", pending)
		}
	}
	for range 2 {
		select {
		case <-confirmed:
		case <-ctx.Done():
			t.Fatal("reports were not acknowledged")
		}
	}
	after, err := store.LoadNode()
	if err != nil || after.LastRevision != 3 || after.GatewayAddr != b.Address || after.CAPEM != b.CAPEM || after.GatewayPort != b.Port || after.NodeID != id.NodeID || after.NodeCredential != id.NodeCredential || before != key() || before.IsZero() {
		t.Fatalf("wrong persisted gateway or changed identity: %v", err)
	}
}

func TestCAOnlyRotationAndEgress(t *testing.T) {
	const address = "fd06:6e7:0:1::1"
	handler := func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/overlay/egress/admit" || r.Header.Get("Authorization") != "Bearer node-key" {
			t.Error("wrong admission request")
		}
		w.Write([]byte(`{"decision":"admit"}`))
	}
	a, s1 := testGateway(t, address, 443, handler)
	b, s2 := testGateway(t, address, 443, handler)
	var route atomic.Value
	route.Store(s1.Listener.Addr().String())
	g := &liveGateway{dial: func(ctx context.Context, network, addr string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, network, route.Load().(string))
	}}
	first, err := g.prepare(a)
	if err != nil {
		t.Fatal(err)
	}
	g.publish(first)
	admit := egress.NewAdmitClient(&http.Client{Transport: g}, first.base.String(), "node-key")
	call := func() {
		d, err := admit.Admit(t.Context(), netip.MustParseAddr("fd06:6e7:0:1::a"), "example.org", 443)
		if err != nil || !d.Admitted {
			t.Fatalf("admission failed: %v", err)
		}
	}
	call()
	broken := b
	broken.CAPEM = "bad"
	if _, err := g.prepare(broken); err == nil || g.current.Load() != first {
		t.Fatal("invalid CA replaced working transport")
	}
	s1.Close()
	route.Store(s2.Listener.Addr().String())
	next, err := g.prepare(b)
	if err != nil {
		t.Fatal(err)
	}
	g.publish(next)
	defer next.client.CloseIdleConnections()
	call()
}
