package tsnode_test

import (
	"context"
	"slices"
	"sync"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
	"tailscale.com/control/controlclient"
	"tailscale.com/ipn/ipnlocal"
	"tailscale.com/syncs"
	"tailscale.com/tsnet"
)

// watchedHead is an engine's client of its head. It writes down what the engine
// does with it, and whether the engine was being closed by then.
type watchedHead struct {
	controlclient.Client
	closing func() bool

	mu   sync.Mutex
	done []string
}

func (w *watchedHead) did(what string) {
	if w.closing() {
		what += " as it is closed"
	}
	w.mu.Lock()
	defer w.mu.Unlock()
	w.done = append(w.done, what)
}

func (w *watchedHead) Logout(ctx context.Context) error {
	w.did("goes for good")
	return w.Client.Logout(ctx)
}

func (w *watchedHead) Shutdown() {
	w.did("leaves")
	w.Client.Shutdown()
}

// A node leaves its head before the close of its engine begins, and in userspace
// mode before that of the server around it. An ephemeral one does not: it has its
// head until the close itself, to tell it that it goes for good.
func TestANodeLeavesItsHeadBeforeItsEngineIsClosed(t *testing.T) {
	userspace := func(_ *tsnet.Server, _ *ipnlocal.LocalBackend, _ bool, closes func()) { closes() }
	// Interface mode's engine has no server around it. Here it has one, which is
	// closed once the engine is.
	onInterface := func(srv *tsnet.Server, lb *ipnlocal.LocalBackend, ephemeral bool, _ func()) {
		tsnode.ShutDown(lb, ephemeral)
		srv.Close()
	}
	first := []string{"leaves"}
	atTheEnd := []string{"goes for good as it is closed", "leaves as it is closed"}
	for name, c := range map[string]struct {
		ephemeral bool
		closes    func(srv *tsnet.Server, lb *ipnlocal.LocalBackend, ephemeral bool, closes func())
		want      []string
	}{
		"userspace mode":                     {false, userspace, first},
		"interface mode's engine":            {false, onInterface, first},
		"userspace mode, ephemeral":          {true, userspace, atTheEnd},
		"interface mode's engine, ephemeral": {true, onInterface, atTheEnd},
	} {
		t.Run(name, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
			defer cancel()
			head := tsnodetest.NewHead(t)

			var watched *watchedHead
			closed := make(chan struct{})
			restore := tsnode.WatchClosing(func(srv *tsnet.Server, closes func()) {
				defer close(closed)
				lb := *unexported[*ipnlocal.LocalBackend](t, srv, "lb")
				mu := unexported[syncs.Mutex](t, lb, "mu")
				cc := unexported[controlclient.Client](t, lb, "cc")
				engine := unexported[bool](t, lb, "shutdownCalled")
				server := *unexported[context.Context](t, srv, "shutdownCtx")
				mu.Lock()
				watched = &watchedHead{Client: *cc, closing: func() bool {
					mu.Lock()
					defer mu.Unlock()
					return *engine || server.Err() != nil
				}}
				*cc = watched
				mu.Unlock()
				c.closes(srv, lb, c.ephemeral, closes)
			})
			defer restore()

			node, err := tsnode.Up(ctx, tsnode.Options{
				ControlURL: head.URL, AuthKey: "test", Hostname: "device", Dir: t.TempDir(), Ephemeral: c.ephemeral,
			})
			if err != nil {
				t.Fatal(err)
			}
			node.Close()
			select {
			case <-closed:
			case <-time.After(20 * time.Second):
				t.Fatal("the node's engine was not closed")
			}
			watched.mu.Lock()
			defer watched.mu.Unlock()
			if !slices.Equal(watched.done, c.want) {
				t.Errorf("the node %q, want %q", watched.done, c.want)
			}
		})
	}
}
