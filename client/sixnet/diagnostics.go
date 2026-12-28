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
}

// Diagnostics reads observations from the daemon's sockets. Private peer
// endpoints require explicit opt-in and access to the daemon's private file.
func (c Client) Diagnostics(private bool) (Diagnostics, error) {
	store := c.store()
	public, err := store.LoadStatus()
	if err != nil {
		return Diagnostics{}, err
	}
	now := time.Now()
	stale := func(at time.Time) bool { return at.IsZero() || at.After(now) || now.Sub(at) >= status.StaleAfter }
	// A daemon that stopped observes nothing, however lately it wrote
	// (state.Stopped).
	d := Diagnostics{WrittenAt: public.WrittenAt, Probe: public.UDPProbe, PeerPaths: public.PeerPaths, PathsIncomplete: public.PathsIncomplete, ReadAt: now,
		Stale: stale(public.WrittenAt) || public.Stopped != nil}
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
