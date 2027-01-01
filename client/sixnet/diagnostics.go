package sixnet

import (
	"time"

	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/status"
	"github.com/sho/6net/client/internal/tsnode"
)

type PeerPath = state.PeerPath
type UDPProbe = state.UDPProbe
type NetCheck = state.NetCheck
type IngressStatus = state.IngressStatus
type PeerDiagnostic = tsnode.PeerDiagnostic
type DiagnosticPath = tsnode.PeerPath

type Diagnostics struct {
	PeerPaths       []PeerPath `json:"peer_paths"`
	PathsIncomplete bool       `json:"paths_incomplete,omitempty"`
	ReadAt          time.Time  `json:"read_at"`
	WrittenAt       time.Time  `json:"written_at"`
	Probe           *UDPProbe  `json:"probe"`
	Stale           bool       `json:"stale"`
	Endpoints       *NetCheck  `json:"endpoints,omitempty"`

	// Stopped reports that the daemon said it stopped (Status.Stopped):
	// what is here is the last it observed, or nothing where it ended
	// before it observed anything, and Stale is true. It is not part of
	// the JSON, which says stale as it does for any daemon that is not
	// refreshing its observations.
	Stopped bool `json:"-"`

	// Ingress is the overlay ingress filter as the daemon last wrote it, and
	// nil where there is none. The daemon writes it on its own, from the
	// moment the node is up, so it has its own age: IngressStale says the
	// daemon has not written it lately, whatever Stale says of the rest.
	Ingress      *IngressStatus `json:"ingress,omitempty"`
	IngressStale bool           `json:"ingress_stale,omitempty"`
	// NoSnapshot says the daemon has written none of the rest yet: it has
	// applied no config document. Only the filter is then known.
	NoSnapshot bool `json:"no_snapshot,omitempty"`
}

// Diagnostics reads observations from the daemon's sockets. Private peer
// endpoints require explicit opt-in and access to the daemon's private file.
func (c Client) Diagnostics(private bool) (Diagnostics, error) {
	store := c.store()
	now := time.Now()
	stale := func(at time.Time) bool { return at.IsZero() || at.After(now) || now.Sub(at) >= status.StaleAfter }
	// The filter first, and by itself: it is known before anything else is,
	// and its age is its own.
	var ingress *IngressStatus
	if in, err := store.LoadIngress(); err == nil {
		ingress = &in
	}
	ingressStale := ingress != nil && status.IngressStale(*ingress, now)
	public, err := store.LoadStatus()
	if err != nil {
		if ingress != nil && state.IsNoStatus(err) {
			return Diagnostics{ReadAt: now, Stale: true, NoSnapshot: true, Ingress: ingress, IngressStale: ingressStale}, nil
		}
		return Diagnostics{}, err
	}
	// A daemon that stopped observes nothing, however lately it wrote
	// (state.Stopped).
	d := Diagnostics{WrittenAt: public.WrittenAt, Probe: public.UDPProbe, PeerPaths: public.PeerPaths, PathsIncomplete: public.PathsIncomplete, ReadAt: now,
		Stale: stale(public.WrittenAt) || public.Stopped != nil, Stopped: public.Stopped != nil}
	d.Ingress, d.IngressStale = ingress, ingressStale
	if private {
		endpoints, err := store.LoadNetCheck()
		if err != nil {
			return Diagnostics{}, err
		}
		d.Endpoints = &endpoints
		d.Stale = d.Stale || stale(endpoints.WrittenAt)
	}
	return d, nil
}
