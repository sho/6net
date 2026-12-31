package egress

import (
	"context"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

// counting is a control plane that admits everything and counts the reports.
func counting(t *testing.T, d *door) *atomic.Int32 {
	t.Helper()
	var reports atomic.Int32
	control := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = io.Copy(io.Discard, r.Body)
		if strings.HasSuffix(r.URL.Path, "/close") {
			reports.Add(1)
			return
		}
		_, _ = io.WriteString(w, `{"decision":"admit","fact_id":"f-1"}`)
	}))
	t.Cleanup(control.Close)
	d.Admit = NewAdmitClient(control.Client(), control.URL, "cred")
	return &reports
}

// A request that 6net admitted, and whose dial was through as the relay left, is
// reported, though there was no tunnel.
func TestARequestThatWasAdmittedIsReportedWhenTheRelayLeaves(t *testing.T) {
	d := newDoor(t, 0, 0)
	reports, reached := counting(t, d), make(chan struct{})
	d.Relay.Dial = func(ctx context.Context, _, _ string) (net.Conn, error) {
		close(reached)
		<-ctx.Done()
		near, far := net.Pipe()
		go func() { _, _ = io.Copy(io.Discard, far) }()
		return near, nil
	}
	go d.Serve(d.hands)
	client := d.client(clientAt(0))
	say(t, client, asks)
	<-reached
	open := d.Relay.leave(make(chan struct{}, 1), make(chan struct{}))
	if len(open) != 1 {
		t.Fatalf("%d connections are to be told, want 1", len(open))
	}
	open[0].Cut()
	if err := d.Shutdown(t.Context()); err != nil {
		t.Fatal(err)
	}
	if n := reports.Load(); n != 1 {
		t.Errorf("it was reported %d times, want once", n)
	}
}

// A turn is given to the next once a report has its answer, so that more are
// reported beside the resets than go at the same time.
func TestATurnToReportIsPassedOn(t *testing.T) {
	d := newDoor(t, 0, 0)
	reports := counting(t, d)
	go d.Serve(d.hands)
	const tunnels = 5
	for range tunnels {
		client := d.client(clientAt(0))
		say(t, client, asks)
		if got := answer(client); !strings.Contains(got, " 200 ") {
			t.Fatalf("a tunnel was answered %q", got)
		}
	}
	for _, c := range d.Relay.leave(make(chan struct{}, 1), make(chan struct{})) {
		c.Cut()
	}
	eventually(t, "every tunnel to be reported before the relay is shut", func() bool { return reports.Load() == tunnels })
}

// A request that has no answer is over once it is reset, whatever the work for it
// still does: here a dial that does not hear that it was given up.
func TestARequestThatIsResetIsOverWhateverItsDialDoes(t *testing.T) {
	d := newDoor(t, 0, 0)
	reached, release := make(chan struct{}), make(chan struct{})
	d.Relay.Dial = func(context.Context, string, string) (net.Conn, error) {
		close(reached)
		<-release
		return nil, io.ErrClosedPipe
	}
	go d.Serve(d.hands)
	client := d.client(clientAt(0))
	say(t, client, asks)
	<-reached
	defer d.WaitIdle()
	defer close(release)
	open := d.Relay.leave(make(chan struct{}, 1), make(chan struct{}))
	open[0].Cut()
	select {
	case <-open[0].Over:
	case <-time.After(5 * time.Second):
		t.Fatal("it was not over: it waited for the dial")
	}
	wasReset(t, client, "its client")
}

// A connection that is over keeps nothing at a relay that goes on: what it ran on
// has ended.
func TestWhatAConnectionRanOnEndsWithIt(t *testing.T) {
	relay, _, client, host := tunnel(t, time.Minute, "")
	relay.mu.Lock()
	var its *life
	for _, l := range relay.lives {
		its = l
	}
	relay.mu.Unlock()
	_ = client.Close()
	_ = host.Close()
	select {
	case <-its.over:
	case <-time.After(5 * time.Second):
		t.Fatal("the tunnel was not over")
	}
	if its.ctx.Err() == nil {
		t.Error("its context had not ended")
	}
}
