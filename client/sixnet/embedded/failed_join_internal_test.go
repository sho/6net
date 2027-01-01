package embedded

import (
	"context"
	"errors"
	"net/netip"
	"path/filepath"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/enroll"
	internal "github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/sixnet/state"
)

// Join and Rejoin answer state.ErrBusy, and bring no node up, while the engine of a
// join that failed is still closing in their directory. Once it is down the same
// call brings a node up again. An application tells by that error that it is to ask
// again.
func TestJoinAndRejoinAreBusyUntilTheEngineOfAFailedJoinIsDown(t *testing.T) {
	enrollment := internal.Enrollment{
		EnrollmentID: "00000000-0000-4000-8000-0000000000e1", Nonce: "nonce", PreauthKey: "key", HeadURL: "https://head.example",
		ExpiresAt: time.Now().Add(time.Hour).Format(time.RFC3339), GatewayAddr: "fd06:6e7:0:2::1", GatewayPort: 443, GatewayCA: "ca",
	}
	for name, bring := range map[string]func(dir string) error{
		"Join": func(dir string) error {
			_, _, err := Join(t.Context(), enrollment, Options{StateDir: dir, Hostname: "device"})
			return err
		},
		"Rejoin": func(dir string) error {
			_, _, err := Rejoin(t.Context(), Options{StateDir: dir})
			return err
		},
	} {
		t.Run(name, func(t *testing.T) {
			dir, err := filepath.EvalSymlinks(t.TempDir())
			if err != nil {
				t.Fatal(err)
			}
			if name == "Rejoin" {
				identityIn(t, dir)
			}
			real := join
			t.Cleanup(func() { join = real })
			ending, joins := make(chan struct{}), 0
			first, next := errors.New("the node did not come up"), errors.New("the next node was brought up")
			join = func(context.Context, enroll.Env, func(string, ...any)) (*tsnode.Node, []netip.Addr, error) {
				if joins++; joins > 1 {
					return nil, nil, next
				}
				return nil, nil, tsnode.SeamedGivenUp(first, func() { <-ending }, time.Millisecond)
			}

			if err := bring(dir); !errors.Is(err, first) || errors.Is(err, state.ErrBusy) {
				t.Fatalf("%s = %v, want what the join ended with", name, err)
			}
			if err := bring(dir); !errors.Is(err, state.ErrBusy) || joins != 1 {
				t.Errorf("%s beside the engine of the last = %v after %d joins, want state.ErrBusy after one", name, err, joins)
			}
			close(ending)
			for end := time.Now().Add(10 * time.Second); ; time.Sleep(time.Millisecond) {
				if err = bring(dir); !errors.Is(err, state.ErrBusy) || time.Now().After(end) {
					break
				}
			}
			if !errors.Is(err, next) || joins != 2 {
				t.Errorf("%s once that engine was down = %v after %d joins, want the next node to be brought up", name, err, joins)
			}
		})
	}
}
