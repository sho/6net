package attach

import (
	"context"
	"errors"
	"fmt"
	"net/netip"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/overlayhttp"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
)

// Where no daemon runs, a command that brings up a device that has applied no config
// document, and has another machine's address for the gateway, sends that machine
// neither the credential nor the enrollment. It says that it waits. A device that has
// applied one goes to the address it has from that.
func TestAnAttachSendsNothingToAMachineTheNetworkDoesNotNameAsItsGateway(t *testing.T) {
	for _, c := range []struct {
		name     string
		revision int64
		runs     time.Duration
		waits    bool
		code     int
	}{
		{"until it is stopped", state.NoRevision, time.Hour, true, 0},
		{"until the enrollment runs out", state.NoRevision, 0, true, exitcodes.MaterialExpired},
		{"with a document", 3, time.Hour, false, 0},
	} {
		t.Run(c.name, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
			defer cancel()
			g := tsnodetest.GivenAnother(t, ctx)
			real := join
			t.Cleanup(func() { join = real })
			join = func(context.Context, enroll.Env, func(string, ...any)) (*tsnode.Node, []netip.Addr, error) {
				return g.Node, g.Own, nil
			}
			store := joined(t)
			here := identity()
			here.GatewayAddr, here.LastRevision = g.At.Addr().String(), c.revision
			if err := store.SaveNode(here); err != nil {
				t.Fatal(err)
			}
			brought := enrollment()
			// In whole seconds, and more than one, so that it waits at all.
			brought.ExpiresAt = time.Now().Add(c.runs + 2*time.Second).UTC().Format(time.RFC3339)
			stops := 2 * time.Second
			if c.code != 0 {
				stops = 20 * time.Second
			}
			short, stop := context.WithTimeout(ctx, stops)
			defer stop()
			var said []string
			_, err := Run(short, Options{Dir: store.Dir, NodeID: nodeID, Enrollment: brought, Via: state.ViaEnrollment,
				Say: func(format string, args ...any) { said = append(said, fmt.Sprintf(format, args...)) }}, Default(nil))
			code, _ := exitcodes.Of(err)
			if err == nil || errors.Is(err, enroll.ErrGatewayUnconfirmed) != c.waits || c.code != 0 && code != c.code {
				t.Errorf("Run = %v (exit code %d)", err, code)
			}
			if c.waits {
				g.Silent()
				if len(said) != 1 || said[0] != overlayhttp.WaitingForGateway {
					t.Errorf("it said %q, want that it waits", said)
				}
			} else if g.Spoken() == 0 || len(said) != 0 {
				t.Errorf("the gateway it has from its document was spoken to %d times, and it said %q", g.Spoken(), said)
			}
			if after, err := store.LoadNode(); err != nil || after != here {
				t.Errorf("the identity changed: %+v, %v", after, err)
			}
			if _, err := store.LoadStatus(); !state.IsNoStatus(err) {
				t.Errorf("a status is left after the wait: %v", err)
			}
		})
	}
}
