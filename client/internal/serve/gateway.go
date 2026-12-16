package serve

import (
	"context"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"sync/atomic"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/enroll"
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
}

type dialFunc func(context.Context, string, string) (net.Conn, error)

type endpoint struct {
	gateway config.Gateway
	base    *url.URL
	client  *http.Client
}

// One config writer publishes a matched target and trust root. Every request,
// including those made by an already running relay, takes exactly one snapshot.
type liveGateway struct {
	current atomic.Pointer[endpoint]
	dial    dialFunc
}

func (g *liveGateway) prepare(target config.Gateway) (*endpoint, error) {
	if prev := g.current.Load(); prev != nil && prev.gateway == target {
		return prev, nil
	}
	if err := state.ValidateGateway(target.Address, target.Port); err != nil {
		return nil, err
	}
	addr := netip.AddrPortFrom(netip.MustParseAddr(target.Address), uint16(target.Port))
	base, tlsConfig, err := enroll.Gateway(addr, target.CAPEM, false)
	if err != nil {
		return nil, err
	}
	u, err := url.Parse(base)
	if err != nil {
		return nil, err
	}
	return &endpoint{target, u, enroll.Client(g.dial, tlsConfig, netip.Addr{})}, nil
}

func (g *liveGateway) publish(next *endpoint) {
	if old := g.current.Swap(next); old != nil && old != next {
		old.client.CloseIdleConnections()
	}
}

func (g *liveGateway) RoundTrip(r *http.Request) (*http.Response, error) {
	ep := g.current.Load()
	req := r.Clone(r.Context())
	req.URL.Scheme, req.URL.Host, req.Host = ep.base.Scheme, ep.base.Host, ep.base.Host
	return ep.client.Transport.RoundTrip(req)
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
	})
}
