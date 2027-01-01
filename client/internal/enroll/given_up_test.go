package enroll

import (
	"context"
	"errors"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/tsnode"
)

// The error of a join says when its engine is down, whether the node did not come
// up or came up and has no address to adopt, and with the exit code it calls for.
func TestAJoinThatFailsSaysWhenItsEngineIsDown(t *testing.T) {
	for name, c := range map[string]struct {
		up   func(closeEngine func()) (*tsnode.Node, error)
		code int
	}{
		"a node that the head no longer knows": {func(closeEngine func()) (*tsnode.Node, error) {
			return nil, tsnode.SeamedGivenUp(tsnode.ErrRejoinRefused, closeEngine, time.Millisecond)
		}, exitcodes.EnrollRefused},
		"a node whose addresses cannot be read": {func(closeEngine func()) (*tsnode.Node, error) {
			return tsnode.SeamedClosing(closeEngine, time.Millisecond), nil
		}, 0},
	} {
		t.Run(name, func(t *testing.T) {
			ending := make(chan struct{})
			real := up
			t.Cleanup(func() { up = real })
			up = func(context.Context, tsnode.Options) (*tsnode.Node, error) { return c.up(func() { <-ending }) }

			_, _, err := Join(t.Context(), Env{StateDir: t.TempDir()}, nil)
			if err == nil {
				t.Fatal("Join gave a node")
			}
			if code, _ := exitcodes.Of(err); code != c.code {
				t.Errorf("Join = %v with the exit code %d, want %d", err, code, c.code)
			}
			if c.code != 0 && !errors.Is(err, tsnode.ErrRejoinRefused) {
				t.Errorf("Join = %v, want ErrRejoinRefused", err)
			}
			down := make(chan struct{})
			tsnode.AfterFailed(err, func() { close(down) })
			select {
			case <-down:
				t.Fatal("the engine was taken for down while it was closing")
			case <-time.After(50 * time.Millisecond):
			}
			close(ending)
			select {
			case <-down:
			case <-time.After(10 * time.Second):
				t.Fatal("never told that the engine was down")
			}
		})
	}
}
