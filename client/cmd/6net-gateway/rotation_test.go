package main

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha1"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"errors"
	"io"
	"log"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"net/url"
	"os"
	"sync"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/gateway"
)

// The control service can replace the root its certificate authority signs
// with (control/README.md, "Replacing the certificate authority's root"). What
// is proved here is what certificates and trust pools do through that, with
// the gateway and the connector's pool as they are:
//
//   - the connector's trust pool (enroll.Gateway) takes a `ca_pem` holding two
//     certificates and trusts both, and nothing else;
//   - the gateway accepts a leaf that arrives with such a `ca_pem`
//     (gateway.Certs, which checks the leaf against it);
//   - a gateway that has not restarted goes on serving the leaf it has, and
//     one that restarts or renews is given a leaf under the root that issues
//     by then, and swaps it in on the same listener.
//
// **A node here builds its pool afresh from the roots it holds at each step.**
// Whether a connector that is already running takes a new root into the pool
// it is using is not shown here, and the control service does not assume it:
// it counts a node as holding a root only when the node's connector says so.
//
// The control service is stood in for twice. `minted` signs with a
// certificate authority made here, shaped as the control service's is, and
// always runs. `recorded` replays what the control service itself answered at
// each step — its own roots, its own leaves, the `ca_pem` its own renderer
// put in a node's document — from a file its tests write:
//
//	cd control && SIXNET_CA_ROTATION_FIXTURE=/tmp/rotation.json mix test test/sixnet/overlay/ca_rotation_test.exs
//	cd client && SIXNET_CA_ROTATION_FIXTURE=/tmp/rotation.json go test ./cmd/6net-gateway -run TestARootIsReplaced
//
// It is not kept in the repository: a leaf lives ninety days and the checks
// here read the clock, so a kept one would start failing by itself. CI makes
// it and replays it on every change to either side
// (.github/workflows/ca-rotation.yml).

const rotationFixture = "SIXNET_CA_ROTATION_FIXTURE"

// control is the control service as a gateway and a node see it, through one
// rotation: one root, a second staged beside it, issuance moved to the
// second, the first retired.
type control interface {
	// address is the gateway's overlay address: the one its leaf names and a
	// node dials.
	address() netip.Addr
	// certificate is what POST /internal/gateway/cert answers now.
	certificate() []byte
	// trust is `gateway.ca_pem` in the document a node that polls now is given.
	trust() string
	// next moves on one step: stage, activate, retire.
	next()
	// foreign is what another installation's control service answers: a leaf
	// under a root this one has never had.
	foreign() []byte
}

func TestARootIsReplaced(t *testing.T) {
	t.Run("minted", func(t *testing.T) { replaceTheRoot(t, newMinted(t)) })

	t.Run("recorded", func(t *testing.T) {
		path := os.Getenv(rotationFixture)
		if path == "" {
			t.Skipf("%s is not set; see the comment at the top of this file", rotationFixture)
		}
		replaceTheRoot(t, newRecorded(t, path))
	})
}

