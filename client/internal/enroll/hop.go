package enroll

import (
	"context"
	"fmt"
	"net"
	"net/http"
	"net/netip"
	"slices"
	"sync/atomic"

	"github.com/sho/6net/client/internal/overlayhttp"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/version"
)

// PeerHeader is the header the gateway sets to say which overlay address a
// connection came from. 6net reads it and nothing else:
// the overlay ingress handler resolves the node from the address, so
// this is the whole of a node's identity before its credential is checked.
const PeerHeader = "X-Overlay-Peer"

// Mothership is where 6net answers and the hop every call to it is made
// over — the whole of the hop, resolved in one place.
//
// Every command reaches 6net this way: `join`, `egress` and `proxy`
// through cmd/connector's identity, and `serve` through internal/serve. A
// second copy of it would be a second answer to what a connector is allowed to
// trust, so there is one.
//
// The CA the identity holds wins. It came from a config document this node
// applied, so a node that has been handed the gateway's CA must not fall back
// to the material its first join was allowed; OVERLAY_GATEWAY_CA is for that
// first exchange, before any document has arrived to hold one (see
// Env.GatewayCA). An identity that has not exchanged yet is state.Node{}, which
// leaves the env's CA as the only one there is.
//
// addresses are the ones the head has just attributed. They are read only on a
// direct hop, where this node has to name itself because there is no gateway to
// name it — see Direct.
//
// A node that has applied no config document is given no hop to a gateway that the
// network does not name (ConfirmGateway), so this may wait for it to. What it
// settles on is env.GatewayAddr from then on, which is what the exchange writes
// down: the gateway that answered it.
func Mothership(ctx context.Context, env *Env, identity state.Node, node *tsnode.Node, addresses []netip.Addr) (string, *Hop, error) {
	confirmed, err := ConfirmGateway(ctx, *env, identity, node)
	if err != nil {
		return "", nil, err
	}
	env.GatewayAddr = confirmed

	dial := Dialer(node, env.GatewayAddr)
	var peer netip.Addr

	// No overlay hop and no gateway: the listener is on this machine, and
	// dialling it through the netstack would ask tsnode for the source address
	// of a destination that is in no organization's /80.
	if Direct(env.GatewayAddr) {
		dial = nil
		if peer, err = SelfPeer(addresses); err != nil {
			return "", nil, err
		}
	}

	return NewHop(env.GatewayAddr, trusted(*env, identity), env.GatewayInsecure, dial, peer)
}

// Hop is the way to 6net for as long as a process runs: the client its calls
// are made with, and the roots that client verifies the gateway with.
//
// The roots change while it runs. 6net replaces the root its gateway's
// certificate is signed by, and before it does it hands every node both roots
// in a config document. Install takes them on, and Trust says which ones this
// hop is verifying with, which is what a node reports and what 6net waits for
// before it moves the gateway to the new root.
//
// One value holds the client and the name of its roots, and one swap replaces
// both, so Trust cannot name roots a request is not being verified with. A
// process that built one client at start and kept it would go on refusing the
// new root however many documents it was handed, and would lose the gateway
// when the old root went.
type Hop struct {
	addr    netip.AddrPort
	dial    func(context.Context, string, string) (net.Conn, error)
	peer    netip.Addr
	current atomic.Pointer[pinned]
}

// from is the revision of the config document caPEM was installed from, or
// overlayhttp.NoDocument for the roots a hop is made with.
type pinned struct {
	client *http.Client
	caPEM  string
	trust  string
	from   int64
}

var _ overlayhttp.Hop = (*Hop)(nil)

// NewHop resolves addr the way Gateway does, and answers the base URL calls
// are made to and the hop to make them over. dial and peer are Client's.
func NewHop(
	addr netip.AddrPort,
	caPEM string,
	insecure bool,
	dial func(context.Context, string, string) (net.Conn, error),
	peer netip.Addr,
) (string, *Hop, error) {
	base, tlsConfig, trust, err := Pinned(addr, caPEM, insecure)
	if err != nil {
		return "", nil, err
	}

	hop := &Hop{addr: addr, dial: dial, peer: peer}
	hop.current.Store(&pinned{
		client: Client(dial, tlsConfig, peer), caPEM: caPEM, trust: trust, from: overlayhttp.NoDocument,
	})
	return base, hop, nil
}

// Do makes one call with the roots this hop holds as it is made.
func (h *Hop) Do(request *http.Request) (*http.Response, error) {
	return h.current.Load().client.Do(request)
}

// Client is the client this hop is making calls with now. It is for the one
// call a process makes before it has a config loop, the exchange; anything
// that outlives a document calls Do, and so follows the roots.
func (h *Hop) Client() *http.Client { return h.current.Load().client }

