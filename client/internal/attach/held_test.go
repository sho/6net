package attach

import (
	"context"
	"errors"
	"net/http"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
)

// nothingLeft fails the test when a handoff, or any part of one, is in dir.
func nothingLeft(t *testing.T, dir string) {
	t.Helper()
	entries, err := os.ReadDir(dir)
	if err != nil {
		t.Fatal(err)
	}
	for _, entry := range entries {
		if name := entry.Name(); strings.HasPrefix(name, "attach") || strings.HasPrefix(name, ".attach.offer") || name == ".attach.taken" {
			t.Errorf("%s was left in the state directory", name)
		}
	}
	noSecretOnDisk(t, dir)
}

// A state directory that is held by a program that takes no enrolments (an
// application that embeds the client, a relay, a daemon older than the
// lock) is left none. Left there, it would wait out the command's whole
// time for a daemon that was never coming. The command waits a few seconds,
// in case a daemon is starting, and then says what the matter is, with the
// code a supervisor starts again on, and that nothing was spent.
func TestAHeldDirectoryWithNoDaemonOnItIsLeftNoEnrolment(t *testing.T) {
	c := newControl(t)
	store := joined(t)
	occupy(t, store.Dir)

	started := time.Now()
	// A handoff would be waited on for a minute, and none is made.
	_, err := Run(t.Context(), Options{Dir: store.Dir, NodeID: nodeID, Enrollment: enrollment(), Via: state.ViaEnrollment, Wait: time.Minute}, Deps{Poll: 10 * time.Millisecond})
	elapsed := time.Since(started)

	if !errors.Is(err, ErrNoWatcher) || errors.Is(err, ErrNotTaken) || errors.Is(err, ErrUnsettled) {
		t.Fatalf("run = %v, want %v", err, ErrNoWatcher)
	}
	if code, typed := exitcodes.Of(err); !typed || code != exitcodes.Temporary {
		t.Errorf("the exit code is %d (typed %v), want %d", code, typed, exitcodes.Temporary)
	}
	if elapsed < DefaultWatcherWait || elapsed > DefaultWatcherWait+3*time.Second {
		t.Errorf("the command waited %s for a daemon to say it was there, want about %s", elapsed, DefaultWatcherWait)
	}
	if DefaultWatcherWait != 5*time.Second {
		t.Errorf("the wait is %s, and the README says 5 seconds", DefaultWatcherWait)
	}
	for _, said := range []string{"does not take enrolments", "not spent", "Nothing was added"} {
		if !strings.Contains(err.Error(), said) {
			t.Errorf("the refusal does not say %q: %v", said, err)
		}
	}
	if c.calls.Load() != 0 {
		t.Error("the enrolment was presented")
	}
	nothingLeft(t, store.Dir)
	// And nothing is there for a daemon that starts later to find.
	Watcher{Store: store, HTTP: c.Client(), BaseURL: c.URL}.Once(t.Context())
	if c.calls.Load() != 0 {
		t.Error("an enrolment was presented by a daemon that looked later")
	}
	// The identity is as it was.
	if after, err := store.LoadNode(); err != nil || after != identity() {
		t.Errorf("the identity changed: %v, %v", after, err)
	}
}

// The wait is the caller's to set, and nothing is asked of the directory's
// holder while it lasts.
func TestTheWaitForADaemonIsAsLongAsItIsToldToBe(t *testing.T) {
	store := joined(t)
	occupy(t, store.Dir)

	started := time.Now()
	_, err := Run(t.Context(), Options{Dir: store.Dir, NodeID: nodeID, Enrollment: enrollment(), Via: state.ViaEnrollment, Wait: time.Minute}, Deps{Poll: 10 * time.Millisecond, WatcherWait: 200 * time.Millisecond})
	if elapsed := time.Since(started); !errors.Is(err, ErrNoWatcher) || elapsed < 200*time.Millisecond || elapsed > 3*time.Second {
		t.Fatalf("run = %v after %s, want %v after about 200ms", err, elapsed, ErrNoWatcher)
	}
	nothingLeft(t, store.Dir)
}

// A daemon that is starting has the directory a moment before it says it
// takes enrolments. A command that arrives in that moment waits for it, and
// hands the enrolment over as it would have a moment later.
func TestADaemonThatSaysItTakesEnrolmentsDuringTheWaitIsHandedOne(t *testing.T) {
	c := newControl(t)
	store := joined(t)
	occupy(t, store.Dir)

	go func() {
		time.Sleep(150 * time.Millisecond)
		release, err := (&state.Store{Dir: store.Dir}).LockWatch()
		if err != nil {
			t.Errorf("the daemon could not say it takes enrolments: %v", err)
			return
		}
		t.Cleanup(release)
		ctx, cancel := context.WithCancel(context.Background())
		done := make(chan struct{})
		go func() {
			defer close(done)
			Watcher{Store: store, HTTP: c.Client(), BaseURL: c.URL}.Run(ctx)
		}()
		t.Cleanup(func() { cancel(); <-done })
	}()

	result, err := Run(t.Context(), Options{Dir: store.Dir, NodeID: nodeID, Enrollment: enrollment(), Via: state.ViaEnrollment, Wait: 20 * time.Second}, Deps{Poll: 10 * time.Millisecond})
	if err != nil {
		t.Fatalf("run = %v, want the enrolment handed to the daemon that started", err)
	}
	if result.NetworkID != "00000000-0000-4000-8000-0000000000b2" {
		t.Errorf("result = %+v", result)
	}
	if c.calls.Load() != 1 {
		t.Errorf("control was asked %d times, want once, by the daemon", c.calls.Load())
	}
	nothingLeft(t, store.Dir)
}

