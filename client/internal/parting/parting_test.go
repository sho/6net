package parting

import (
	"context"
	"fmt"
	"net/netip"
	"slices"
	"sync"
	"testing"
	"testing/synctest"
	"time"
)

// overlay is far nodes that each answer after a time of their own, or never, and
// connections with them. It writes down what is done and when.
type overlay struct {
	mu    sync.Mutex
	began time.Time
	// after is how long each node takes to answer, and one with none is gone.
	after map[netip.Addr]time.Duration
	// asked is when each node was asked, and cuts when each connection was cut.
	asked map[netip.Addr][]time.Duration
	cuts  map[int]time.Duration
	order []int
	// unheard is how many connections of nodes that answer have been cut since
	// the node was last asked, and most the most there were over all of them.
	unheard map[netip.Addr]int
	most    int
}

var local = netip.MustParseAddr("fd06:6e7:0:1::1")

func far(n int) netip.Addr { return netip.MustParseAddr(fmt.Sprintf("fd06:6e7:0:1::f:%x", n)) }

func newOverlay(after map[netip.Addr]time.Duration) *overlay {
	return &overlay{
		began: time.Now(), after: after, asked: map[netip.Addr][]time.Duration{},
		cuts: map[int]time.Duration{}, unheard: map[netip.Addr]int{},
	}
}

func (o *overlay) ask(ctx context.Context, from, to netip.Addr) bool {
	o.mu.Lock()
	o.asked[to] = append(o.asked[to], time.Since(o.began))
	takes, there := o.after[to]
	o.mu.Unlock()
	if !there || from != local {
		<-ctx.Done()
		return false
	}
	select {
	case <-time.After(takes):
	case <-ctx.Done():
		return false
	}
	o.mu.Lock()
	defer o.mu.Unlock()
	o.unheard[to] = 0
	return true
}

// open is n connections to each of some nodes, a node after the other.
func (o *overlay) open(n int, nodes ...netip.Addr) (open []Conn) {
	for _, node := range nodes {
		for range n {
			at, over := len(open), make(chan struct{})
			open = append(open, Conn{Local: local, Far: node, Over: over, Cut: func() {
				o.mu.Lock()
				defer o.mu.Unlock()
				o.cuts[at] = time.Since(o.began)
				o.order = append(o.order, at)
				if _, there := o.after[node]; there {
					o.unheard[node]++
				}
				all := 0
				for _, some := range o.unheard {
					all += some
				}
				o.most = max(o.most, all)
				close(over)
			}})
		}
	}
	return open
}

const trip = 40 * time.Millisecond

func TestConnectionsAreCutABatchAtATimeAndTheirNodesAskedAfterEach(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		// The second answers a little later, so the first's go first.
		const later = trip + time.Millisecond
		o := newOverlay(map[netip.Addr]time.Duration{far(1): trip, far(2): later})
		End(o.open(20, far(1), far(2)), o.ask, Limit)

		// Before the first batch, and after each that has one of its own.
		if want := []time.Duration{0, trip, 2 * trip}; !slices.Equal(o.asked[far(1)], want) {
			t.Errorf("the first node was asked at %v, want %v", o.asked[far(1)], want)
		}
		if want := []time.Duration{0, 2 * trip, 2*trip + later}; !slices.Equal(o.asked[far(2)], want) {
			t.Errorf("the second node was asked at %v, want %v", o.asked[far(2)], want)
		}
		for at := range 40 {
			if want := []time.Duration{trip, 2 * trip, 2*trip + later}[at/batch]; o.cuts[at] != want {
				t.Errorf("connection %d was cut after %s, want %s", at, o.cuts[at], want)
			}
		}
		if !slices.IsSorted(o.order) || len(o.order) != 40 {
			t.Errorf("they were cut in the order %v, want the order given, each once", o.order)
		}
		if o.most != batch {
			t.Errorf("%d resets at once had no answer after them, want %d at the most", o.most, batch)
		}
		if took := time.Since(o.began); took != 2*trip+2*later {
			t.Errorf("it took %s, want %s: until the last answer and no longer", took, 2*trip+2*later)
		}
	})
}

// However many nodes are gone, they cost one question, and those that are there
// are told meanwhile.
func TestNodesThatAreGoneCostOneQuestionTogether(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		o := newOverlay(map[netip.Addr]time.Duration{far(0): trip})
		nodes := []netip.Addr{far(100), far(101), far(102), far(103), far(104), far(0)}
		End(o.open(batch, nodes...), o.ask, Limit)

		for at := range len(nodes) * batch {
			want := quiet
			if at >= 5*batch {
				want = trip
			}
			if o.cuts[at] != want {
				t.Errorf("connection %d was cut after %s, want %s", at, o.cuts[at], want)
			}
		}
		for _, node := range nodes[:5] {
			if len(o.asked[node]) != 1 {
				t.Errorf("%s was asked %d times, want once", node, len(o.asked[node]))
			}
		}
		if took := time.Since(o.began); took != quiet+Leave {
			t.Errorf("it took %s, want %s", took, quiet+Leave)
		}
	})
}

