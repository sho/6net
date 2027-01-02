package enroll

import (
	"context"
	"errors"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
)

// In interface mode the engine comes up whether or not the head has given
// the node an address, so Up does not fail and does no waiting: the join
// finds a node with no address and waits there, asking the same question.
//
// Interface mode needs root, which no test job here has. This is the same
// engine in userspace, brought up with an address that the head then takes
// away, and handed to the join as what Up returned.
func TestJoinOrWaitWaitsOnANodeThatCameUpWithNoAddress(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 90*time.Second)
	defer cancel()
	head := tsnodetest.NewHead(t)
	node := head.Up(t, ctx, t.TempDir(), nil)

	without := func() {
		t.Helper()
		head.TakeAddress(t)
		for deadline := time.Now().Add(20 * time.Second); ; time.Sleep(20 * time.Millisecond) {
			if addresses, err := node.Addresses(ctx); err == nil && len(addresses) == 0 {
				return
			}
			if time.Now().After(deadline) {
				t.Fatal("the node kept its address after the head took it away")
			}
		}
	}
	standIn := func(wait bool) {
		t.Helper()
		real := up
		t.Cleanup(func() { up = real })
		up = func(_ context.Context, opts tsnode.Options) (*tsnode.Node, error) {
			if (opts.NoAddress != nil) != wait {
				t.Errorf("the engine was told to wait: %t, want %t", opts.NoAddress != nil, wait)
			}
			return node, nil
		}
	}

	// Asked to wait, it does, and goes on once the head gives the address.
	without()
	standIn(true)
	var looks atomic.Int64
	joined, addresses, err := JoinOrWait(ctx, Env{HeadURL: head.URL, StateDir: t.TempDir()}, nil, func(look context.Context) bool {
		if looks.Add(1) == 3 {
			head.Address(t)
		}
		select {
		case <-look.Done():
			return false
		case <-time.After(50 * time.Millisecond):
			return true
		}
	})
	if err != nil || joined != node || len(addresses) == 0 {
		t.Fatalf("join = %v, %v, %v; want the node with the address the head gave it", joined, addresses, err)
	}
	if got := looks.Load(); got < 3 {
		t.Fatalf("the join looked %d times, and the head gave the address on the third", got)
	}

	// A wait that gives up ends the join with no address, as it always was.
	without()
	looks.Store(0)
	_, _, err = JoinOrWait(ctx, Env{HeadURL: head.URL, StateDir: t.TempDir()}, nil, func(context.Context) bool {
		looks.Add(1)
		return false
	})
	if !errors.Is(err, tsnode.ErrNoAddress) || looks.Load() != 1 {
		t.Fatalf("join = %v after %d look(s), want ErrNoAddress after one", err, looks.Load())
	}
}

// A panic that passes through a join whose node is up, here one of the caller's own
// wait, finds the node closed: nobody else has it to close.
func TestAPanicThatPassesThroughAJoinFindsTheNodeClosed(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 90*time.Second)
	defer cancel()
	head, dir := tsnodetest.NewHead(t), t.TempDir()
	head.Enroll(t, ctx, dir)
	node := head.Up(t, ctx, dir, nil)
	head.TakeAddress(t)
	for deadline := time.Now().Add(20 * time.Second); ; time.Sleep(20 * time.Millisecond) {
		if addresses, err := node.Addresses(ctx); err == nil && len(addresses) == 0 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("the node kept its address after the head took it away")
		}
	}
	real := up
	t.Cleanup(func() { up = real })
	up = func(context.Context, tsnode.Options) (*tsnode.Node, error) { return node, nil }

	defer func() {
		if got := recover(); got != "the caller's own" {
			t.Errorf("what came through the join was %v, want the panic as it was", got)
		}
		if _, err := node.Addresses(ctx); err == nil {
			t.Error("the node was still up when the panic came through")
		}
	}()
	_, _, err := JoinOrWait(ctx, Env{HeadURL: head.URL, StateDir: t.TempDir()}, nil, func(context.Context) bool {
		panic("the caller's own")
	})
	t.Fatalf("the join returned (%v)", err)
}

// It waits no longer than CloseLimit for that, also for a node with an interface,
// whose Close waits for as long as it takes.
// AfterClosing waits for that engine.
func TestAPanicThatPassesThroughAJoinIsNotKeptByAnEngineThatDoesNotClose(t *testing.T) {
	for name, within := range map[string]time.Duration{"userspace": 10 * time.Millisecond, "an interface": 0} {
		t.Run(name, func(t *testing.T) { panicsOverAnEngine(t, within) })
	}
}

func panicsOverAnEngine(t *testing.T, within time.Duration) {
	dir, closing, ending := t.TempDir(), make(chan struct{}), make(chan struct{})
	end := sync.OnceFunc(func() { close(ending) })
	defer end()
	node := tsnode.SeamedPlaceless(tsnode.SeamedClosing(func() { close(closing); <-ending }, within))
	real := up
	t.Cleanup(func() { up = real })
	up = func(context.Context, tsnode.Options) (*tsnode.Node, error) { return node, nil }

	through := make(chan any, 1)
	go func() {
		defer func() { through <- recover() }()
		_, _, err := JoinOrWait(t.Context(), Env{StateDir: dir}, nil, func(context.Context) bool {
			panic("the caller's own")
		})
		t.Errorf("the join returned (%v)", err)
	}()
	select {
	case got := <-through:
		if got != "the caller's own" {
			t.Errorf("what came through the join was %v, want the panic as it was", got)
		}
	case <-time.After(tsnode.CloseLimit + 20*time.Second):
		t.Fatal("the panic never came through")
	}
	select {
	case <-closing:
	default:
		t.Error("the node was not closed")
	}

	elsewhere := false
	AfterClosing(t.TempDir(), func() { elsewhere = true })
	if !elsewhere {
		t.Error("another directory is kept too")
	}
	down := make(chan struct{})
	AfterClosing(dir, func() { close(down) })
	select {
	case <-down:
		t.Fatal("the engine was taken for down while it was closing")
	case <-time.After(50 * time.Millisecond):
	}
	end()
	select {
	case <-down:
	case <-time.After(10 * time.Second):
		t.Fatal("never told that the engine was down")
	}
	now := false
	AfterClosing(dir, func() { now = true })
	if !now {
		t.Error("with the engine down the directory is still kept")
	}
}
