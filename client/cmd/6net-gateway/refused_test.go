package main

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"path/filepath"
	"strconv"
	"sync"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/gateway"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
)

// TestAGatewayThatControlKnowsNoPlaceForEndsOnlyWhereItIsRevoked: 403 unknown_peer from
// the control plane never ends the gateway, and is never written down as a revocation.
// That its node is none of the head's ends it, however long the head was away.
func TestAGatewayThatControlKnowsNoPlaceForEndsOnlyWhereItIsRevoked(t *testing.T) {
	another := netip.MustParseAddr("fd06:6e7:0:7::a")
	for _, c := range []struct {
		name         string
		fromTheStart bool
		comes, goes  func(*testing.T, *tsnodetest.Head, netip.Addr)
		revoked      bool
	}{
		{name: "as it starts", fromTheStart: true},
		{name: "removed from one network and still in another",
			comes: func(t *testing.T, head *tsnodetest.Head, _ netip.Addr) { head.Give(t, another) },
			goes:  func(t *testing.T, head *tsnodetest.Head, own netip.Addr) { head.Give(t, own, another) }},
		{name: "its last place ended",
			comes: func(t *testing.T, head *tsnodetest.Head, _ netip.Addr) { head.TakeAddress(t) },
			goes:  func(t *testing.T, head *tsnodetest.Head, _ netip.Addr) { head.Address(t) }},
		{name: "revoked, and the head cannot be reached until later", revoked: true,
			comes: func(t *testing.T, head *tsnodetest.Head, _ netip.Addr) {
				head.Fails(t, 1, tsnodetest.Outages()["502"])
			}},
	} {
		t.Run(c.name, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
			defer cancel()
			head := tsnodetest.NewHead(t)

			var mu sync.Mutex
			var refuses bool
			var own netip.Addr
			revision := int64(1)
			changed := make(chan struct{})
			served, refused := make(chan struct{}, 64), make(chan struct{}, 64)
			set := func(now bool) {
				mu.Lock()
				defer mu.Unlock()
				if refuses = now; !now {
					revision++
				}
				close(changed)
				changed = make(chan struct{})
			}
			upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				mu.Lock()
				refusing, now, change := refuses, revision, changed
				mu.Unlock()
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
					if refusing {
						refused <- struct{}{}
						http.Error(w, `{"error":"unknown_peer"}`, http.StatusForbidden)
						return
					}
					if r.URL.Query().Get("since") == strconv.FormatInt(now, 10) {
						served <- struct{}{}
						select {
						case <-change:
						case <-r.Context().Done():
						}
						w.WriteHeader(http.StatusNotModified)
						return
					}
					address := netip.MustParseAddr(r.Header.Get(gateway.PeerHeader))
					mu.Lock()
					own = address
					mu.Unlock()
					json.NewEncoder(w).Encode(config.Document{
						RendererVersion: config.RendererVersion, Revision: now, NodeID: "gateway",
						Grants: []tsnode.ConfigGrant{{Org: "acme", Address: address.String()}},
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
			before, err := store.LoadNode()
			if err != nil {
				t.Fatal(err)
			}
			if c.fromTheStart {
				// As an earlier program may have left it, that took the answer for a
				// revocation.
				if err := store.MarkRevoked(time.Now(), "test"); err != nil {
					t.Fatal(err)
				}
				set(true)
			}

			stop, cancelRun := context.WithCancel(ctx)
			defer cancelRun()
			var stdout, stderr lockedBuffer
			done := make(chan int, 1)
			go func() { done <- run(stop, nil, &stdout, &stderr) }()
			until := func(what string, seen <-chan struct{}, times int) {
				t.Helper()
				for range times {
					select {
					case <-seen:
					case code := <-done:
						t.Fatalf("the gateway ended with %d before it was %s:\n%s", code, what, stderr.String())
					}
				}
			}

			if !c.fromTheStart {
				until("served", served, 1)
				mu.Lock()
				at := own
				mu.Unlock()
				if c.comes != nil {
					c.comes(t, head, at)
				}
				set(true)
			}
			until("refused twice", refused, 2)
			if !c.fromTheStart {
				if last, err := store.LoadStatus(); err == nil && last.State == state.StateRevoked {
					t.Error("it was written down that the gateway was revoked, and nobody had said so")
				}
			}
			if c.revoked {
				head.Answer(tsnodetest.NodeNotFound)
			} else {
				if c.goes != nil {
					mu.Lock()
					at := own
					mu.Unlock()
					c.goes(t, head, at)
				}
				for len(served) > 0 {
					<-served
				}
				set(false)
				until("served again", served, 1)
				if last, err := store.LoadStatus(); err == nil && last.State == state.StateRevoked {
					t.Error("a gateway that is served is still written down as revoked")
				}
				cancelRun()
			}
			want := exitcodes.OK
			if c.revoked {
				want = exitcodes.EnrollRefused
			}
			if code := <-done; code != want {
				t.Errorf("exit %d, want %d:\n%s", code, want, stderr.String())
			}
			if last, err := store.LoadStatus(); c.revoked && (err != nil || last.State != state.StateRevoked) {
				t.Errorf("the status = %+v, %v, want that the gateway was revoked", last, err)
			}
			if after, err := store.LoadNode(); err != nil || after.NodeID != before.NodeID || after.NodeCredential != before.NodeCredential {
				t.Errorf("node.json = %v, %v, want the identity kept", after, err)
			}
		})
	}
}
