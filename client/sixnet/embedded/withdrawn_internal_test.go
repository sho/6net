package embedded

import (
	"context"
	"errors"
	"net/netip"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
)

// Options.LeaveWithdrawnOpen reaches the node, set and unset, by Join and by
// Rejoin: an entry point that dropped it would close connections on a caller
// who asked that they be left, or leave them on one who did not.
func TestJoinAndRejoinBringTheNodeUpWithTheOptionAsItWasGiven(t *testing.T) {
	real := join
	defer func() { join = real }()
	var got []bool
	stop := errors.New("far enough")
	join = func(_ context.Context, env enroll.Env, _ func(string, ...any)) (*tsnode.Node, []netip.Addr, error) {
		got = append(got, env.LeaveWithdrawnOpen)
		return nil, nil, stop
	}

	enrollment := state.Enrollment{EnrollmentID: "enrollment", PreauthKey: "key", Nonce: "nonce", HeadURL: "https://head.example",
		ExpiresAt: time.Now().Add(10 * time.Minute).UTC().Format(time.RFC3339), GatewayAddr: "fd06:6e7:0:2::1", GatewayPort: 443}
	stored := state.Node{NodeID: "phone-1", NodeCredential: "cred", HeadURL: "https://head.example", Hostname: "iphone",
		LastRevision: state.NoRevision, GatewayAddr: "fd06:6e7:0:2::1", GatewayPort: 443}

	for _, leave := range []bool{false, true} {
		got = nil
		if _, _, err := Join(t.Context(), enrollment, Options{StateDir: t.TempDir(), Hostname: "iphone", LeaveWithdrawnOpen: leave}); !errors.Is(err, stop) {
			t.Fatalf("Join did not reach the node: %v", err)
		}
		dir := t.TempDir()
		if err := (&state.Store{Dir: dir}).SaveNode(stored); err != nil {
			t.Fatal(err)
		}
		if _, _, err := Rejoin(t.Context(), Options{StateDir: dir, Hostname: "iphone", LeaveWithdrawnOpen: leave}); !errors.Is(err, stop) {
			t.Fatalf("Rejoin did not reach the node: %v", err)
		}
		if len(got) != 2 || got[0] != leave || got[1] != leave {
			t.Errorf("with the option %t, Join and Rejoin brought the node up with %v", leave, got)
		}
	}
}
