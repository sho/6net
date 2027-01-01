package tsnode_test

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptrace"
	"reflect"
	"sync"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
	"tailscale.com/tsnet"
)

// A node that is given up on is closed without waiting for what watches whether
// its head asks for a login. The library would wait for that request as long as a
// close may take.
func TestANodeGivenUpOnDoesNotWaitForItsLoginWatch(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
	defer cancel()
	head, dir := tsnodetest.NewHead(t), t.TempDir()
	head.Enroll(t, ctx, dir)

	took := make(chan time.Duration, 1)
	restore := tsnode.WatchClosing(func(_ *tsnet.Server, closes func()) {
		began := time.Now()
		closes()
		took <- time.Since(began)
	})
	defer restore()

	head.NoAddress()
	_, err := tsnode.Up(ctx, tsnode.Options{
		ControlURL: head.URL, Hostname: "device", Dir: dir,
		NoAddress: func(context.Context) bool { return false },
	})
	if !errors.Is(err, tsnode.ErrNoAddress) {
		t.Fatalf("Up = %v, want ErrNoAddress", err)
	}
	if waited := <-took; waited >= tsnode.CloseLimit {
		t.Errorf("the close took %s, want less than %s", waited, tsnode.CloseLimit)
	}
}

// No request that a node makes of itself leaves a connection behind, whether it was
// answered or ended before that. A close would wait for one that was not used yet.
func TestARequestOfTheNodesOwnLeavesNoConnection(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
	defer cancel()
	head, dir := tsnodetest.NewHead(t), t.TempDir()
	head.Enroll(t, ctx, dir)

	looked := make(chan struct{})
	restore := tsnode.WatchClosing(func(srv *tsnet.Server, closes func()) {
		defer close(looked)
		defer closes()
		client, err := srv.LocalClient()
		if err != nil {
			t.Error(err)
			return
		}
		var asked sync.WaitGroup
		for range 8 {
			asked.Go(func() {
				if _, err := client.Status(ctx); err != nil {
					t.Error(err)
				}
			})
			asked.Go(func() {
				ended, end := context.WithCancel(ctx)
				defer end()
				_, _ = client.Status(httptrace.WithClientTrace(ended, &httptrace.ClientTrace{GetConn: func(string) { end() }}))
			})
		}
		asked.Wait()
		left := connections(t, srv)
		for end := time.Now().Add(10 * time.Second); left > 0 && time.Now().Before(end); left = connections(t, srv) {
			time.Sleep(10 * time.Millisecond)
		}
		if left > 0 {
			t.Errorf("%d connections are left with no request on them", left)
		}
	})
	defer restore()

	node, err := tsnode.Up(ctx, tsnode.Options{ControlURL: head.URL, Hostname: "device", Dir: dir})
	if err != nil {
		t.Fatal(err)
	}
	node.Close()
	<-looked
}

// connections is how many connections the server holds that answers the node's
// requests of itself.
func connections(t *testing.T, srv *tsnet.Server) int {
	t.Helper()
	answers := *unexported[*http.Server](t, srv, "localAPIServer")
	mu := unexported[sync.Mutex](t, answers, "mu")
	mu.Lock()
	defer mu.Unlock()
	held := reflect.ValueOf(answers).Elem().FieldByName("activeConn")
	if !held.IsValid() {
		t.Fatal("net/http's server has no field activeConn")
	}
	return held.Len()
}
