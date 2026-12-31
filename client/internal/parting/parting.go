// Package parting ends the connections a node carries for its peers when the
// node is about to stop, so that the peers hear of it.
//
// A reset is sent once, and is only queued on the node when a connection is
// over. A node that is closed drops what it has queued, and a queue on the way
// that is full drops what is in it. A peer whose reset is lost, and that is only
// reading, is told nothing. So the resets go a few at a time, and the far nodes
// are asked for an answer between them.
//
// It is for a node that stops. What a document takes away is ended at once, by
// whoever carries it: access that is withdrawn is not kept open for this.
package parting

import (
	"context"
	"net/netip"
	"sync"
	"time"
)

// Limit is the longest that a stop takes over it. It is short because a stop is
// waited for: a container is given ten seconds before it is killed. And it costs
// little to be short, since what is still open at the limit is reset at once,
// which is no worse than to have reset everything at once.
//
// Four fifths of it are for the resets that are waited for. That is a round trip
// for each batch and one more before the first, so the 256 connections a peer
// may have through a share fit where a round trip takes a seventh of a second.
const Limit = 3 * time.Second

const (
	// batch is how many connections are reset before their nodes are asked, over
	// all nodes together. A node queues 32 packets for a DERP server, whoever
	// they are for, and the server 32 for one client; where there is no more
	// room, packets are lost. This leaves half to everything else.
	batch = 16
	// apart is how long after one another the first questions go out, a batch of
	// them at a time: long enough for a batch to leave the node, and short enough
	// that a thousand nodes are asked in a third of a second.
	apart = 5 * time.Millisecond
	// quiet is how long a node has for an answer. One that gives none is taken
	// for gone, and is not asked again.
	quiet = time.Second
)

// Leave is how long resets that nobody answers for have to leave this node, before
// it is closed or sends much else.
const Leave = 50 * time.Millisecond

// Conn is a connection to a peer.
type Conn struct {
	// Local is this node's address on it, and Far the peer's.
	Local, Far netip.Addr
	// Cut resets it, and returns without waiting for that.
	Cut func()
	// Over is closed once whatever was still to be said to the peer of it is
	// queued on the node.
	Over <-chan struct{}
}

// Ask is whether the node at far answered before ctx ended, asked from local.
// What was queued for that node before the question has to go out ahead of it, so
// that an answer says that the resets have had their turn (tsnode.Node.Ask).
type Ask func(ctx context.Context, local, far netip.Addr) bool

// path is a far node as it is asked: by which of its addresses, and from which
// of this node's. A node in two organizations with this one is asked in each.
type path struct{ local, far netip.Addr }

func (c Conn) path() path { return path{c.Local, c.Far} }

// End resets every connection there is, and returns once the far nodes have
// answered that they had their turn, or when it has had all of within. There are
// to be no new ones by now. A nil ask is answered by nobody.
//
// Every node is asked once before anything is reset. The questions go out a batch
// at a time too, for they fill the same queues, but no batch waits for the
// answers to the one before it (apart). So nodes that are gone by then cost the
// time of one question and not of one each, and the others are not kept waiting
// for them. The connections of a node that has answered go a batch at a time, in
// the order given. A node that goes quiet once it has answered costs the time of
// one question for the batch that meets it, and what it has left is not reset
// with a batch any more. Several that do, in as many batches, cost it each time.
//
// The connections of a node that did not answer, and what is left when a fifth
// of within is, are reset at once and together. Those resets may not arrive, and
// for such a peer it is then as if this node had vanished.
//
// The connections still open go on carrying meanwhile, by the same queues. Where
// what they send fills one, a reset may be lost and the question answered all
// the same.
func End(open []Conn, ask Ask, within time.Duration) {
	if len(open) == 0 {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), within)
	defer cancel()
	paced, done := context.WithTimeout(ctx, within-within/5)
	defer done()

	type answer struct {
		path path
		is   standing
	}
	nodes := map[path]standing{}
	all := paths(open)
	first := make(chan answer, len(all))
	for i, p := range all {
		if i > 0 && i%batch == 0 {
			select {
			case <-time.After(apart):
			case <-paced.Done():
			}
		}
		go func() { first <- answer{p, asked(paced, ask, p)} }()
	}

	left, asking := open, len(all)
	// unsure is the last batch, where the time was up before its nodes answered.
	var unsure []Conn
	for paced.Err() == nil {
		for asking > 0 && len(first) > 0 {
			a := <-first
			nodes[a.path], asking = a.is, asking-1
		}
		var some []Conn
		some, left = take(left, nodes)
		if len(some) > 0 {
			cut(paced, some)
			for p, is := range together(paced, ask, paths(some)) {
				nodes[p] = is
			}
			if paced.Err() != nil {
				unsure = some
			}
			continue
		}
		if asking == 0 {
			break
		}
		select {
		case a := <-first:
			nodes[a.path], asking = a.is, asking-1
		case <-paced.Done():
		}
	}

	cut(ctx, left)
	var there []path
	gone := false
	for _, p := range paths(append(unsure, left...)) {
		if nodes[p] == silent {
			gone = true
		} else {
			there = append(there, p)
		}
	}
	together(ctx, ask, there)
	if gone && ask != nil {
		select {
		case <-ctx.Done():
		case <-time.After(Leave):
		}
	}
}

// standing is what is known of a node.
type standing int

const (
	// unknown: it has not been asked, or the time was up before its own was.
	unknown standing = iota
	// here: it answered when it was last asked.
	here
	// silent: it had all of quiet and gave no answer.
	silent
)

// paths is the nodes that some connections are with, each once.
func paths(some []Conn) (all []path) {
	seen := map[path]bool{}
	for _, c := range some {
		if p := c.path(); !seen[p] {
			seen[p] = true
			all = append(all, p)
		}
	}
	return all
}

// take is the first batch of the connections whose nodes are here, and the
// others.
func take(all []Conn, nodes map[path]standing) (some, others []Conn) {
	for _, c := range all {
		if len(some) < batch && nodes[c.path()] == here {
			some = append(some, c)
		} else {
			others = append(others, c)
		}
	}
	return some, others
}

// cut resets each of some, and waits until they are over. One that does not end
// when it is told to is not waited for longer than a node is.
func cut(ctx context.Context, some []Conn) {
	ctx, cancel := context.WithTimeout(ctx, quiet)
	defer cancel()
	for _, c := range some {
		c.Cut()
	}
	for _, c := range some {
		select {
		case <-c.Over:
		case <-ctx.Done():
			return
		}
	}
}

// asked asks one node.
func asked(ctx context.Context, ask Ask, p path) standing {
	if ask == nil {
		return silent
	}
	own, cancel := context.WithTimeout(ctx, quiet)
	defer cancel()
	switch {
	case ask(own, p.local, p.far):
		return here
	case ctx.Err() == nil:
		return silent
	}
	return unknown
}

// together asks some nodes at the same time.
func together(ctx context.Context, ask Ask, some []path) map[path]standing {
	var mu sync.Mutex
	var each sync.WaitGroup
	all := make(map[path]standing, len(some))
	for _, p := range some {
		each.Go(func() {
			is := asked(ctx, ask, p)
			mu.Lock()
			defer mu.Unlock()
			all[p] = is
		})
	}
	each.Wait()
	return all
}
