// Package rotationtest replaces the root of a gateway's certificate under a
// node that is running, the way 6net does it, and says whether the node kept
// up. Import it only from _test.go files.
//
// 6net's rotation (control/README.md, "Replacing the certificate authority's
// root") has four moments a node can get wrong, and Walk goes through each of
// them against one node that is never restarted:
//
//  1. before anything, the node names the root it enrolled with;
//  2. it is handed both roots, and says so only once it is verifying with
//     both — the gateway here changes to the new root's certificate the
//     instant the node names the new root, which is as soon as 6net could;
//  3. it is handed the new root alone, and stops naming the old one;
//  4. the gateway shows the old root's certificate again, and is refused.
//
// Everything a mode does around its config loop is the mode's own, so each
// long-lived mode runs its real entry point over this and is walked the same
// way. The keys are made for the test and never leave its memory.
package rotationtest

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"fmt"
	"io"
	"log"
	"maps"
	"math/big"
	"net"
	"net/http"
	"net/netip"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/overlayhttp"
	"github.com/sho/6net/client/internal/tsnode"
)

// Root is a certificate authority's root, as 6net holds one.
type Root struct {
	// PEM is the certificate, as a config document carries it.
	PEM string
	// Name is how 6net names the root and how a node names it back: the
	// SHA-256 of the certificate's DER, in lowercase hex. It is worked out
	// here apart from the connector's own code, so the two are checked
	// against each other.
	Name string

	certificate *x509.Certificate
	key         *ecdsa.PrivateKey
}

// NewRoot makes a root.
func NewRoot(t testing.TB, name string) *Root {
	t.Helper()

	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	template := &x509.Certificate{
		SerialNumber:          serial(t),
		Subject:               pkix.Name{CommonName: name},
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

	sum := sha256.Sum256(der)
	return &Root{
		PEM:         string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})),
		Name:        hex.EncodeToString(sum[:]),
		certificate: certificate,
		key:         key,
	}
}

// leaf is a certificate for a gateway at address, signed by this root.
func (r *Root) leaf(t testing.TB, address netip.Addr) *tls.Certificate {
	t.Helper()

	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	template := &x509.Certificate{
		SerialNumber: serial(t),
		Subject:      pkix.Name{CommonName: "gateway"},
		NotBefore:    time.Now().Add(-time.Hour),
		NotAfter:     time.Now().Add(time.Hour),
		KeyUsage:     x509.KeyUsageDigitalSignature,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		IPAddresses:  []net.IP{address.AsSlice()},
	}
	der, err := x509.CreateCertificate(rand.Reader, template, r.certificate, &key.PublicKey, r.key)
	if err != nil {
		t.Fatal(err)
	}
	return &tls.Certificate{Certificate: [][]byte{der}, PrivateKey: key}
}

func serial(t testing.TB) *big.Int {
	t.Helper()
	n, err := rand.Int(rand.Reader, new(big.Int).Lsh(big.NewInt(1), 120))
	if err != nil {
		t.Fatal(err)
	}
	return n
}

// Bundle is the roots as a config document carries them: their PEMs, one
// after another.
func Bundle(roots ...*Root) string {
	var bundle strings.Builder
	for _, root := range roots {
		bundle.WriteString(root.PEM)
	}
	return bundle.String()
}

// Says is what a node that verifies with exactly these roots sends as `trust`.
func Says(roots ...*Root) string {
	names := make([]string, 0, len(roots))
	for _, root := range roots {
		names = append(names, root.Name)
	}
	slices.Sort(names)
	return strings.Join(names, ",")
}

// Poll is one request a node made for its config document.
type Poll struct {
	// Since, Trust and From are what the node sent: the revision it holds,
	// the roots it verifies with, and the revision it says those roots are
	// from (`trust_from`), each "" when it sent none.
	Since, Trust, From string
	// Shown is the name of the root whose certificate the gateway showed on
	// the connection this request came over.
	Shown string
	// Answered is the revision of the document it was sent, or 0 for a 304
	// and for a poll that is still being held.
	Answered int64
}

func (p Poll) String() string {
	return fmt.Sprintf("{since %q, trust %s from %q, shown %s, answered %d}", p.Since, short(p.Trust), p.From, short(p.Shown), p.Answered)
}

// short keeps a failure readable: eight characters of each name.
func short(trust string) string {
	if trust == "" {
		return "none"
	}
	names := strings.Split(trust, ",")
	for i, name := range names {
		if len(name) > 8 {
			names[i] = name[:8]
		}
	}
	return strings.Join(names, "+")
}

