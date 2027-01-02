package main

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/gateway"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
)

// A gateway is its own gateway: the document it is served names one of its own
// addresses, and so does what it has kept. It applies the document, on its first
// start and on the next, although any other node refuses such a one.
func TestAGatewayAppliesADocumentThatNamesItAsItsGateway(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 90*time.Second)
	defer cancel()
	head := tsnodetest.NewHead(t)
	// Asking for the revision after it is what a node does that applied the one.
	applied := make(chan string, 1)
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		own := r.Header.Get(gateway.PeerHeader)
		switch r.URL.Path {
		case gateway.CertPath:
			var body struct {
				Addresses []netip.Addr `json:"addresses"`
			}
			if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
				t.Error(err)
			}
			json.NewEncoder(w).Encode(selfSigned(t, body.Addresses))
		case config.Path:
			if r.URL.Query().Has("since") {
				applied <- own
				<-r.Context().Done()
				return
			}
			json.NewEncoder(w).Encode(config.Document{
				RendererVersion: config.RendererVersion, Revision: 1, NodeID: "gateway",
				Grants:  []tsnode.ConfigGrant{{Org: "acme", Address: own}},
				Gateway: config.Gateway{Address: own, Port: 443},
			})
		default:
			w.WriteHeader(http.StatusNoContent)
		}
	}))
	defer upstream.Close()

	store := &state.Store{Dir: t.TempDir()}
	head.Enroll(t, ctx, filepath.Join(store.Dir, state.TSNetDir))
	seedNode(t, store.Dir)
	restartEnvironment(t, store.Dir)
	t.Setenv(enroll.VarHeadURL, head.URL)
	t.Setenv(gateway.VarUpstream, upstream.URL)

	for _, start := range []string{"first", "next"} {
		stop, cancelRun := context.WithCancel(ctx)
		var stdout, stderr lockedBuffer
		done := make(chan int, 1)
		go func() { done <- run(stop, nil, &stdout, &stderr) }()
		var own string
		select {
		case own = <-applied:
		case code := <-done:
			cancelRun()
			t.Fatalf("the %s start ended with %d:\n%s", start, code, stderr.String())
		case <-time.After(40 * time.Second):
			cancelRun()
			t.Fatalf("the %s start had applied nothing after 40s:\n%s", start, stderr.String())
		}
		if !strings.Contains(stdout.String(), "config rev 1 applied") {
			t.Errorf("the %s start said %q, want that it applied the document", start, stdout.String())
		}
		cancelRun()
		select {
		case <-done:
		case <-time.After(30 * time.Second):
			t.Fatalf("the %s start had not stopped 30s after it was told to:\n%s", start, stderr.String())
		}
		// What the gateway's first exchange writes down.
		stored, err := store.LoadNode()
		if err != nil {
			t.Fatal(err)
		}
		stored.GatewayAddr, stored.GatewayPort, stored.LastRevision = own, 443, state.NoRevision
		if err := store.SaveNode(stored); err != nil {
			t.Fatal(err)
		}
	}
}
