package tsnode

import (
	"errors"
	"slices"
	"sync"
	"time"
)

// awaitDown waits for an engine that is closing until down is closed, and no
// longer than within, or for as long as it takes where that is zero. Where it stops
// waiting before the engine is down it says so to say, which may be nil.
func awaitDown(down <-chan struct{}, within time.Duration, say func(format string, args ...any)) {
	var late <-chan time.Time
	if within > 0 {
		late = time.After(within)
	}
	select {
	case <-down:
	case <-late:
		if say != nil {
			say("tsnode: the overlay engine had not closed after %s, and is not waited for any longer", within)
		}
	}
}

// giveUpOn closes the engine of a node that does not come up, and waits for it
// as Close waits for that of a node that did. What it returns is closed once the
// engine is down.
func giveUpOn(closeEngine func(), within time.Duration, say func(format string, args ...any)) <-chan struct{} {
	down := make(chan struct{})
	go func() {
		defer close(down)
		closeEngine()
	}()
	awaitDown(down, within, say)
	return down
}

// unheld are the engines that are closing and that nobody has a node or an error to
// ask about, by the directory each is at work in, as written.
var unheld struct {
	sync.Mutex
	in map[string][]<-chan struct{}
}

// closingUnheld has AfterClosing wait for an engine in dir until gone is called, once.
func closingUnheld(dir string) (gone func()) {
	down := make(chan struct{})
	unheld.Lock()
	defer unheld.Unlock()
	if unheld.in == nil {
		unheld.in = map[string][]<-chan struct{}{}
	}
	unheld.in[dir] = append(unheld.in[dir], down)
	return func() {
		unheld.Lock()
		defer unheld.Unlock()
		unheld.in[dir] = slices.DeleteFunc(unheld.in[dir], func(c <-chan struct{}) bool { return c == down })
		if len(unheld.in[dir]) == 0 {
			delete(unheld.in, dir)
		}
		close(down)
	}
}

// giveUpIn is giveUpOn for an engine at work in dir. AfterClosing knows of it before
// anything is said, as what say does may be to panic.
func giveUpIn(dir string, closeEngine func(), within time.Duration, say func(format string, args ...any)) <-chan struct{} {
	gone := closingUnheld(dir)
	return giveUpOn(func() {
		closeEngine()
		gone()
	}, within, say)
}

// AfterClosing is AfterClose for a caller that a panic passed through and that has
// neither a node nor an error for it. It runs f once every engine is down that Up, or
// CloseInPanic, began to close in dir (Options.Dir, as it was written there): before
// it returns where there is none, and otherwise when they are, which may be never.
func AfterClosing(dir string, f func()) {
	unheld.Lock()
	closing := slices.Clone(unheld.in[dir])
	unheld.Unlock()
	if len(closing) == 0 {
		f()
		return
	}
	go func() {
		for _, down := range closing {
			<-down
		}
		f()
	}()
}

// CloseInPanic is Close for a caller that a panic is passing through. It waits no
// longer than CloseLimit in interface mode as well: what panicked may hold a lock that
// the closing needs. dir is the node's Options.Dir, by which AfterClosing knows that the
// engine is closing.
func (n *Node) CloseInPanic(dir string) {
	if n.closeWithin > 0 {
		gone := closingUnheld(dir)
		defer func() { n.AfterClose(gone) }() // Also where it panics, as it says something.
		n.Close()
		return
	}
	giveUpIn(dir, n.Close, CloseLimit, n.tell)
}

// stillClosing is the error of a join whose engine was not down when the join
// ended. It reads, and is to errors.Is and errors.As, what the join ended with.
type stillClosing struct {
	error
	down <-chan struct{}
}

func (e *stillClosing) Unwrap() error { return e.error }

// whileClosing is err, and where the engine that down tells of is not down yet, an
// err that AfterFailed knows it by. A nil down is no engine.
func whileClosing(err error, down <-chan struct{}) error {
	if err == nil || down == nil {
		return err
	}
	select {
	case <-down:
		return err
	default:
		return &stillClosing{error: err, down: down}
	}
}

// WhileClosing is err for a caller that closed the node because of it, and that
// answers err and not the node: AfterFailed then knows of the node's engine what
// AfterClose does.
func (n *Node) WhileClosing(err error) error {
	n.mu.Lock()
	down := n.down
	n.mu.Unlock()
	return whileClosing(err, down)
}

// AfterFailed is AfterClose for a join that ended with err and so gave no node. It
// runs f once the engine of that join is down: before it returns where the engine
// is down already or there was none, and otherwise when it is, which may be never.
func AfterFailed(err error, f func()) {
	var still *stillClosing
	if !errors.As(err, &still) {
		f()
		return
	}
	afterDown(still.down, f)
}

// afterDown runs f once down is closed: before it returns where it is already.
func afterDown(down <-chan struct{}, f func()) {
	select {
	case <-down:
		f()
	default:
		go func() {
			<-down
			f()
		}()
	}
}