func replaceTheRoot(t *testing.T, c control) {
	issuer := issuing(t, c)

	// ── One root ──
	first := issuer()
	onlyFirst := c.trust()
	if n := certificates(t, onlyFirst); n != 1 {
		t.Fatalf("with one root a node is given %d certificates, want 1", n)
	}

	// The gateway that is running throughout, and its one listener.
	running := boot(t, c)
	door := serve(t, running)
	reaches(t, c, onlyFirst, door, first)

	// ── Staged: nodes are told to trust a second root; nothing is signed with it ──
	c.next()
	both := c.trust()
	if n := certificates(t, both); n != 2 {
		t.Fatalf("with a root staged a node is given %d certificates, want 2", n)
	}
	if got := issuer(); got != first {
		t.Fatalf("staging moved issuance: %q issues, want %q", got, first)
	}

	// The gateway has not restarted. A node that has polled and one that has
	// not both reach it.
	reaches(t, c, both, door, first)
	reaches(t, c, onlyFirst, door, first)

	// A gateway that restarts now is handed a leaf with a two-certificate
	// `ca_pem`, accepts it, and serves a leaf every node accepts.
	duringStage := serve(t, boot(t, c))
	reaches(t, c, both, duringStage, first)
	reaches(t, c, onlyFirst, duringStage, first)

	// ── Activated: issuance has moved to the second root ──
	c.next()
	second := issuer()
	if second == first {
		t.Fatalf("activating left %q issuing", first)
	}
	if got := c.trust(); got != both {
		t.Fatal("moving issuance changed what a node is told to trust")
	}

	// The gateway that has not restarted still serves the leaf it had, and
	// every node that holds both roots still reaches it.
	reaches(t, c, both, door, first)

	// It reaches two thirds of that leaf's life before anybody restarts it,
	// and renews. The leaf it is given is the second root's, and it is served
	// from the same listener: no restart, and no node that holds both roots
	// loses the gateway.
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	t.Cleanup(func() { cancel(); <-done })

	running.Now = func() time.Time { return time.Now().Add(61 * 24 * time.Hour) }
	running.CheckEvery = 5 * time.Millisecond
	running.RenewFloor = time.Hour
	running.RenewRetry = time.Hour
	go func() {
		defer close(done)
		_ = running.Run(ctx, func(context.Context) ([]netip.Addr, error) {
			return []netip.Addr{c.address()}, nil
		})
	}()

	deadline := time.Now().Add(10 * time.Second)
	for running.Current().Certificate.Leaf.Issuer.CommonName != second {
		if time.Now().After(deadline) {
			t.Fatalf("the running gateway never renewed onto %q", second)
		}
		time.Sleep(5 * time.Millisecond)
	}
	reaches(t, c, both, door, second)

	// A node that was away since before the second root was staged holds
	// only the first. This is the node the control service refuses to move
	// issuance past unless told to: it can no longer verify the gateway.
	refuses(t, c, onlyFirst, door)

	// A gateway restarted after the move is handed a leaf under the second
	// root with both in its `ca_pem`, and accepts it.
	restarted := serve(t, boot(t, c))
	reaches(t, c, both, restarted, second)

	// ── Retired: nodes are told to trust the second root alone ──
	c.next()
	onlySecond := c.trust()
	if n := certificates(t, onlySecond); n != 1 {
		t.Fatalf("with the first root retired a node is given %d certificates, want 1", n)
	}

	reaches(t, c, onlySecond, door, second)
	reaches(t, c, onlySecond, restarted, second)
	// A node that has not polled since still holds both, and is still served.
	reaches(t, c, both, door, second)
	// A leaf the retired root signed is no longer accepted.
	refuses(t, c, onlySecond, duringStage)

	// A gateway that boots now is given the second root alone.
	reaches(t, c, onlySecond, serve(t, boot(t, c)), second)

	// ── A root this installation never had ──
	elsewhere := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write(c.foreign())
	}))
	t.Cleanup(elsewhere.Close)

	stranger := serve(t, fetch(t, elsewhere.URL, c.address()))
	refuses(t, c, both, stranger)
	refuses(t, c, onlySecond, stranger)
	refuses(t, c, onlyFirst, stranger)
}

// issuing answers a func that says which root signs now, by the name on the
// leaf the control service hands out.
func issuing(t *testing.T, c control) func() string {
	t.Helper()

	return func() string {
		t.Helper()

		var answer struct {
			CertificatePEM string `json:"certificate_pem"`
		}
		if err := json.Unmarshal(c.certificate(), &answer); err != nil {
			t.Fatalf("reading the certificate answer: %v", err)
		}
		block, _ := pem.Decode([]byte(answer.CertificatePEM))
		if block == nil {
			t.Fatal("the certificate answer holds no certificate")
		}
		leaf, err := x509.ParseCertificate(block.Bytes)
		if err != nil {
			t.Fatalf("parsing the issued leaf: %v", err)
		}

		return leaf.Issuer.CommonName
	}
}

func certificates(t *testing.T, bundle string) int {
	t.Helper()

	n := 0
	for rest := []byte(bundle); ; {
		var block *pem.Block
		block, rest = pem.Decode(rest)
		if block == nil {
			return n
		}
		if block.Type != "CERTIFICATE" {
			t.Fatalf("a node's ca_pem holds a %q block", block.Type)
		}
		n++
	}
}

// boot is a gateway starting: it asks the control service for a leaf, as
// `6net-gateway` does before it listens, and a refusal is fatal.
func boot(t *testing.T, c control) *gateway.Certs {
	t.Helper()

	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost || r.URL.Path != gateway.CertPath {
			http.NotFound(w, r)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write(c.certificate())
	}))
	t.Cleanup(upstream.Close)

	return fetch(t, upstream.URL, c.address())
}

