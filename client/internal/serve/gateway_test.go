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

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/egress"
	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/refusal"
	"github.com/sho/6net/client/internal/report"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/traffic"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
)

// Each server has an independent trust anchor and a certificate for its
// overlay IP. Only TCP routing is substituted. TLS still verifies the IP.
// always is one dial for the client of every gateway address: a test's own,
// which is asked for an address and goes where the test says.
func always(dial dialFunc) func(netip.AddrPort) dialFunc {
	return func(netip.AddrPort) dialFunc { return dial }
}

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
	last    atomic.Value
}

func (h *rotationHook) Update(ctx context.Context, b Binding) error {
	h.last.Store(b)
	if b.Organization == "acme" && !h.closed {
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
	const first = "[fd06:6e7:0:1::1]:443"
	const second = "[fd06:6e7:0:2::1]:8443"
	grantA := tsnode.ConfigGrant{Org: "beta", Address: "fd06:6e7:0:1::a"}
	grantB := tsnode.ConfigGrant{Org: "acme", Address: "fd06:6e7:0:2::a"}
	check := func(r *http.Request, host string) {
		if r.Host != host || r.Header.Get("Authorization") != "Bearer node-key" {
			t.Errorf("wrong host or credential for %s", r.URL.Path)
		}
	}
	store := &state.Store{Dir: t.TempDir()}
	var updates atomic.Int32
	var s1, s2 *httptest.Server
	a, s1 = testGateway(t, "fd06:6e7:0:1::1", 443, func(w http.ResponseWriter, r *http.Request) {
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
		doc := config.Document{RendererVersion: config.RendererVersion, Revision: 1, NodeID: "device", Gateway: a, Grants: []tsnode.ConfigGrant{grantA, grantB}}
		if r.URL.Query().Get("since") == "1" {
			// The open poll removes Beta entirely. Reject two broken
			// rotations and keep polling Beta with the same cursor and pin.
			saved, err := store.LoadNode()
			if err != nil || saved.GatewayAddr != a.Address || saved.CAPEM != a.CAPEM || saved.LastRevision != 1 {
				t.Errorf("bad rotation changed persisted state: %v", err)
			}
			doc.Revision, doc.Gateway, doc.Grants = 2, b, []tsnode.ConfigGrant{grantB}
			switch updates.Add(1) {
			case 1:
				select {
				case <-firstBeat:
				case <-ctx.Done():
					return
				}
				doc.Gateway.CAPEM = ""
			case 2:
				doc.Gateway.CAPEM = "not a certificate"
			case 3:
			default:
				t.Error("valid rotation did not take effect")
			}
		}
		json.NewEncoder(w).Encode(doc)
	})
	b, s2 = testGateway(t, "fd06:6e7:0:2::1", 8443, func(w http.ResponseWriter, r *http.Request) {
		check(r, second)
		if updates.Load() != 3 {
			t.Error("switched on invalid CA")
		}
		switch r.URL.Path {
		case config.Path:
			if r.URL.Query().Get("since") == "2" {
				// A further poll must carry the adopted revision.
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
	id := state.Node{NodeID: "device", NodeCredential: "node-key", GatewayAddr: a.Address, GatewayPort: a.Port, CAPEM: a.CAPEM}
	if err := store.SaveNode(id); err != nil {
		t.Fatal(err)
	}
	attendance := Attendance{Session: Session{Node: node}, Store: store, Identity: id, Env: enroll.Env{GatewayAddr: netip.MustParseAddrPort(first)}}
	beat, flush, batch := make(chan time.Time, 1), make(chan time.Time, 1), make(chan time.Time, 1)
	attempts := make(chan refusal.Attempt)
	done := make(chan error, 1)
	go func() {
		done <- runDaemon(ctx, Options{Interface: true, Lifecycle: hook}, attendance, logf, always(dial), reportTicks{presence: beat, refusal: flush, traffic: batch, attempts: attempts})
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
	gotBinding, ok := hook.last.Load().(Binding)
	if !ok || gotBinding.NodeID != id.NodeID || gotBinding.StateDir != store.Dir || gotBinding.Revision != 3 || gotBinding.Organization != "acme" || gotBinding.HTTP == nil {
		t.Fatalf("unexpected lifecycle binding: %+v", gotBinding)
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
	g := &liveGateway{dialTo: always(func(ctx context.Context, network, addr string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, network, route.Load().(string))
	})}
	first, err := g.prepare(a)
	if err != nil {
		t.Fatal(err)
	}
	g.publish(first)
	admit := egress.NewAdmitClient(g, first.base.String(), "node-key")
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

func TestDaemonHomeRemoval(t *testing.T) {
	const beta = "fd06:6e7:0:1::1"
	const acme = "fd06:6e7:0:2::1"
	grantBeta := tsnode.ConfigGrant{Org: "beta", Address: "fd06:6e7:0:1::a"}
	grantAcme := tsnode.ConfigGrant{Org: "acme", Address: "fd06:6e7:0:2::a"}
	// Share the live Acme map across sequential cases. Each daemon starts
	// with fresh persisted state and adopts the map as it would on join.
	live := tsnodetest.GatewayNode(t, t.Context(), []string{grantAcme.Address}, []string{acme})
	defer live.Close()
	for _, tc := range []struct {
		name                             string
		offline, single, revoked, closed bool
		// The home organization's claim on the device has lapsed.
		lapsed      bool
		probeStatus int
	}{
		{name: "between polls"},
		{name: "home org closed", closed: true},
		{name: "home org sign-in lapsed", lapsed: true},
		{name: "offline with only Acme", offline: true},
		{name: "unchanged probe", probeStatus: 304},
		{name: "render pending", probeStatus: 409},
		{name: "transient probe", probeStatus: 503},
		{name: "single org removed", single: true},
		{name: "all refuse", probeStatus: 403},
		{name: "offline and all live gateways refuse", offline: true, probeStatus: 403},
		{name: "credential revoked", revoked: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
			defer cancel()
			node := live
			if tc.single {
				node = tsnodetest.GatewayNode(t, ctx, []string{grantBeta.Address}, []string{beta})
				defer node.Close()
			}
			if _, err := node.AdoptAddresses(ctx); err != nil {
				t.Fatal(err)
			}
			store := &state.Store{Dir: t.TempDir()}
			var a, b config.Gateway
			var sa, sb *httptest.Server
			var probes atomic.Int32
			polled, reported := make(chan struct{}, 1), make(chan struct{}, 2)
			refusalResponse := func(w http.ResponseWriter) { http.Error(w, `{"error":"unknown_peer"}`, 403) }
			a, sa = testGateway(t, beta, 443, func(w http.ResponseWriter, r *http.Request) {
				if r.URL.Path != config.Path {
					w.WriteHeader(204)
					return
				}
				if tc.offline {
					t.Error("dialled removed org after restart")
				}
				if r.URL.Query().Get("since") == "" {
					grants := []tsnode.ConfigGrant{grantBeta}
					if !tc.single {
						grants = append(grants, grantAcme)
					}
					json.NewEncoder(w).Encode(config.Document{RendererVersion: config.RendererVersion, Revision: 1, Gateway: a, Grants: grants})
					return
				}
				if tc.revoked {
					http.Error(w, `{"error":"node_revoked"}`, 401)
					return
				}
				if tc.closed {
					http.Error(w, `{"error":"organization_closed"}`, 401)
					return
				}
				if tc.lapsed {
					http.Error(w, `{"error":"claim_expired"}`, 401)
					return
				}
				refusalResponse(w)
			})
			b, sb = testGateway(t, acme, 443, func(w http.ResponseWriter, r *http.Request) {
				if r.Header.Get("Authorization") != "Bearer key" || r.Host != "["+acme+"]:443" {
					t.Error("wrong credential or target")
				}
				switch r.URL.Path {
				case report.Path:
					w.WriteHeader(204)
					reported <- struct{}{}
				case config.Path:
					if r.URL.Query().Has("since") {
						if probes.Load() == 0 || r.URL.Query().Get("since") != "1" {
							t.Error("wrong cursor on Acme")
						}
						polled <- struct{}{}
						<-ctx.Done()
						return
					}
					if probes.Add(1) == 1 && tc.probeStatus != 0 {
						if tc.probeStatus == 403 {
							refusalResponse(w)
							return
						}
						w.WriteHeader(tc.probeStatus)
						return
					}
					if tc.probeStatus == 304 || tc.probeStatus == 409 {
						saved, err := store.LoadNode()
						if err != nil || saved.GatewayAddr != acme {
							t.Error("accepted probe was not persisted")
						}
					}
					// Even an identical revision must replace Beta's binding.
					json.NewEncoder(w).Encode(config.Document{RendererVersion: config.RendererVersion, Revision: 1, Gateway: b, Grants: []tsnode.ConfigGrant{grantAcme}})
				default:
					w.WriteHeader(204)
				}
			})
			// Both IP certificates are verified against one previously pinned bundle.
			a.CAPEM += b.CAPEM
			b.CAPEM = a.CAPEM
			id := state.Node{NodeID: "device", NodeCredential: "key", GatewayAddr: beta, GatewayPort: 443, CAPEM: a.CAPEM, LastRevision: 1}
			if err := store.SaveNode(id); err != nil {
				t.Fatal(err)
			}
			att := Attendance{Session: Session{Node: node}, Store: store, Identity: id, Env: enroll.Env{GatewayAddr: netip.MustParseAddrPort("[" + beta + "]:443")}}
			dial := func(ctx context.Context, network, addr string) (net.Conn, error) {
				dst := sa.Listener.Addr()
				if addr == "["+acme+"]:443" {
					dst = sb.Listener.Addr()
				} else if tc.offline {
					return enroll.Dialer(node, netip.MustParseAddrPort("["+beta+"]:443"))(ctx, network, addr)
				}
				return (&net.Dialer{}).DialContext(ctx, network, dst.String())
			}
			ticks := make(chan time.Time, 1)
			done := make(chan error, 1)
			go func() {
				done <- runDaemon(ctx, Options{Interface: true}, att, t.Logf, always(dial), reportTicks{presence: ticks})
			}()
			select {
			case err := <-done:
				code, _ := exitcodes.Of(err)
				if code != exitcodes.EnrollRefused || !(tc.single || tc.revoked || tc.probeStatus == 403) {
					t.Fatalf("unexpected daemon exit %v", err)
				}
				if (probes.Load() > 0) != (tc.probeStatus == 403) {
					t.Fatal("incorrect fallback attempts")
				}
				return
			case <-polled:
			case <-ctx.Done():
				t.Fatalf("no poll at Acme: %v", <-done)
			}
			defer func() {
				cancel()
				if err := <-done; !errors.Is(err, context.Canceled) {
					t.Errorf("exit: %v", err)
				}
			}()
			if tc.single || tc.revoked || tc.probeStatus == 403 {
				t.Fatal("expected fatal refusal")
			}
			ticks <- time.Now()
			select {
			case <-reported:
			case <-ctx.Done():
				t.Fatal("no presence at Acme")
			}
			saved, err := store.LoadNode()
			if err != nil || saved.GatewayAddr != acme || saved.CAPEM != a.CAPEM || saved.LastRevision != 1 || saved.NodeCredential != id.NodeCredential {
				t.Fatalf("wrong persisted identity: %v", err)
			}
		})
	}
}

func TestTransportErrorsNameCurrentGateway(t *testing.T) {
	g := &liveGateway{dialTo: always(func(context.Context, string, string) (net.Conn, error) { return nil, errors.New("offline") })}
	target, _ := testGateway(t, "fd06:6e7:0:2::1", 443, func(http.ResponseWriter, *http.Request) {})
	ep, err := g.prepare(target)
	if err != nil {
		t.Fatal(err)
	}
	g.publish(ep)
	const old = "https://[fd06:6e7:0:1::1]:443"
	c := config.New(old, state.Node{}, nil, g)
	_, err = c.Pull(t.Context())
	if err == nil || !strings.Contains(err.Error(), ep.base.String()) || strings.Contains(err.Error(), old) {
		t.Fatalf("wrong pull error %v", err)
	}
	r := report.Reporter{HTTP: g, BaseURL: old, Status: func(context.Context) (report.Status, error) { return report.Status{}, nil }}
	if err := r.Beat(t.Context()); err == nil || !strings.Contains(err.Error(), ep.base.String()) || strings.Contains(err.Error(), old) {
		t.Fatalf("wrong report error %v", err)
	}
}

func TestFailoverBacksOffWhenHomeGatewayStillNamed(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 15*time.Second)
	defer cancel()
	const beta, acme = "fd06:6e7:0:1::1", "fd06:6e7:0:2::1"
	grantBeta := tsnode.ConfigGrant{Org: "beta", OrgID: "org-beta", Address: "fd06:6e7:0:1::a", Label: "box"}
	grantAcme := tsnode.ConfigGrant{Org: "acme", OrgID: "org-acme", Address: "fd06:6e7:0:2::a", Label: "box"}
	node := tsnodetest.GatewayNode(t, ctx, []string{grantBeta.Address, grantAcme.Address}, []string{beta, acme})
	defer node.Close()
	if _, err := node.AdoptAddresses(ctx); err != nil {
		t.Fatal(err)
	}
	store := &state.Store{Dir: t.TempDir()}
	var a, b config.Gateway
	var sa, sb *httptest.Server
	var failBeta atomic.Bool
	var acmeHits, loggedErrors atomic.Int32
	doc := func() config.Document {
		return config.Document{RendererVersion: config.RendererVersion, Revision: 1, Gateway: a, Grants: []tsnode.ConfigGrant{grantBeta, grantAcme}}
	}
	a, sa = testGateway(t, beta, 443, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != config.Path {
			w.WriteHeader(204)
			return
		}
		if r.URL.Query().Get("since") == "" {
			json.NewEncoder(w).Encode(doc())
			failBeta.Store(true)
			return
		}
		w.WriteHeader(500)
	})
	b, sb = testGateway(t, acme, 443, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == config.Path {
			acmeHits.Add(1)
			json.NewEncoder(w).Encode(doc())
			return
		}
		w.WriteHeader(204)
	})
	a.CAPEM += b.CAPEM
	b.CAPEM = a.CAPEM
	id := state.Node{NodeID: "device", NodeCredential: "key", GatewayAddr: beta, GatewayPort: 443, CAPEM: a.CAPEM}
	if err := store.SaveNode(id); err != nil {
		t.Fatal(err)
	}
	att := Attendance{Session: Session{Node: node}, Store: store, Identity: id, Env: enroll.Env{GatewayAddr: netip.MustParseAddrPort("[" + beta + "]:443")}}
	dial := func(ctx context.Context, network, addr string) (net.Conn, error) {
		if addr == "["+beta+"]:443" && failBeta.Load() {
			return nil, errors.New("connection refused")
		}
		dst := sa.Listener.Addr()
		if addr == "["+acme+"]:443" {
			dst = sb.Listener.Addr()
		}
		return (&net.Dialer{}).DialContext(ctx, network, dst.String())
	}
	errLogged := make(chan struct{}, 1)
	logf := func(format string, args ...any) {
		if strings.HasPrefix(format, "error:") {
			if loggedErrors.Add(1) == 1 {
				select {
				case errLogged <- struct{}{}:
				default:
				}
			}
		}
	}
	done := make(chan error, 1)
	go func() {
		done <- runDaemon(ctx, Options{Interface: true}, att, logf, always(dial), reportTicks{})
	}()
	select {
	case <-errLogged:
	case err := <-done:
		t.Fatalf("unexpected exit: %v", err)
	case <-ctx.Done():
		t.Fatal("expected config loop to log retryable error and back off")
	}
	time.Sleep(1500 * time.Millisecond)
	cancel()
	if err := <-done; !errors.Is(err, context.Canceled) {
		t.Fatalf("exit: %v", err)
	}
	if hits := acmeHits.Load(); hits > 3 {
		t.Fatalf("failover spun without backoff: %d Acme polls in 1.5s", hits)
	}
}

func TestFailoverSurvivesRenderLagAndClosedHomeAbsentFromMap(t *testing.T) {
	const beta, acme = "fd06:6e7:0:1::1", "fd06:6e7:0:2::1"
	grantBeta := tsnode.ConfigGrant{Org: "beta", OrgID: "org-beta", Address: "fd06:6e7:0:1::a", Label: "box"}
	grantAcme := tsnode.ConfigGrant{Org: "acme", OrgID: "org-acme", Address: "fd06:6e7:0:2::a", Label: "box"}

	t.Run("403 unknown_peer during render lag rotates once rev 2 lands", func(t *testing.T) {
		ctx, cancel := context.WithTimeout(t.Context(), 15*time.Second)
		defer cancel()
		node := tsnodetest.GatewayNode(t, ctx, []string{grantBeta.Address, grantAcme.Address}, []string{beta, acme})
		defer node.Close()
		if _, err := node.AdoptAddresses(ctx); err != nil {
			t.Fatal(err)
		}
		store := &state.Store{Dir: t.TempDir()}
		var a, b config.Gateway
		var sa, sb *httptest.Server
		var acmeProbes atomic.Int32
		polled := make(chan struct{}, 1)
		a, sa = testGateway(t, beta, 443, func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path != config.Path {
				w.WriteHeader(204)
				return
			}
			if r.URL.Query().Get("since") == "" {
				json.NewEncoder(w).Encode(config.Document{RendererVersion: config.RendererVersion, Revision: 1, Gateway: a, Grants: []tsnode.ConfigGrant{grantBeta, grantAcme}})
				return
			}
			http.Error(w, `{"error":"unknown_peer"}`, 403)
		})
		b, sb = testGateway(t, acme, 443, func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path != config.Path {
				w.WriteHeader(204)
				return
			}
			if r.URL.Query().Has("since") {
				polled <- struct{}{}
				<-ctx.Done()
				return
			}
			if acmeProbes.Add(1) <= 2 {
				json.NewEncoder(w).Encode(config.Document{RendererVersion: config.RendererVersion, Revision: 1, Gateway: a, Grants: []tsnode.ConfigGrant{grantBeta, grantAcme}})
				return
			}
			json.NewEncoder(w).Encode(config.Document{RendererVersion: config.RendererVersion, Revision: 2, Gateway: b, Grants: []tsnode.ConfigGrant{grantAcme}})
		})
		a.CAPEM += b.CAPEM
		b.CAPEM = a.CAPEM
		id := state.Node{NodeID: "device", NodeCredential: "key", GatewayAddr: beta, GatewayPort: 443, CAPEM: a.CAPEM}
		if err := store.SaveNode(id); err != nil {
			t.Fatal(err)
		}
		att := Attendance{Session: Session{Node: node}, Store: store, Identity: id, Env: enroll.Env{GatewayAddr: netip.MustParseAddrPort("[" + beta + "]:443")}}
		dial := func(ctx context.Context, network, addr string) (net.Conn, error) {
			dst := sa.Listener.Addr()
			if addr == "["+acme+"]:443" {
				dst = sb.Listener.Addr()
			}
			return (&net.Dialer{}).DialContext(ctx, network, dst.String())
		}
		done := make(chan error, 1)
		go func() {
			done <- runDaemon(ctx, Options{Interface: true}, att, t.Logf, always(dial), reportTicks{})
		}()
		select {
		case err := <-done:
			t.Fatalf("daemon exited during render lag: %v", err)
		case <-polled:
		case <-ctx.Done():
			t.Fatal("daemon never rotated to Acme after render lag cleared")
		}
		cancel()
		if err := <-done; !errors.Is(err, context.Canceled) {
			t.Fatalf("exit: %v", err)
		}
		saved, err := store.LoadNode()
		if err != nil || saved.GatewayAddr != acme || saved.LastRevision != 2 {
			t.Fatalf("wrong persisted state after render lag: %v %v", saved, err)
		}
	})

	t.Run("organization_closed stays retryable when closed home is absent from netmap and Acme returns 403", func(t *testing.T) {
		ctx, cancel := context.WithTimeout(t.Context(), 15*time.Second)
		defer cancel()
		// Beta was dropped from the live netmap when closed; only Acme remains in ExtraRecords.
		node := tsnodetest.GatewayNode(t, ctx, []string{grantAcme.Address}, []string{acme})
		defer node.Close()
		if _, err := node.AdoptAddresses(ctx); err != nil {
			t.Fatal(err)
		}
		store := &state.Store{Dir: t.TempDir()}
		var a, b config.Gateway
		var sa, sb *httptest.Server
		var acmeProbes atomic.Int32
		a, sa = testGateway(t, beta, 443, func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path != config.Path {
				w.WriteHeader(204)
				return
			}
			http.Error(w, `{"error":"organization_closed"}`, 401)
		})
		b, sb = testGateway(t, acme, 443, func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path != config.Path {
				w.WriteHeader(204)
				return
			}
			acmeProbes.Add(1)
			http.Error(w, `{"error":"unknown_peer"}`, 403)
		})
		a.CAPEM += b.CAPEM
		b.CAPEM = a.CAPEM
		id := state.Node{NodeID: "device", NodeCredential: "key", GatewayAddr: beta, GatewayPort: 443, CAPEM: a.CAPEM}
		if err := store.SaveNode(id); err != nil {
			t.Fatal(err)
		}
		att := Attendance{Session: Session{Node: node}, Store: store, Identity: id, Env: enroll.Env{GatewayAddr: netip.MustParseAddrPort("[" + beta + "]:443")}}
		dial := func(ctx context.Context, network, addr string) (net.Conn, error) {
			dst := sa.Listener.Addr()
			if addr == "["+acme+"]:443" {
				dst = sb.Listener.Addr()
			}
			return (&net.Dialer{}).DialContext(ctx, network, dst.String())
		}
		retried := make(chan struct{}, 1)
		logf := func(format string, args ...any) {
			if strings.HasPrefix(format, "error:") {
				select {
				case retried <- struct{}{}:
				default:
				}
			}
		}
		done := make(chan error, 1)
		go func() {
			done <- runDaemon(ctx, Options{Interface: true}, att, logf, always(dial), reportTicks{})
		}()
		select {
		case err := <-done:
			t.Fatalf("daemon fatally exited on closed home org: %v", err)
		case <-retried:
		case <-ctx.Done():
			t.Fatal("daemon never logged retryable error")
		}
		cancel()
		if err := <-done; !errors.Is(err, context.Canceled) {
			t.Fatalf("exit: %v", err)
		}
		if acmeProbes.Load() == 0 {
			t.Fatal("expected failover to probe Acme")
		}
	})
}
