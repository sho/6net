package join

import (
	"context"
	"errors"
	"net/netip"
	"testing"

	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/sixnet"
	"github.com/sho/6net/client/sixnet/exitcodes"
)

// A program that runs its node through this package is told by the same value
// as Client.Run's that the engine's state holds no identity to start on, and
// not to try again.
func TestAStartWithNoIdentityInTheEnginesStateIsReturned(t *testing.T) {
	was := joinOverlay
	t.Cleanup(func() { joinOverlay = was })
	joinOverlay = func(context.Context, enroll.Env, func(string, ...any), func(string, ...any)) (*tsnode.Node, []netip.Addr, error) {
		return nil, nil, exitcodes.Wrap(exitcodes.EnrollRefused, tsnode.ErrEngineState)
	}
	err := Run(t.Context(), Options{Env: Env{HeadURL: "https://head.example", StateDir: t.TempDir(), Hostname: "box", Interface: true}})
	if !errors.Is(err, sixnet.ErrEngineState) {
		t.Fatalf("Run = %v, want sixnet.ErrEngineState", err)
	}
	if code, fatal := exitcodes.Of(err); !fatal || code != exitcodes.EnrollRefused {
		t.Errorf("its code is (%d, %t), want (%d, true)", code, fatal, exitcodes.EnrollRefused)
	}
}
