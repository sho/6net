package tsnode

// How a running node learns that the head has removed it.
//
// The head answers a poll for a node it does not hold with 404 "node not
// found", inside the Noise session. genscale has no typed form of that answer:
// controlclient.Direct turns every status but 200 into a plain error,
// controlclient.Auto prefixes it and backs off, and ipnlocal.LocalBackend logs
// it and returns, with no ipn.Notify (only a vizerror gets one). The log line
// is the only place it comes out, so this file reads that one line, and
// nothing outside this package knows it does.
//
// revoked_test.go holds the pinned genscale to the line, and
// revoked_engine_test.go gets it from a real engine and a real Noise session.

import (
	"context"
	"errors"
	"sync"

	"tailscale.com/types/logger"
)

// ErrNodeRevoked reports that this node's identity was withdrawn: the head
// answered that it holds no such node, or the config channel that the node is
// revoked (enroll.Revoked). Neither an outage nor a restart of the head or the
// gateway is it, nor a gateway that knows no place at the node's address.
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
	nodeNotFound = "PollNetMap: initial fetch failed 404: node not found"
)

// revocation is the signal that the head has removed this node. It is raised
// at most once and never lowered.
type revocation struct {
	once sync.Once
	ch   chan struct{}
}

func newRevocation() *revocation { return &revocation{ch: make(chan struct{})} }

// watch returns a log function that raises the signal on the head's answer,
// and passes every line on to next (nil is silence).
//
// LocalBackend calls it with its mutex held. So it only closes a channel:
// closing the engine from here would wait for that same mutex.
func (r *revocation) watch(next logger.Logf) logger.Logf {
	return func(format string, args ...any) {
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