func fetch(t *testing.T, upstream string, address netip.Addr) *gateway.Certs {
	t.Helper()

	parsed, err := url.Parse(upstream)
	if err != nil {
		t.Fatal(err)
	}

	certs := gateway.NewCerts(parsed, []byte("an ingress secret for a test"), nil, t.Logf)
	if _, err := certs.Fetch(context.Background(), []netip.Addr{address}); err != nil {
		t.Fatalf("the gateway refused the leaf it was handed: %v", err)
	}

	return certs
}

// serve is the gateway's overlay listener, with the TLS settings `6net-gateway`
// gives it. It answers on loopback; a node is pointed at it by its dialler,
// which is where the overlay is in production.
func serve(t *testing.T, certs *gateway.Certs) string {
	t.Helper()

	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}

	server := &http.Server{
		Handler: http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			_, _ = io.WriteString(w, "the control service, through the gateway")
		}),
		// A refused certificate leaves a handshake failure in the server's
		// log, and several of these cases are for exactly that.
		ErrorLog: log.New(io.Discard, "", 0),
	}
	go func() { _ = server.Serve(tls.NewListener(listener, gatewayTLS(certs.GetCertificate))) }()
	t.Cleanup(func() { _ = server.Close() })

	return listener.Addr().String()
}

// call is one request from a node holding `trust` to the gateway behind
// `door`, made with the connector's own trust pool and client. It answers the
// name of the root that signed the leaf the gateway presented.
func call(t *testing.T, c control, trust, door string) (string, error) {
	t.Helper()

	base, tlsConfig, err := enroll.Gateway(netip.AddrPortFrom(c.address(), gateway.Port), trust, false)
	if err != nil {
		t.Fatalf("the connector would not build a trust pool from its ca_pem: %v", err)
	}

	dial := func(ctx context.Context, _, _ string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, "tcp", door)
	}
	client := enroll.Client(dial, tlsConfig, netip.Addr{})
	defer client.CloseIdleConnections()

	response, err := client.Get(base + "/overlay/self/config")
	if err != nil {
		return "", err
	}
	defer response.Body.Close()
	if _, err := io.Copy(io.Discard, response.Body); err != nil {
		return "", err
	}

	return response.TLS.PeerCertificates[0].Issuer.CommonName, nil
}

func reaches(t *testing.T, c control, trust, door, signedBy string) {
	t.Helper()

	got, err := call(t, c, trust, door)
	if err != nil {
		t.Fatalf("a node holding %d root(s) could not reach the gateway: %v", certificates(t, trust), err)
	}
	if got != signedBy {
		t.Fatalf("the gateway presented a leaf signed by %q, want %q", got, signedBy)
	}
}

func refuses(t *testing.T, c control, trust, door string) {
	t.Helper()

	_, err := call(t, c, trust, door)

	var unknown x509.UnknownAuthorityError
	if !errors.As(err, &unknown) {
		t.Fatalf("a node holding %d root(s) = %v, want it to refuse the gateway's certificate as signed by an authority it does not know",
			certificates(t, trust), err)
	}
}

// ── The control service, replayed ───────────────────────────────────────────

// recorded is what the control service's own tests wrote: at each step, the
// body its certificate endpoint answered and the `ca_pem` in the document its
// renderer gave a node.
type recorded struct {
	Address string `json:"address"`
	Steps   []struct {
		Step        string `json:"step"`
		Trust       string `json:"trust"`
		Certificate string `json:"certificate"`
	} `json:"steps"`
	Foreign string `json:"foreign"`

	at int
}

func newRecorded(t *testing.T, path string) *recorded {
	t.Helper()

	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("reading %s: %v", rotationFixture, err)
	}

	var r recorded
	if err := json.Unmarshal(raw, &r); err != nil {
		t.Fatalf("reading %s: %v", rotationFixture, err)
	}

	want := []string{"one root", "staged", "activated", "retired"}
	if len(r.Steps) != len(want) {
		t.Fatalf("%s holds %d steps, want %d", rotationFixture, len(r.Steps), len(want))
	}
	for i, step := range r.Steps {
		if step.Step != want[i] {
			t.Fatalf("%s step %d is %q, want %q", rotationFixture, i, step.Step, want[i])
		}
	}

	return &r
}

func (r *recorded) address() netip.Addr { return netip.MustParseAddr(r.Address) }
func (r *recorded) certificate() []byte { return []byte(r.Steps[r.at].Certificate) }
func (r *recorded) trust() string       { return r.Steps[r.at].Trust }
func (r *recorded) next()               { r.at++ }
func (r *recorded) foreign() []byte     { return []byte(r.Foreign) }

// ── The control service, made here ──────────────────────────────────────────

