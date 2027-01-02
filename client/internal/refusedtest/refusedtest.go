// Package refusedtest runs a long-lived mode as a node whose gateway answers that it
// knows no place at the node's address, and says what the mode does of it. Import it only
// from _test.go files.
//
// The node is one of a head of the test's own, and what its config is asked for at is the
// test's too. The config loop, what the mode does with a refusal and what it writes down
// are the mode's, so each long-lived mode runs its real entry point over this.
package refusedtest

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"strconv"
	"sync"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
)

// Head is a head of the test's own that holds one node. It is tsnodetest's, which only
// _test.go files import, and so this package is given it.
type Head interface {
	Up(t *testing.T, ctx context.Context, dir string, logf func(string, ...any)) *tsnode.Node
	Give(t *testing.T, addresses ...netip.Addr)
	TakeAddress(t *testing.T)
	Address(t *testing.T)
	Answer(fn http.HandlerFunc)
	Fails(t *testing.T, n int, fn http.HandlerFunc)
}

// Heads is where Stay has its heads from, and two things one can be made to answer.
type Heads struct {
	// New starts a head, and says where it is.
	New func(*testing.T) (Head, string)
	// NotFound is the answer for a node that the head does not hold, and Outage one that
	// says nothing of the node.
	NotFound, Outage http.HandlerFunc
}

// Refused is a node that is up and has its identity, and the gateway that refuses it.
type Refused struct {
	Node  *tsnode.Node
	Own   []netip.Addr
	Store *state.Store
	// Env is what the mode is run with.
	Env enroll.Env

	head     Head
	identity state.Node
	server   *httptest.Server

	mu       sync.Mutex
	refuses  bool
	revision int64         // what the gateway has for the node
	applied  int64         // what the node last said it had
	refusals int           // polls refused since refuses was set
	changed  chan struct{} // closed when any of these changes
}

// another is the node's address in a second network.
var another = netip.MustParseAddr("fd06:6e7:0:7::a")

// Stay runs a mode through each way a node comes to be refused. run is the mode's entry
// point, which returns what the mode ended with. It is called once for each way, one
// after the other.
func Stay(t *testing.T, heads Heads, run func(context.Context, *testing.T, *Refused) error) {
	for _, c := range []struct {
		name string
		// fromTheStart is a node that is refused as its mode starts, and not first
		// once it has been served.
		fromTheStart bool
		// comes is what the head does as the refusals begin, and goes what it does
		// before the gateway knows the node again.
		comes, goes func(*testing.T, *Refused)
		// revoked is a node that the head says it does not hold, in the end.
		revoked bool
	}{
		{name: "as it starts", fromTheStart: true},
		{name: "removed from one network and still in another",
			comes: func(t *testing.T, r *Refused) { r.head.Give(t, another) },
			goes:  func(t *testing.T, r *Refused) { r.head.Give(t, r.Own[0], another) }},
		{name: "its last place ended",
			comes: func(t *testing.T, r *Refused) { r.head.TakeAddress(t) },
			goes:  func(t *testing.T, r *Refused) { r.head.Address(t) }},
		{name: "revoked", revoked: true},
		{name: "revoked, and the head cannot be reached until later", revoked: true,
			comes: func(t *testing.T, r *Refused) { r.head.Fails(t, 1, heads.Outage) }},
	} {
		t.Run(c.name, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
			defer cancel()
			r := refused(t, ctx, heads)
			if c.fromTheStart {
				// As an earlier program may have left it, that took the refusal for a
				// revocation.
				if err := r.Store.MarkRevoked(time.Now(), "test"); err != nil {
					t.Fatal(err)
				}
				r.set(true)
			}
			done := make(chan error, 1)
			go func() { done <- run(ctx, t, r) }()
			goesOn := func(until string, ok func() bool) {
				t.Helper()
				if err := r.await(ctx, done, ok); err != nil {
					t.Fatalf("%s: %v", until, err)
				}
			}
			if !c.fromTheStart {
				goesOn("until it was served", func() bool { return r.applied == r.revision })
				if c.comes != nil {
					c.comes(t, r)
				}
				r.set(true)
			}
			goesOn("while it was refused", func() bool { return r.refusals >= 2 })
			if last, err := r.Store.LoadStatus(); !c.fromTheStart && err == nil && last.State == state.StateRevoked {
				t.Error("it was written down that the node was revoked, and nobody had said so")
			}

			if c.revoked {
				r.head.Answer(heads.NotFound)
				select {
				case err := <-done:
					if code, _ := exitcodes.Of(err); !errors.Is(err, tsnode.ErrNodeRevoked) || code != exitcodes.EnrollRefused {
						t.Errorf("the mode ended with %v (exit code %d), want that the node was revoked", err, code)
					}
				case <-ctx.Done():
					t.Fatal("the mode did not end once the head held no such node")
				}
				if last, err := r.Store.LoadStatus(); err != nil || last.State != state.StateRevoked {
					t.Errorf("the status = %+v, %v, want that the node was revoked", last, err)
				}
			} else {
				if c.goes != nil {
					c.goes(t, r)
				}
				r.set(false)
				goesOn("until it was served again", func() bool { return r.applied == r.revision })
				if last, err := r.Store.LoadStatus(); err == nil && last.State == state.StateRevoked {
					t.Error("a node that is served is still written down as revoked")
				}
				cancel()
				<-done
			}
			if held, err := r.Store.LoadNode(); err != nil || held.NodeID != r.identity.NodeID || held.NodeCredential != r.identity.NodeCredential {
				t.Errorf("the identity = %v, %v, want it kept", held, err)
			}
		})
	}
}

