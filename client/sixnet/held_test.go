package sixnet

import (
	"context"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/attach"
	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/serve"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
	"github.com/sho/6net/client/sixnet/embedded"
)

// Whatever runs a node on a state directory holds that directory for as long
// as the node runs, so that everything else that would work on it finds it
// busy: a second start, an attach, a leave. What only reads it is refused
// nothing. The daemon (Client.Run) is the control: it held its directory
// before any other program did, and an application that embeds the client
// (embedded.Rejoin) is held to the same.
func TestWhateverRunsANodeHoldsItsStateDirectory(t *testing.T) {
	const nodeID = "6f1c2d3e-4a5b-4c6d-8e7f-a1b2c3d4e5f6"

	// once closes a channel at the first log line that starts with prefix.
	once := func(prefix string) (func(string, ...any), chan struct{}) {
		seen, first := make(chan struct{}), sync.Once{}
		return func(format string, _ ...any) {
			if strings.HasPrefix(format, prefix) {
				first.Do(func() { close(seen) })
			}
		}, seen
	}

	holders := map[string]func(ctx context.Context, dir string) (up chan struct{}, done chan error){
		"sixnet.Client.Run": func(ctx context.Context, dir string) (chan struct{}, chan error) {
			logf, up := once("joined as")
			done := make(chan error, 1)
			go func() { done <- (Client{Dir: dir, Log: logf}).Run(ctx) }()
			return up, done
		},
		"embedded.Rejoin": func(ctx context.Context, dir string) (chan struct{}, chan error) {
			logf, up := once("embedded: netmap in")
			done := make(chan error, 1)
			go func() {
				// The gateway is out of reach, so the node is up and waiting
				// for its first document for the whole of the test.
				node, _, err := embedded.Rejoin(ctx, embedded.Options{StateDir: dir, ReadyTimeout: 5 * time.Minute, Log: logf})
				if node != nil {
					node.Close()
				}
				done <- err
			}()
			return up, done
		},
	}

	takesEnrolments := map[string]bool{"sixnet.Client.Run": true}

	for name, hold := range holders {
		t.Run(name, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(t.Context(), 120*time.Second)
			defer cancel()

			var withdrawn atomic.Int32
			control := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				withdrawn.Add(1)
				io.WriteString(w, `{"status":"revoked"}`)
			}))
			defer control.Close()

			head := tsnodetest.NewHead(t)
			store := &state.Store{Dir: t.TempDir()}
			head.Enroll(t, ctx, filepath.Join(store.Dir, state.TSNetDir))
			e := fixture(t)
			e.EnrollmentID, e.HeadURL = "7a2d3e4f-5b6c-4d7e-9f8a-b2c3d4e5f6a7", head.URL
			if err := store.SaveNode(state.Node{
				NodeID: nodeID, NodeCredential: "secret", Origin: control.URL, HeadURL: head.URL, Hostname: "device", LastRevision: 4,
				GatewayAddr: e.GatewayAddr, GatewayPort: e.GatewayPort, CAPEM: e.GatewayCA,
			}); err != nil {
				t.Fatal(err)
			}

			up, done := hold(ctx, store.Dir)
			select {
			case <-up:
			case err := <-done:
				t.Fatalf("the node did not come up: %v", err)
			}
			running := func(when string) {
				t.Helper()
				select {
				case err := <-done:
					t.Fatalf("the node ended %s: %v", when, err)
				default:
				}
			}

			// 1. The lock itself.
			err := state.Exclusive(store.Dir, func(*state.Store) error { return nil })
			if !errors.Is(err, state.ErrBusy) {
				t.Errorf("the directory of a running node is free to take: state.Exclusive = %v, want state.ErrBusy", err)
			}
			running("after the lock was tried")

			// What only reads the directory takes no lock and is refused by
			// none: `6net status`, and a program that reads the node's files.
			if status, err := (Client{Dir: store.Dir}).Status(); err != nil || status.NodeID != nodeID {
				t.Errorf("Status under a running node = %+v, %v, want the device's status", status, err)
			}
			if node, err := store.LoadNode(); err != nil || node.NodeID != nodeID {
				t.Errorf("LoadNode under a running node = %+v, %v", node, err)
			}
			if _, err := (Client{Dir: store.Dir}).Diagnostics(false); errors.Is(err, state.ErrBusy) {
				t.Errorf("Diagnostics under a running node = %v", err)
			}
			running("after the directory was read")

			// 2. A second start on the same directory, which is `6net serve`.
			secondLog, secondUp := once("joined as")
			secondCtx, stopSecond := context.WithCancel(ctx)
			second := make(chan error, 1)
			go func() { second <- (Client{Dir: store.Dir, Log: secondLog}).Run(secondCtx) }()
			select {
			case err := <-second:
				if code, typed := exitcodes.Of(err); !errors.Is(err, state.ErrHeldHere) || !typed || code != exitcodes.Temporary {
					t.Errorf("a second start = %v with the code %d (typed %v), want state.ErrHeldHere with %d", err, code, typed, exitcodes.Temporary)
				}
			case <-secondUp:
				t.Errorf("a second engine came up on the directory of a running node")
				// Gone before the next step, which would otherwise find it
				// holding the directory and take it for the daemon.
				stopSecond()
				<-second
			}
			stopSecond()
			running("after a second start")

			// 3. An attach, which is `6net join <file>` on a device that is on
			// 6net, and `6net login` on one another tenant enrolled. Session
			// is where enroll.Join brings a node up when no daemon is found.
			var sessions atomic.Int32
			attachCtx, stopAttach := context.WithTimeout(ctx, 2*time.Second)
			_, err = (Client{Dir: store.Dir}).attach(attachCtx, nodeID, e, attach.Deps{
				Poll: 10 * time.Millisecond, WatcherWait: 300 * time.Millisecond,
				Session: func(context.Context, enroll.Env, state.Node) (attach.Session, error) {
					sessions.Add(1)
					return attach.Session{}, errors.New("this is where a second engine is brought up")
				},
			})
			stopAttach()
			if sessions.Load() != 0 {
				t.Errorf("an attach found no daemon and went to bring the node up itself")
			}
			// The daemon takes enrolments and is left this one, as it was
			// before. An application takes none, is left none, and the
			// command says so with the code a supervisor starts again on.
			if code, typed := exitcodes.Of(err); takesEnrolments[name] {
				if err == nil || errors.Is(err, attach.ErrNoWatcher) {
					t.Errorf("an attach beside the daemon = %v, want it left for the daemon, which never answers here", err)
				}
			} else if !errors.Is(err, attach.ErrNoWatcher) || !typed || code != exitcodes.Temporary {
				t.Errorf("an attach beside a program that takes no enrolments = %v with the code %d (typed %v), want attach.ErrNoWatcher with %d", err, code, typed, exitcodes.Temporary)
			}
			if _, found, err := store.TakeAttach(); !takesEnrolments[name] && (found || err != nil) {
				t.Errorf("an enrolment was left for a program that takes none: %v, %v", found, err)
			}
			running("after an attach")

			// 4. A leave, last, because one that gets in takes the identity.
			err = (Client{Dir: store.Dir}).Leave(ctx)
			if !errors.Is(err, state.ErrBusy) || withdrawn.Load() != 0 || !store.HoldsMachine() {
				t.Errorf("a leave went ahead under a running node: %v, %d withdrawal(s), identity on disk %t", err, withdrawn.Load(), store.HoldsMachine())
			}
			if code, typed := exitcodes.Of(err); !typed || code != exitcodes.Temporary {
				t.Errorf("the leave's exit code is %d (typed %v), want %d", code, typed, exitcodes.Temporary)
			}
			running("after a leave")

			// And once the node is down the directory is free.
			cancel()
			<-done
			if err := state.Exclusive(store.Dir, func(*state.Store) error { return nil }); err != nil {
				t.Errorf("the directory of a node that stopped is still held: %v", err)
			}
		})
	}
}