type authority struct {
	certificate *x509.Certificate
	key         *ecdsa.PrivateKey
	pem         string
}

// minted is a certificate authority shaped as the control service's: P-256
// roots that may sign leaves and nothing else, each with a name of its own,
// and ninety-day server leaves naming the gateway's overlay address.
type minted struct {
	t *testing.T

	mu      sync.Mutex
	live    []authority
	issuing int
	other   authority
}

func newMinted(t *testing.T) *minted {
	t.Helper()

	// The root of an installation from before roots could be replaced has
	// the bare name.
	return &minted{t: t, live: []authority{mintRoot(t, true)}, other: mintRoot(t, false)}
}

func (m *minted) address() netip.Addr { return netip.MustParseAddr("fd06:6e7::1") }

func (m *minted) trust() string {
	m.mu.Lock()
	defer m.mu.Unlock()

	bundle := ""
	for _, root := range m.live {
		bundle += root.pem
	}
	return bundle
}

func (m *minted) certificate() []byte {
	m.mu.Lock()
	root := m.live[m.issuing]
	m.mu.Unlock()

	return answer(m.t, root, m.address(), m.trust())
}

func (m *minted) foreign() []byte { return answer(m.t, m.other, m.address(), m.other.pem) }

func (m *minted) next() {
	m.mu.Lock()
	defer m.mu.Unlock()

	switch {
	case len(m.live) == 1:
		m.live = append(m.live, mintRoot(m.t, false))
	case m.issuing == 0:
		m.issuing = 1
	default:
		m.live, m.issuing = m.live[1:], 0
	}
}

func mintRoot(t *testing.T, bare bool) authority {
	t.Helper()

	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	public, err := key.PublicKey.ECDH()
	if err != nil {
		t.Fatal(err)
	}
	identifier := sha1.Sum(public.Bytes())

	name := "Sixnet Overlay Root CA"
	if !bare {
		name += " " + hex.EncodeToString(identifier[:])[:8]
	}

	now := time.Now()
	template := &x509.Certificate{
		SerialNumber:          serial(t),
		Subject:               pkix.Name{CommonName: name},
		NotBefore:             now.Add(-5 * time.Minute),
		NotAfter:              now.Add(3650 * 24 * time.Hour),
		IsCA:                  true,
		BasicConstraintsValid: true,
		MaxPathLenZero:        true,
		KeyUsage:              x509.KeyUsageCertSign | x509.KeyUsageCRLSign,
		SubjectKeyId:          identifier[:],
	}

	der, err := x509.CreateCertificate(rand.Reader, template, template, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	certificate, err := x509.ParseCertificate(der)
	if err != nil {
		t.Fatal(err)
	}

	// A blank line after each certificate, as the control service writes them.
	encoded := string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})) + "\n"

	return authority{certificate: certificate, key: key, pem: encoded}
}

func answer(t *testing.T, root authority, address netip.Addr, trust string) []byte {
	t.Helper()

	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}

	now := time.Now().UTC().Truncate(time.Second)
	notBefore, notAfter := now.Add(-5*time.Minute), now.Add(90*24*time.Hour)

	template := &x509.Certificate{
		SerialNumber:          serial(t),
		Subject:               pkix.Name{CommonName: "sixnet.internal"},
		NotBefore:             notBefore,
		NotAfter:              notAfter,
		BasicConstraintsValid: true,
		KeyUsage:              x509.KeyUsageDigitalSignature,
		ExtKeyUsage:           []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		DNSNames:              []string{"sixnet.internal"},
		IPAddresses:           []net.IP{net.IP(address.AsSlice())},
	}

	der, err := x509.CreateCertificate(rand.Reader, template, root.certificate, &key.PublicKey, root.key)
	if err != nil {
		t.Fatal(err)
	}
	keyDER, err := x509.MarshalECPrivateKey(key)
	if err != nil {
		t.Fatal(err)
	}

	body, err := json.Marshal(map[string]any{
		"certificate_pem": string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})),
		"private_key_pem": string(pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: keyDER})),
		"ca_pem":          trust,
		"not_before":      notBefore,
		"not_after":       notAfter,
	})
	if err != nil {
		t.Fatal(err)
	}

	return body
}

func serial(t *testing.T) *big.Int {
	t.Helper()

	n, err := rand.Int(rand.Reader, new(big.Int).Lsh(big.NewInt(1), 126))
	if err != nil {
		t.Fatal(err)
	}
	return n.Add(n, big.NewInt(1))
}
