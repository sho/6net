package enroll

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"errors"
	"math/big"
	"net"
	"net/http"
	"net/netip"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/state"
)

var (
	otherOrganization = netip.MustParseAddr("fd06:6e7:0:1:1::1")
	newOrganization   = netip.MustParseAddr("fd06:6e7:0:1:8::1")
)

// authority is a CA a test gateway's certificates are signed by.
type authority struct {
	certificate *x509.Certificate
	key         *ecdsa.PrivateKey
	pem         string
}

func newAuthority(t *testing.T) authority {
	t.Helper()

	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}

	template := &x509.Certificate{
		SerialNumber:          big.NewInt(1),
		Subject:               pkix.Name{CommonName: "overlay test CA"},
		NotBefore:             time.Now().Add(-time.Hour),
		NotAfter:              time.Now().Add(time.Hour),
		IsCA:                  true,
		BasicConstraintsValid: true,
		KeyUsage:              x509.KeyUsageCertSign,
	}

	der, err := x509.CreateCertificate(rand.Reader, template, template, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	certificate, err := x509.ParseCertificate(der)
	if err != nil {
		t.Fatal(err)
	}

	return authority{
		certificate: certificate,
		key:         key,
		pem:         string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})),
	}
}

// leaf is a gateway's certificate from this CA. change alters it before it is
// signed.
func (a authority) leaf(t *testing.T, addresses []netip.Addr, change func(*x509.Certificate)) *tls.Certificate {
	t.Helper()

	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}

	template := &x509.Certificate{
		SerialNumber: big.NewInt(2),
		Subject:      pkix.Name{CommonName: "gateway"},
		NotBefore:    time.Now().Add(-time.Minute),
		NotAfter:     time.Now().Add(time.Hour),
		KeyUsage:     x509.KeyUsageDigitalSignature,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}
	for _, address := range addresses {
		template.IPAddresses = append(template.IPAddresses, net.IP(address.AsSlice()))
	}
	if change != nil {
		change(template)
	}

	der, err := x509.CreateCertificate(rand.Reader, template, a.certificate, &key.PublicKey, a.key)
	if err != nil {
		t.Fatal(err)
	}

	return &tls.Certificate{Certificate: [][]byte{der}, PrivateKey: key}
}

// gateway is a stand-in for a gateway at the new organization's address: a
// TLS listener that presents whatever certificate it holds at each handshake,
// and answers the exchange. It answers the client that dials it by that
// address, the base URL to use, and how many handshakes it has seen.
type gateway struct {
	certificate atomic.Pointer[tls.Certificate]
	handshakes  atomic.Int64
	// after is called at each handshake with how many came before it.
	after func(handshakes int64)
}

func (g *gateway) start(t *testing.T, pinned string) (*http.Client, string) {
	t.Helper()

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}

	server := &http.Server{
		Handler: http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			writeJSON(t, w, 200, handedOver(nil))
		}),
		ErrorLog: nil,
	}
	go server.Serve(tls.NewListener(ln, &tls.Config{
		GetCertificate: func(*tls.ClientHelloInfo) (*tls.Certificate, error) {
			if g.after != nil {
				g.after(g.handshakes.Load())
			}
			g.handshakes.Add(1)
			return g.certificate.Load(), nil
		},
	}))
	t.Cleanup(func() { server.Close() })

	base, tlsConfig, err := Gateway(netip.AddrPortFrom(newOrganization, 443), pinned, false)
	if err != nil {
		t.Fatalf("Gateway: %v", err)
	}

	// Whatever address is dialled, the stand-in answers.
	dial := func(ctx context.Context, network, _ string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, network, ln.Addr().String())
	}

	client := Client(dial, tlsConfig, netip.Addr{})
	t.Cleanup(client.CloseIdleConnections)

	return client, base
}

func quickly(t *testing.T, wait time.Duration) {
	t.Helper()

	first, most, whole := namedFirst, namedMost, namedWait
	namedFirst, namedMost, namedWait = time.Millisecond, 4*time.Millisecond, wait
	t.Cleanup(func() { namedFirst, namedMost, namedWait = first, most, whole })
}

func joining(t *testing.T) (Env, *state.Store) {
	t.Helper()

	vars := environment()
	vars["OVERLAY_STATE_DIR"] = filepath.Join(t.TempDir(), "gentility")
	env, err := ReadEnv(lookupIn(vars))
	if err != nil {
		t.Fatalf("ReadEnv: %v", err)
	}

	return env, &state.Store{Dir: env.StateDir}
}

// A device enrolled into an organization seconds after it was made reaches a
// gateway whose certificate names its other organizations and not this one
// yet. The exchange waits, says so, and succeeds when the certificate does.
func TestExchangeWaitsForACertificateThatDoesNotNameTheAddressYet(t *testing.T) {
	quickly(t, 5*time.Second)
	ca := newAuthority(t)

	behind := ca.leaf(t, []netip.Addr{otherOrganization}, nil)
	caughtUp := ca.leaf(t, []netip.Addr{otherOrganization, newOrganization}, nil)

	g := &gateway{}
	g.certificate.Store(behind)
	g.after = func(handshakes int64) {
		if handshakes == 3 {
			g.certificate.Store(caughtUp)
		}
	}
	client, base := g.start(t, ca.pem)

	var said []string
	ctx := WithLog(context.Background(), func(format string, _ ...any) { said = append(said, format) })

	env, store := joining(t)
	node, err := Exchange(ctx, client, base, env, store)
	if err != nil {
		t.Fatalf("Exchange: %v", err)
	}
	if node.NodeID == "" {
		t.Fatal("the exchange succeeded and handed over no identity")
	}
	if got := g.handshakes.Load(); got != 4 {
		t.Errorf("the gateway saw %d handshakes, want three refused and the one that worked", got)
	}
	if len(said) != 3 || !strings.Contains(said[0], "does not name") {
		t.Errorf("the wait was said %d times (%q), want once for each refused handshake", len(said), said)
	}
}

