package serve

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/http/httptrace"
	"net/netip"
	"net/url"
	"slices"
	"sync"
	"sync/atomic"
	"time"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/overlayhttp"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
)

// Lifecycle receives serialized updates after adoption and on unchanged polls.
// Errors are logged and retried on the next poll. Close runs after cancellation
// and must drain any workers before the overlay session shuts down.
type Lifecycle interface {
	Update(context.Context, Binding) error
	Close()
}

// Binding is a snapshot for a trusted extension. HTTP is pinned to this
// generation. Replace the whole snapshot on Update, including the credential.
type Binding struct {
	BaseURL, Credential, Origin, Interface string
	HTTP                                   *http.Client
	Gateway                                config.Gateway
	Organization, OrganizationID           string
	NodeID                                 string
	Revision                               int64
	StateDir                               string
}

// String renders Binding without its node credential so %v/%+v/%s on both value
// and pointer receivers cannot leak secrets into logs.
func (b Binding) String() string {
	return fmt.Sprintf(
		"binding node %s org %s (%s) base %s (credential %s, origin %s, interface %s, rev %d, state %s)",
		b.NodeID, b.Organization, b.OrganizationID, b.BaseURL,
		redacted(b.Credential), b.Origin, b.Interface, b.Revision, b.StateDir,
	)
}

// GoString redacts Credential for %#v formatting.
func (b Binding) GoString() string {
	return fmt.Sprintf(
		"serve.Binding{BaseURL:%q, Credential:%q, Origin:%q, Interface:%q, Organization:%q, OrganizationID:%q, NodeID:%q, Revision:%d, StateDir:%q}",
		b.BaseURL, redacted(b.Credential), b.Origin, b.Interface,
		b.Organization, b.OrganizationID, b.NodeID, b.Revision, b.StateDir,
	)
}

func redacted(secret string) string {
	if secret == "" {
		return "none"
	}
	return "REDACTED"
}

type dialFunc func(context.Context, string, string) (net.Conn, error)

// trust names the roots client verifies the gateway with (enroll.Pinned). It
// is made with the client and travels with it, so whatever is published as
// the gateway in use is published with the name of its own roots. from is the
// revision of the config document those roots are from, or
// overlayhttp.NoDocument for the ones the daemon was started with.
type endpoint struct {
	gateway config.Gateway
	base    *url.URL
	client  *http.Client
	trust   string
	from    int64
}

// An endpoint is a hop for the one pull a failover probe makes over it. The
// probe names the endpoint's own roots, the ones that pull is verified with: a
// probe that named none would have 6net forget what this node last said. It
// installs nothing, because a probe adopts nothing.
func (e *endpoint) Do(r *http.Request) (*http.Response, error) { return e.client.Do(r) }
func (e *endpoint) Trust() (string, int64)                     { return e.trust, e.from }
func (e *endpoint) Install(string, int64) error                { return nil }

// One config writer publishes a matched target and trust root. Every request,
// including those made by an already running relay, takes exactly one snapshot.
type liveGateway struct {
	current atomic.Pointer[endpoint]
	// dialTo is the dial for a client made for the gateway at that address.
	// A new gateway address is a new client with a dial of its own, so what
	// is exempt from the node's rules moves with the gateway and is never
	// more than the one address (gatewayDial).
	dialTo func(gateway netip.AddrPort) dialFunc

	// dropped is told that connections to the gateway made before a moment
	// are gone: the config loop's Abandon, which ends a poll waiting on one
	// of them. See learn. Nil is nobody to tell.
	dropped func(before time.Time)

	// doubt is told of a certificate that the roots do not vouch for, and of
	// one they do, until this node has applied a document. Nil is a node that
	// had applied one before.
	doubt *doubt

	// since and looked are the addresses that the network named as 6net's gateway
	// when another was last looked for, while this node's own has failed it since
	// then. They are mu's.
	since  time.Time
	looked map[netip.Addr]bool

	mu sync.Mutex
	// away is when the gateway was first seen to be gone: a connection could
	// not be made to it, or one kept to it was no longer there to use. It
	// stands until a request is answered, and zero is nothing of the kind
	// outstanding.
	away time.Time
	// kept is when each connection waiting for the next request was put
	// back, oldest first. The next request is handed the newest.
	kept []time.Time
}

// keptFor is how long a connection put back is counted on to be there. This
// side closes one that has sat idle for ninety seconds, and that is not the
// gateway's doing, so nothing is read into a connection older than this being
// gone.
const keptFor = 60 * time.Second

