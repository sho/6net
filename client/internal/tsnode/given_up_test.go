package tsnode_test

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
	"tailscale.com/tsnet"
)

// A node that Up gives up on is closed as Close closes one. Up waits for an engine
// that does not end as long as Close does and no longer, says so in the same words,
// and answers what it would have. What waits for the engine is told once it is down.
func TestUpDoesNotWaitForAnEngineThatDoesNotEnd(t *testing.T) {
	for name, c := range map[string]struct {
		opts func(t *testing.T, ctx context.Context) tsnode.Options
		want func(err error) bool
		logf bool // the caller gives no Warnf
	}{
		"a node that the head gives no address": {func(t *testing.T, ctx context.Context) tsnode.Options {
			head, dir := tsnodetest.NewHead(t), t.TempDir()
			head.Enroll(t, ctx, dir)
			head.NoAddress()
			return tsnode.Options{ControlURL: head.URL, Dir: dir, NoAddress: func(context.Context) bool { return false }}
		}, func(err error) bool { return errors.Is(err, tsnode.ErrNoAddress) }, false},
		"a node that does not start": {func(t *testing.T, _ context.Context) tsnode.Options {
			dir := t.TempDir()
			if err := os.WriteFile(filepath.Join(dir, "tailscaled.state"), []byte("no state"), 0o600); err != nil {
				t.Fatal(err)
			}
			return tsnode.Options{ControlURL: "http://127.0.0.1:1", AuthKey: "test", Dir: dir}
		}, func(err error) bool { return strings.Contains(err.Error(), "starting the node") }, true},
	} {
		t.Run(name, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(t.Context(), 90*time.Second)
			defer cancel()
			opts := c.opts(t, ctx)
			opts.Hostname = "device"
			var mu sync.Mutex
			var said []string
			say := func(format string, args ...any) {
				mu.Lock()
				defer mu.Unlock()
				if line := fmt.Sprintf(format, args...); !c.logf || strings.HasPrefix(line, "tsnode: ") {
					said = append(said, line)
				}
			}
			if c.logf {
				opts.Logf = say // with the library's own lines
			} else {
				opts.Warnf = say
			}

			closing, ending, ended := make(chan time.Time, 1), make(chan struct{}), make(chan struct{})
			restore := tsnode.WatchClosing(func(_ *tsnet.Server, closes func()) {
				defer close(ended)
				closing <- time.Now()
				<-ending
				closes()
			})
			defer restore()
			end := sync.OnceFunc(func() { close(ending); <-ended })
			defer end()

			failed := make(chan error, 1)
			go func() {
				node, err := tsnode.Up(ctx, opts)
				if node != nil {
					node.Close()
				}
				failed <- err
			}()
			var began time.Time
			select {
			case began = <-closing:
			case err := <-failed:
				close(ended)
				t.Fatalf("Up = %v, and closed nothing", err)
			}
			var err error
			select {
			case err = <-failed:
			case <-time.After(tsnode.CloseLimit + 15*time.Second):
				t.Fatal("Up waits for an engine that does not end")
			}
			if took := time.Since(began); took < tsnode.CloseLimit-100*time.Millisecond {
				t.Errorf("Up waited %s for the engine, want %s", took, tsnode.CloseLimit)
			}
			if err == nil || !c.want(err) {
				t.Errorf("Up = %v, want what it ended with", err)
			}
			mu.Lock()
			if want := fmt.Sprintf("had not closed after %s", tsnode.CloseLimit); len(said) != 1 || !strings.Contains(said[0], want) {
				t.Errorf("Up said %q, want one line that the engine %s", said, want)
			}
			mu.Unlock()

			// As a caller passes it on.
			down := make(chan struct{})
			tsnode.AfterFailed(fmt.Errorf("joining: %w", err), func() { close(down) })
			select {
			case <-down:
				t.Fatal("the engine was taken for down while it was closing")
			case <-time.After(50 * time.Millisecond):
			}
			end()
			select {
			case <-down:
			case <-time.After(10 * time.Second):
				t.Fatal("never told that the engine was down")
			}
		})
	}
}

// Where the engine of a join that failed is down when the join ends, and where
// there was none, what waits for it runs before AfterFailed returns.
func TestAfterFailedRunsAtOnceWhereNoEngineIsLeft(t *testing.T) {
	joining := errors.New("joining")
	for name, err := range map[string]error{
		"an engine that is down": tsnode.SeamedGivenUp(joining, func() {}, time.Minute),
		"no engine":              joining,
		"no error":               nil,
	} {
		ran := false
		tsnode.AfterFailed(err, func() { ran = true })
		if !ran {
			t.Errorf("%s: it had not run when AfterFailed returned", name)
		}
	}

	// And an engine that was still closing when its join ended.
	ending := make(chan struct{})
	err := tsnode.SeamedGivenUp(joining, func() { <-ending }, time.Millisecond)
	if !errors.Is(err, joining) || err.Error() != joining.Error() {
		t.Errorf("the join ended with %v, want %v", err, joining)
	}
	close(ending)
	done := make(chan struct{})
	tsnode.AfterFailed(err, func() { close(done) })
	<-done
}

