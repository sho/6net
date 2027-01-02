package embedded

import (
	"context"
	"encoding/pem"
	"errors"
	"net/http/httptest"
	"net/netip"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/enroll"
	internal "github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
	"github.com/sho/6net/client/sixnet/exitcodes"
)

// An application whose enrollment, or whose identity, has another machine's address
// for the gateway sends it nothing. Join and Rejoin end with the caller's context, or
// after ReadyTimeout, and Join as its enrollment runs out.
func TestJoinAndRejoinSendNothingToAMachineTheNetworkDoesNotNameAsItsGateway(t *testing.T) {
	for _, c := range []struct {
		name               string
		rejoin             bool
		ready, runs, stops time.Duration
		code               int
	}{
		{"Join, until it is stopped", false, time.Minute, time.Hour, time.Second, 0},
		{"Join, until ReadyTimeout", false, time.Second, time.Hour, time.Minute, 0},
		{"Join, until the enrollment runs out", false, time.Minute, 0, time.Minute, exitcodes.MaterialExpired},
		{"Rejoin, until it is stopped", true, time.Minute, 0, time.Second, 0},
		{"Rejoin, until ReadyTimeout", true, time.Second, 0, time.Minute, 0},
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
			store := &internal.Store{Dir: t.TempDir()}
			opts := Options{StateDir: store.Dir, Hostname: "device", ReadyTimeout: c.ready}
			stopped, stop := context.WithTimeout(ctx, c.stops)
			defer stop()
			var node *Node
			var err error
			if c.rejoin {
				if err := store.SaveNode(internal.Node{NodeID: "6f1c2d3e-4a5b-4c6d-8e7f-a1b2c3d4e5f6", NodeCredential: "secret", LastRevision: internal.NoRevision,
					HeadURL: "https://head.example", Hostname: "device", GatewayAddr: g.At.Addr().String(), GatewayPort: 443, CAPEM: g.CA}); err != nil {
					t.Fatal(err)
				}
				node, _, err = Rejoin(stopped, opts)
			} else {
				node, _, err = Join(stopped, internal.Enrollment{
					EnrollmentID: "7a2d3e4f-5b6c-4d7e-9f8a-b2c3d4e5f6a7", PreauthKey: "key", Nonce: "nonce", HeadURL: "https://head.example",
					// A time is written down in whole seconds.
					ExpiresAt:   time.Now().Add(c.runs + time.Second).UTC().Format(time.RFC3339),
					GatewayAddr: g.At.Addr().String(), GatewayPort: 443, GatewayCA: g.CA,
				}, opts)
			}
			if node != nil {
				node.Close()
			}
			if own := c.stops < c.ready; (stopped.Err() != nil) != own && c.code == 0 {
				t.Errorf("the caller's context has ended: %v, want %t", stopped.Err(), own)
			}
			code, _ := exitcodes.Of(err)
			if !errors.Is(err, enroll.ErrGatewayUnconfirmed) || errors.Is(err, context.DeadlineExceeded) != (c.code == 0) || c.code != 0 && code != c.code {
				t.Errorf("it ended with %v (exit code %d)", err, code)
			}
			g.Silent()
			if _, err := store.LoadStatus(); !internal.IsNoStatus(err) {
				t.Errorf("a status is left after the wait: %v", err)
			}
		})
	}
}

// A device that is revoked while an application waits for its gateway is said to be, in
// the directory's status too.
func TestADeviceThatIsRevokedWhileItWaitsIsSaidToBe(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
	defer cancel()
	head := tsnodetest.NewHead(t)
	real := join
	t.Cleanup(func() { join = real })
	join = func(ctx context.Context, _ enroll.Env, _ func(string, ...any)) (*tsnode.Node, []netip.Addr, error) {
		node := head.Up(t, ctx, t.TempDir(), nil)
		own, err := node.AdoptAddresses(ctx)
		return node, own, err
	}
	shown := httptest.NewTLSServer(nil)
	defer shown.Close()
	store := &internal.Store{Dir: t.TempDir()}
	if err := store.SaveNode(internal.Node{NodeID: "6f1c2d3e-4a5b-4c6d-8e7f-a1b2c3d4e5f6", NodeCredential: "secret", LastRevision: internal.NoRevision,
		HeadURL: "https://head.example", Hostname: "device", GatewayAddr: "fd06:6e7:0:1::b", GatewayPort: 443,
		CAPEM: string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: shown.Certificate().Raw}))}); err != nil {
		t.Fatal(err)
	}
	done := make(chan error, 1)
	go func() {
		node, _, err := Rejoin(ctx, Options{StateDir: store.Dir, Hostname: "device", ReadyTimeout: time.Minute})
		if node != nil {
			node.Close()
		}
		done <- err
	}()
	for {
		if last, err := store.LoadStatus(); err == nil && last.State == internal.StateGatewayUnconfirmed {
			break
		}
		select {
		case err := <-done:
			t.Fatalf("Rejoin = %v with no gateway named", err)
		case <-time.After(10 * time.Millisecond):
		}
	}
	head.Answer(tsnodetest.NodeNotFound)
	if err := <-done; !errors.Is(err, ErrNodeRevoked) {
		t.Errorf("Rejoin = %v, want ErrNodeRevoked", err)
	}
	if last, err := store.LoadStatus(); err != nil || last.State != internal.StateRevoked {
		t.Errorf("the status = %+v, %v, want %s", last, err, internal.StateRevoked)
	}
}
