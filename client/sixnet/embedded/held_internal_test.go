package embedded

import (
	"context"
	"encoding/json"
	"encoding/pem"
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/enroll"
	internal "github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
	"github.com/sho/6net/client/sixnet/exitcodes"
	"github.com/sho/6net/client/sixnet/state"
)

// identityIn writes an identity Rejoin would bring up.
func identityIn(t *testing.T, dir string) {
	t.Helper()
	if err := (&internal.Store{Dir: dir}).SaveNode(internal.Node{
		NodeID: "6f1c2d3e-4a5b-4c6d-8e7f-a1b2c3d4e5f6", NodeCredential: "secret",
		Origin: "https://control.example", HeadURL: "https://head.example", Hostname: "device",
		GatewayAddr: "fd06:6e7:0:2::1", GatewayPort: 443, CAPEM: "ca",
	}); err != nil {
		t.Fatal(err)
	}
}

// Join and Rejoin on a state directory something else holds end busy, with
// the exported error and the code a supervisor starts again on, and bring
// no node up: there is no head here to bring one up against, and neither
// gets as far as looking for one.
func TestJoinAndRejoinOnAHeldStateDirectoryEndBusy(t *testing.T) {
	// Neither waits for a directory that is held. One that did not find it
	// held would go looking for a head that is not there: it is given ten
	// seconds, so that it fails here by saying so.
	ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
	defer cancel()
	for name, bring := range map[string]func(dir string) (*Node, error){
		"Rejoin": func(dir string) (*Node, error) {
			identityIn(t, dir)
			node, _, err := Rejoin(ctx, Options{StateDir: dir})
			return node, err
		},
		"Join": func(dir string) (*Node, error) {
			node, _, err := Join(ctx, internal.Enrollment{
				Origin: "https://control.example", EnrollmentID: "7a2d3e4f-5b6c-4d7e-9f8a-b2c3d4e5f6a7", PreauthKey: "key", Nonce: "nonce",
				HeadURL: "https://head.example", ExpiresAt: "2999-01-01T00:00:00Z",
				GatewayAddr: "fd06:6e7:0:2::1", GatewayPort: 443, GatewayCA: "ca",
			}, Options{StateDir: dir, Hostname: "device"})
			return node, err
		},
	} {
		t.Run(name, func(t *testing.T) {
			base, err := filepath.EvalSymlinks(t.TempDir())
			if err != nil {
				t.Fatal(err)
			}
			dir := filepath.Join(base, "state")
			if err := os.Mkdir(dir, 0o700); err != nil {
				t.Fatal(err)
			}
			// The holder is a command that names the directory by its plain
			// path, and the application names it through a link.
			link := filepath.Join(base, "link")
			if err := os.Symlink(dir, link); err != nil {
				t.Fatal(err)
			}
			held := make(chan struct{})
			done := make(chan error, 1)
			go func() {
				done <- internal.Exclusive(dir, func(*internal.Store) error {
					node, err := bring(link)
					if node != nil {
						node.Close()
					}
					close(held)
					return err
				})
			}()
			select {
			case <-held:
			case <-time.After(30 * time.Second):
				t.Fatalf("%s on a directory that is held was still going after 30s: it did not find the directory held", name)
			}
			err = <-done
			if !errors.Is(err, state.ErrBusy) {
				t.Fatalf("%s = %v, want state.ErrBusy", name, err)
			}
			if code, typed := exitcodes.Of(err); !typed || code != 75 || exitcodes.Temporary != 75 {
				t.Errorf("the exit code is %d (typed %v), want 75", code, typed)
			}
			if _, err := os.Lstat(filepath.Join(dir, internal.TSNetDir)); !errors.Is(err, os.ErrNotExist) {
				t.Errorf("an engine's state was made in a directory that is held: %v", err)
			}
		})
	}
}

