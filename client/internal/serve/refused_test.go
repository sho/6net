package serve

import (
	"context"
	"testing"

	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/refusedtest"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
)

// heads is the head that the refused node is one of.
var heads = refusedtest.Heads{
	New: func(t *testing.T) (refusedtest.Head, string) {
		head := tsnodetest.NewHead(t)
		return head, head.URL
	},
	NotFound: tsnodetest.NodeNotFound, Outage: tsnodetest.Outages()["502"],
}

func TestADaemonThatItsGatewayRefusesEndsOnlyWhereItIsRevoked(t *testing.T) {
	refusedtest.Stay(t, heads, func(ctx context.Context, t *testing.T, r *refusedtest.Refused) error {
		deps := Default(nil)
		deps.Join = func(context.Context, enroll.Env, func(context.Context) bool) (Session, error) {
			return Session{Node: r.Node, Addresses: r.Own}, nil
		}
		deps.Attend = func(ctx context.Context, opts Options, a Attendance) error {
			return runDaemon(ctx, opts, a, func(string, ...any) {}, always(r.Dial), reportTicks{})
		}
		return Run(ctx, Options{StateDir: r.Store.Dir}, deps)
	})
}
