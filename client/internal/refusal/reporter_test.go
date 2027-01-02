package refusal

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

type mothership struct {
	mu      sync.Mutex
	status  int
	batches []Batch
	headers []http.Header
}

func (m *mothership) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	m.mu.Lock()
	defer m.mu.Unlock()
	var b Batch
	_ = json.NewDecoder(r.Body).Decode(&b)
	m.batches = append(m.batches, b)
	m.headers = append(m.headers, r.Header.Clone())
	if r.URL.Path != Path {
		w.WriteHeader(http.StatusNotFound)
		return
	}
	w.WriteHeader(m.status)
}

func harness(t *testing.T, status int, configure ...func(*Reporter)) (*mothership, chan Attempt, chan time.Time, *[]string, func()) {
	// Both channels are unbuffered, so a send completes only once the loop
	// has taken it: a second tick proves the first tick's report is done.
	m := &mothership{status: status}
	srv := httptest.NewServer(m)
	in, ticks := make(chan Attempt), make(chan time.Time)
	var lines []string
	var mu sync.Mutex
	r := &Reporter{
		BaseURL: srv.URL, Credential: "node-secret", HTTP: srv.Client(),
		Attempts: in, Ticks: ticks, Now: func() time.Time { return t0 },
		Log: func(f string, a ...any) { mu.Lock(); lines = append(lines, fmt.Sprintf(f, a...)); mu.Unlock() },
	}
	for _, configure := range configure {
		configure(r)
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() { r.Run(ctx); close(done) }()
	return m, in, ticks, &lines, func() { cancel(); <-done; srv.Close() }
}

func TestNothingIsSentUntilThereIsSomethingToSay(t *testing.T) {
	m, _, ticks, _, stop := harness(t, http.StatusNoContent)
	ticks <- t0
	ticks <- t0 // a second tick proves the first was handled
	stop()
	if len(m.batches) != 0 {
		t.Fatalf("sent %d empty batches", len(m.batches))
	}
}

func TestATickSendsTheBatchWithTheNodesCredential(t *testing.T) {
	m, in, ticks, lines, stop := harness(t, http.StatusNoContent)
	in <- Attempt{Side: Destination, Src: mac, Dst: cedar, Port: 8080}
	in <- Attempt{Side: Destination, Src: mac, Dst: cedar, Port: 8080}
	ticks <- t0
	ticks <- t0
	stop()
	if len(m.batches) != 1 || m.batches[0].Edges[0].Count != 2 {
		t.Fatalf("batches %+v", m.batches)
	}
	h := m.headers[0]
	if h.Get("Authorization") != "Bearer node-secret" || h.Get("X-Node-Capver") == "" || h.Get("Content-Type") != "application/json" {
		t.Fatalf("headers %v", h)
	}
	for _, line := range *lines {
		if strings.Contains(line, "node-secret") {
			t.Fatalf("the credential was logged: %q", line)
		}
	}
	if !anyContains(*lines, "reported 1 refused") || !anyContains(*lines, "fd06:6e7:0:2::4 -> fd06:6e7:0:2::5:8080") {
		t.Fatalf("log %q", *lines)
	}
}

func TestAFailedReportIsKeptAndMergedIntoTheNext(t *testing.T) {
	m, in, ticks, _, stop := harness(t, http.StatusServiceUnavailable)
	in <- Attempt{Side: Destination, Src: mac, Dst: cedar, Port: 8080}
	ticks <- t0
	// in is unbuffered: this send completes only once the first report is done.
	in <- Attempt{Side: Destination, Src: mac, Dst: cedar, Port: 8080}
	m.mu.Lock()
	m.status = http.StatusNoContent
	m.mu.Unlock()
	ticks <- t0
	ticks <- t0
	stop()
	if len(m.batches) != 2 || m.batches[1].Edges[0].Count != 2 {
		t.Fatalf("batches %+v", m.batches)
	}
}

func TestABatchTheMothershipWillNeverTakeIsDropped(t *testing.T) {
	for _, status := range []int{http.StatusNotFound, http.StatusUnprocessableEntity} {
		m, in, ticks, lines, stop := harness(t, status)
		in <- Attempt{Side: Destination, Src: mac, Dst: cedar, Port: 8080}
		ticks <- t0
		ticks <- t0
		stop()
		if len(m.batches) != 1 {
			t.Fatalf("%d: batches %+v", status, m.batches)
		}
		if !anyContains(*lines, "dropped") {
			t.Fatalf("%d: log %q", status, *lines)
		}
	}
}

func TestAPeersRejectionIsLoggedOnceAMinuteAndNeverSent(t *testing.T) {
	m, in, ticks, lines, stop := harness(t, http.StatusNoContent)
	for i := 0; i < 5; i++ {
		in <- Attempt{Side: Rejected, Src: mac, Dst: cedar, Port: 8080}
	}
	ticks <- t0
	ticks <- t0
	stop()
	if len(m.batches) != 0 {
		t.Fatalf("a rejection was reported: %+v", m.batches)
	}
	n := 0
	for _, line := range *lines {
		if strings.Contains(line, "refused by fd06:6e7:0:2::5's rules: fd06:6e7:0:2::5:8080") {
			n++
		}
	}
	if n != 1 {
		t.Fatalf("logged %d times; want once: %q", n, *lines)
	}
}

func anyContains(lines []string, s string) bool {
	for _, l := range lines {
		if strings.Contains(l, s) {
			return true
		}
	}
	return false
}

func TestARejectionIsLoggedAgainAfterAMinute(t *testing.T) {
	// The test hands the loop every reading of the clock, so a reading is the
	// time the test means whichever goroutine runs first. A clock the test
	// moved after a send would not be: the send returns once the loop has
	// taken the attempt, which is before the loop reads the time for it, and a
	// first rejection read at 59 seconds is never logged a second time.
	var mu sync.Mutex
	n := 0
	in, ticks, clock := make(chan Attempt), make(chan time.Time), make(chan time.Time)
	r := &Reporter{
		Attempts: in, Ticks: ticks,
		Now: func() time.Time { return <-clock },
		Log: func(string, ...any) { mu.Lock(); n++; mu.Unlock() },
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() { r.Run(ctx); close(done) }()

	// Each takes the one reading the loop makes for it. The loop reads the
	// clock once for a rejection and once for a tick.
	rejected := func(after time.Duration) {
		t.Helper()
		hand(t, in, Attempt{Side: Rejected, Src: mac, Dst: cedar, Port: 8080}, "the rejection")
		hand(t, clock, t0.Add(after), "the time of the rejection")
	}
	tick := func(after time.Duration) {
		t.Helper()
		hand(t, ticks, t0.Add(after), "the tick")
		hand(t, clock, t0.Add(after), "the time of the tick")
	}
	// A tick is taken only once the loop is done with what came before it, so
	// the count after one is the count of everything before it.
	logged := func(want int, when string) {
		t.Helper()
		mu.Lock()
		defer mu.Unlock()
		if n != want {
			t.Fatalf("%s: logged %d times; want %d", when, n, want)
		}
	}

	rejected(0)
	tick(59 * time.Second)
	logged(1, "the first rejection")
	rejected(59 * time.Second)
	tick(time.Minute)
	logged(1, "a second inside the minute")
	rejected(time.Minute)
	cancel()
	<-done
	logged(2, "a third a minute after the first")
}

// hand gives the reporter's loop one value on a channel it reads. A loop that
// never takes it has stopped reading where the test expects it to, and the
// test says so and does not hang.
func hand[T any](t *testing.T, to chan<- T, value T, what string) {
	t.Helper()
	select {
	case to <- value:
	case <-time.After(10 * time.Second):
		t.Fatalf("the reporter did not take %s", what)
	}
}

// While 6net refuses this node nothing is sent, and what is counted meanwhile goes out
// once the node is served.
func TestNothingIsSentWhileTheNodeIsRefused(t *testing.T) {
	var refused atomic.Bool
	m, in, ticks, _, stop := harness(t, http.StatusNoContent, func(r *Reporter) {
		r.Refused = func() error {
			if refused.Load() {
				return errors.New("unknown_peer")
			}
			return nil
		}
	})
	refused.Store(true)
	in <- Attempt{Side: Destination, Src: mac, Dst: cedar, Port: 8080}
	ticks <- t0
	in <- Attempt{Side: Destination, Src: mac, Dst: cedar, Port: 8080}
	m.mu.Lock()
	if len(m.batches) != 0 {
		t.Errorf("sent %+v while the node was refused", m.batches)
	}
	m.mu.Unlock()
	refused.Store(false)
	ticks <- t0
	ticks <- t0
	stop()
	if len(m.batches) != 1 || m.batches[0].Edges[0].Count != 2 {
		t.Fatalf("batches %+v, want one with both", m.batches)
	}
}