// What a request went out on: nothing, a connection made for it, or one kept
// from an earlier request.
const (
	noConn int32 = iota
	newConn
	keptConn
)

var (
	_ overlayhttp.Hop = (*liveGateway)(nil)
	_ overlayhttp.Hop = (*endpoint)(nil)
)

func (g *liveGateway) prepare(target config.Gateway) (*endpoint, error) {
	if prev := g.current.Load(); prev != nil && prev.gateway == target {
		return prev, nil
	}
	if err := state.ValidateGateway(target.Address, target.Port); err != nil {
		return nil, err
	}
	addr := netip.AddrPortFrom(netip.MustParseAddr(target.Address), uint16(target.Port))
	base, tlsConfig, trust, err := enroll.Pinned(addr, target.CAPEM, false)
	if err != nil {
		// A bad document is retryable. Only startup assigns a usage exit code.
		return nil, fmt.Errorf("gateway: %v", err)
	}
	u, err := url.Parse(base)
	if err != nil {
		return nil, err
	}
	// The same roots at another address are from the document they were from:
	// a failover moves where the gateway is reached and not what verifies it.
	from := overlayhttp.NoDocument
	if prev := g.current.Load(); prev != nil && prev.gateway.CAPEM == target.CAPEM {
		from = prev.from
	}
	return &endpoint{target, u, enroll.Client(g.dialTo(addr), tlsConfig, netip.Addr{}), trust, from}, nil
}

func (g *liveGateway) publish(next *endpoint) {
	if old := g.current.Swap(next); old != nil && old != next {
		old.client.CloseIdleConnections()

		// What was known was about the gateway this node has moved off.
		g.mu.Lock()
		g.away, g.kept = time.Time{}, nil
		g.mu.Unlock()
	}
}

// Rewrite before http.Client.Do so even its url.Error names the actual target.
//
// Every request to 6net goes through here, the poll and the reports alike, on
// one pool of connections. So this is where one request's failure is what the
// others learn from: see learn.
func (g *liveGateway) Do(r *http.Request) (*http.Response, error) {
	ep := g.current.Load()
	sent := time.Now()

	// The last connection the request was given. The transport tries a
	// request it can safely repeat a second time itself when a kept
	// connection turns out to be dead, and that second try is the one that
	// counts.
	var conn atomic.Int32
	ctx := httptrace.WithClientTrace(r.Context(), &httptrace.ClientTrace{
		GotConn: func(info httptrace.GotConnInfo) {
			conn.Store(g.took(ep, info.Reused, time.Now()))
		},
		PutIdleConn: func(err error) {
			if err == nil {
				g.putBack(ep, time.Now())
			}
		},
	})

	req := r.Clone(ctx)
	req.URL.Scheme, req.URL.Host, req.Host = ep.base.Scheme, ep.base.Host, ep.base.Host
	response, err := ep.client.Do(req)
	g.doubt.heard(err)

	// The poll's own outcome ends no poll. There is one, and it has just been
	// answered or has failed; what it learnt still stands for the next.
	before := g.learn(ep, r.Context().Err(), conn.Load(), err, sent)
	if !before.IsZero() && g.dropped != nil && r.URL.Path != config.Path {
		g.dropped(before)
	}
	return response, err
}

// putBack is a connection kept for the next request.
func (g *liveGateway) putBack(ep *endpoint, now time.Time) {
	if g.current.Load().client != ep.client {
		return
	}

	g.mu.Lock()
	defer g.mu.Unlock()
	g.kept = append(g.kept, now)
}

// took is a request being given a connection, and answers which kind.
//
// A new one, made while one put back not long ago should still have been
// there, is how a node sees a gateway that was stopped: such a gateway closes
// the connections it has idle, the node drops them without a word, and no
// request fails. The poll's own connection is not idle and is told nothing.
func (g *liveGateway) took(ep *endpoint, reused bool, now time.Time) int32 {
	if g.current.Load().client != ep.client {
		return noConn
	}

	g.mu.Lock()
	defer g.mu.Unlock()

	if reused {
		if len(g.kept) > 0 {
			g.kept = g.kept[:len(g.kept)-1]
		}
		return keptConn
	}

	// The newest is the one this request would have been handed.
	if n := len(g.kept); n > 0 && now.Sub(g.kept[n-1]) < keptFor && g.away.IsZero() {
		g.away = now
	}
	g.kept = nil
	return newConn
}