// A Join or Rejoin that fails lets the directory go. The next one, in the
// same program, is not refused for the one before: it is not busy.
func TestAJoinThatFailsLetsTheStateDirectoryGo(t *testing.T) {
	// Each is given a context that has ended, and fails with the directory
	// taken and no node up.
	ended, cancel := context.WithCancel(t.Context())
	cancel()
	for name, bring := range map[string]func(dir string) (*Node, error){
		"Rejoin": func(dir string) (*Node, error) {
			node, _, err := Rejoin(ended, Options{StateDir: dir})
			return node, err
		},
		"Join": func(dir string) (*Node, error) {
			node, _, err := Join(ended, internal.Enrollment{
				Origin: "https://control.example", EnrollmentID: "7a2d3e4f-5b6c-4d7e-9f8a-b2c3d4e5f6a7", PreauthKey: "key", Nonce: "nonce",
				HeadURL: "https://head.example", ExpiresAt: "2999-01-01T00:00:00Z",
				GatewayAddr: "fd06:6e7:0:2::1", GatewayPort: 443, GatewayCA: "ca",
			}, Options{StateDir: dir, Hostname: "device"})
			return node, err
		},
	} {
		t.Run(name, func(t *testing.T) {
			dir, err := filepath.EvalSymlinks(t.TempDir())
			if err != nil {
				t.Fatal(err)
			}
			identityIn(t, dir)
			for _, which := range []string{"the first", "the second, after one that failed"} {
				node, err := bring(dir)
				if node != nil {
					node.Close()
				}
				if err == nil {
					t.Fatalf("%s: a node came up on a context that had ended", which)
				}
				if errors.Is(err, state.ErrBusy) || strings.Contains(err.Error(), "in use") {
					t.Fatalf("%s = %v: the directory was still held by the one before", which, err)
				}
			}
			release, err := internal.Occupy(dir)
			if err != nil {
				t.Fatalf("after two that failed the directory is not free: %v", err)
			}
			release()
		})
	}
}

// A Join or Rejoin that fails with its node up holds the directory until that
// node's engine is down, as Close does: the next one, in the same program, is
// not to start a second engine beside it.
func TestAJoinThatFailsWithItsNodeUpHoldsTheStateDirectoryUntilTheEngineIsDown(t *testing.T) {
	real := join
	defer func() { join = real }()
	certified := httptest.NewTLSServer(nil)
	ca := string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: certified.Certificate().Raw}))
	certified.Close()

	enrollment := func(ca string) internal.Enrollment {
		return internal.Enrollment{
			Origin: "https://control.example", EnrollmentID: "7a2d3e4f-5b6c-4d7e-9f8a-b2c3d4e5f6a7", PreauthKey: "key", Nonce: "nonce",
			HeadURL: "https://head.example", ExpiresAt: "2999-01-01T00:00:00Z",
			GatewayAddr: "fd06:6e7:0:2::1", GatewayPort: 443, GatewayCA: ca,
		}
	}
	for name, c := range map[string]struct {
		bring func(dir string) (*Node, error)
		want  string
	}{
		"Rejoin, on a gateway certificate it cannot read": {func(dir string) (*Node, error) {
			identityIn(t, dir)
			node, _, err := Rejoin(t.Context(), Options{StateDir: dir})
			return node, err
		}, "mothership hop"},
		"Rejoin, given no config document": {func(dir string) (*Node, error) {
			identityIn(t, dir)
			store := &internal.Store{Dir: dir}
			identity, err := store.LoadNode()
			if err != nil {
				t.Fatal(err)
			}
			identity.CAPEM = ca
			if err := store.SaveNode(identity); err != nil {
				t.Fatal(err)
			}
			node, _, err := Rejoin(t.Context(), Options{StateDir: dir, ReadyTimeout: time.Millisecond})
			return node, err
		}, "no config document within"},
		"Join, on a gateway certificate it cannot read": {func(dir string) (*Node, error) {
			node, _, err := Join(t.Context(), enrollment("ca"), Options{StateDir: dir, Hostname: "device"})
			return node, err
		}, "mothership hop"},
		"Join, whose exchange fails": {func(dir string) (*Node, error) {
			// The node reaches nobody, and an exchange is tried until its
			// context ends.
			ctx, cancel := context.WithTimeout(t.Context(), 200*time.Millisecond)
			defer cancel()
			node, _, err := Join(ctx, enrollment(ca), Options{StateDir: dir, Hostname: "device"})
			return node, err
		}, "exchange"},
	} {
		t.Run(name, func(t *testing.T) {
			dir, err := filepath.EvalSymlinks(t.TempDir())
			if err != nil {
				t.Fatal(err)
			}
			tsnodetest.HeldWhileClosing(t, dir, func(node *tsnode.Node) {
				own := []netip.Addr{netip.MustParseAddr("fd06:6e7:0:2::a")}
				tsnode.SeamedNaming(node, own, func() []netip.Addr { return []netip.Addr{netip.MustParseAddr("fd06:6e7:0:2::1")} })
				join = func(context.Context, enroll.Env, func(string, ...any)) (*tsnode.Node, []netip.Addr, error) {
					return node, own, nil
				}
				up, err := c.bring(dir)
				if up != nil {
					up.Close()
				}
				if err == nil || !strings.Contains(err.Error(), c.want) {
					t.Errorf("it ended with %v, want one that says %q", err, c.want)
				}
			})
		})
	}
}

