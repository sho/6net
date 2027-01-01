package egress

import (
	"context"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/tsnode"
)

// isQuiet fails the test if anything has come on conn, or it has ended.
func isQuiet(t *testing.T, conn net.Conn, when string) {
	t.Helper()
	_ = conn.SetReadDeadline(time.Now().Add(50 * time.Millisecond))
	if n, err := conn.Read(make([]byte, 1)); n != 0 || !errors.Is(err, os.ErrDeadlineExceeded) {
		t.Errorf("%s the client read %d bytes and then %v, want nothing yet", when, n, err)
	}
}

// slow is a connection that takes its time over a reset, so that a close which
// does not wait for the reset comes first.
type slow struct {
	arrived
	once   *sync.Once
	closed chan struct{}
}

func (c slow) Reset() error {
	select {
	case <-c.closed:
	case <-time.After(100 * time.Millisecond):
	}
	_ = c.SetLinger(0)
	return c.Close()
}

func (c slow) Close() error {
	defer c.once.Do(func() { close(c.closed) })
	return c.TCPConn.Close()
}

// slowly is a client whose connection is slow.
func (d *door) slowly(from netip.Addr) *net.TCPConn {
	d.t.Helper()
	client, here := d.comes(from)
	d.hands <- slow{here.(arrived), new(sync.Once), make(chan struct{})}
	return client
}

// A request that has no answer when the relay leaves gets none, wherever it had
// come to. The work for it ends at once. Its client is among those that are to
// be told, and is reset when it is its turn and not before. Nothing closes the
// connection ahead of the reset, however long that takes.
func TestARequestWithNoAnswerIsResetInItsTurn(t *testing.T) {
	held := func(set func(d *door, wait func(context.Context) error)) func(*door) (reached, ended chan struct{}) {
		return func(d *door) (reached, ended chan struct{}) {
			reached, ended = make(chan struct{}), make(chan struct{})
			set(d, func(ctx context.Context) error {
				close(reached)
				<-ctx.Done()
				close(ended)
				return ctx.Err()
			})
			return reached, ended
		}
	}
	for name, c := range map[string]struct {
		says string
		hold func(*door) (reached, ended chan struct{})
	}{
		"nothing is said yet": {"", nil},
		"half of it is":       {asks[:20], nil},
		"who it is": {asks, held(func(d *door, wait func(context.Context) error) {
			d.Peers = asking(func(ctx context.Context) error { return wait(ctx) })
		})},
		"the lookup": {asks, held(func(d *door, wait func(context.Context) error) {
			d.Lookup = func(ctx context.Context, _ string) ([]netip.Addr, error) { return nil, wait(ctx) }
		})},
		"the dial": {asks, held(func(d *door, wait func(context.Context) error) {
			d.Relay.Dial = func(ctx context.Context, _, _ string) (net.Conn, error) { return nil, wait(ctx) }
		})},
		// It is through as the relay leaves, and there is no tunnel all the same.
		"the dial, and it is through": {asks, held(func(d *door, wait func(context.Context) error) {
			d.Relay.Dial = func(ctx context.Context, _, _ string) (net.Conn, error) {
				_ = wait(ctx)
				near, far := net.Pipe()
				go func() { _, _ = io.Copy(io.Discard, far) }()
				return near, nil
			}
		})},
	} {
		t.Run(name, func(t *testing.T) {
			d := newDoor(t, 0, 0)
			var reached, ended chan struct{}
			if c.hold != nil {
				reached, ended = c.hold(d)
			}
			go d.Serve(d.hands)
			client := d.slowly(clientAt(0))
			say(t, client, c.says)
			if reached != nil {
				<-reached
			}
			eventually(t, "it to be accepted", func() bool { d.Relay.mu.Lock(); defer d.Relay.mu.Unlock(); return d.active == 1 })

			open := d.Relay.leave(make(chan struct{}, 1), make(chan struct{}))
			if len(open) != 1 || open[0].Far != clientAt(0) {
				t.Fatalf("those to be told are %+v, want the one client", open)
			}
			if ended != nil {
				select {
				case <-ended:
				case <-time.After(5 * time.Second):
					t.Fatal("the work for it went on")
				}
			}
			isQuiet(t, client, "before its turn")
			open[0].Cut()
			select {
			case <-open[0].Over:
			case <-time.After(5 * time.Second):
				t.Fatal("it was not over once it was reset")
			}
			wasReset(t, client, "a client whose request had no answer")
			d.WaitIdle()
		})
	}
}

// asking is who a client is, where that is not found out.
type asking func(context.Context) error

