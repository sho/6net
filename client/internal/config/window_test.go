package config

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/overlayhttp"
)

// held is a mothership that holds every ask open until the node gives it up
// or the test ends, which is a poll whose connection the gateway has dropped
// and a mothership that ignores the window alike. asks carries each ask as it
// arrives.
func held(t *testing.T) (*Client, chan url.Values) {
	t.Helper()

	asks := make(chan url.Values, 16)
	release := make(chan struct{})

	c := client(t, store(t), func(w http.ResponseWriter, r *http.Request) {
		asks <- r.URL.Query()
		select {
		case <-r.Context().Done():
		case <-release:
		}
	})
	// After the client's own cleanup is registered, so it runs before the
	// server waits for its handlers.
	t.Cleanup(func() { close(release) })

	return c, asks
}

// running starts Run and answers what it returned once the test's context ends.
func running(t *testing.T, c *Client) {
	t.Helper()

	ctx, cancel := context.WithCancel(t.Context())
	done := make(chan struct{})
	go func() {
		defer close(done)
		_ = c.Run(ctx, func(*Document) error { return nil })
	}()
	t.Cleanup(func() {
		cancel()
		<-done
	})
}

func next(t *testing.T, asks chan url.Values, within time.Duration, why string) url.Values {
	t.Helper()

	select {
	case ask := <-asks:
		return ask
	case <-time.After(within):
		t.Fatalf("no ask within %s: %s", within, why)
		return nil
	}
}

func none(t *testing.T, asks chan url.Values, during time.Duration, why string) {
	t.Helper()

	select {
	case <-asks:
		t.Fatalf("an ask within %s: %s", during, why)
	case <-time.After(during):
	}
}

func TestEveryAskNamesAThirtySecondWindowAndIsBoundedThreeSecondsPastIt(t *testing.T) {
	var asked url.Values
	c := client(t, store(t), func(w http.ResponseWriter, r *http.Request) {
		asked = r.URL.Query()
		w.WriteHeader(http.StatusNotModified)
	})

	if _, err := c.Pull(t.Context()); !errors.Is(err, ErrUnchanged) {
		t.Fatalf("Pull = %v", err)
	}
	if got := asked.Get("timeout_ms"); got != "30000" {
		t.Fatalf("timeout_ms = %q, want the thirty-second window", got)
	}
	if c.window != 30*time.Second || c.bound != 33*time.Second {
		t.Fatalf("window %s and bound %s, want 30s and 33s", c.window, c.bound)
	}
}

func TestTheWindowNamedIsTheClientsOwn(t *testing.T) {
	var asked url.Values
	c := client(t, store(t), func(w http.ResponseWriter, r *http.Request) {
		asked = r.URL.Query()
		w.WriteHeader(http.StatusNotModified)
	})
	c.window = 1500 * time.Millisecond

	if _, err := c.Pull(t.Context()); !errors.Is(err, ErrUnchanged) {
		t.Fatalf("Pull = %v", err)
	}
	if got := asked.Get("timeout_ms"); got != "1500" {
		t.Fatalf("timeout_ms = %q, want 1500", got)
	}
}

// A mothership that says nothing: a dropped connection, or one that holds for
// its own sixty seconds whatever window it is given. The ask ends at the
// client's bound, as a transport failure, and the loop asks again.
func TestAnAskNeverAnsweredEndsAtItsBoundAndIsAskedAgain(t *testing.T) {
	c, asks := held(t)
	c.window, c.bound = 50*time.Millisecond, 150*time.Millisecond

	started := time.Now()
	_, err := c.Pull(t.Context())
	took := time.Since(started)

	var transport *url.Error
	if !errors.As(err, &transport) || !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("Pull = %v, want a transport failure that ran out of time", err)
	}
	if took < 150*time.Millisecond || took > 2*time.Second {
		t.Fatalf("the ask ended after %s, want its 150ms bound", took)
	}
	next(t, asks, time.Second, "the ask that ran out of time")

	c.retry.base = time.Millisecond
	running(t, c)
	next(t, asks, 2*time.Second, "the loop's first ask")
	next(t, asks, 2*time.Second, "the loop asks again after an ask ends at its bound")
}

func TestAnAbandonedAskIsAskedAgainAtOnce(t *testing.T) {
	c, asks := held(t)

	// Neither wait the loop has would let a second ask through in time, so one
	// that arrives was made at once.
	c.MinPoll, c.retry.base = time.Hour, time.Hour

	var probed int
	c.Failover = func(context.Context, error) (*Document, error) {
		probed++
		return nil, errors.New("no other gateway")
	}

	var mu sync.Mutex
	var said []string
	c.Log = func(format string, args ...any) {
		mu.Lock()
		defer mu.Unlock()
		said = append(said, fmt.Sprintf(format, args...))
	}

	running(t, c)
	first := next(t, asks, 2*time.Second, "the loop's first ask")

	c.Abandon(time.Now())
	second := next(t, asks, 2*time.Second, "an abandoned ask is asked again at once")

	if first.Get("timeout_ms") != second.Get("timeout_ms") || second.Has("since") {
		t.Fatalf("the second ask %v is not the first %v again", second, first)
	}
	if probed != 0 {
		t.Fatalf("an abandoned ask probed another gateway %d times", probed)
	}
	if c.Ready() {
		t.Fatal("an abandoned ask made the node ready")
	}

	mu.Lock()
	defer mu.Unlock()
	if len(said) != 1 || said[0] != ErrAbandoned.Error() {
		t.Fatalf("log = %q, want the one line saying the ask was abandoned", said)
	}
}