// learn takes what one request's outcome says about the gateway's other
// connections.
//
// A poll for the config document waits, already written, on a connection
// through the overlay, and a gateway that restarts forgets that connection
// without the node ever being told (config.pollWindow). The node's reports
// are what find out, because they send. Two things say the gateway dropped
// what it held:
//
//   - A request was cut on a connection kept from before: it failed there
//     with time still left to it. A reset is the usual one, the new gateway
//     refusing a connection it has never heard of, and it says the gateway
//     is there to ask.
//   - A request was answered on a new connection after the gateway was seen
//     to be away: a connection could not be made to it, or one kept to it
//     was gone (took). The connections from before it went are gone; one
//     made since is not.
//
// Either way learn answers a moment, for the poll to be told (dropped), and
// otherwise the zero time. The moment is when the request that found out was
// sent, and not when it failed: a poll sent before then may be waiting on a
// connection the gateway forgot, and one sent since went out after the gateway
// had gone, so it is refused in its turn or was made on a new connection. A
// request that ran out of its own time says less: the gateway
// may be gone, or the mothership behind it slow, and a slow mothership is not
// helped by another poll. So it ends no poll, now or when it is next answered.
//
// **Any failure closes the idle connections**, though, timeouts included. A
// connection that sat beside one that failed is not one to hand the next
// request: a poll that was refused, waited, and came back to such a
// connection has waited out its whole bound on it. A new connection costs a
// handshake with the gateway and nothing at the mothership.
//
// A request its caller cancelled says nothing, and neither does one made
// through a gateway this node has since moved off.
func (g *liveGateway) learn(ep *endpoint, gave error, conn int32, err error, sent time.Time) time.Time {
	if errors.Is(gave, context.Canceled) || g.current.Load().client != ep.client {
		return time.Time{}
	}

	var before time.Time

	g.mu.Lock()
	switch {
	case err == nil && conn == newConn:
		before, g.away = g.away, time.Time{}
	case err == nil:
		// Answered on a connection from before: the gateway is the one it
		// was.
		g.away = time.Time{}
	case conn == noConn:
		if g.away.IsZero() {
			g.away = sent
		}
	case conn == keptConn && gave == nil:
		before = sent
	}
	if err != nil {
		g.kept = nil
	}
	g.mu.Unlock()

	if err != nil {
		ep.client.CloseIdleConnections()
	}
	return before
}

// Trust names the roots of the endpoint in use: what the next request is
// verified with, and so what this node says it trusts, and the document they
// are from.
func (g *liveGateway) Trust() (string, int64) {
	ep := g.current.Load()
	return ep.trust, ep.from
}

// Install has the roots already. The daemon's apply publishes a document's
// gateway whole, its address and its roots in one endpoint, after writing it
// down and before the config loop gets here. What is left to say is which
// document they are from, and it is said of the endpoint in use only if its
// roots are that document's.
//
// The endpoint is replaced by a copy and not published: the client is the
// same one, and there is nothing of the old endpoint's to close.
func (g *liveGateway) Install(caPEM string, revision int64) error {
	ep := g.current.Load()
	if caPEM == "" || ep.gateway.CAPEM != caPEM || ep.from == revision {
		return nil
	}
	next := *ep
	next.from = revision
	g.current.Store(&next)
	return nil
}

func (g *liveGateway) update(ctx context.Context, hook Lifecycle, a Attendance, doc *config.Document) error {
	ep := g.current.Load()
	n, err := a.Store.LoadNode()
	if err != nil {
		return err
	}
	grants, err := tsnode.ParseGrants(doc.Grants)
	if err != nil {
		return err
	}
	grant, err := tsnode.SourceFor(grants, netip.MustParseAddr(ep.gateway.Address))
	if err != nil {
		return err
	}
	return hook.Update(ctx, Binding{
		BaseURL: ep.base.String(), HTTP: ep.client, Gateway: ep.gateway,
		Credential: n.NodeCredential, Origin: n.Origin, Interface: a.Session.Node.Interface(),
		Organization: grant.Org, OrganizationID: grant.OrgID,
		NodeID: n.NodeID, Revision: doc.Revision, StateDir: a.Store.Dir,
	})
}

// firstLook is how long after this node's gateway failed it the network's map is read
// for another, doubled each time up to mostLook. A look sends nothing.
const (
	firstLook = time.Second
	mostLook  = 5 * time.Second
)