func (a asking) WhoIs(ctx context.Context, _ net.Addr) (netip.Addr, error) {
	return netip.Addr{}, a(ctx)
}

// Those that are to be told are the tunnels and the requests with no answer, the
// oldest first. Not among them is a tunnel that is over, or a client that was
// refused, though the one or the other is still being reported. A connection
// that comes once the relay is leaving is reset.
func TestThoseToBeToldAreTheOnesThatAreOwedIt(t *testing.T) {
	d := newDoor(t, 0, 0)
	reporting, answered := make(chan struct{}, 2), make(chan struct{})
	control := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if strings.HasSuffix(r.URL.Path, "/close") {
			_, _ = io.Copy(io.Discard, r.Body)
			reporting <- struct{}{}
			<-answered
			return
		}
		_, _ = io.WriteString(w, `{"decision":"admit","fact_id":"f-1"}`)
	}))
	t.Cleanup(control.Close)
	letGo := sync.OnceFunc(func() { close(answered) })
	t.Cleanup(letGo) // before control is closed, which waits for its answers
	d.Admit = NewAdmitClient(control.Client(), control.URL, "cred")
	d.Admit.Timeout = 30 * time.Second
	refused := false
	d.Hygiene = func([]netip.Addr) error {
		if refused {
			return errors.New("not to be dialled")
		}
		return nil
	}
	go d.Serve(d.hands)

	tunnel := func(from netip.Addr) (client, host *net.TCPConn) {
		client = d.client(from)
		say(t, client, asks)
		if got := answer(client); !strings.Contains(got, " 200 ") {
			t.Fatalf("a tunnel was answered %q", got)
		}
		return client, <-d.hosts
	}
	over, host := tunnel(clientAt(0))
	first, _ := tunnel(clientAt(1))
	_ = over.SetLinger(0)
	_ = over.Close()
	_, _ = heard(t, host)
	<-reporting
	waits := d.client(clientAt(2))
	second, _ := tunnel(clientAt(3))
	refused = true
	turned := d.client(clientAt(4))
	say(t, turned, asks)
	<-reporting

	open := d.Relay.leave(make(chan struct{}, 1), make(chan struct{}))
	var told []netip.Addr
	for _, c := range open {
		told = append(told, c.Far)
	}
	if len(told) != 3 || told[0] != clientAt(1) || told[1] != clientAt(2) || told[2] != clientAt(3) {
		t.Errorf("those to be told are %v, want the first tunnel, the client that waits and the second tunnel", told)
	}
	wasReset(t, d.client(clientAt(5)), "a client that came as the relay was leaving")
	for _, c := range open {
		c.Cut()
		<-c.Over
	}
	wasReset(t, first, "the first tunnel")
	wasReset(t, waits, "the client that waited")
	wasReset(t, second, "the second tunnel")
	letGo()
	if got, err := heard(t, turned); err != nil || !strings.HasPrefix(got, "HTTP/1.1 403 ") {
		t.Errorf("the client that was refused read %q and then %v, want the whole refusal", got, err)
	}
	if err := d.Shutdown(t.Context()); err != nil {
		t.Error(err)
	}
}

// While others are to be reset a tunnel's report waits for its turn, and the
// tunnel is over without it. Once the relay is shut every report goes.
func TestAReportWaitsForItsTurnAndHoldsUpNoReset(t *testing.T) {
	relay, rec, client, host := tunnel(t, time.Minute, "")
	turns := make(chan struct{}, 1)
	turns <- struct{}{}
	open := relay.leave(turns, make(chan struct{}))
	if len(open) != 1 {
		t.Fatalf("%d connections are to be told, want the tunnel", len(open))
	}
	open[0].Cut()
	select {
	case <-open[0].Over:
	case <-time.After(5 * time.Second):
		t.Fatal("the tunnel was not over: it waited for its report")
	}
	wasReset(t, client, "the client")
	wasReset(t, host, "the host")
	time.Sleep(50 * time.Millisecond)
	if body := rec.seen(); body != "" {
		t.Errorf("%s was reported out of turn", body)
	}
	if err := relay.Shutdown(t.Context()); err != nil {
		t.Fatal(err)
	}
	if body := rec.seen(); !strings.Contains(body, `"bytes_to_host":`) {
		t.Errorf("once the relay was shut the tunnel was not reported: %q", body)
	}
}

// The clients of a node's exits are asked by the node.
func TestANodesExitsAskTheirClients(t *testing.T) {
	if NewRelays(&tsnode.Node{}, nil, t.Logf).Ask == nil {
		t.Error("the exits have nobody to ask")
	}
}