// A node that ended and was not closed still holds its directory. A Rejoin
// then, as from OnEnded, is busy, and is told that the holder is this same
// program. Once the node is closed the directory is free to join on.
func TestARejoinBeforeTheNodeThatEndedIsClosedIsBusy(t *testing.T) {
	dir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	identityIn(t, dir)
	release, err := internal.Occupy(dir)
	if err != nil {
		t.Fatal(err)
	}
	// The node as it is after its config channel was refused: ended, told
	// the application, and not closed.
	n := &Node{ended: make(chan error, 1)}
	n.holds(release)
	n.ended <- errors.New("the config channel was refused")

	ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
	defer cancel()
	node, _, err := Rejoin(ctx, Options{StateDir: dir})
	if node != nil {
		node.Close()
	}
	if !errors.Is(err, state.ErrBusy) || !strings.Contains(err.Error(), "The holder is this same program") {
		t.Fatalf("Rejoin before Close = %v, want state.ErrBusy, saying that this program holds the directory", err)
	}
	if code, typed := exitcodes.Of(err); !typed || code != exitcodes.Temporary {
		t.Errorf("the exit code is %d (typed %v), want %d", code, typed, exitcodes.Temporary)
	}

	n.Close()
	ended, stop := context.WithCancel(t.Context())
	stop()
	node, _, err = Rejoin(ended, Options{StateDir: dir})
	if node != nil {
		node.Close()
	}
	if err == nil || errors.Is(err, state.ErrBusy) {
		t.Errorf("Rejoin after Close, on a context that had ended = %v, want its own failure and not busy", err)
	}
}

// A node lets its state directory go when it is closed, once, and after its
// engine is down. One that ended and closed itself before it was given the
// directory to let go of lets it go as it is given it.
func TestANodeLetsItsStateDirectoryGoWhenItCloses(t *testing.T) {
	t.Run("closed after", func(t *testing.T) {
		var order []string
		n := &Node{closeFn: func() { order = append(order, "engine down") }}
		n.holds(func() { order = append(order, "directory let go") })
		if len(order) != 0 {
			t.Fatalf("before Close: %v", order)
		}
		n.Close()
		n.Close()
		if len(order) != 2 || order[0] != "engine down" || order[1] != "directory let go" {
			t.Errorf("Close did %v, want the engine down and then the directory let go, once", order)
		}
	})
	// An engine that Close did not wait for is still running in it.
	t.Run("with the engine still closing", func(t *testing.T) {
		released := 0
		var down []func()
		n := &Node{downFn: func(f func()) { down = append(down, f) }}
		n.holds(func() { released++ })
		n.Close()
		if released != 0 || len(down) != 1 {
			t.Fatalf("the directory was let go %d times before the engine was down", released)
		}
		down[0]()
		if released != 1 {
			t.Errorf("the directory was let go %d times once the engine was down, want once", released)
		}

		n = &Node{downFn: n.downFn}
		n.Close()
		n.holds(func() { released++ })
		if released != 1 || len(down) != 2 {
			t.Errorf("a node that had closed already let the directory go before its engine was down")
		}
	})
	t.Run("closed before", func(t *testing.T) {
		released := 0
		n := &Node{}
		n.Close()
		n.holds(func() { released++ })
		if released != 1 {
			t.Errorf("the directory was let go %d times by a node that had closed already, want once", released)
		}
	})
	t.Run("with the lock itself", func(t *testing.T) {
		dir, err := filepath.EvalSymlinks(t.TempDir())
		if err != nil {
			t.Fatal(err)
		}
		release, err := internal.Occupy(dir)
		if err != nil {
			t.Fatal(err)
		}
		n := &Node{}
		n.holds(release)
		if err := internal.Exclusive(dir, func(*internal.Store) error { return nil }); !errors.Is(err, state.ErrBusy) {
			t.Fatalf("with the node open, Exclusive = %v, want busy", err)
		}
		n.Close()
		if err := internal.Exclusive(dir, func(*internal.Store) error { return nil }); err != nil {
			t.Errorf("with the node closed, Exclusive = %v", err)
		}
	})
}

