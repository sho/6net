package egress

import (
	"context"
	"errors"
	"fmt"
	"net/netip"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/enroll"
	internal "github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
	"github.com/sho/6net/client/sixnet/exitcodes"
)

// A relay and a proxy that are given another machine's address for the gateway send
// it neither their enrollment nor their credential. The wait ends with the caller's
// context, or as what they were given to enroll with runs out, where they are told.
func TestTheModesSendNothingToAMachineTheNetworkDoesNotNameAsItsGateway(t *testing.T) {
	for name, run := range map[string]func(context.Context, Env) error{
		"RunRelay": func(ctx context.Context, env Env) error { return RunRelay(ctx, RelayOptions{Env: env}) },
		"RunProxy": func(ctx context.Context, env Env) error {
			return RunProxy(ctx, ProxyOptions{Env: env, ListenAddr: "127.0.0.1:0"})
		},
	} {
		for _, c := range []struct {
			name               string
			identity, runsOut  bool
			stops, otherwiseIs error
			code               int
		}{
			{"the nonce", false, false, context.DeadlineExceeded, nil, 0},
			{"the nonce, which runs out", false, true, nil, context.DeadlineExceeded, exitcodes.MaterialExpired},
			{"the credential", true, false, context.DeadlineExceeded, nil, 0},
			// What it was given to enroll with is spent, and its end is nothing.
			{"the credential, where the enrollment ran out", true, true, context.DeadlineExceeded, nil, 0},
			{"the credential, until the required filter is lost", true, false, enroll.ErrIngressFilterLost, context.DeadlineExceeded, 0},
		} {
			t.Run(name+", "+c.name, func(t *testing.T) {
				ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
				defer cancel()
				g := tsnodetest.GivenAnother(t, ctx)
				join := joinOverlay
				t.Cleanup(func() { joinOverlay = join })
				joinOverlay = func(context.Context, enroll.Env, func(string, ...any), func(string, ...any)) (*tsnode.Node, []netip.Addr, error) {
					return g.Node, g.Own, nil
				}
				if c.stops == enroll.ErrIngressFilterLost {
					watch := untilIngressLost
					t.Cleanup(func() { untilIngressLost = watch })
					untilIngressLost = func(ctx context.Context, _ *tsnode.Node, _ bool) (context.Context, func()) {
						ctx, lost := context.WithCancelCause(ctx)
						lost(fmt.Errorf("%w: its table is gone", enroll.ErrIngressFilterLost))
						return ctx, func() {}
					}
				}
				env := Env{StateDir: t.TempDir(), Hostname: "box", HeadURL: "https://head.example", EnrollmentID: "enr-1", Nonce: "nonce", GatewayAddr: g.At, GatewayCA: g.CA}
				if c.runsOut {
					env.ExpiresAt = time.Now().Add(300 * time.Millisecond)
				}
				store := &internal.Store{Dir: env.StateDir}
				if c.identity {
					if err := store.SaveNode(internal.Node{NodeID: "node-1", NodeCredential: "cred", LastRevision: internal.NoRevision, HeadURL: env.HeadURL, Hostname: "box",
						GatewayAddr: g.At.Addr().String(), GatewayPort: 443, CAPEM: g.CA}); err != nil {
						t.Fatal(err)
					}
				}
				within := time.Second
				if c.runsOut {
					within = 7 * time.Second // A wait goes on for five at the least.
				}
				short, stop := context.WithTimeout(ctx, within)
				defer stop()
				err := run(short, env)
				code, _ := exitcodes.Of(err)
				if !errors.Is(err, enroll.ErrGatewayUnconfirmed) || c.stops != nil && !errors.Is(err, c.stops) || c.otherwiseIs != nil && errors.Is(err, c.otherwiseIs) || c.code != 0 && code != c.code {
					t.Errorf("%s = %v (exit code %d)", name, err, code)
				}
				g.Silent()
				if _, err := store.LoadStatus(); !internal.IsNoStatus(err) {
					t.Errorf("a status is left after the wait: %v", err)
				}
			})
		}
	}
}
