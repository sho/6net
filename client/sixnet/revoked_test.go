package sixnet_test

import (
	"context"
	"encoding/json"
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
	"github.com/sho/6net/client/internal/version"
	"github.com/sho/6net/client/sixnet"
	"github.com/sho/6net/client/sixnet/egress"
	"github.com/sho/6net/client/sixnet/embedded"
	"github.com/sho/6net/client/sixnet/exitcodes"
	"github.com/sho/6net/client/sixnet/join"
	"github.com/sho/6net/client/sixnet/state"
)

// runners are the headless sessions driven by a join environment.
var runners = map[string]func(context.Context, join.Env, func(string, ...any)) error{
	"join.Run": func(ctx context.Context, env join.Env, logf func(string, ...any)) error {
		return join.Run(ctx, join.Options{Env: env, Log: logf})
	},
	"egress.RunRelay": func(ctx context.Context, env join.Env, logf func(string, ...any)) error {
		return egress.RunRelay(ctx, egress.RelayOptions{Env: env, Log: logf})
	},
	"egress.RunProxy": func(ctx context.Context, env join.Env, logf func(string, ...any)) error {
		return egress.RunProxy(ctx, egress.ProxyOptions{Env: env, ListenAddr: "127.0.0.1:0", Log: logf})
	},
}

// controlPlane answers one config document and then holds the config channel
// open, until revoke is closed and it answers 401 node_revoked. It never
// answers an exchange. It says on held that it is holding one or the other: a
// held poll is a node that has written down the document it was given.
func controlPlane(t *testing.T, revoke <-chan struct{}) (gateway netip.AddrPort, held <-chan struct{}) {
	t.Helper()
	connector := version.Connector
	version.Connector = "dev" // what a loopback gateway needs
	t.Cleanup(func() { version.Connector = connector })

	holding := make(chan struct{}, 1)
	hold := func() {
		select {
		case holding <- struct{}{}:
		default:
		}
	}
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.URL.Path == enroll.Path:
			// The server sees the client hang up only once the body is read.
			json.NewDecoder(r.Body).Decode(&struct{}{})
			hold()
			<-r.Context().Done()
		case r.URL.Path != config.Path:
			w.WriteHeader(http.StatusNoContent)
		case r.URL.Query().Has("since"):
			hold()
			select {
			case <-revoke:
				http.Error(w, `{"error":"node_revoked"}`, http.StatusUnauthorized)
			case <-r.Context().Done():
			}
		default:
			self := netip.MustParseAddr(r.Header.Get(enroll.PeerHeader))
			json.NewEncoder(w).Encode(config.Document{
				RendererVersion: config.RendererVersion, Revision: 1, NodeID: "device",
				Gateway: config.Gateway{Address: self.Next().String(), Port: 443},
				Grants:  []tsnode.ConfigGrant{{Org: "acme", Address: self.String()}},
				Egress:  &config.Egress{Org: "acme", Via: self.Next().String(), Port: 8443},
			})
		}
	}))
	t.Cleanup(server.Close)
	return netip.MustParseAddrPort(server.Listener.Addr().String()), holding
}

func assertRevoked(t *testing.T, err error) {
	t.Helper()
	if code, fatal := exitcodes.Of(err); !errors.Is(err, sixnet.ErrNodeRevoked) || !fatal || code != exitcodes.EnrollRefused {
		t.Fatalf("ended with %v (exit %d, fatal %v), want ErrNodeRevoked as exit %d", err, code, fatal, exitcodes.EnrollRefused)
	}
}