// A node that answers and is then gone is waited for once more.
func TestANodeThatGoesQuietIsNotAskedAgain(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		o := newOverlay(map[netip.Addr]time.Duration{far(1): trip, far(2): trip})
		time.AfterFunc(trip+trip/2, func() {
			o.mu.Lock()
			defer o.mu.Unlock()
			delete(o.after, far(1))
		})
		End(o.open(3*batch, far(1), far(2)), func(ctx context.Context, from, to netip.Addr) bool {
			answered := o.ask(ctx, from, to)
			o.mu.Lock()
			defer o.mu.Unlock()
			_, there := o.after[to]
			if answered && !there {
				o.mu.Unlock()
				<-ctx.Done()
				o.mu.Lock()
			}
			return answered && there
		}, Limit)

		if got := len(o.asked[far(1)]); got != 2 {
			t.Errorf("the node that went quiet was asked %d times, want 2", got)
		}
		if got := len(o.asked[far(2)]); got != 4 {
			t.Errorf("the node that is there was asked %d times, want 4", got)
		}
		if len(o.cuts) != 6*batch {
			t.Errorf("%d connections were cut, want all %d", len(o.cuts), 6*batch)
		}
		if took, want := time.Since(o.began), trip+quiet+3*trip+Leave; took != want {
			t.Errorf("it took %s, want %s", took, want)
		}
	})
}

func TestWhatThereIsNoTimeForIsCutTogetherBeforeTheEnd(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		// Seven answers and the first fit in what is waited for.
		const slow = 300 * time.Millisecond
		o := newOverlay(map[netip.Addr]time.Duration{far(1): slow})
		End(o.open(20*batch, far(1)), o.ask, Limit)

		last := Limit - Limit/5
		for at := range 20 * batch {
			want := min(time.Duration(1+at/batch)*slow, last)
			if o.cuts[at] != want {
				t.Fatalf("connection %d was cut after %s, want %s", at, o.cuts[at], want)
			}
		}
		if took := time.Since(o.began); took != last+slow {
			t.Errorf("it took %s, want %s: the last are asked after too", took, last+slow)
		}
	})
}

func TestItEndsAtItsLimit(t *testing.T) {
	for name, c := range map[string]struct {
		within time.Duration
		answer time.Duration
	}{
		"its own":                     {Limit, 900 * time.Millisecond},
		"a shorter one":               {time.Second, 300 * time.Millisecond},
		"shorter than one node's own": {quiet / 2, time.Hour},
	} {
		t.Run(name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				o := newOverlay(map[netip.Addr]time.Duration{far(1): c.answer})
				End(o.open(20*batch, far(1)), o.ask, c.within)
				if took := time.Since(o.began); took > c.within {
					t.Errorf("it took %s, want %s at the most", took, c.within)
				}
				if len(o.cuts) != 20*batch {
					t.Errorf("%d connections were cut, want all %d", len(o.cuts), 20*batch)
				}
			})
		})
	}
}

// One that is not over though it was told to end does not keep the others.
func TestAConnectionThatDoesNotEndIsNotWaitedForLong(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		o := newOverlay(map[netip.Addr]time.Duration{far(1): trip})
		open := o.open(2*batch, far(1))
		open[0].Over = make(chan struct{})
		End(open, o.ask, Limit)
		if got, want := o.cuts[batch], trip+quiet+trip; got != want {
			t.Errorf("the second batch was cut after %s, want %s", got, want)
		}
	})
}

func TestNobodyIsWaitedForWhereThereIsNobodyToAsk(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		o := newOverlay(nil)
		End(nil, o.ask, Limit)
		End(o.open(3*batch, far(1)), nil, Limit)
		if took := time.Since(o.began); took != 0 || len(o.cuts) != 3*batch || len(o.asked) != 0 {
			t.Errorf("it took %s, cut %d and asked %v; want no time, all %d cut and nobody asked", took, len(o.cuts), o.asked, 3*batch)
		}
	})
}

// Where the time is up before the last few are answered for, their node is asked
// once more in what is left.
func TestTheLastFewAreAskedAfterWhereTheirAnswerWasCutShort(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		const slow = 500 * time.Millisecond
		o := newOverlay(map[netip.Addr]time.Duration{far(1): slow})
		End(o.open(4*batch, far(1)), o.ask, Limit)
		if o.cuts[4*batch-1] != 4*slow {
			t.Fatalf("the last was cut after %s, want %s", o.cuts[4*batch-1], 4*slow)
		}
		if took, want := time.Since(o.began), Limit-Limit/5+slow; took != want {
			t.Errorf("it took %s, want %s: the last few are asked after", took, want)
		}
	})
}

// The first questions go out a batch at a time, and no batch waits for the
// answers to the one before it. Nothing is cut before the last of them.
func TestTheFirstQuestionsGoABatchAtATime(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		var nodes []netip.Addr
		after := map[netip.Addr]time.Duration{}
		for n := range 2*batch + 1 {
			nodes = append(nodes, far(n))
			// At once, but for golang/go#76691: before go1.27, timers of no time at all
			// in a synctest bubble can crash the race detector.
			after[far(n)] = time.Nanosecond
		}
		delete(after, far(0)) // which is gone
		o := newOverlay(after)
		End(o.open(1, nodes...), o.ask, Limit)
		for n, node := range nodes {
			if want := time.Duration(n/batch) * apart; o.asked[node][0] != want {
				t.Errorf("node %d was asked after %s, want %s", n, o.asked[node][0], want)
			}
			if o.cuts[n] < 2*apart {
				t.Errorf("connection %d was cut after %s, before the last question at %s", n, o.cuts[n], 2*apart)
			}
		}
	})
}

// The first questions do not outlast the time for the resets, however many nodes
// there are.
func TestTheFirstQuestionsEndWithTheTimeForTheResets(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		var nodes []netip.Addr
		for n := range 40 * batch {
			nodes = append(nodes, far(n))
		}
		o := newOverlay(map[netip.Addr]time.Duration{})
		const within = 100 * time.Millisecond
		End(o.open(1, nodes...), o.ask, within)
		if took := time.Since(o.began); took > within {
			t.Errorf("it took %s, want no more than %s", took, within)
		}
	})
}
