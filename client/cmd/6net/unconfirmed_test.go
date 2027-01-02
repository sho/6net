package main

import (
	"bytes"
	"context"
	"errors"
	"net/netip"
	"strings"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/overlayhttp"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
)

// `6net login` on a machine with no identity holds what the accounts service gives it
// for the gateway to what the network names, says to the person that it waits, and
// ends when they stop it or when the enrollment runs out.
func TestALoginSendsNothingToAMachineTheNetworkDoesNotNameAsItsGateway(t *testing.T) {
	for _, c := range []struct {
		name  string
		runs  time.Duration
		stops time.Duration
		code  int
	}{
		{"until it is stopped", time.Hour, time.Second, 0},
		{"until the enrollment runs out", 0, 20 * time.Second, exitcodes.MaterialExpired},
	} {
		t.Run(c.name, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
			defer cancel()
			g := tsnodetest.GivenAnother(t, ctx)
			real := joinOnce
			t.Cleanup(func() { joinOnce = real })
			joinOnce = func(context.Context, enroll.Env, func(string, ...any)) (*tsnode.Node, []netip.Addr, error) {
				return g.Node, g.Own, nil
			}
			store := &state.Store{Dir: t.TempDir()}
			env, err := enroll.EnvFromEnrollment(state.Enrollment{
				EnrollmentID: "enr-1", PreauthKey: "key", Nonce: "nonce", HeadURL: "https://head.example",
				// In whole seconds, and more than one, so that it waits at all.
				ExpiresAt:   time.Now().Add(c.runs + 2*time.Second).UTC().Format(time.RFC3339),
				GatewayAddr: g.At.Addr().String(), GatewayPort: 443, GatewayCA: g.CA,
			}, enroll.EnrollmentOptions{StateDir: store.Dir, Hostname: "my-laptop"})
			if err != nil {
				t.Fatal(err)
			}
			short, stop := context.WithTimeout(ctx, c.stops)
			defer stop()
			var stderr bytes.Buffer
			_, err = defaultJoinAndExchange(short, env, store, &stderr)
			code, _ := exitcodes.Of(err)
			if !errors.Is(err, enroll.ErrGatewayUnconfirmed) || errors.Is(err, context.DeadlineExceeded) != (c.code == 0) || c.code != 0 && code != c.code {
				t.Errorf("the login ended with %v (exit code %d)", err, code)
			}
			if n := strings.Count(stderr.String(), overlayhttp.WaitingForGateway+"\n"); n != 1 {
				t.Errorf("the person was told %d times that it waits, want once:\n%s", n, stderr.String())
			}
			g.Silent()
			if _, err := store.LoadNode(); !state.IsNotEnrolled(err) {
				t.Errorf("the machine has an identity: %v", err)
			}
			if _, err := store.LoadStatus(); !state.IsNoStatus(err) {
				t.Errorf("a status is left after the wait: %v", err)
			}
		})
	}
}