func refused(t *testing.T, ctx context.Context, heads Heads) *Refused {
	t.Helper()
	head, url := heads.New(t)
	r := &Refused{head: head, Store: &state.Store{Dir: t.TempDir()}, revision: 1, changed: make(chan struct{})}
	r.Node = r.head.Up(t, ctx, t.TempDir(), nil)
	own, err := r.Node.AdoptAddresses(ctx)
	if err != nil {
		t.Fatal(err)
	}
	r.Own = own
	r.head.Give(t, own[0], another)

	at := netip.AddrPortFrom(own[0].Next(), 443)
	certificate, roots := certificateFor(t, at.Addr())
	r.server = httptest.NewUnstartedServer(http.HandlerFunc(r.serve))
	r.server.TLS = &tls.Config{Certificates: []tls.Certificate{certificate}}
	r.server.StartTLS()
	t.Cleanup(r.server.Close)

	r.identity = state.Node{NodeID: "node", NodeCredential: "credential", LastRevision: 1, HeadURL: url,
		Hostname: "box", GatewayAddr: at.Addr().String(), GatewayPort: 443, CAPEM: roots}
	if err := r.Store.SaveNode(r.identity); err != nil {
		t.Fatal(err)
	}
	r.Env = enroll.Env{StateDir: r.Store.Dir, HeadURL: url, Hostname: "box", GatewayAddr: at}
	return r
}

// certificateFor is a certificate for a gateway at address that is its own root.
func certificateFor(t *testing.T, address netip.Addr) (tls.Certificate, string) {
	t.Helper()
	public, private, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	template := &x509.Certificate{SerialNumber: big.NewInt(1), IsCA: true, BasicConstraintsValid: true,
		IPAddresses: []net.IP{address.AsSlice()}, NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour),
		KeyUsage: x509.KeyUsageCertSign | x509.KeyUsageDigitalSignature}
	der, err := x509.CreateCertificate(rand.Reader, template, template, public, private)
	if err != nil {
		t.Fatal(err)
	}
	return tls.Certificate{Certificate: [][]byte{der}, PrivateKey: private},
		string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}))
}

// Dial leads to the gateway, whatever address it is given.
func (r *Refused) Dial(ctx context.Context, network, _ string) (net.Conn, error) {
	return (&net.Dialer{}).DialContext(ctx, network, r.server.Listener.Addr().String())
}

// Reach is the node's way to 6net, for the modes that have that as one step.
func (r *Refused) Reach() (state.Node, string, *enroll.Hop, error) {
	base, hop, err := enroll.NewHop(r.Env.GatewayAddr, r.identity.CAPEM, false, r.Dial, netip.Addr{})
	return r.identity, base, hop, err
}

// set makes the gateway refuse the node, or know it again with a document that it has
// not had.
func (r *Refused) set(refuses bool) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.refuses, r.refusals = refuses, 0; !refuses {
		r.revision++
	}
	r.tell()
}

// tell wakes whoever waits. r.mu is held.
func (r *Refused) tell() {
	close(r.changed)
	r.changed = make(chan struct{})
}

// await waits until ok, which is called with r.mu held, and answers why it was not to be.
func (r *Refused) await(ctx context.Context, done <-chan error, ok func() bool) error {
	for {
		r.mu.Lock()
		now, changed, refusals := ok(), r.changed, r.refusals
		r.mu.Unlock()
		if now {
			return nil
		}
		select {
		case <-changed:
		case err := <-done:
			return fmt.Errorf("the mode ended, with %w", err)
		case <-ctx.Done():
			return fmt.Errorf("the mode did not go on, and was refused %d times", refusals)
		}
	}
}

func (r *Refused) serve(w http.ResponseWriter, q *http.Request) {
	if q.URL.Path != config.Path {
		w.WriteHeader(http.StatusNoContent)
		return
	}
	since, err := strconv.ParseInt(q.URL.Query().Get("since"), 10, 64)
	if err != nil {
		since = state.NoRevision
	}
	for {
		r.mu.Lock()
		changed := r.changed
		switch {
		case r.refuses:
			r.refusals++
			r.tell()
			r.mu.Unlock()
			http.Error(w, `{"error":"unknown_peer"}`, http.StatusForbidden)
			return
		case since != r.revision:
			document := config.Document{RendererVersion: config.RendererVersion, Revision: r.revision, NodeID: r.identity.NodeID,
				Gateway: config.Gateway{Address: r.identity.GatewayAddr, Port: r.identity.GatewayPort, CAPEM: r.identity.CAPEM},
				Grants:  []tsnode.ConfigGrant{{Org: "acme", OrgID: "org-acme", Address: r.Own[0].String(), Label: "box"}}}
			r.mu.Unlock()
			_ = json.NewEncoder(w).Encode(document)
			return
		case r.applied != since:
			r.applied = since
			r.tell()
			changed = r.changed
		}
		r.mu.Unlock()
		select {
		case <-changed:
		case <-q.Context().Done():
			return
		}
	}
}
