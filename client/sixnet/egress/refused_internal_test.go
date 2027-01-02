package egress

import (
	"context"
	"encoding/json"
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"sync/atomic"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/rotationtest"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/sixnet/exitcodes"
)

// A relay and a proxy go on while their gateway answers that it knows no place at their
// address, as they start and after they have been served, and say nothing of it in the
// directory. They end with 3, and write down that the node was revoked, where it is said
// that it was.
func TestTheModesEndOnlyWhereTheirNodeIsSaidToBeRevoked(t *testing.T) {
	for name, run := range map[string]func(context.Context, Env) error{
		"RunRelay": func(ctx context.Context, env Env) error { return RunRelay(ctx, RelayOptions{Env: env, Log: t.Logf}) },
		"RunProxy": func(ctx context.Context, env Env) error {
			return RunProxy(ctx, ProxyOptions{Env: env, ListenAddr: "127.0.0.1:0", Log: t.Logf})
		},
	} {
		t.Run(name, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
			defer cancel()
			env, store, _ := enrolled(t, ctx, rotationtest.NewRoot(t, "root"))

			refuse := func(w http.ResponseWriter, code int, reason string) {
				http.Error(w, `{"error":"`+reason+`"}`, code)
			}
			var polls atomic.Int32
			var atLast state.Status
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.URL.Path != config.Path {
					w.WriteHeader(http.StatusNoContent)
					return
				}
				switch polls.Add(1) {
				case 1, 3:
					refuse(w, http.StatusForbidden, "unknown_peer")
				case 2:
					_ = json.NewEncoder(w).Encode(config.Document{
						RendererVersion: config.RendererVersion, Revision: 1, NodeID: "node",
						Gateway: config.Gateway{Address: rotatedGateway, Port: 443},
						Grants:  []tsnode.ConfigGrant{{Org: "acme", OrgID: "org-acme", Address: rotatedNode, Label: "box"}},
					})
				default:
					var err error
					if atLast, err = store.LoadStatus(); err != nil {
						t.Error(err)
					}
					refuse(w, http.StatusUnauthorized, "node_revoked")
				}
			}))
			defer server.Close()
			reach = func(context.Context, enroll.Env, *state.Store, *tsnode.Node, []netip.Addr) (state.Node, string, *enroll.Hop, error) {
				stored, err := store.LoadNode()
				if err != nil {
					return state.Node{}, "", nil, err
				}
				base, hop, err := enroll.NewHop(env.GatewayAddr, "", true, func(ctx context.Context, network, _ string) (net.Conn, error) {
					return (&net.Dialer{}).DialContext(ctx, network, server.Listener.Addr().String())
				}, netip.Addr{})
				return stored, base, hop, err
			}

			err := run(ctx, env)
			if code, _ := exitcodes.Of(err); !errors.Is(err, tsnode.ErrNodeRevoked) || code != exitcodes.EnrollRefused {
				t.Errorf("the mode ended with %v (exit code %d), want that the node was revoked", err, code)
			}
			if n := polls.Load(); n != 4 {
				t.Errorf("it asked %d times, want once more after each refusal and until it was said to be revoked", n)
			}
			if atLast.State == state.StateRevoked {
				t.Error("it was written down that the node was revoked while the gateway only knew no place at its address")
			}
			if last, err := store.LoadStatus(); err != nil || last.State != state.StateRevoked {
				t.Errorf("the status = %+v, %v, want that the node was revoked", last, err)
			}
			if held, err := store.LoadNode(); err != nil || held.NodeCredential != "credential" {
				t.Errorf("the identity = %v, %v, want it kept", held, err)
			}
		})
	}
}