// A panic that passes through Up, here one of the caller's own NoAddress, finds the
// engine closed: nobody else has it to close.
func TestAPanicThatPassesThroughUpFindsTheEngineClosed(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 90*time.Second)
	defer cancel()
	head, dir := tsnodetest.NewHead(t), t.TempDir()
	head.Enroll(t, ctx, dir)
	head.NoAddress()

	var closed atomic.Int32
	defer tsnode.WatchClosing(func(_ *tsnet.Server, closes func()) {
		closes()
		closed.Add(1)
	})()
	defer func() {
		if got := recover(); got != "the caller's own" {
			t.Errorf("what came through Up was %v, want the panic as it was", got)
		}
		if got := closed.Load(); got != 1 {
			t.Errorf("the engine had been closed %d times when the panic came through, want once", got)
		}
	}()
	node, err := tsnode.Up(ctx, tsnode.Options{ControlURL: head.URL, Hostname: "device", Dir: dir, NoAddress: func(context.Context) bool {
		panic("the caller's own")
	}})
	if node != nil {
		node.Close()
	}
	t.Fatalf("Up returned (%v)", err)
}

// An engine that does not end as the panic passes is known to AfterClosing until it is
// down, also where the caller's own Warnf panics as it is told of that.
func TestAPanicThatPassesThroughUpLeavesWordOfAnEngineThatDoesNotEnd(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 90*time.Second)
	defer cancel()
	head, dir := tsnodetest.NewHead(t), t.TempDir()
	head.Enroll(t, ctx, dir)
	head.NoAddress()

	ending, ended := make(chan struct{}), make(chan struct{})
	defer tsnode.WatchClosing(func(_ *tsnet.Server, closes func()) {
		defer close(ended)
		<-ending
		closes()
	})()
	end := sync.OnceFunc(func() { close(ending); <-ended })
	defer end()
	func() {
		defer func() {
			if got := recover(); got != "as it is told" {
				t.Errorf("what came through Up was %v, want the last panic as it was", got)
			}
		}()
		node, err := tsnode.Up(ctx, tsnode.Options{
			ControlURL: head.URL, Hostname: "device", Dir: dir,
			NoAddress: func(context.Context) bool { panic("the caller's own") },
			Warnf:     func(string, ...any) { panic("as it is told") },
		})
		if node != nil {
			node.Close()
		}
		t.Errorf("Up returned (%v)", err)
	}()

	down := make(chan struct{})
	tsnode.AfterClosing(dir, func() { close(down) })
	select {
	case <-down:
		t.Fatal("the engine was taken for down while it was closing")
	case <-time.After(50 * time.Millisecond):
	}
	end()
	select {
	case <-down:
	case <-time.After(10 * time.Second):
		t.Fatal("never told that the engine was down")
	}
}

// AfterClosing waits for every engine that is closing in the directory, also where the
// node panics as it says that its engine is not waited for any longer.
func TestAfterClosingWaitsForEveryEngineOfTheDirectory(t *testing.T) {
	dir := t.TempDir()
	engines := []chan struct{}{make(chan struct{}), make(chan struct{})}
	for _, ending := range engines {
		node := tsnode.SeamedClosing(func() { <-ending }, time.Millisecond)
		node.SayClosed(func(string, ...any) { panic("as it is told") })
		func() {
			defer func() { recover() }()
			node.CloseInPanic(dir)
		}()
	}
	free := make(chan struct{})
	tsnode.AfterClosing(dir, func() { close(free) })
	for i, ending := range engines {
		select {
		case <-free:
			t.Fatalf("let go after %d of %d engines", i, len(engines))
		case <-time.After(50 * time.Millisecond):
		}
		close(ending)
	}
	select {
	case <-free:
	case <-time.After(10 * time.Second):
		t.Fatal("never told that the engines were down")
	}
}

// So does one of the caller's own Logf while the engine is being started, with nothing
// of it made yet or with its backend starting: the panic is the caller's to recover, and
// the close of what there is brings no other.
func TestAPanicOfLogfAsTheEngineStartsReachesTheCaller(t *testing.T) {
	for name, at := range map[string]string{"with the first line": "", "as the backend starts": "Start"} {
		t.Run(name, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(t.Context(), 90*time.Second)
			defer cancel()
			head, dir := tsnodetest.NewHead(t), t.TempDir()
			head.Enroll(t, ctx, dir)

			var closed atomic.Int32
			defer tsnode.WatchClosing(func(_ *tsnet.Server, closes func()) {
				closes()
				closed.Add(1)
			})()
			defer func() {
				if got := recover(); got != "the caller's own" {
					t.Errorf("what came through Up was %v, want the panic as it was", got)
				}
				if got := closed.Load(); got != 1 {
					t.Errorf("the engine had been closed %d times when the panic came through, want once", got)
				}
			}()
			var panicked atomic.Bool
			node, err := tsnode.Up(ctx, tsnode.Options{ControlURL: head.URL, Hostname: "device", Dir: dir, Logf: func(format string, _ ...any) {
				if (at == "" || format == at) && panicked.CompareAndSwap(false, true) {
					panic("the caller's own")
				}
			}})
			if node != nil {
				node.Close()
			}
			t.Errorf("Up returned (%v)", err)
		})
	}
}