// The daemon keeps its state directory until its node's engine is down, also
// when it ends before that, and has written its last word by then.
func TestTheDaemonHoldsItsStateDirectoryUntilItsEngineIsDown(t *testing.T) {
	dir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	store := &state.Store{Dir: dir}
	if err := store.SaveNode(state.Node{
		NodeID: "6f1c2d3e-4a5b-4c6d-8e7f-a1b2c3d4e5f6", NodeCredential: "secret", HeadURL: "https://head.example", Hostname: "device",
	}); err != nil {
		t.Fatal(err)
	}
	c := Client{Dir: dir}
	deps := attending(t, func(context.Context, *state.Store) error { return nil })
	tsnodetest.HeldWhileClosing(t, dir, func(node *tsnode.Node) {
		deps.Join = func(context.Context, enroll.Env, func(context.Context) bool) (serve.Session, error) {
			return serve.Session{Node: node, Close: node.Close}, nil
		}
		if err := c.run(t.Context(), deps); err != nil {
			t.Fatalf("the daemon ended with %v", err)
		}
		if status, err := store.LoadStatus(); err != nil || status.Stopped == nil {
			t.Errorf("the daemon left no last word: %+v, %v", status, err)
		}
		err := c.run(t.Context(), deps)
		if !errors.Is(err, state.ErrHeldHere) || !strings.Contains(err.Error(), "its engine has not finished closing") {
			t.Errorf("run again beside its own engine it ended with %v, want state.ErrHeldHere, saying whose the engine is", err)
		}
	})
}