// A gateway that never comes to name the address is a failure, after the wait
// and not before, and it is the verification's own error: nothing was
// accepted in the meantime.
func TestTheWaitForACertificateEnds(t *testing.T) {
	quickly(t, 50*time.Millisecond)
	ca := newAuthority(t)

	g := &gateway{}
	g.certificate.Store(ca.leaf(t, []netip.Addr{otherOrganization}, nil))
	client, base := g.start(t, ca.pem)

	env, store := joining(t)
	_, err := Exchange(context.Background(), client, base, env, store)

	var hostname x509.HostnameError
	if !errors.As(err, &hostname) {
		t.Fatalf("Exchange = %v, want the certificate's refusal", err)
	}
	if !strings.Contains(err.Error(), "still did not") {
		t.Errorf("the error does not say the wait is over: %v", err)
	}
	if _, fatal := exitcodes.Of(err); fatal {
		t.Errorf("the error carries an exit code, want the plain failure it always was: %v", err)
	}
	if got := g.handshakes.Load(); got < 3 {
		t.Errorf("the gateway saw %d handshakes in the wait, want several", got)
	}
	if _, err := store.LoadNode(); err == nil {
		t.Error("an identity was written down by an exchange that never happened")
	}
}

// Every other way a certificate can be wrong is refused at the first
// handshake, as it always was.
func TestOnlyAMissingAddressIsWaitedFor(t *testing.T) {
	ca := newAuthority(t)
	stranger := newAuthority(t)

	cases := []struct {
		name        string
		certificate *tls.Certificate
	}{
		{
			"another issuer, naming the address",
			stranger.leaf(t, []netip.Addr{newOrganization}, nil),
		},
		{
			// The verification reports the name before the issuer, so this
			// one arrives looking like the certificate that is waited for.
			"another issuer, not naming the address",
			stranger.leaf(t, []netip.Addr{otherOrganization}, nil),
		},
		{
			"expired, not naming the address",
			ca.leaf(t, []netip.Addr{otherOrganization}, func(c *x509.Certificate) {
				c.NotBefore, c.NotAfter = time.Now().Add(-2*time.Hour), time.Now().Add(-time.Hour)
			}),
		},
		{
			"expired, naming the address",
			ca.leaf(t, []netip.Addr{newOrganization}, func(c *x509.Certificate) {
				c.NotBefore, c.NotAfter = time.Now().Add(-2*time.Hour), time.Now().Add(-time.Hour)
			}),
		},
		{
			"not for a server",
			ca.leaf(t, []netip.Addr{otherOrganization}, func(c *x509.Certificate) {
				c.ExtKeyUsage = []x509.ExtKeyUsage{x509.ExtKeyUsageClientAuth}
			}),
		},
		{
			"naming a host and no address",
			ca.leaf(t, nil, func(c *x509.Certificate) { c.DNSNames = []string{"gateway.example"} }),
		},
	}

	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			quickly(t, 5*time.Second)

			g := &gateway{}
			g.certificate.Store(c.certificate)
			client, base := g.start(t, ca.pem)

			env, store := joining(t)
			_, err := Exchange(context.Background(), client, base, env, store)

			var verification *tls.CertificateVerificationError
			if !errors.As(err, &verification) {
				t.Fatalf("Exchange = %v, want the certificate refused", err)
			}
			if got := g.handshakes.Load(); got != 1 {
				t.Errorf("the gateway saw %d handshakes, want the one that was refused", got)
			}
		})
	}
}

// A daemon told to stop while it waits stops, and says it was told to.
func TestTheWaitForACertificateStopsWhenToldTo(t *testing.T) {
	quickly(t, time.Hour)
	namedFirst, namedMost = time.Minute, time.Minute

	ca := newAuthority(t)

	g := &gateway{}
	g.certificate.Store(ca.leaf(t, []netip.Addr{otherOrganization}, nil))
	client, base := g.start(t, ca.pem)

	ctx, cancel := context.WithCancel(context.Background())
	g.after = func(int64) { time.AfterFunc(10*time.Millisecond, cancel) }

	env, store := joining(t)
	began := time.Now()
	_, err := Exchange(ctx, client, base, env, store)

	if !errors.Is(err, context.Canceled) {
		t.Fatalf("Exchange = %v, want the cancellation", err)
	}
	if waited := time.Since(began); waited > 10*time.Second {
		t.Errorf("stopping took %s", waited)
	}
}

// A client this package did not build pins nothing it can read, so nothing is
// waited for with it.
func TestNothingIsWaitedForWithoutPinnedRoots(t *testing.T) {
	if roots := verifiedWith(nil); roots != nil {
		t.Error("no client, and roots to verify with")
	}
	if roots := verifiedWith(&http.Client{}); roots != nil {
		t.Error("a client with no transport of its own, and roots to verify with")
	}

	pool := x509.NewCertPool()
	plain := &http.Client{Transport: &http.Transport{TLSClientConfig: &tls.Config{RootCAs: pool}}}
	if verifiedWith(plain) != pool {
		t.Error("a plain client's roots were not found")
	}

	named := &http.Client{Transport: peerHeader{peer: "fd06:6e7:0:1::2", inner: plain.Transport}}
	if verifiedWith(named) != pool {
		t.Error("the roots behind the peer header were not found")
	}
}
