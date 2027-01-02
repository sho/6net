package tsnode

import (
	"errors"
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

// CloseInPanic is Close for a caller that a panic is passing through. It waits no
// longer than CloseLimit in interface mode as well: what panicked may hold a lock that
// the closing needs.
func (n *Node) CloseInPanic() {
	if n.closeWithin > 0 {
		n.Close()
		return
	}
	giveUpOn(n.Close, CloseLimit, n.tell)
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