// notLooked is which of the addresses named were not named when another gateway was
// last looked for, in the time that this node's own has failed it since.
func (g *liveGateway) notLooked(since time.Time, named []netip.Addr) []netip.Addr {
	g.mu.Lock()
	defer g.mu.Unlock()
	if g.looked == nil || !since.Equal(g.since) {
		g.since, g.looked = since, map[netip.Addr]bool{}
	}
	current := g.current.Load().gateway.Address
	var first []netip.Addr
	for _, addr := range named {
		if !g.looked[addr] && addr.String() != current {
			first = append(first, addr)
		}
	}
	return first
}

// look reads the network's map now and again while this node's gateway fails it, and
// has the config loop ask the others at once when the map first names one that was
// not there to ask. A map that names the same ones changes nothing: they are asked
// again as often as the node's own is.
func (g *liveGateway) look(ctx context.Context, configs *config.Client, named func(context.Context) ([]netip.Addr, error), after func(time.Duration) <-chan time.Time, logf func(string, ...any)) {
	wait := firstLook
	for {
		select {
		case <-ctx.Done():
			return
		case <-after(wait):
		}
		since := configs.Failing()
		if since.IsZero() {
			wait = firstLook
			continue
		}
		wait = min(2*wait, mostLook)
		addresses, err := named(ctx)
		if err != nil {
			continue
		}
		if first := g.notLooked(since, addresses); len(first) > 0 && configs.AskOthers() {
			logf("the network names 6net's gateway at %s now: asking there", first[0])
		}
	}
}

// failover uses the installation's existing port and trust root. A probe has
// no cursor and cannot redirect reporters until the document is adopted.
//
// It goes only to what the network map names as the platform's gateway
// (tsnode.Node.NamedGateways), whether this node has applied a document or not:
// a probe presents the credential, and what answers it may become the gateway this
// node goes by. Where the map names none, the node stays with the gateway it has, and
// asks at the first one that the map names after that (look).
//
// since is when this node's gateway began to fail it. An address that the map did not
// name the last time since then is asked before the others.
func (g *liveGateway) failover(ctx context.Context, a Attendance, ready bool, currentRevision int64, since time.Time, cause error) (*config.Document, error) {
	candidates, err := a.Session.Node.NamedGateways(ctx)
	if err != nil && !errors.Is(err, tsnode.ErrNoAddress) {
		return nil, fmt.Errorf("discovering gateways: %w", err)
	}
	first := g.notLooked(since, candidates)
	candidates = append(first, slices.DeleteFunc(candidates, func(addr netip.Addr) bool { return slices.Contains(first, addr) })...)
	g.mu.Lock()
	for _, addr := range candidates {
		g.looked[addr] = true
	}
	g.mu.Unlock()
	current := g.current.Load().gateway
	currentAddr := netip.MustParseAddr(current.Address)
	// What this ends with where no gateway answers. It is never the last word on
	// the device by itself: a gateway that cannot be reached, and one that knows no
	// place at the device's address, are both asked again.
	failed := cause
	for _, addr := range candidates {
		if addr == currentAddr {
			continue
		}
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		target := current
		target.Address = addr.String()
		ep, err := g.prepare(target)
		if err != nil {
			return nil, err
		}
		probe := config.New(ep.base.String(), a.Identity, a.Store, ep)
		doc, err := probe.Pull(ctx)
		if errors.Is(err, config.ErrUnchanged) || errors.Is(err, config.ErrNotRendered) {
			// A pinned, authenticated gateway can carry the next full poll even
			// when the renderer has no document yet. Keep readiness and revision.
			if saveErr := a.Store.RecordGateway(target.Address, target.Port, target.CAPEM); saveErr != nil {
				ep.client.CloseIdleConnections()
				return nil, saveErr
			}
			g.publish(ep)
			return nil, err
		}
		ep.client.CloseIdleConnections()
		if err == nil {
			// If a fallback gateway returns the same already-applied document still
			// pointing at the failing gateway, keep backing off instead of spinning.
			if ready && doc.Gateway == current && doc.Revision == currentRevision {
				failed = fmt.Errorf("gateway %s still named after failover probe: %w", current.Address, cause)
				continue
			}
			return doc, nil
		}
		if _, fatal := exitcodes.Of(err); fatal {
			return nil, err
		}
		failed = err
	}
	return nil, failed
}