// What held the directory may have been a command that was finishing. Once
// it lets go, this command takes the directory and does the work itself.
func TestADirectoryLetGoDuringTheWaitIsTakenByTheCommand(t *testing.T) {
	c := newControl(t)
	store := joined(t)
	release := occupy(t, store.Dir)
	go func() {
		time.Sleep(150 * time.Millisecond)
		release()
	}()

	var opened atomic.Int32
	result, err := Run(t.Context(), Options{Dir: store.Dir, NodeID: nodeID, Enrollment: enrollment(), Via: state.ViaLogin}, Deps{Poll: 10 * time.Millisecond, Session: sessionAt(c, &opened)})
	if err != nil {
		t.Fatalf("run = %v, want the command to take the directory once it was let go", err)
	}
	if result.NetworkID != "00000000-0000-4000-8000-0000000000b2" || c.calls.Load() != 1 {
		t.Errorf("result = %+v, control asked %d times", result, c.calls.Load())
	}
	if opened.Load() != 0 {
		t.Error("the session brought up for the attach was left open")
	}
	nothingLeft(t, store.Dir)
}

// A command that is stopped while it waits says so, and that nothing was
// spent, and leaves nothing.
func TestACommandStoppedWhileItWaitsForADaemonLeavesNothing(t *testing.T) {
	c := newControl(t)
	store := joined(t)
	occupy(t, store.Dir)

	ctx, cancel := context.WithCancel(t.Context())
	go func() {
		time.Sleep(100 * time.Millisecond)
		cancel()
	}()
	started := time.Now()
	_, err := Run(ctx, Options{Dir: store.Dir, NodeID: nodeID, Enrollment: enrollment(), Via: state.ViaEnrollment, Wait: time.Minute}, Deps{Poll: 10 * time.Millisecond})
	if !errors.Is(err, context.Canceled) || errors.Is(err, ErrNoWatcher) || !strings.Contains(err.Error(), "not spent") {
		t.Fatalf("run = %v, want a stop that says the enrolment was not spent", err)
	}
	if elapsed := time.Since(started); elapsed > 3*time.Second {
		t.Errorf("the command took %s to stop", elapsed)
	}
	if c.calls.Load() != 0 {
		t.Error("the enrolment was presented")
	}
	nothingLeft(t, store.Dir)
}

// A daemon's own lock file says nothing once the daemon is gone: the file
// stays, and nothing holds it.
func TestALockFileADaemonLeftBehindIsNotADaemon(t *testing.T) {
	store := joined(t)
	release, err := store.LockWatch()
	if err != nil {
		t.Fatal(err)
	}
	release()
	if _, err := os.Stat(filepath.Join(store.Dir, ".watch.lock")); err != nil {
		t.Fatalf("the lock file: %v", err)
	}
	occupy(t, store.Dir)

	_, err = Run(t.Context(), Options{Dir: store.Dir, NodeID: nodeID, Enrollment: enrollment(), Via: state.ViaEnrollment, Wait: time.Minute}, Deps{Poll: 10 * time.Millisecond, WatcherWait: 100 * time.Millisecond})
	if !errors.Is(err, ErrNoWatcher) {
		t.Fatalf("run = %v, want %v", err, ErrNoWatcher)
	}
	nothingLeft(t, store.Dir)
}

// An attach keeps the directory until the engine of the node it brought up is down,
// for a program that goes on after Run. Here the node did not come up.
func TestAnAttachHoldsTheDirectoryUntilTheEngineOfAFailedJoinIsDown(t *testing.T) {
	store := joined(t)
	unjoined := errors.New("the node did not come up")
	tsnodetest.HeldAfterFailing(t, store.Dir, unjoined, func(failed error) {
		_, err := Run(t.Context(), Options{Dir: store.Dir, NodeID: nodeID, Enrollment: enrollment(), Via: state.ViaEnrollment},
			Deps{Session: func(context.Context, enroll.Env, state.Node) (Session, error) {
				return Session{}, failed
			}})
		if !errors.Is(err, unjoined) {
			t.Fatalf("Run = %v", err)
		}
	})
}

