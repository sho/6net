package enroll

import (
	"context"
	"errors"
	"fmt"
	"time"

	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
)

// WithLastMode is env with whether this node last came up in interface mode
// and what says so, which is what a start in that mode is decided on where
// the overlay ingress filter cannot be installed
// (tsnode.Options.RanOnInterface).
//
// It is what the store holds (state.Store.RanOnInterface). A caller that
// already says the node ran in interface mode is believed where the node has
// its identity: a program that embeds the client knows how it has run its own
// node, where there is no mode file too. Without an identity the answer is
// no, whoever says otherwise: there is then no node to have run.
func WithLastMode(env Env, store *state.Store) Env {
	ran, evidence := store.RanOnInterface()
	switch _, err := store.LoadNode(); {
	case err != nil:
		env.RanOnInterface, env.LastMode = false, evidence
	case env.RanOnInterface:
		env.LastMode = "the program that runs it says so"
	default:
		env.RanOnInterface, env.LastMode = ran, evidence
	}
	return env
}

// RecordMode writes down the mode node came up in, for WithLastMode at the
// next start. node may be nil, which is a node on no kernel interface.
//
// A record that cannot be written is said and no more, with one exception:
// the node is up, and what is lost is the evidence for a later start that
// may never need it. The exception is a node that came up in userspace mode
// while what is written down says interface mode. Left standing, that would
// let a later start put it on a kernel interface without the overlay ingress
// filter, as a node that had run there. That is an error, and the start it
// is returned to fails.
func RecordMode(store *state.Store, identity state.Node, node *tsnode.Node, logf func(string, ...any)) error {
	iface := ""
	if node != nil {
		iface = node.Interface()
	}
	err := saveMode(store, state.Mode{Interface: iface, NodeID: identity.NodeID, At: time.Now()})
	if err == nil {
		return nil
	}
	if iface == "" {
		if ran, evidence := store.RanOnInterface(); ran {
			return fmt.Errorf("this node is up in userspace mode, and what is written down still says it last ran in interface mode (%s): "+
				"that record could not be replaced, and is not left to speak for a later start: %w", evidence, err)
		}
	}
	if logf != nil {
		logf("could not write down the mode this node came up in: %v", err)
	}
	return nil
}

// saveMode writes the record, and is a variable so that a test can have the
// write fail.
var saveMode = (*state.Store).SaveMode

// ErrIngressFilterLost is a node stopped because its overlay ingress filter
// is out and not coming back by itself, where the node is set to run only
// behind it (Env.RequireIngressFilter).
var ErrIngressFilterLost = errors.New("the overlay ingress filter is no longer in place, and this node is set to run only behind it")

// IngressLost is why a node must stop for the filter's state, or nil. A node
// stops only for a filter that is lost (tsnode.Ingress.Lost): no table of it
// in force and none put back, or its state unreadable for three checks
// running. Not for one found out of place for the moment a removal takes,
// which is put back, nor for one with one table of its two.
func IngressLost(require bool, in tsnode.Ingress) error {
	if !require || !in.Applies || in.Installed || !in.Lost {
		return nil
	}
	return fmt.Errorf("%w: %s", ErrIngressFilterLost, in.Reason)
}

// IngressWatched is the part of a node UntilIngressLost asks of it, which a
// *tsnode.Node is.
type IngressWatched interface {
	Ingress() tsnode.Ingress
	WatchIngress(func(tsnode.Ingress))
}

// UntilIngressLost is ctx, ended with ErrIngressFilterLost as its cause when
// node's overlay ingress filter is lost, where require says the node runs
// only behind it. It takes node's one ingress watcher; stop gives it back.
// Without require, and for a node that has no such filter, it is ctx.
func UntilIngressLost(ctx context.Context, node IngressWatched, require bool) (context.Context, func()) {
	if !require || node == nil {
		return ctx, func() {}
	}
	ctx, lost := context.WithCancelCause(ctx)
	check := func(in tsnode.Ingress) {
		if err := IngressLost(true, in); err != nil {
			lost(err)
		}
	}
	node.WatchIngress(check)
	check(node.Ingress())
	return ctx, func() {
		node.WatchIngress(nil)
		lost(nil)
	}
}

// LostIngress is the ErrIngressFilterLost that ended what ran on ctx and answered err,
// or nil where something else did. An err that says it already is answered as it is, with
// what else it says (ErrGatewayUnconfirmed).
func LostIngress(ctx context.Context, err error) error {
	if errors.Is(err, ErrIngressFilterLost) {
		return err
	}
	if cause := context.Cause(ctx); errors.Is(cause, ErrIngressFilterLost) {
		return cause
	}
	return nil
}
