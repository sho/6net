package tsnode_test

import (
	"bytes"
	"context"
	"net/http"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
	"tailscale.com/control/controlclient"
	"tailscale.com/ipn/ipnlocal"
	"tailscale.com/syncs"
	"tailscale.com/tsnet"
	"tailscale.com/types/netmap"
)

// An engine lets go of its lock part-way through taking on a netmap. One that is
// closed just then takes on no more of it, whether it had a netmap before or not.
func TestAClosedNodeTakesOnNoMoreOfANetmapItHadBegun(t *testing.T) {
	for name, first := range map[string]bool{"its first": true, "a later one": false} {
		t.Run(name, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
			defer cancel()
			head, dir := tsnodetest.NewHead(t), t.TempDir()
			head.Enroll(t, ctx, dir)
			opts := tsnode.Options{ControlURL: head.URL, Hostname: "device", Dir: dir}

			// A netmap of this head's, for a node that is to have had none.
			var netmapOf *netmap.NetworkMap
			restore := tsnode.WatchClosing(func(srv *tsnet.Server, closes func()) {
				netmapOf = (*unexported[*ipnlocal.LocalBackend](t, srv, "lb")).NetMap()
				closes()
			})
			node, err := tsnode.Up(ctx, opts)
			if err != nil {
				restore()
				t.Fatal(err)
			}
			tsnodetest.Close(t, node)
			restore()

			state := filepath.Join(dir, "tailscaled.state")
			var halfway *syncs.Mutex
			rest := make(chan any, 1)
			restore = tsnode.WatchClosing(func(srv *tsnet.Server, closes func()) {
				lb := *unexported[*ipnlocal.LocalBackend](t, srv, "lb")
				said := *unexported[controlclient.Client](t, lb, "cc")
				before, _ := os.ReadFile(state)
				halfway = unexported[syncs.Mutex](t, lb, "tkaSyncLock")
				halfway.Lock()
				go func() {
					defer func() { rest <- recover() }()
					lb.SetControlClientStatus(said, controlclient.Status{LoggedIn: true, InMapPoll: true, NetMap: renamed(netmapOf)})
				}()
				// The state is written before the engine lets go of its lock.
				for now := before; bytes.Equal(before, now) && ctx.Err() == nil; now, _ = os.ReadFile(state) {
					time.Sleep(time.Millisecond)
				}
				closes()
				if first != (lb.NetMap() == nil) {
					t.Errorf("the rig: the engine had a netmap: %v", first)
				}
				had := lb.NetMap()
				halfway.Unlock()
				if p := <-rest; p != nil {
					t.Errorf("the closed engine went on with the netmap: %v", p)
				}
				if lb.NetMap() != had {
					t.Error("the closed engine has the netmap in place")
				}
			})
			defer restore()
			attempt := ctx
			if first {
				head.Answer(holds)
				var giveUp context.CancelFunc
				attempt, giveUp = context.WithTimeout(ctx, 300*time.Millisecond)
				defer giveUp()
			}
			node, err = tsnode.Up(attempt, opts)
			if first == (err == nil) {
				t.Fatalf("Up = %v", err)
			}
			if err == nil {
				node.Close()
			}
		})
	}
}

// holds is a head's answer to a poll that says nothing for as long as it is held.
func holds(_ http.ResponseWriter, r *http.Request) { <-r.Context().Done() }