// A running session ends when the head no longer holds the node, and when the
// config channel says so, but not when the head is merely away. A cancelled
// one still ends clean.
func TestHeadlessSessionsEndWhenRevoked(t *testing.T) {
	for name, run := range runners {
		for _, by := range []string{"head", "config channel", "nobody"} {
			t.Run(name+"/"+by, func(t *testing.T) {
				ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
				defer cancel()
				head := tsnodetest.NewHead(t)
				revoke := make(chan struct{})
				gateway, held := controlPlane(t, revoke)

				store := state.New(t.TempDir())
				head.Enroll(t, ctx, filepath.Join(store.Dir, state.TSNetDir))
				if err := store.SaveNode(state.Node{NodeID: "device", NodeCredential: "secret", LastRevision: state.NoRevision}); err != nil {
					t.Fatal(err)
				}
				// Left by an earlier revocation that was undone: a served node
				// clears it.
				if err := store.MarkRevoked(time.Now(), "test"); err != nil {
					t.Fatal(err)
				}

				proxied := make(chan string, 1)
				stop, cancelRun := context.WithCancel(ctx)
				defer cancelRun()
				done := make(chan error, 1)
				go func() {
					done <- run(stop, join.Env{HeadURL: head.URL, GatewayAddr: gateway, StateDir: store.Dir, Hostname: "device"},
						func(format string, args ...any) {
							if strings.HasPrefix(format, "HTTPS_PROXY=") {
								proxied <- args[0].(net.Addr).String()
							}
						})
				}()
				var proxy string
				if name == "egress.RunProxy" {
					select {
					case proxy = <-proxied:
					case err := <-done:
						t.Fatalf("ended with %v before it was serving", err)
					}
				}
				select {
				case <-held:
				case err := <-done:
					t.Fatalf("ended with %v before its first document", err)
				}
				if _, err := store.LoadStatus(); !state.IsNoStatus(err) {
					t.Fatalf("a served node kept the mark of a revocation: %v", err)
				}
				before, err := os.ReadFile(filepath.Join(store.Dir, "node.json"))
				if err != nil {
					t.Fatal(err)
				}

				switch by {
				case "head":
					head.Fails(t, 1, tsnodetest.Outages()["503 with the same words"])
					select {
					case err := <-done:
						t.Fatalf("an outage ended the session: %v", err)
					default:
					}
					head.Answer(tsnodetest.NodeNotFound)
				case "config channel":
					close(revoke)
				case "nobody":
					cancelRun()
				}
				err = <-done

				if by == "nobody" {
					if err != nil {
						t.Fatalf("a cancelled session ended with %v", err)
					}
					if _, err := store.LoadStatus(); !state.IsNoStatus(err) {
						t.Fatalf("a cancelled session wrote a status (%v)", err)
					}
					return
				}
				assertRevoked(t, err)
				if got, err := sixnet.LoadStatus(store.Dir, time.Now()); err != nil || got.State != sixnet.StateRevoked {
					t.Fatalf("status = %+v, %v", got, err)
				}
				if after, err := os.ReadFile(filepath.Join(store.Dir, "node.json")); err != nil || string(after) != string(before) {
					t.Fatalf("node.json was changed (%v)", err)
				}
				if proxy != "" {
					if conn, err := net.Dial("tcp", proxy); err == nil {
						conn.Close()
						t.Fatal("the preflight proxy is still listening")
					}
				}
			})
		}
	}
}

// A restart of a revoked node is refused on its first poll, and is marked too.
func TestHeadlessSessionsRefuseToRejoinWhenRevoked(t *testing.T) {
	for name, run := range runners {
		t.Run(name, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
			defer cancel()
			head := tsnodetest.NewHead(t)
			store := state.New(t.TempDir())
			head.Enroll(t, ctx, filepath.Join(store.Dir, state.TSNetDir))
			if err := store.SaveNode(state.Node{NodeID: "device", NodeCredential: "secret", LastRevision: state.NoRevision}); err != nil {
				t.Fatal(err)
			}
			head.Answer(tsnodetest.LateNodeNotFound)

			assertRevoked(t, run(ctx, join.Env{HeadURL: head.URL, StateDir: store.Dir, Hostname: "device"},
				func(format string, args ...any) {
					if strings.HasPrefix(format, "joined as") {
						t.Errorf("joined on what the head no longer says: "+format, args...)
					}
				}))
			if got, err := sixnet.LoadStatus(store.Dir, time.Now()); err != nil || got.State != sixnet.StateRevoked {
				t.Fatalf("status = %+v, %v", got, err)
			}
		})
	}
}

// A first join revoked while its exchange is unanswered ends at once, and not
// when the exchange times out. There is no identity yet, so nothing is marked.
func TestAFirstJoinRevokedDuringItsExchangeEnds(t *testing.T) {
	joins := map[string]func(context.Context, join.Env, func(string, ...any)) error{
		"embedded.Join": func(ctx context.Context, env join.Env, logf func(string, ...any)) error {
			_, _, err := embedded.Join(ctx, state.Enrollment{
				HeadURL: env.HeadURL, PreauthKey: env.PreauthKey, EnrollmentID: env.EnrollmentID, Nonce: env.Nonce,
				GatewayAddr: env.GatewayAddr.Addr().String(), GatewayPort: int(env.GatewayAddr.Port()),
			}, embedded.Options{StateDir: env.StateDir, Hostname: env.Hostname, Log: logf})
			return err
		},
	}
	for name, run := range runners {
		joins[name] = run
	}
	for name, run := range joins {
		t.Run(name, func(t *testing.T) {
			// Shorter than the exchange's own 30 s.
			ctx, cancel := context.WithTimeout(t.Context(), 25*time.Second)
			defer cancel()
			head := tsnodetest.NewHead(t)
			gateway, held := controlPlane(t, nil)
			store := state.New(t.TempDir())

			done := make(chan error, 1)
			go func() {
				done <- run(ctx, join.Env{
					HeadURL: head.URL, PreauthKey: "test", EnrollmentID: "enrollment", Nonce: "nonce",
					GatewayAddr: gateway, StateDir: store.Dir, Hostname: "device",
				}, func(string, ...any) {})
			}()
			select {
			case <-held:
			case err := <-done:
				t.Fatalf("ended with %v before it exchanged", err)
			}
			head.Answer(tsnodetest.NodeNotFound)

			assertRevoked(t, <-done)
			if _, err := store.LoadStatus(); !state.IsNoStatus(err) {
				t.Fatalf("a node with no identity was marked (%v)", err)
			}
		})
	}
}