func TestOnlyOneAskIsAbandonedInTheGap(t *testing.T) {
	c, asks := held(t)
	c.MinPoll, c.retry.base = time.Hour, time.Hour
	c.gap = 300 * time.Millisecond

	running(t, c)
	next(t, asks, 2*time.Second, "the loop's first ask")

	c.Abandon(time.Now())
	next(t, asks, 2*time.Second, "the first abandoned ask is asked again")

	// A gateway that goes on dropping its connections says so again and again.
	for range 20 {
		c.Abandon(time.Now())
	}
	none(t, asks, 150*time.Millisecond, "a second ask was abandoned inside the gap")

	time.Sleep(200 * time.Millisecond)
	c.Abandon(time.Now())
	next(t, asks, 2*time.Second, "past the gap an ask is abandoned again")
}

func TestAnAskSentSinceTheFailureIsLeftAlone(t *testing.T) {
	c, asks := held(t)
	c.MinPoll, c.retry.base = time.Hour, time.Hour

	failed := time.Now()
	time.Sleep(5 * time.Millisecond)

	running(t, c)
	next(t, asks, 2*time.Second, "the loop's first ask")

	c.Abandon(failed)
	none(t, asks, 150*time.Millisecond, "an ask sent after the failure was abandoned")

	// And leaving it alone did not use up the gap.
	c.Abandon(time.Now())
	next(t, asks, 2*time.Second, "the ask sent before a later failure is abandoned")
}

func TestAbandonBetweenAsksDoesNothingAndUsesNoGap(t *testing.T) {
	c, asks := held(t)
	c.MinPoll, c.retry.base = time.Hour, time.Hour

	// No ask in flight: nothing to end, and nothing remembered.
	c.Abandon(time.Now())
	c.Abandon(time.Now())

	running(t, c)
	next(t, asks, 2*time.Second, "the loop's first ask")

	c.Abandon(time.Now())
	next(t, asks, 2*time.Second, "the first ask in flight is abandoned")
}

func TestAnAnsweredAskIsNotAbandoned(t *testing.T) {
	answered := make(chan struct{})
	c := client(t, store(t), func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
		w.(http.Flusher).Flush()
		close(answered)

		// The document is still on its way when the node is told its
		// connections are gone.
		time.Sleep(100 * time.Millisecond)
		_ = json.NewEncoder(w).Encode(document(7))
	})

	go func() {
		<-answered
		time.Sleep(20 * time.Millisecond)
		c.Abandon(time.Now())
	}()

	doc, err := c.Pull(t.Context())
	if err != nil || doc.Revision != 7 {
		t.Fatalf("Pull = %v, %v; want the document it was already being sent", doc, err)
	}
}

// telling is a way to the gateway that says something to the client as each
// answer comes back, before the client has seen it: where the daemon's own
// tells the poll what a request found.
type telling struct {
	overlayhttp.Hop
	tell func()
}

func (h telling) Do(r *http.Request) (*http.Response, error) {
	response, err := h.Hop.Do(r)
	h.tell()
	return response, err
}

// An ask given up in the instant its answer began to arrive has an answer
// that can no longer be read. It is asked again like any other given up, and
// is not a failure to wait out.
func TestAnAskGivenUpAsItsAnswerArrivesIsAskedAgainAndNotFailed(t *testing.T) {
	var asks atomic.Int32
	c := client(t, store(t), func(w http.ResponseWriter, r *http.Request) {
		asks.Add(1)
		if r.URL.Query().Has("since") {
			<-r.Context().Done()
			return
		}
		writeJSON(t, w, http.StatusOK, document(7))
	})
	c.MinPoll, c.retry.base = time.Hour, time.Hour

	var told atomic.Bool
	c.http = telling{Hop: c.http, tell: func() {
		if told.CompareAndSwap(false, true) {
			c.Abandon(time.Now())
		}
	}}

	var mu sync.Mutex
	var said []string
	c.Log = func(format string, args ...any) {
		mu.Lock()
		defer mu.Unlock()
		said = append(said, fmt.Sprintf(format, args...))
	}

	applied := make(chan int64, 4)
	ctx, cancel := context.WithCancel(t.Context())
	done := make(chan struct{})
	go func() {
		defer close(done)
		_ = c.Run(ctx, func(doc *Document) error {
			applied <- doc.Revision
			return nil
		})
	}()
	t.Cleanup(func() {
		cancel()
		<-done
	})

	select {
	case revision := <-applied:
		if revision != 7 {
			t.Fatalf("applied revision %d, want 7", revision)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("the document was not applied: the ask given up was waited out as a failure")
	}
	if got := asks.Load(); got < 2 {
		t.Fatalf("%d asks, want the one given up and the one that was answered", got)
	}

	mu.Lock()
	defer mu.Unlock()
	if len(said) != 1 || said[0] != ErrAbandoned.Error() {
		t.Fatalf("log = %q, want the one line saying the ask was given up", said)
	}
}