// An embedded node that did not come up keeps its directory until its engine is
// down. A Rejoin before that is busy, and is told that the holder is this same
// program.
func TestADirectoryIsHeldUntilTheEngineOfAFailedJoinIsDown(t *testing.T) {
	real := join
	t.Cleanup(func() { join = real })
	dir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	identityIn(t, dir)
	unjoined := errors.New("the node did not come up")
	tsnodetest.HeldAfterFailing(t, dir, unjoined, func(failed error) {
		join = func(context.Context, enroll.Env, func(string, ...any)) (*tsnode.Node, []netip.Addr, error) {
			return nil, nil, failed
		}
		if _, _, err := Rejoin(t.Context(), Options{StateDir: dir}); !errors.Is(err, unjoined) {
			t.Fatalf("Rejoin = %v", err)
		}
		if _, _, err := Rejoin(t.Context(), Options{StateDir: dir}); !errors.Is(err, state.ErrBusy) || !strings.Contains(err.Error(), "The holder is this same program") {
			t.Errorf("Rejoin beside the engine of the last = %v, want state.ErrBusy, saying that this program holds the directory", err)
		}
	})
}

// A panic that passes through Rejoin with the node up, here one of the program's own
// Log, finds the node closed, and the directory held until its engine is down.
func TestAPanicThatPassesThroughAJoinHoldsTheStateDirectoryUntilTheEngineIsDown(t *testing.T) {
	real := join
	t.Cleanup(func() { join = real })
	dir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	identityIn(t, dir)
	tsnodetest.HeldWhileClosing(t, dir, func(node *tsnode.Node) {
		join = func(context.Context, enroll.Env, func(string, ...any)) (*tsnode.Node, []netip.Addr, error) {
			return node, []netip.Addr{netip.MustParseAddr("fd06:6e7:0:1::a")}, nil
		}
		defer func() {
			if got := recover(); got != "the program's own" {
				t.Errorf("what came through Rejoin was %v, want the panic as it was", got)
			}
		}()
		_, _, err := Rejoin(t.Context(), Options{StateDir: dir, Log: func(string, ...any) { panic("the program's own") }})
		t.Errorf("Rejoin returned (%v)", err)
	})
}

// So it does where the join itself panics, which has closed what it made: the
// directory is free again once the panic has passed.
func TestAPanicInTheJoinItselfLetsTheStateDirectoryGo(t *testing.T) {
	real := join
	t.Cleanup(func() { join = real })
	join = func(context.Context, enroll.Env, func(string, ...any)) (*tsnode.Node, []netip.Addr, error) {
		panic("the program's own")
	}
	dir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	identityIn(t, dir)
	func() {
		defer func() {
			if got := recover(); got != "the program's own" {
				t.Errorf("what came through Rejoin was %v, want the panic as it was", got)
			}
		}()
		_, _, err := Rejoin(t.Context(), Options{StateDir: dir})
		t.Errorf("Rejoin returned (%v)", err)
	}()
	release, err := internal.Occupy(dir)
	if err != nil {
		t.Fatalf("after a join that panicked the directory is not free: %v", err)
	}
	release()
}

// An engine that the join left closing as it panicked keeps the directory until it is down.
func TestAPanicInTheJoinItselfHoldsTheStateDirectoryUntilTheEngineIsDown(t *testing.T) {
	real := join
	t.Cleanup(func() { join = real })
	dir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	identityIn(t, dir)
	tsnodetest.HeldAfterPanicking(t, dir, "the program's own", func(panics func()) {
		join = func(context.Context, enroll.Env, func(string, ...any)) (*tsnode.Node, []netip.Addr, error) {
			panics()
			return nil, nil, nil
		}
		Rejoin(t.Context(), Options{StateDir: dir})
	})
}

// So it is where Log panics again as the node that is being closed says that it was not
// waited for.
func TestALogThatPanicsInTheCloseTooHoldsTheStateDirectoryUntilTheEngineIsDown(t *testing.T) {
	real := join
	t.Cleanup(func() { join = real })
	dir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	identityIn(t, dir)
	tsnodetest.HeldWhileClosing(t, dir, func(node *tsnode.Node) {
		join = func(_ context.Context, _ enroll.Env, logf func(string, ...any)) (*tsnode.Node, []netip.Addr, error) {
			node.SayClosed(logf) // as Up has it
			return node, []netip.Addr{netip.MustParseAddr("fd06:6e7:0:1::a")}, nil
		}
		defer func() {
			if recover() == nil {
				t.Error("the panic did not reach the caller")
			}
		}()
		Rejoin(t.Context(), Options{StateDir: dir, Log: func(string, ...any) { panic("the program's own") }})
	})
}