// Gateway stands in for a gateway and 6net behind it: one TLS listener, which
// answers a node's config polls and takes whatever else a node sends.
type Gateway struct {
	// Address is where a node believes the gateway is. Nothing listens there:
	// Dial takes a dial for it to the listener, and the certificates name it.
	Address netip.AddrPort
	// Grants are what every document says the node holds. One of them must be
	// in the gateway's organization, or the node refuses the document.
	Grants []tsnode.ConfigGrant

	listener net.Listener
	showing  atomic.Pointer[shown]
	refused  atomic.Int32

	mu       sync.Mutex
	revision int64
	caPEM    string
	carried  map[int64]string // a revision → the roots its document carried
	rendered chan struct{}
	polls    []Poll
	shownTo  map[string]string // a connection's remote address → the root shown on it
	onPoll   func(Poll)
}

type shown struct {
	root        *Root
	certificate *tls.Certificate
}

// hold is how long a poll that has nothing to answer is kept. Every step of a
// walk ends in a render, which answers the poll at once, so this is only the
// bound on a node that has stopped being walked.
const hold = 3 * time.Second

// NewGateway starts a gateway at address that shows a certificate signed by
// root, and has rendered one document carrying that root.
func NewGateway(t testing.TB, address string, grants []tsnode.ConfigGrant, root *Root) *Gateway {
	t.Helper()

	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	g := &Gateway{
		Address:  netip.MustParseAddrPort(address),
		Grants:   grants,
		listener: listener,
		revision: 1,
		caPEM:    root.PEM,
		carried:  map[int64]string{1: root.PEM},
		rendered: make(chan struct{}),
		shownTo:  map[string]string{},
	}
	g.Show(t, root)

	server := &http.Server{
		Handler: http.HandlerFunc(g.serve),
		// What a node that will not trust the certificate looks like from
		// here: the handshake it broke off.
		ErrorLog: log.New(refusals{g}, "", 0),
	}
	// A connection per request, so every request is a handshake with the
	// certificate being shown as it is made.
	server.SetKeepAlivesEnabled(false)

	go func() {
		_ = server.Serve(tls.NewListener(listener, &tls.Config{
			GetCertificate: func(hello *tls.ClientHelloInfo) (*tls.Certificate, error) {
				showing := g.showing.Load()
				g.mu.Lock()
				g.shownTo[hello.Conn.RemoteAddr().String()] = showing.root.Name
				g.mu.Unlock()
				return showing.certificate, nil
			},
		}))
	}()
	t.Cleanup(func() { _ = server.Close() })

	return g
}

type refusals struct{ g *Gateway }

func (r refusals) Write(line []byte) (int, error) {
	// Only the node's own alert: a connection cut by a cancelled context is a
	// handshake error too, and says nothing about the certificate.
	if strings.Contains(string(line), "TLS handshake error") && strings.Contains(string(line), "remote error: tls:") {
		r.g.refused.Add(1)
	}
	return len(line), nil
}

// Dial is the dial a node's hop is given: wherever it means to go, it reaches
// this gateway.
func (g *Gateway) Dial(ctx context.Context, network, _ string) (net.Conn, error) {
	return (&net.Dialer{}).DialContext(ctx, network, g.listener.Addr().String())
}

// Show has the gateway show a certificate signed by root from the next
// connection on, as a gateway does once it has been restarted after 6net moved
// issuance.
func (g *Gateway) Show(t testing.TB, root *Root) {
	t.Helper()
	g.showing.Store(&shown{root: root, certificate: root.leaf(t, g.Address.Addr())})
}

// Render writes a new document for the node carrying these roots, and answers
// the revision it has.
func (g *Gateway) Render(roots ...*Root) int64 { return g.RenderPEM(Bundle(roots...)) }

// RenderPEM is Render with the document's roots given as they stand. It is
// for the documents 6net should never write and a node has to survive: roots
// that cannot be read, and none at all.
func (g *Gateway) RenderPEM(caPEM string) int64 {
	g.mu.Lock()
	defer g.mu.Unlock()

	g.revision++
	g.caPEM = caPEM
	g.carried[g.revision] = caPEM
	close(g.rendered)
	g.rendered = make(chan struct{})
	return g.revision
}

// Refused counts the connections a node broke off over the certificate.
func (g *Gateway) Refused() int { return int(g.refused.Load()) }

