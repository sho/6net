package egress

import (
	"context"
	"fmt"
	"net/http"
	"slices"
	"sync"
	"time"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/parting"
	"github.com/sho/6net/client/internal/tsnode"
)

// Relays is every exit relay a node runs: one for each listener its config
// document names, each ended by itself. Both long-lived modes that serve an
// exit, the daemon and RunRelay, run this one set, so what a document means
// for a node's exits does not depend on which of them is running.
//
// One relay for each listener, and not one generation for the whole set,
// because a listener is one organization's exit. Ending them all to change
// one would close the tunnels of every organization this node is an exit for
// whenever one of them approved, withdrew or moved its service. A rebind of
// one listener is still a stop and a start, because a listener is bound to
// one port on one address and there is nothing to move.
//
// It is the config loop's own: Apply, Retry, Leave and StopAll are called one
// at a time, from there or once it has ended.
type Relays struct {
	// Listen binds a listener, and Wire turns a document into what a relay
	// is built from. NewRelays gives both as the node's own.
	Listen ListenerFactory
	Wire   func(*config.Document) Config
	// Log says what was bound, what was closed and what could not be bound,
	// and which clients a relay had no place for. A relay says that while it
	// serves, so Log is called from more than one place at once.
	Log func(format string, args ...any)
	// Ask is whether a client's node answers, which StopAll asks between the
	// connections it resets (parting.Ask). With none nobody is asked, and they
	// are all reset at once.
	Ask parting.Ask

	running map[listener]*Serving
	// document is the last one applied, and literals is its list, which is
	// the one every running relay has.
	document *config.Document
	literals []string
	// unbound is every listener document names that could not be bound, and
	// what was said of it.
	unbound map[listener]string
	// turns has room for atOnce reports, once the node is stopping, and told is
	// closed, by tell, once every reset has gone and the other reports may go.
	turns chan struct{}
	told  chan struct{}
	tell  func()
}

// atOnce is how many tunnels are reported at the same time, over all exits, while
// others are still to be reset. It is as many connections as an HTTP client keeps
// to one host, so the reports go by those and open no others.
const atOnce = http.DefaultMaxIdleConnsPerHost

// LastReports is the longest that StopAll waits for the reports once the resets
// are over. It is what a single report has for its answer (NewAdmitClient).
const LastReports = 2 * time.Second

// NewRelays is a node's exits, on the overlay as the node is on it. Nothing
// is bound until a document is applied.
func NewRelays(node *tsnode.Node, admit *AdmitClient, log func(string, ...any)) *Relays {
	return &Relays{
		Listen: OverlayListeners{Node: node},
		Wire: func(document *config.Document) Config {
			return NewConfig(document, node, admit)
		},
		Log: log,
		Ask: node.Ask,
	}
}

// Apply makes the node's exits the ones a document names. Everything here is
// what reconcile decided, and nothing here decides anything. It answers
// whether this binary is below the document's floor, where no listener is
// bound and none is closed.
//
// Whatever the decision, the relays that go on serving are given the literals
// this document allows: that list is a permission, it changes while a relay
// runs, and a change to it alone is nothing to rebind for.
//
// A listener that cannot be bound is that listener's failure and not the
// document's. The rest are bound and serve, the log says which is not bound
// and why, and Retry binds it when it can be.
func (r *Relays) Apply(document *config.Document) (below bool) {
	d := reconcile(document, r.serving())
	said := r.unbound
	r.document, r.unbound = document, nil

	// Closed before anything is bound: an address and port that one listener
	// gives up may be the one another is about to take.
	for _, l := range d.stop {
		r.stop(l)
		r.Log("egress: closed %s and the tunnels open through it: this node's document no longer names it", l)
	}

	if len(d.start) > 0 || len(r.running) > 0 {
		cfg := r.Wire(document)
		if r.allow(cfg.LiteralAllow) {
			r.Log("egress: the literals this node's exits may be asked for changed: %d now", len(cfg.LiteralAllow))
		}
		r.bind(cfg, d.start, said)
	}
	return d.do == hold
}

// Retry binds what the last document names and could not be bound, and
// touches nothing else. A document arrives only when something changes, so a
// mode calls this on each poll that finds nothing new.
func (r *Relays) Retry() {
	if len(r.unbound) == 0 {
		return
	}
	said := r.unbound
	r.unbound = nil

	var missing []listener
	for l := range said {
		missing = append(missing, l)
	}
	slices.SortFunc(missing, inOrder)
	r.bind(r.Wire(r.document), missing, said)
}

