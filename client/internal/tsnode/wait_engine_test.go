package tsnode_test

import (
	"context"
	"errors"
	"sync/atomic"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
)

// With a real engine: a node that waits for an address stops when the wait
// says so. It is asked once, and Up ends as it does for a node that does not
// wait.
func TestUpStopsWaitingForAnAddressWhenTheWaitGivesUp(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
	defer cancel()
	head := tsnodetest.NewHead(t)
	dir := t.TempDir()
	head.Enroll(t, ctx, dir)
	head.NoAddress()

	var asked atomic.Int64
	node, err := tsnode.Up(ctx, tsnode.Options{
		ControlURL: head.URL, Hostname: "device", Dir: dir,
		NoAddress: func(context.Context) bool {
			// A wait that goes on after it gave up is ended here, and counted.
			if asked.Add(1) > 3 {
				cancel()
			}
			return false
		},
	})
	if err == nil {
		node.Close()
	}
	if !errors.Is(err, tsnode.ErrNoAddress) {
		t.Fatalf("Up = %v, want ErrNoAddress", err)
	}
	if got := asked.Load(); got != 1 {
		t.Fatalf("the wait was asked %d times, want once", got)
	}
}

// Only a netmap with no address is waited on. A node the head holds no longer
// is revoked, and is not asked whether it would wait for a place.
func TestUpDoesNotWaitForAnAddressWhenTheHeadHasRemovedTheNode(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
	defer cancel()
	head := tsnodetest.NewHead(t)
	head.Answer(tsnodetest.NodeNotFound)

	var asked atomic.Int64
	node, err := tsnode.Up(ctx, tsnode.Options{
		ControlURL: head.URL, AuthKey: "test", Dir: t.TempDir(),
		NoAddress: func(context.Context) bool {
			asked.Add(1)
			return false
		},
	})
	if err == nil {
		node.Close()
	}
	if !errors.Is(err, tsnode.ErrNodeRevoked) {
		t.Fatalf("Up = %v, want ErrNodeRevoked", err)
	}
	if got := asked.Load(); got != 0 {
		t.Fatalf("the wait was asked %d times of a node the head had removed, want never", got)
	}
}

// A node the head removes while the wait is inside one of its looks is
// revoked. The daemon's look lasts five seconds, so that is where a removal
// lands: the removal ends the look, and what Up answers is that the node was
// removed, not that it had no address, which a supervisor would start again
// from.
func TestUpIsRevokedWhenTheHeadRemovesTheNodeInsideALook(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 90*time.Second)
	defer cancel()
	head := tsnodetest.NewHead(t)
	dir := t.TempDir()
	head.Enroll(t, ctx, dir)
	head.NoAddress()

	var asked atomic.Int64
	var ended atomic.Bool
	node, err := tsnode.Up(ctx, tsnode.Options{
		ControlURL: head.URL, Hostname: "device", Dir: dir,
		NoAddress: func(look context.Context) bool {
			if asked.Add(1) == 1 {
				head.Answer(tsnodetest.NodeNotFound)
			}
			// A look longer than the test: nothing ends it but the removal.
			select {
			case <-look.Done():
				ended.Store(true)
				return false
			case <-time.After(2 * time.Minute):
				return true
			}
		},
	})
	if err == nil {
		node.Close()
	}
	if !errors.Is(err, tsnode.ErrNodeRevoked) || errors.Is(err, tsnode.ErrNoAddress) {
		t.Fatalf("Up = %v, want ErrNodeRevoked and not ErrNoAddress", err)
	}
	if got := asked.Load(); got != 1 || !ended.Load() {
		t.Fatalf("the wait was asked %d times and its look ended by the removal: %t; want one look, ended by it", got, ended.Load())
	}
}