// Polls are the config polls so far, oldest first, the last of them perhaps
// still held.
func (g *Gateway) Polls() []Poll {
	g.mu.Lock()
	defer g.mu.Unlock()
	return slices.Clone(g.polls)
}

func (g *Gateway) serve(w http.ResponseWriter, r *http.Request) {
	_, _ = io.Copy(io.Discard, r.Body)

	g.mu.Lock()
	shownRoot := g.shownTo[r.RemoteAddr]
	delete(g.shownTo, r.RemoteAddr)
	g.mu.Unlock()

	if r.URL.Path != config.Path {
		w.WriteHeader(http.StatusNoContent)
		return
	}

	poll := Poll{
		Since: r.URL.Query().Get("since"), Trust: r.URL.Query().Get("trust"),
		From: r.URL.Query().Get("trust_from"), Shown: shownRoot,
	}

	g.mu.Lock()
	// Before the poll is held, because this is the moment 6net learns what
	// the node trusts and may act on it.
	if g.onPoll != nil {
		g.onPoll(poll)
	}
	// Counted as it arrives: a poll that is being held has already said what
	// the node trusts.
	arrived := len(g.polls)
	g.polls = append(g.polls, poll)
	held := poll.Since == strconv.FormatInt(g.revision, 10)
	rendered := g.rendered
	g.mu.Unlock()

	if held {
		select {
		case <-rendered:
		case <-r.Context().Done():
			return
		case <-time.After(hold):
		}
	}

	g.mu.Lock()
	unchanged := poll.Since == strconv.FormatInt(g.revision, 10)
	document := config.Document{
		RendererVersion: config.RendererVersion,
		Revision:        g.revision,
		CapverFloor:     1,
		NodeID:          "node",
		Grants:          g.Grants,
		Gateway:         config.Gateway{Address: g.Address.Addr().String(), Port: int(g.Address.Port()), CAPEM: g.caPEM},
	}
	if !unchanged {
		g.polls[arrived].Answered = g.revision
	}
	g.mu.Unlock()

	if unchanged {
		w.WriteHeader(http.StatusNotModified)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(document)
}

// Walk replaces old with next under whatever node is polling this gateway, and
// fails t at the first moment the node gets wrong.
//
// A node that passes has, without being restarted: named only what it was
// verifying with; verified the new root's certificate from the first
// connection after it named the new root; dropped the old root when the
// document did; and refused the old root's certificate after that.
func (g *Gateway) Walk(t testing.TB, old, next *Root) {
	t.Helper()

	began := time.Now()
	defer func() {
		t.Logf("walked in %s; what the node said:\n%s", time.Since(began).Round(time.Millisecond), g.told())
	}()
	// 1. Before: it holds the document and names the root it enrolled with.
	g.mu.Lock()
	first := strconv.FormatInt(g.revision, 10)
	g.mu.Unlock()
	g.await(t, "to hold the first document and name the root it enrolled with", func(polls []Poll) bool {
		last := polls[len(polls)-1]
		return last.Since == first && last.Trust == Says(old) && last.From == first
	})

	// 2. Staged. 6net may move issuance the moment the last node names the
	// new root, and a gateway restarted then shows the new root's
	// certificate. So that is what happens here, inside the poll that names
	// it: a node that named the root before verifying with it loses the
	// gateway on its very next connection.
	g.mu.Lock()
	g.onPoll = func(poll Poll) {
		if strings.Contains(poll.Trust, next.Name) && g.showing.Load().root != next {
			g.Show(t, next)
		}
	}
	g.mu.Unlock()

	staged := g.Render(old, next)
	g.await(t, "to name both roots once it held the document that carries both", func(polls []Poll) bool {
		last := polls[len(polls)-1]
		return last.Since == strconv.FormatInt(staged, 10) && last.Trust == Says(old, next) &&
			last.From == last.Since
	})
	for _, poll := range g.Polls() {
		if strings.Contains(poll.Trust, next.Name) && poll.Since != strconv.FormatInt(staged, 10) {
			t.Fatalf("the node named the new root in %v, before it held the document that carries it:\n%s", poll, g.told())
		}
		if poll.Answered == staged && poll.Trust != Says(old) {
			t.Fatalf("the node was sent the new root in answer to %v, which already named something else:\n%s", poll, g.told())
		}
	}

	// 3. Issuance has moved. The node goes on, over the new root's
	// certificate, and has not once been refused the gateway.
	moved := g.Render(old, next)
	g.await(t, "to reach the gateway once it showed the new root's certificate", func(polls []Poll) bool {
		last := polls[len(polls)-1]
		return last.Since == strconv.FormatInt(moved, 10) && last.Shown == next.Name
	})
	// That document carries the roots the node already had, and the node's
	// word has to move to it all the same: 6net believes a root is dropped
	// only on a word about a document from after it was taken out.
	g.await(t, "to say its roots are from the newest document, which carries the same ones", func(polls []Poll) bool {
		last := polls[len(polls)-1]
		return last.From == strconv.FormatInt(moved, 10) && last.Trust == Says(old, next)
	})
	if refused := g.Refused(); refused != 0 {
		t.Fatalf("the node named the new root and then refused its certificate %d time(s):\n%s", refused, g.told())
	}

	// 4. Retired: the document carries the new root alone.
	retired := g.Render(next)
	g.await(t, "to name the new root alone once the old one was retired", func(polls []Poll) bool {
		last := polls[len(polls)-1]
		return last.Since == strconv.FormatInt(retired, 10) && last.Trust == Says(next) &&
			last.From == last.Since
	})

	// 5. And the old root is gone from what it verifies with, not only from
	// what it says: a certificate from the retired root is refused.
	g.mu.Lock()
	g.onPoll = nil
	g.mu.Unlock()
	g.Show(t, old)
	after := g.Render(next)

	deadline := time.Now().Add(10 * time.Second)
	for g.Refused() == 0 {
		for _, poll := range g.Polls() {
			if poll.Shown == old.Name && poll.Trust == Says(next) {
				t.Fatalf("the node said it trusted the new root alone and accepted the retired root's certificate in %v:\n%s", poll, g.told())
			}
		}
		if time.Now().After(deadline) {
			t.Fatalf("the node never refused the retired root's certificate:\n%s", g.told())
		}
		time.Sleep(5 * time.Millisecond)
	}

	// The gateway shows the right certificate again and the node comes back
	// by itself, holding the document it was refused the connection for.
	g.Show(t, next)
	g.await(t, "to come back once the gateway showed the new root's certificate again", func(polls []Poll) bool {
		last := polls[len(polls)-1]
		return last.Since == strconv.FormatInt(after, 10) && last.Shown == next.Name && last.Trust == Says(next) &&
			last.From == last.Since
	})

	g.Spoken(t)
}

// Spoken fails t unless everything the node said, it said of a document it
// could have had the roots from.
//
// 6net takes what a node says it trusts as being about the document the node
// names with it, and about no other. So a node must name only a document it
// had been sent before it spoke, and the roots it names must be the ones that
// document carried. A node that names roots and no document is one that has
// not installed any yet: that is its first poll and no later one.
func (g *Gateway) Spoken(t testing.TB) {
	t.Helper()

	g.mu.Lock()
	carried := maps.Clone(g.carried)
	g.mu.Unlock()

	sent := map[string]bool{}
	for _, poll := range g.Polls() {
		switch {
		case poll.Trust == "" && poll.From != "":
			t.Fatalf("the node named a document and no roots in %v:\n%s", poll, g.told())
		case poll.Trust == "":
		case poll.From == "":
			if len(sent) != 0 {
				t.Fatalf("the node named roots and not the document they are from in %v, after it had been sent one:\n%s", poll, g.told())
			}
		default:
			revision, err := strconv.ParseInt(poll.From, 10, 64)
			if err != nil || !sent[poll.From] {
				t.Fatalf("the node said its roots are from a document it had not been sent in %v:\n%s", poll, g.told())
			}
			if _, names := overlayhttp.Roots(carried[revision]); names != poll.Trust {
				t.Fatalf("the node said its roots are from revision %d, which carried %s, in %v:\n%s", revision, short(names), poll, g.told())
			}
		}
		if poll.Answered != 0 {
			sent[strconv.FormatInt(poll.Answered, 10)] = true
		}
	}
}

func (g *Gateway) await(t testing.TB, what string, ok func([]Poll) bool) {
	t.Helper()

	deadline := time.Now().Add(15 * time.Second)
	for {
		if polls := g.Polls(); len(polls) > 0 && ok(polls) {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("the node was expected %s, and did not. Its polls:\n%s", what, g.told())
		}
		time.Sleep(5 * time.Millisecond)
	}
}

// told lists the polls for a failure.
func (g *Gateway) told() string {
	var told strings.Builder
	for i, poll := range g.Polls() {
		fmt.Fprintf(&told, "  %d %v\n", i+1, poll)
	}
	fmt.Fprintf(&told, "  connections refused by the node: %d", g.Refused())
	return told.String()
}
