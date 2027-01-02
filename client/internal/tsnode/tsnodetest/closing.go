package tsnodetest

import (
	"errors"
	"path/filepath"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
)

// HeldWhileClosing runs something that brings a node up on dir, closes it and
// returns, and gives it a node whose engine is still closing when Close returns.
// The directory is to be held until that engine is down, by then with nothing
// that says otherwise, and to be free after that. dir is a plain path.
func HeldWhileClosing(t *testing.T, dir string, run func(node *tsnode.Node)) {
	t.Helper()
	closing, down := make(chan struct{}), make(chan struct{})
	run(tsnode.SeamedClosing(func() { close(closing); <-down }, 10*time.Millisecond))
	select {
	case <-closing:
	default:
		close(down)
		t.Fatal("it returned without closing its node")
	}
	heldUntil(t, dir, down)
}

// HeldAfterFailing is HeldWhileClosing for something whose join ends with an error
// and gives no node. It is given such an error, which is joining to errors.Is, of a
// join whose engine is still closing.
func HeldAfterFailing(t *testing.T, dir string, joining error, run func(failed error)) {
	t.Helper()
	down := make(chan struct{})
	run(tsnode.SeamedGivenUp(joining, func() { <-down }, 10*time.Millisecond))
	heldUntil(t, dir, down)
}

// HeldAfterPanicking is HeldWhileClosing for something whose join panics and so gives
// neither a node nor an error. run is given such a join, which panics with what and whose
// engine is still closing by then, and has to let the panic through.
func HeldAfterPanicking(t *testing.T, dir string, what any, run func(join func())) {
	t.Helper()
	down := make(chan struct{})
	func() {
		defer func() {
			if got := recover(); got != what {
				t.Errorf("what came through was %v, want the panic as it was", got)
			}
		}()
		run(func() {
			tsnode.SeamedPanic(what, filepath.Join(dir, state.TSNetDir), func() { <-down }, 10*time.Millisecond)
		})
		t.Error("it returned")
	}()
	heldUntil(t, dir, down)
}

// heldUntil has dir held until it closes down, which ends an engine's close, and
// free after that.
func heldUntil(t *testing.T, dir string, down chan struct{}) {
	t.Helper()
	take := func() error { return state.Exclusive(dir, func(*state.Store) error { return nil }) }
	if err := take(); !errors.Is(err, state.ErrBusy) {
		t.Errorf("while the engine was closing the directory was free to take: %v, want state.ErrBusy", err)
	}
	if release, err := state.Occupy(dir); err == nil {
		release()
		t.Error("while the engine was closing another node could be brought up on the directory")
	}
	close(down)
	var err error
	for until := time.Now().Add(10 * time.Second); time.Now().Before(until); time.Sleep(time.Millisecond) {
		if err = take(); err == nil {
			return
		}
	}
	t.Errorf("once the engine was down the directory was not let go: %v", err)
}
