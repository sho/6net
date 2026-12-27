package tsnode

// How a running node learns that the head has removed it.
//
// The head answers a poll for a node it does not hold with 404 "node not
// found", inside the Noise session. controlclient.Direct turns every status
// but 200 into a plain error, controlclient.Auto prefixes it and backs off,
// and ipnlocal.LocalBackend logs it. The log line is the only place the
// head's own words come out, so this file reads that one line, and nothing
// outside this package knows it does.
//
// Since upstream v1.106.0 the library has a typed form, but of a wider
// answer: Direct wraps EVERY 404 to a poll in controlclient.ErrNodeRemoved,
// and LocalBackend then goes to NeedsLogin and unconfigures the engine until
// the next netmap arrives. A 404 is not always the head saying the node is
// gone (headscale also answers 404 "node not found in registration cache",
// and a mux answers "404 page not found"), so the signal here is still the
// head's exact words. The wider answer is kept too, as answered404: it is
// how a rejoin tells the library's own NeedsLogin from the head asking for a
// login (asksForLogin).
//
// revoked_test.go holds the pinned genscale to the line, and
// revoked_engine_test.go gets it from a real engine and a real Noise session.

import (
	"context"
	"errors"
	"sync"
	"sync/atomic"

	"tailscale.com/control/controlclient"
	"tailscale.com/ipn"
	"tailscale.com/types/logger"
)

// ErrNodeRevoked reports that this node's identity was withdrawn: the head
// answered that it holds no such node, or the config channel that the node is
// revoked. Neither an outage nor a restart of the head or the gateway is it.
var ErrNodeRevoked = errors.New(
	"this device was revoked, so restarting will not bring it back — " +
		"remove its saved identity with leave, then enroll it again",
)

const (
	// receivedErrorFormat is how LocalBackend logs an error from the control
	// client. The error is its one argument.
	receivedErrorFormat = "Received error: %v"

	// nodeNotFound is that error, whole, when the head holds no such node. It
	// is compared for equality: a proxy's "404 page not found", another
	// status, and a transport error that quotes this text are all not it.
	// "node removed from tailnet" is controlclient.ErrNodeRemoved, which the
	// library puts in front of every 404.
	nodeNotFound = "PollNetMap: node removed from tailnet: initial fetch failed 404: node not found"
)

// revocation is the signal that the head has removed this node. It is raised
// at most once and never lowered.
type revocation struct {
	once sync.Once
	ch   chan struct{}

	// answered404 is set once any poll has been answered 404, the head's
	// "node not found" or not. From then on the library may be in NeedsLogin
	// on its own account, and only a login URL is the head asking for one.
	answered404 atomic.Bool
}

func newRevocation() *revocation { return &revocation{ch: make(chan struct{})} }

// watch returns a log function that raises the signal on the head's answer,
// and passes every line on to next (nil is silence).
//
// LocalBackend calls it with its mutex held. So it only closes a channel:
// closing the engine from here would wait for that same mutex.
func (r *revocation) watch(next logger.Logf) logger.Logf {
	return func(format string, args ...any) {
		if pollAnswered404(format, args) {
			r.answered404.Store(true)
		}
		if headHoldsNoSuchNode(format, args) {
			r.once.Do(func() { close(r.ch) })
		}
		if next != nil {
			next(format, args...)
		}
	}
}

func (r *revocation) raised() bool {
	select {
	case <-r.ch:
		return true
	default:
		return false
	}
}

func headHoldsNoSuchNode(format string, args []any) bool {
	if format != receivedErrorFormat || len(args) != 1 {
		return false
	}
	err, ok := args[0].(error)
	return ok && err.Error() == nodeNotFound
}

// pollAnswered404 reports whether the line is the control client's error for
// a poll answered 404, whatever the answer said. LocalBackend logs it and
// then, in the same breath, goes to NeedsLogin.
func pollAnswered404(format string, args []any) bool {
	if format != receivedErrorFormat || len(args) != 1 {
		return false
	}
	err, ok := args[0].(error)
	return ok && errors.Is(err, controlclient.ErrNodeRemoved)
}

// asksForLogin reports whether notify is the head asking this node to log in,
// which on a rejoin is the head refusing the identity it came back on.
//
// It is needsLogin until a poll has been answered 404. After that the state
// alone says nothing: the library sits in NeedsLogin because of the 404, and
// leaves it at the next netmap. A login URL still says it, as only a refused
// registration produces one.
func (r *revocation) asksForLogin(notify ipn.Notify) bool {
	if r.answered404.Load() {
		return notify.BrowseToURL != nil && *notify.BrowseToURL != ""
	}
	return needsLogin(notify)
}

// Revoked is closed once the head has answered that it no longer holds this
// node. It is nil, and so never ready, on a Node built by New: the log of a
// server the caller started is the caller's.
func (n *Node) Revoked() <-chan struct{} {
	if n == nil {
		return nil
	}
	return n.revoked
}

// UntilRevoked returns a context that ends with ctx, or with ErrNodeRevoked as
// its cause once the head has removed this node. The receiver closes nothing:
// whoever runs on the context stops, and then closes the Node from its own
// goroutine.
func (n *Node) UntilRevoked(ctx context.Context) (context.Context, context.CancelFunc) {
	ctx, cancel := untilClosed(ctx, n.Revoked())
	return ctx, func() { cancel(nil) }
}

func untilClosed(ctx context.Context, revoked <-chan struct{}) (context.Context, context.CancelCauseFunc) {
	ctx, cancel := context.WithCancelCause(ctx)
	go func() {
		select {
		case <-revoked:
			cancel(ErrNodeRevoked)
		case <-ctx.Done():
		}
	}()
	return ctx, cancel
}