// Trust names the roots this hop is verifying the gateway with, or "" on a
// plaintext hop, which verifies with none, and the revision of the config
// document they were installed from. That is overlayhttp.NoDocument until the
// first document: the roots a hop is made with are the ones the node was
// started with, whichever document once wrote them down.
func (h *Hop) Trust() (string, int64) {
	held := h.current.Load()
	return held.trust, held.from
}

// Install takes on the roots the config document at revision carries: calls
// made after it returns are verified with them and nothing else, and Trust
// says they are from that document.
//
// A document that carries the roots this hop already has moves the revision
// and nothing else. That matters as much as the roots do: 6net takes a node's
// word for a root it has dropped only when the word is about a document from
// after the root was taken out, so a hop that went on naming the document it
// first got its roots from would never be believed.
//
// A hop that verifies nothing stays one. Plaintext is the dev recipe's choice
// for the life of a process, the way it always was; such a hop reports no
// roots, so 6net never counts it as holding one. A document that carries no
// roots leaves the ones this hop has, and the revision they are from, because
// a hop that verified the gateway a moment ago is not made to stop by a
// document that says nothing.
//
// A document whose roots cannot be read is refused and the hop keeps what it
// has. That is retryable: only startup turns unreadable roots into an exit.
func (h *Hop) Install(caPEM string, revision int64) error {
	held := h.current.Load()
	if held.trust == "" || caPEM == "" {
		return nil
	}
	if caPEM == held.caPEM {
		if held.from != revision {
			h.current.Store(&pinned{client: held.client, caPEM: caPEM, trust: held.trust, from: revision})
		}
		return nil
	}

	_, tlsConfig, trust, err := Pinned(h.addr, caPEM, false)
	if err != nil {
		return fmt.Errorf("gateway: %v", err)
	}

	h.current.Store(&pinned{client: Client(h.dial, tlsConfig, h.peer), caPEM: caPEM, trust: trust, from: revision})
	// A connection the old roots verified is not one to make the next call on:
	// what this hop says it verifies with must be true of every call after.
	held.client.CloseIdleConnections()
	return nil
}

// CloseIdleConnections closes the connections this hop is keeping.
func (h *Hop) CloseIdleConnections() { h.current.Load().client.CloseIdleConnections() }

// Direct reports whether 6net is reached with no gateway in between.
//
// A loopback gateway address is the dev recipe — Gateway resolves it to plain
// http for the same reason — and it means the overlay listener is on this
// machine. Both of the things a gateway does then have nobody left to do them:
// the overlay hop a connection is dialled through, and the X-Overlay-Peer
// header that attributes it. So a direct hop dials the socket itself and names
// its own address.
//
// That is exactly what the development loopback handler exists to
// believe, and it believes it only from a loopback client on a deployment that
// has set OVERLAY_GATEWAY_INSECURE. A node cannot talk its way past a real
// gateway with this: it deletes every client-supplied X-Overlay-Peer before
// setting the one its own WhoIs attributed.
func Direct(addr netip.AddrPort) bool { return version.Connector == "dev" && addr.Addr().IsLoopback() }

// SelfPeer is the address a node names as its own on a direct hop.
//
// tsnode.SourceFor cannot answer this. It picks the source by the
// DESTINATION's /80, and a loopback listener has no /80 to pick by — the dev
// recipe's one listener stands for every organization at once.
//
// So the lowest address is taken. Every address this node holds resolves to
// this same node, which is all the exchange, the config pull and the heartbeat
// ask of one; and the lowest is stable, so a node names the same address on
// every restart rather than whichever the netmap happened to list first.
func SelfPeer(addresses []netip.Addr) (netip.Addr, error) {
	if len(addresses) == 0 {
		return netip.Addr{}, fmt.Errorf(
			"enroll: this node holds no overlay address, so it has nothing to name itself as",
		)
	}

	return slices.MinFunc(addresses, netip.Addr.Compare), nil
}

// peerHeader names this node on a hop with no gateway on it.
//
// It is a transport rather than a line in each of the three request builders
// because all three calls need it and only the client knows whether there is a
// gateway between this node and the listener. Everything else about a request
// stays where it is written.
type peerHeader struct {
	peer  string
	inner http.RoundTripper
}

// RoundTrip sets the header on a copy: a RoundTripper may not modify the
// request it is handed, and the caller may still be holding it.
func (p peerHeader) RoundTrip(request *http.Request) (*http.Response, error) {
	cloned := request.Clone(request.Context())
	cloned.Header.Set(PeerHeader, p.peer)

	return p.inner.RoundTrip(cloned)
}
