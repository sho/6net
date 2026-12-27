package tsnode_test

import (
	"context"
	"errors"
	"net/http"
	"net/netip"
	"slices"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
)

// A real engine over a real Noise session: an outage of any kind is waited
// out, and the head's own answer raises the signal. The engine is then closed
// from another goroutine while ipnlocal is still inside the log callback, with
// its mutex held.
func TestRevokedByTheHeadAndNotByAnOutage(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
	defer cancel()
	head := tsnodetest.NewHead(t)

	var node *tsnode.Node
	ready, closed := make(chan struct{}), make(chan struct{})
	var closing bool
	node = head.Up(t, ctx, t.TempDir(), func(format string, _ ...any) {
		if format != "Received error: %v" {
			return
		}
		<-ready
		select {
		case <-node.Revoked():
		default:
			return
		}
		if !closing {
			closing = true
			go func() { defer close(closed); node.Close() }()
			time.Sleep(100 * time.Millisecond) // let Close reach the mutex
		}
	})
	close(ready)

	for name, outage := range tsnodetest.Outages() {
		head.Fails(t, 2, outage)
		select {
		case <-node.Revoked():
			t.Fatalf("%s was read as a revocation", name)
		default:
		}
	}
	// The node is still the head's, and comes back.
	head.Answer(nil)
	if _, err := node.Addresses(ctx); err != nil {
		t.Fatal(err)
	}

	head.Answer(tsnodetest.NodeNotFound)
	for what, done := range map[string]<-chan struct{}{"signal": node.Revoked(), "close": closed} {
		select {
		case <-done:
		case <-ctx.Done():
			t.Fatalf("no %s after the head's answer", what)
		}
	}
}

// A rejoin whose polls are answered 404 by something that is not the head
// saying the node is gone. The library goes to NeedsLogin on every 404 (since
// upstream v1.106.0) and leaves it at the next netmap; a rejoin that read that
// state as the head asking for a login would tell an operator to throw a good
// identity away.
func TestARejoinWaitsOutA404ThatIsNotTheHeads(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 90*time.Second)
	defer cancel()
	head := tsnodetest.NewHead(t)
	dir := t.TempDir()
	head.Enroll(t, ctx, dir)

	// Each 404 takes its time, so the wait for Running is watching the
	// backend's state by the time the first one lands.
	late := func(w http.ResponseWriter, r *http.Request) {
		select {
		case <-time.After(2 * time.Second):
		case <-r.Context().Done():
		}
		http.NotFound(w, r)
	}
	head.Answer(late)
	type result struct {
		node *tsnode.Node
		err  error
	}
	up := make(chan result, 1)
	go func() {
		node, err := tsnode.Up(ctx, tsnode.Options{ControlURL: head.URL, Hostname: "device", Dir: dir})
		up <- result{node, err}
	}()

	head.Fails(t, 3, late)
	select {
	case got := <-up:
		if got.err == nil {
			got.node.Close()
		}
		t.Fatalf("Up ended while the polls were answered 404: %v", got.err)
	default:
	}

	head.Answer(nil)
	got := <-up
	if got.err != nil {
		t.Fatalf("Up = %v, want the node once the head answers again", got.err)
	}
	defer got.node.Close()
	if held, err := got.node.Addresses(ctx); err != nil || len(held) == 0 {
		t.Fatalf("Addresses = %v, %v", held, err)
	}
}

// A head that takes the registration and then holds no such node. Without the
// signal Up would wait for a netmap that is never sent.
func TestUpEndsWhenTheFirstPollIsRefused(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
	defer cancel()
	head := tsnodetest.NewHead(t)
	head.Answer(tsnodetest.NodeNotFound)

	_, err := tsnode.Up(ctx, tsnode.Options{ControlURL: head.URL, AuthKey: "test", Dir: t.TempDir()})
	if !errors.Is(err, tsnode.ErrNodeRevoked) {
		t.Fatalf("Up = %v, want ErrNodeRevoked", err)
	}
}

// A rejoin hears from the head before it is up, even with a netmap cached by an
// earlier run. Forgetting that netmap leaves the identity alone: once the head
// holds the node again, the same directory comes back with the same address.
func TestUpDoesNotRejoinOnACachedNetmap(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
	defer cancel()
	head := tsnodetest.NewHead(t)
	dir := t.TempDir()
	head.Enroll(t, ctx, dir)
	rejoin := tsnode.Options{ControlURL: head.URL, Hostname: "device", Dir: dir}

	addresses := func() []netip.Addr {
		t.Helper()
		node, err := tsnode.Up(ctx, rejoin)
		if err != nil {
			t.Fatal(err)
		}
		defer node.Close()
		held, err := node.Addresses(ctx)
		if err != nil {
			t.Fatal(err)
		}
		return held
	}
	before := addresses()

	head.Enroll(t, ctx, dir) // cached again
	head.Answer(tsnodetest.LateNodeNotFound)
	if node, err := tsnode.Up(ctx, rejoin); !errors.Is(err, tsnode.ErrNodeRevoked) {
		if err == nil {
			node.Close()
		}
		t.Fatalf("Up = %v, want ErrNodeRevoked", err)
	}

	head.Answer(nil)
	if after := addresses(); !slices.Equal(after, before) {
		t.Fatalf("came back as %v, was %v", after, before)
	}
}