// So it does where it panics, for a program that recovers and goes on.
func TestTheDaemonThatPanicsHoldsItsStateDirectoryUntilItsEngineIsDown(t *testing.T) {
	c := aDevice(t)
	deps := attending(t, func(context.Context, *state.Store) error { panic("in the daemon") })
	tsnodetest.HeldWhileClosing(t, c.Dir, func(node *tsnode.Node) {
		deps.Join = func(context.Context, enroll.Env, func(context.Context) bool) (serve.Session, error) {
			return serve.Session{Node: node, Close: node.Close}, nil
		}
		defer func() {
			if recover() != "in the daemon" {
				t.Error("the panic did not reach the caller")
			}
		}()
		c.run(t.Context(), deps)
	})
}

// So it does where the join itself panics.
func TestTheDaemonWhoseJoinPanicsHoldsItsStateDirectoryUntilTheEngineIsDown(t *testing.T) {
	c := aDevice(t)
	deps := attending(t, func(context.Context, *state.Store) error { return nil })
	tsnodetest.HeldAfterPanicking(t, c.Dir, "in the join", func(panics func()) {
		deps.Join = func(context.Context, enroll.Env, func(context.Context) bool) (serve.Session, error) {
			panics()
			return serve.Session{}, nil
		}
		c.run(t.Context(), deps)
	})
}

// So it does where its node did not come up, and where it was stopped while its
// node was coming up, which is no error of the daemon's.
func TestTheDaemonHoldsItsStateDirectoryUntilTheEngineOfAFailedJoinIsDown(t *testing.T) {
	unjoined := errors.New("the node did not come up")
	for name, c := range map[string]struct {
		joining, want error
		stopped       bool
	}{
		"a join that failed":       {joining: unjoined, want: unjoined},
		"a join that a stop ended": {joining: context.Canceled, stopped: true},
	} {
		t.Run(name, func(t *testing.T) {
			dir, err := filepath.EvalSymlinks(t.TempDir())
			if err != nil {
				t.Fatal(err)
			}
			store := &state.Store{Dir: dir}
			if err := store.SaveNode(state.Node{
				NodeID: "6f1c2d3e-4a5b-4c6d-8e7f-a1b2c3d4e5f6", NodeCredential: "secret", HeadURL: "https://head.example", Hostname: "device",
			}); err != nil {
				t.Fatal(err)
			}
			client := Client{Dir: dir}
			deps := attending(t, func(context.Context, *state.Store) error { return nil })
			tsnodetest.HeldAfterFailing(t, dir, c.joining, func(failed error) {
				ctx, stop := context.WithCancel(t.Context())
				defer stop()
				deps.Join = func(context.Context, enroll.Env, func(context.Context) bool) (serve.Session, error) {
					if c.stopped {
						stop()
					}
					return serve.Session{}, failed
				}
				if err := client.run(ctx, deps); !errors.Is(err, c.want) {
					t.Fatalf("the daemon ended with %v, want %v", err, c.want)
				}
			})
		})
	}
}

// So it does where the join failed, and what the daemon says of that panics.
func TestTheDaemonThatPanicsAfterAFailedJoinHoldsItsStateDirectoryUntilTheEngineIsDown(t *testing.T) {
	c := aDevice(t)
	c.Log = func(string, ...any) { panic("the caller's own") }
	deps := attending(t, func(context.Context, *state.Store) error { return nil })
	tsnodetest.HeldAfterFailing(t, c.Dir, errors.New("the node did not come up"), func(failed error) {
		deps.Join = func(context.Context, enroll.Env, func(context.Context) bool) (serve.Session, error) {
			// Its last word cannot be written, and is said instead.
			if err := os.MkdirAll(filepath.Join(c.Dir, "status.json", "in the way"), 0o700); err != nil {
				t.Fatal(err)
			}
			return serve.Session{}, failed
		}
		defer func() {
			if got := recover(); got != "the caller's own" {
				t.Errorf("what came through was %v, want the panic as it was", got)
			}
		}()
		err := c.run(t.Context(), deps)
		t.Errorf("run returned (%v)", err)
	})
}