// So it is where Log panics over a join that failed, whose engine is still closing: here
// it is told that the revocation could not be written down.
func TestAPanicOverAFailedJoinHoldsTheStateDirectoryUntilTheEngineIsDown(t *testing.T) {
	real := join
	t.Cleanup(func() { join = real })
	dir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	identityIn(t, dir)
	// Something stands where the revocation is written, which no file can replace.
	if err := os.MkdirAll(filepath.Join(dir, "status.json", "in the way"), 0o700); err != nil {
		t.Fatal(err)
	}
	tsnodetest.HeldAfterFailing(t, dir, tsnode.ErrNodeRevoked, func(failed error) {
		join = func(context.Context, enroll.Env, func(string, ...any)) (*tsnode.Node, []netip.Addr, error) {
			return nil, nil, failed
		}
		defer func() {
			if got := recover(); got != "the program's own" {
				t.Errorf("what came through Rejoin was %v, want the panic as it was", got)
			}
		}()
		_, _, err := Rejoin(t.Context(), Options{StateDir: dir, Log: func(string, ...any) { panic("the program's own") }})
		t.Errorf("Rejoin returned (%v)", err)
	})
}

// A node that came up has its state directory for as long as it is open: the bringing up
// that answers it lets nothing go.
func TestANodeThatCameUpHoldsItsStateDirectoryUntilItIsClosed(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 15*time.Second)
	defer cancel()
	real := join
	t.Cleanup(func() { join = real })
	const ownAddr, gwAddr = "fd06:6e7:0:1::a", "fd06:6e7:0:1::1"
	var polls atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == config.Path && polls.Add(1) > 1 {
			<-r.Context().Done()
			return
		}
		if r.URL.Path == config.Path {
			json.NewEncoder(w).Encode(config.Document{
				RendererVersion: config.RendererVersion, Revision: 1, NodeID: "phone-1",
				Gateway: config.Gateway{Address: gwAddr, Port: 443},
				Grants:  []tsnode.ConfigGrant{{OrgID: "org-1", Org: "acme", Address: ownAddr, Label: "iphone"}},
			})
			return
		}
		w.WriteHeader(http.StatusNoContent)
	}))
	defer srv.Close()
	join = func(context.Context, enroll.Env, func(string, ...any)) (*tsnode.Node, []netip.Addr, error) {
		node := tsnode.Seamed(func(ctx context.Context, _ netip.Addr, _ netip.AddrPort) (net.Conn, error) {
			return (&net.Dialer{}).DialContext(ctx, "tcp", srv.Listener.Addr().String())
		}, nil, tsnode.Options{})
		own := netip.MustParseAddr(ownAddr)
		node.SetGrants([]tsnode.Grant{{Address: own}})
		tsnode.SeamedNaming(node, []netip.Addr{own}, func() []netip.Addr { return []netip.Addr{netip.MustParseAddr(gwAddr)} })
		return node, []netip.Addr{own}, nil
	}
	dir := t.TempDir()
	stored := internal.Node{
		NodeID: "phone-1", NodeCredential: "cred", HeadURL: "https://head.example", Hostname: "iphone",
		LastRevision: internal.NoRevision, GatewayAddr: gwAddr, GatewayPort: 443,
	}
	if err := (&internal.Store{Dir: dir}).SaveNode(stored); err != nil {
		t.Fatal(err)
	}
	env := enroll.Env{StateDir: dir, GatewayAddr: netip.MustParseAddrPort("[" + gwAddr + "]:443"), GatewayInsecure: true}
	node, _, err := bring(ctx, env, stored, true, Options{StateDir: dir, Log: t.Logf})
	if err != nil {
		t.Fatal(err)
	}
	if release, err := internal.Occupy(dir); err == nil {
		release()
		t.Error("another node could be brought up on the directory of one that is up")
	}
	node.Close()
	release, err := internal.Occupy(dir)
	if err != nil {
		t.Fatalf("once the node was closed the directory was not let go: %v", err)
	}
	release()
}
