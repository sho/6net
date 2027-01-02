package embedded

import (
	"context"
	"testing"
	"time"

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

func TestANodeThatItsGatewayRefusesEndsOnlyWhereItIsRevoked(t *testing.T) {
	refusedtest.Stay(t, heads, func(ctx context.Context, t *testing.T, r *refusedtest.Refused) error {
		stored, base, hop, err := r.Reach()
		if err != nil {
			return err
		}
		n, _, err := startNode(ctx, r.Node, r.Own, stored, r.Store, base, hop, time.Now(), 0, 0, 30*time.Second, func(string, ...any) {}, nil)
		if err != nil {
			return err
		}
		defer n.Close()
		select {
		case err := <-n.Ended():
			return err
		case <-ctx.Done():
			return ctx.Err()
		}
	})
}