// Here it came up, and the way to the gateway could not be made.
func TestAnAttachWithNoWayToTheGatewayHoldsTheDirectoryUntilItsEngineIsDown(t *testing.T) {
	store := joined(t)
	// There is no way to a gateway on this machine for a node that has no address.
	here, brought := identity(), enrollment()
	here.GatewayAddr, brought.GatewayAddr = "::1", "::1"
	if err := store.SaveNode(here); err != nil {
		t.Fatal(err)
	}
	real := join
	t.Cleanup(func() { join = real })
	tsnodetest.HeldWhileClosing(t, store.Dir, func(node *tsnode.Node) {
		join = func(context.Context, enroll.Env, func(string, ...any)) (*tsnode.Node, []netip.Addr, error) {
			return node, nil, nil
		}
		_, err := Run(t.Context(), Options{Dir: store.Dir, NodeID: nodeID, Enrollment: brought, Via: state.ViaEnrollment}, Default(nil))
		if err == nil || !strings.Contains(err.Error(), "bringing this machine up") {
			t.Fatalf("Run = %v, want no way to the gateway", err)
		}
	})
}

// And here it came up, and Run has its answer.
func TestAnAttachHoldsTheDirectoryUntilTheEngineOfItsNodeIsDown(t *testing.T) {
	store := joined(t)
	real := join
	t.Cleanup(func() { join = real })
	tsnodetest.HeldWhileClosing(t, store.Dir, func(node *tsnode.Node) {
		own := []netip.Addr{netip.MustParseAddr("fd06:6e7:0:1::2")}
		tsnode.SeamedNaming(node, own, func() []netip.Addr { return []netip.Addr{netip.MustParseAddr(identity().GatewayAddr)} })
		join = func(context.Context, enroll.Env, func(string, ...any)) (*tsnode.Node, []netip.Addr, error) {
			return node, own, nil
		}
		// The node reaches nobody, so the enrolment is not presented.
		_, err := Run(t.Context(), Options{Dir: store.Dir, NodeID: nodeID, Enrollment: enrollment(), Via: state.ViaEnrollment}, Default(nil))
		if err == nil || strings.Contains(err.Error(), "bringing this machine up") {
			t.Fatalf("Run = %v, want an enrolment that reached nobody", err)
		}
	})
}

// So it does where it panics, for a program that recovers and goes on.
func TestAnAttachThatPanicsHoldsTheDirectoryUntilItsEngineIsDown(t *testing.T) {
	store := joined(t)
	tsnodetest.HeldWhileClosing(t, store.Dir, func(node *tsnode.Node) {
		defer func() {
			if recover() != "in the attach" {
				t.Error("the panic did not reach the caller")
			}
		}()
		Run(t.Context(), Options{Dir: store.Dir, NodeID: nodeID, Enrollment: enrollment(), Via: state.ViaEnrollment},
			Deps{Session: func(context.Context, enroll.Env, state.Node) (Session, error) {
				return Session{Base: "https://gateway.example", Client: &http.Client{Transport: panicking{}}, Close: node.Close, AfterClose: node.AfterClose}, nil
			}})
	})
}

type panicking struct{}

func (panicking) RoundTrip(*http.Request) (*http.Response, error) { panic("in the attach") }

// So it does where the join itself panics.
func TestAnAttachWhoseJoinPanicsHoldsTheDirectoryUntilItsEngineIsDown(t *testing.T) {
	store := joined(t)
	tsnodetest.HeldAfterPanicking(t, store.Dir, "in the join", func(panics func()) {
		Run(t.Context(), Options{Dir: store.Dir, NodeID: nodeID, Enrollment: enrollment(), Via: state.ViaEnrollment},
			Deps{Session: func(context.Context, enroll.Env, state.Node) (Session, error) {
				panics()
				return Session{}, nil
			}})
	})
}

// So it does where it is the caller's own Log that panics, as the node that came up
// says that the network names its gateway at another address.
func TestAnAttachWhoseLogPanicsOnTheWayToTheGatewayHoldsTheDirectoryUntilItsEngineIsDown(t *testing.T) {
	store := joined(t)
	real := join
	t.Cleanup(func() { join = real })
	tsnodetest.HeldWhileClosing(t, store.Dir, func(node *tsnode.Node) {
		own := []netip.Addr{netip.MustParseAddr("fd06:6e7:0:1::2")}
		tsnode.SeamedNaming(node, own, func() []netip.Addr { return []netip.Addr{netip.MustParseAddr("fd06:6e7:0:1::9")} })
		join = func(context.Context, enroll.Env, func(string, ...any)) (*tsnode.Node, []netip.Addr, error) {
			return node, own, nil
		}
		defer func() {
			if got := recover(); got != "the caller's own" {
				t.Errorf("what came through was %v, want the panic as it was", got)
			}
		}()
		_, err := Run(t.Context(), Options{
			Dir: store.Dir, NodeID: nodeID, Enrollment: enrollment(), Via: state.ViaEnrollment,
			Log: func(string, ...any) { panic("the caller's own") },
		}, Default(nil))
		t.Errorf("Run returned (%v)", err)
	})
}
