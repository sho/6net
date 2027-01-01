package tsnode_test

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"sync"
	"testing"
	"time"
	"unsafe"

	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
	"tailscale.com/control/controlclient"
	"tailscale.com/ipn/ipnlocal"
	"tailscale.com/tailcfg"
	"tailscale.com/tsnet"
	"tailscale.com/types/netmap"
)

// unexported is the field of that name that the library keeps to itself in what
// of points to. A library that has no such field fails the test.
func unexported[T any](t *testing.T, of any, name string) T {
	t.Helper()
	in := reflect.ValueOf(of).Elem()
	field := in.FieldByName(name)
	if !field.IsValid() || field.Type() != reflect.TypeFor[T]() {
		t.Fatalf("%s has no field %s of type %s", in.Type(), name, reflect.TypeFor[T]())
	}
	return *(*T)(unsafe.Pointer(field.UnsafeAddr()))
}

// A node that is closed takes on nothing that its head says from then on, so its
// state directory is as the close left it. That goes for one that was up, for one
// that was given up on before it was, and for the engine of interface mode.
func TestAClosedNodeTakesOnNothingMoreFromItsHead(t *testing.T) {
	for name, c := range map[string]struct {
		givenUp bool
		closes  func(srv *tsnet.Server, lb *ipnlocal.LocalBackend, closes func())
	}{
		"one that was up":          {false, func(_ *tsnet.Server, _ *ipnlocal.LocalBackend, closes func()) { closes() }},
		"one that was given up on": {true, func(_ *tsnet.Server, _ *ipnlocal.LocalBackend, closes func()) { closes() }},
		"interface mode's engine":  {false, func(srv *tsnet.Server, lb *ipnlocal.LocalBackend, _ func()) { tsnode.ShutDown(lb); srv.Close() }},
	} {
		t.Run(name, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
			defer cancel()
			head := tsnodetest.NewHead(t)
			dir := t.TempDir()
			head.Enroll(t, ctx, dir)

			var looked sync.Once
			closed := make(chan struct{})
			restore := tsnode.WatchClosing(func(srv *tsnet.Server, closes func()) {
				looked.Do(func() {
					defer close(closed)
					lb := unexported[*ipnlocal.LocalBackend](t, srv, "lb")
					said := unexported[controlclient.Client](t, lb, "cc")
					c.closes(srv, lb, closes)

					// What the head said as the close began.
					state := filepath.Join(dir, "tailscaled.state")
					before, err := os.ReadFile(state)
					if err != nil {
						t.Error(err)
					}
					lb.SetControlClientStatus(said, controlclient.Status{LoggedIn: true, InMapPoll: true, NetMap: renamed(lb.NetMap())})
					after, err := os.ReadFile(state)
					if err != nil || !bytes.Equal(before, after) {
						t.Errorf("the closed node wrote to its state directory (%v)", err)
					}
				})
			})
			defer restore()

			attempt, giveUp := context.WithCancel(ctx)
			defer giveUp()
			if c.givenUp {
				head.NoAddress()
			}
			node, err := tsnode.Up(attempt, tsnode.Options{
				ControlURL: head.URL, Hostname: "device", Dir: dir,
				NoAddress: func(context.Context) bool { return false },
			})
			switch {
			case c.givenUp:
				if !errors.Is(err, tsnode.ErrNoAddress) {
					t.Fatalf("Up = %v, want ErrNoAddress", err)
				}
			case err != nil:
				t.Fatal(err)
			default:
				node.Close()
			}
			select {
			case <-closed:
			case <-time.After(10 * time.Second):
				t.Fatal("the node's engine was not closed")
			}
		})
	}
}

// renamed is the netmap of a network that has another name, which the library
// writes down.
func renamed(was *netmap.NetworkMap) *netmap.NetworkMap {
	nm := *was
	self := was.SelfNode.AsStruct()
	name, _ := json.Marshal("renamed")
	self.CapMap = tailcfg.NodeCapMap{tailcfg.NodeAttrTailnetDisplayName: {tailcfg.RawMessage(name)}}
	nm.SelfNode = self.View()
	return &nm
}
