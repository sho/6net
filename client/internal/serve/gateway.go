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
	dial    dialFunc

	// dropped is told that connections to the gateway made before a moment
	// are gone: the config loop's Abandon, which ends a poll waiting on one
	// of them. See learn. Nil is nobody to tell.
	dropped func(before time.Time)

	mu sync.Mutex
	// unmade is when a request first failed without a connection kept from
	// before, and no request has been answered since. Zero is no such
	// failure outstanding.
	unmade time.Time
}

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
	return &endpoint{target, u, enroll.Client(g.dial, tlsConfig, netip.Addr{}), trust, from}, nil
}

func (g *liveGateway) publish(next *endpoint) {
	if old := g.current.Swap(next); old != nil && old != next {
		old.client.CloseIdleConnections()
	}
}

// Rewrite before http.Client.Do so even its url.Error names the actual target.
//
// Every request to 6net goes through here, the poll and the reports alike, on
// one pool of connections. So this is where one request's failure is what the
// others learn from: see learn.
func (g *liveGateway) Do(r *http.Request) (*http.Response, error) {
	ep := g.current.Load()

	// The last connection the request was given. The transport tries a
	// request it can safely repeat a second time itself when a kept
	// connection turns out to be dead, and that second try is the one that
	// counts.
	var conn atomic.Int32
	ctx := httptrace.WithClientTrace(r.Context(), &httptrace.ClientTrace{
		GotConn: func(info httptrace.GotConnInfo) {
			if info.Reused {
				conn.Store(keptConn)
			} else {
				conn.Store(newConn)
			}
		},
	})

	req := r.Clone(ctx)
	req.URL.Scheme, req.URL.Host, req.Host = ep.base.Scheme, ep.base.Host, ep.base.Host
	response, err := ep.client.Do(req)
	g.learn(ep, conn.Load(), err, time.Now())
	return response, err
}

// learn takes what one request's outcome says about the gateway's other
// connections.
//
// A poll for the config document waits, already written, on a connection
// through the overlay, and a gateway that restarts forgets that connection
// without the node ever being told (config.pollWindow). The node's reports
// are what find out, because they send. Two outcomes say the gateway dropped
// what it held:
//
//   - A request failed on a connection kept from before, other than by
//     running out of its own time. A reset is the usual one: the new gateway
//     refusing a connection it has never heard of.
//   - A request was answered on a new connection after one failed without a
//     kept connection to blame, which is a gateway that was away and is back.
//     The connections from before it went are gone; one made since is not.
//
// Either way the poll is told (dropped), with the moment the failure was
// seen. A request that ran out of time on a kept connection says less: the
// gateway may be gone, or the mothership behind it slow, and a slow
// mothership is not helped by another poll. So it ends no poll.
//
// **Any failure closes the idle connections**, though, timeouts included. A
// connection that sat beside one that failed is not one to hand the next
// request: a poll that was refused, waited, and came back to such a
// connection has waited out its whole bound on it. A new connection costs a
// handshake with the gateway and nothing at the mothership.
//
// A request its caller cancelled says nothing, and neither does one made
// through a gateway this node has since moved off.
func (g *liveGateway) learn(ep *endpoint, conn int32, err error, now time.Time) {
	if errors.Is(err, context.Canceled) || g.current.Load().client != ep.client {
		return
	}

	var before time.Time

	g.mu.Lock()
	switch {
	case err == nil && conn == newConn:
		before, g.unmade = g.unmade, time.Time{}
	case err == nil:
		g.unmade = time.Time{}
	case conn == keptConn && !errors.Is(err, context.DeadlineExceeded):
		before = now
	case conn != keptConn && g.unmade.IsZero():
		g.unmade = now
	}
	g.mu.Unlock()

	if err != nil {
		ep.client.CloseIdleConnections()
	}
	if !before.IsZero() && g.dropped != nil {
		g.dropped(before)
	}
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

// failover uses the installation's existing port and trust root. A probe has
// no cursor and cannot redirect reporters until the document is adopted.
func (g *liveGateway) failover(ctx context.Context, a Attendance, ready bool, currentRevision int64, cause error) (*config.Document, error) {
	candidates, err := a.Session.Node.GatewayCandidates(ctx)
	if err != nil {
		return nil, fmt.Errorf("discovering gateways: %w", err)
	}
	current := g.current.Load().gateway
	currentAddr := netip.MustParseAddr(current.Address)
	var retry, refused error
	if config.OrganizationClosed(cause) || config.ClaimExpired(cause) {
		retry = cause
	}
	for _, addr := range candidates {
		if addr == currentAddr {
			// A transport failure on a still-live gateway proves nothing about
			// its grant, even if every other gateway refuses.
			if !config.UnknownPeer(cause) {
				retry = cause
			}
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
			// pointing at the failing gateway, keep backing off instead of spinning,
			// and strip any fatal exit code (such as 403 unknown_peer during render lag).
			if ready && doc.Gateway == current && doc.Revision == currentRevision {
				retry = fmt.Errorf("gateway %s still named after failover probe: %v", current.Address, cause)
				continue
			}
			return doc, nil
		}
		if config.UnknownPeer(err) {
			refused = err
			continue
		}
		if _, fatal := exitcodes.Of(err); fatal {
			return nil, err
		}
		retry = err
	}
	// A transient failure in any live org leaves revocation unconfirmed.
	if retry != nil {
		return nil, retry
	}
	if refused != nil {
		return nil, refused
	}
	return nil, cause
}