// Leave closes every listener and takes nothing new, as the node does first when
// it is told to stop, and leaves nothing for Retry to bind. The tunnels that are
// open are carried until StopAll, which is to follow.
func (r *Relays) Leave() { r.leave() }

// leave is Leave, and every connection that StopAll ends, one exit's after
// another's.
func (r *Relays) leave() (open []parting.Conn) {
	r.unbound = nil
	if r.turns == nil {
		r.turns, r.told = make(chan struct{}, atOnce), make(chan struct{})
		r.tell = sync.OnceFunc(func() { close(r.told) })
	}
	for _, l := range r.serving() {
		open = append(open, r.running[l].leave(r.turns, r.told)...)
	}
	return open
}

// StopAll ends every exit of a node that stops: it does what Leave does, resets
// the connections of all of them together, a few at a time, so that the clients
// hear of it before the node is closed (parting.End), and waits for the tunnels
// to report their close.
//
// A tunnel is reported once both its ends have their reset, a few at a time
// beside the resets of those after it (atOnce). When the last is reset, and that
// reset has had parting.Leave to go out ahead of them, all the others are
// reported together, whether or not the clients' nodes have answered by then.
//
// The resets have parting.Limit, and the reports LastReports more. It returns as
// soon as every report has its answer, and gives up those that have none by then.
func (r *Relays) StopAll() {
	open := r.leave()
	ended := make(chan struct{})
	go func() {
		defer r.tell()
		for _, c := range open {
			select {
			case <-c.Over:
			case <-ended:
				return
			}
		}
		select {
		case <-time.After(parting.Leave):
		case <-ended:
		}
	}()
	parting.End(open, r.Ask, parting.Limit)
	close(ended)

	ctx, cancel := context.WithTimeout(context.Background(), LastReports)
	defer cancel()
	var stopping sync.WaitGroup
	for _, serving := range r.running {
		stopping.Go(func() { serving.end(ctx) })
	}
	stopping.Wait()
	clear(r.running)
}

// bind binds each listener and serves on it. cfg is the document's, so a
// service is bound only if that document approves it, on the address that
// document grants. said is what has been said already of listeners that are
// not bound: one is said again only when the reason is another, so a node
// that waits does not log once a poll.
func (r *Relays) bind(cfg Config, listeners []listener, said map[listener]string) {
	for _, l := range listeners {
		cfg.Log = func(format string, args ...any) {
			r.Log("egress: %s: %s", l, fmt.Sprintf(format, args...))
		}
		serving, err := StartService(cfg, r.Listen, l.org, l.port)
		if err != nil {
			reason := err.Error()
			if r.unbound == nil {
				r.unbound = map[listener]string{}
			}
			r.unbound[l] = reason
			if said[l] != reason {
				r.Log("egress: %s is not bound, and is tried again while this node's document names it: %s", l, reason)
			}
			continue
		}

		if r.running == nil {
			r.running = map[listener]*Serving{}
		}
		r.running[l] = serving
		r.Log("egress: serving %s", l)
	}
}

// serving is the listeners that are bound, in the order reconcile compares
// them in.
func (r *Relays) serving() []listener {
	listeners := make([]listener, 0, len(r.running))
	for l := range r.running {
		listeners = append(listeners, l)
	}
	slices.SortFunc(listeners, inOrder)
	return listeners
}

// stop closes one listener and the tunnels open through it, and waits for
// their close reports, so a byte count is not lost to a rebind. The others
// are not touched.
func (r *Relays) stop(l listener) {
	r.running[l].Stop()
	delete(r.running, l)
}

// allow gives every running relay the literals a document allows, and says
// whether that gave any of them another list than it had. A relay started
// afterwards is started with the same document's list.
//
// It is one list for every relay, because a document carries one: the list
// of the organization this node itself exits through (its `egress` block),
// whichever organizations its relays serve. A document that carried a list
// for each organization a relay serves would have to be given out here by
// organization, each relay its own, and r.literals kept by organization.
func (r *Relays) allow(literals []string) bool {
	changed := !slices.Equal(r.literals, literals)
	r.literals = literals
	if !changed || len(r.running) == 0 {
		return false
	}

	for _, serving := range r.running {
		serving.Relay.SetLiteralAllow(literals)
	}
	return true
}
