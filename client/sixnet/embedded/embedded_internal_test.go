package embedded

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"sync/atomic"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/report"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
)

func TestStartNodeLifecycleAndUnexpectedEnd(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 15*time.Second)
	defer cancel()

	const ownAddr = "fd06:6e7:0:1::a"
	const gwAddr = "fd06:6e7:0:1::1"
	tsNode := tsnodetest.GatewayNode(t, ctx, []string{ownAddr}, []string{gwAddr})
	defer tsNode.Close()

	store := &state.Store{Dir: t.TempDir()}
	stored := state.Node{
		NodeID:         "phone-1",
		NodeCredential: "cred",
		HeadURL:        "https://head.example",
		Hostname:       "iphone",
		LastRevision:   state.NoRevision,
		GatewayAddr:    gwAddr,
		GatewayPort:    443,
	}
	if err := store.SaveNode(stored); err != nil {
		t.Fatal(err)
	}

	revokeNext := make(chan struct{})
	var polls atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case report.Path:
			w.WriteHeader(http.StatusNoContent)
		case config.Path:
			if polls.Add(1) == 1 {
				json.NewEncoder(w).Encode(config.Document{
					RendererVersion: config.RendererVersion,
					Revision:        1,
					NodeID:          "phone-1",
					Gateway:         config.Gateway{Address: gwAddr, Port: 443},
					Grants: []tsnode.ConfigGrant{
						{OrgID: "org-1", Org: "acme", Address: ownAddr, Label: "iphone"},
					},
				})
				return
			}
			select {
			case <-revokeNext:
				http.Error(w, `{"error":"node_revoked"}`, http.StatusUnauthorized)
			case <-r.Context().Done():
			}
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer srv.Close()

	endedCallback := make(chan error, 1)
	var n *Node
	n, metrics, err := startNode(
		ctx,
		tsNode,
		[]netip.Addr{netip.MustParseAddr(ownAddr)},
		stored,
		store,
		srv.URL,
		srv.Client(),
		time.Now(),
		10*time.Millisecond,
		20*time.Millisecond,
		5*time.Second,
		t.Logf,
		func(err error) {
			// Verify calling Close inside OnEnded never deadlocks.
			n.Close()
			endedCallback <- err
		},
	)
	if err != nil {
		t.Fatalf("startNode: %v", err)
	}
	defer n.Close()

	if n.NodeID() != "phone-1" || !n.Ready() || n.Revision() != 1 || metrics.NodeID != "phone-1" {
		t.Fatalf("unexpected started state: id=%s ready=%v rev=%d metrics=%+v", n.NodeID(), n.Ready(), n.Revision(), metrics)
	}
	grants := n.Grants()
	if len(grants) != 1 || grants[0].Org != "acme" || grants[0].Address != ownAddr {
		t.Fatalf("unexpected grants: %+v", grants)
	}
	if rep, err := n.Status(ctx); err != nil || len(rep.Addresses) == 0 {
		t.Fatalf("Status: (%+v, %v)", rep, err)
	}
	// Dialing an ungranted org returns ErrNoGrant.
	if _, err := n.DialInOrg(ctx, netip.MustParseAddrPort("[fd06:6e7:0:99::1]:443")); err == nil {
		t.Fatal("expected ErrNoGrant for ungranted org")
	}

	// Trigger revocation on the config channel and confirm Ended + OnEnded both fire.
	close(revokeNext)
	select {
	case endErr := <-n.Ended():
		if code, fatal := exitcodes.Of(endErr); !fatal || code != exitcodes.EnrollRefused {
			t.Fatalf("expected EnrollRefused on Ended, got code=%d fatal=%v err=%v", code, fatal, endErr)
		}
	case <-ctx.Done():
		t.Fatal("timed out waiting for Ended")
	}
	select {
	case cbErr := <-endedCallback:
		if code, fatal := exitcodes.Of(cbErr); !fatal || code != exitcodes.EnrollRefused {
			t.Fatalf("expected EnrollRefused on OnEnded, got code=%d fatal=%v err=%v", code, fatal, cbErr)
		}
	case <-ctx.Done():
		t.Fatal("timed out waiting for OnEnded")
	}
}

func TestStartNodeDoesNotInvokeOnEndedWhenStartupFails(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
	defer cancel()

	const ownAddr = "fd06:6e7:0:1::a"
	const gwAddr = "fd06:6e7:0:1::1"
	tsNode := tsnodetest.GatewayNode(t, ctx, []string{ownAddr}, []string{gwAddr})
	defer tsNode.Close()

	store := &state.Store{Dir: t.TempDir()}
	stored := state.Node{
		NodeID:         "phone-revoked",
		NodeCredential: "cred",
		HeadURL:        "https://head.example",
		Hostname:       "iphone",
		LastRevision:   state.NoRevision,
		GatewayAddr:    gwAddr,
		GatewayPort:    443,
	}
	if err := store.SaveNode(stored); err != nil {
		t.Fatal(err)
	}

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Error(w, `{"error":"node_revoked"}`, http.StatusUnauthorized)
	}))
	defer srv.Close()

	var called atomic.Bool
	_, _, err := startNode(
		ctx,
		tsNode,
		[]netip.Addr{netip.MustParseAddr(ownAddr)},
		stored,
		store,
		srv.URL,
		srv.Client(),
		time.Now(),
		0,
		0,
		5*time.Second,
		t.Logf,
		func(error) { called.Store(true) },
	)
	if err == nil {
		t.Fatal("expected startNode to fail on immediate 401")
	}
	if code, fatal := exitcodes.Of(err); !fatal || code != exitcodes.EnrollRefused {
		t.Fatalf("expected EnrollRefused, got code=%d fatal=%v err=%v", code, fatal, err)
	}
	if called.Load() {
		t.Fatal("OnEnded must not fire when startup fails before returning *Node")
	}
}
