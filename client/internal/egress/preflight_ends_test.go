package egress

import (
	"context"
	"io"
	"math"
	"net"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

// behind is a preflight proxy in front of an exit, and what a program dials it
// by.
func behind(t *testing.T, relay func(context.Context) (net.Conn, error)) (proxy *Preflight, dial func() *net.TCPConn) {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close() })
	proxy = &Preflight{DialRelay: relay}
	go proxy.Serve(ln)
	return proxy, func() *net.TCPConn {
		t.Helper()
		program, err := net.Dial("tcp", ln.Addr().String())
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { program.Close() })
		return program.(*net.TCPConn)
	}
}

// tunnel is a program's to a host, by the proxy and the exit.
func (e *exit) tunnel(dial func() *net.TCPConn) (program, host *net.TCPConn) {
	e.t.Helper()
	program = dial()
	say(e.t, program, asks)
	if got := answer(program); !strings.Contains(got, " 200 ") {
		e.t.Fatalf("the program was answered %q, want 200", got)
	}
	return program, <-e.hosts
}

// through is one such tunnel, and its proxy.
func through(t *testing.T) (proxy *Preflight, program, host *net.TCPConn) {
	t.Helper()
	e := newExit(t, 1, 1)
	proxy, dial := behind(t, func(context.Context) (net.Conn, error) { return e.dial(clientAt(0)), nil })
	program, host = e.tunnel(dial)
	return proxy, program, host
}

// takes reads exactly what is said to conn, and leaves how it goes on.
func takes(t *testing.T, conn net.Conn, want string) {
	t.Helper()
	_ = conn.SetReadDeadline(time.Now().Add(10 * time.Second))
	got := make([]byte, len(want))
	if _, err := io.ReadFull(conn, got); err != nil || string(got) != want {
		t.Fatalf("%q was read, and %v, want %q", got, err, want)
	}
}

// A program that hangs up on this node's own proxy has hung up on the relay
// too: its host is told, and its place is given back.
func TestAProgramThatHangsUpBehindThePreflightGivesItsPlaceBack(t *testing.T) {
	for name, hangsUp := range map[string]func(*net.TCPConn){
		"it closes": func(c *net.TCPConn) { _ = c.Close() },
		"it breaks": func(c *net.TCPConn) { _ = c.SetLinger(0); _ = c.Close() },
	} {
		t.Run(name, func(t *testing.T) {
			e := newExit(t, 1, 1)
			ln, err := net.Listen("tcp", "127.0.0.1:0")
			if err != nil {
				t.Fatal(err)
			}
			defer ln.Close()
			proxy := &Preflight{DialRelay: func(context.Context) (net.Conn, error) { return e.dial(clientAt(0)), nil }}
			go proxy.Serve(ln)

			// Twice, so that a place that was kept is missed.
			for range 2 {
				program, err := net.Dial("tcp", ln.Addr().String())
				if err != nil {
					t.Fatal(err)
				}
				defer program.Close()
				say(t, program, asks)
				if got := answer(program); !strings.Contains(got, " 200 ") {
					t.Fatalf("the program was answered %q, want 200", got)
				}
				host := <-e.hosts
				hangsUp(program.(*net.TCPConn))
				// The host ends its side when it hears that its client has, and
				// not before.
				_, _ = heard(t, host)
				_ = host.Close()
				eventually(t, "the place of a program that hung up", func() bool { all, _ := e.taken(); return all == 0 })
			}
		})
	}
}

// A program that has finished sending is still answered through the proxy, and
// what it said with its request, before it was answered, comes first.
func TestAProgramBehindThePreflightCanFinishSendingAndStillBeAnswered(t *testing.T) {
	e := newExit(t, 1, 1)
	_, dial := behind(t, func(context.Context) (net.Conn, error) { return e.dial(clientAt(0)), nil })
	program := dial()
	say(t, program, asks+"early, ")
	if got := answer(program); !strings.Contains(got, " 200 ") {
		t.Fatalf("the program was answered %q, want 200", got)
	}
	host := <-e.hosts
	say(t, program, "and late")
	if err := program.CloseWrite(); err != nil {
		t.Fatal(err)
	}
	if got, err := heard(t, host); err != nil || got != "early, and late" {
		t.Fatalf("the host heard %q, %v", got, err)
	}
	say(t, host, "the answer")
	_ = host.Close()
	if got, err := heard(t, program); err != nil || got != "the answer" {
		t.Errorf("the program heard %q, %v", got, err)
	}
}

// A host that says a part and breaks does not read as one that said it all.
func TestAProgramBehindThePreflightReadsThatItsHostBroke(t *testing.T) {
	_, program, host := through(t)
	say(t, host, "part")
	takes(t, program, "part")
	_ = host.SetLinger(0)
	_ = host.Close()
	if got, err := heard(t, program); err == nil || got != "" {
		t.Errorf("the program heard %q and then %v (nil is the end of the stream), want a reset", got, err)
	}
}

// A proxy that is stopped resets the program and the host of each connection.
func TestAPreflightThatIsStoppedResetsBothEnds(t *testing.T) {
	proxy, program, host := through(t)
	say(t, host, "part")
	takes(t, program, "part")
	say(t, program, "ask")
	takes(t, host, "ask")
	proxy.Drain(10 * time.Second)
	for who, conn := range map[string]net.Conn{"program": program, "host": host} {
		if got, err := heard(t, conn); err == nil || got != "" {
			t.Errorf("the %s heard %q and then %v (nil is the end of the stream), want a reset", who, got, err)
		}
	}
}

// A relay that is gone before it could be asked has given no answer, and the
// program is not told that one had ended.
func TestAProgramWhoseRequestNeverReachedTheRelayIsReset(t *testing.T) {
	_, dial := behind(t, func(context.Context) (net.Conn, error) {
		gone, _ := net.Pipe()
		_ = gone.Close()
		return gone, nil
	})
	program := dial()
	say(t, program, asks)
	if got, err := heard(t, program); err == nil || got != "" {
		t.Errorf("the program heard %q and then %v (nil is the end of the stream), want a reset", got, err)
	}
}

// drained has a proxy with that many tunnels drained within a time, and
// answers how many of them were open as each dial of the drain began, and
// whether the drain ended before its time. relay is what each of those dials
// goes by, the first being 1.
func drained(t *testing.T, tunnels int, within time.Duration, relay func(ctx context.Context, dial int) error) (open []int, early bool) {
	t.Helper()
	e := newExit(t, 0, 0)
	var is atomic.Pointer[Preflight]
	proxy, dial := behind(t, func(ctx context.Context) (net.Conn, error) {
		proxy := is.Load()
		proxy.mu.Lock()
		draining, now := proxy.draining, len(proxy.open)
		proxy.mu.Unlock()
		if draining {
			open = append(open, now)
			if err := relay(ctx, len(open)); err != nil {
				return nil, err
			}
		}
		return e.dial(clientAt(0)), nil
	})
	is.Store(proxy)
	for range tunnels {
		e.tunnel(dial)
	}
	began := time.Now()
	proxy.Drain(within)
	early = time.Since(began) < within
	if left := len(proxy.left(math.MaxInt)); left != 0 {
		t.Errorf("after the drain %d connections are open", left)
	}
	eventually(t, "the places of a proxy that was stopped", func() bool { all, _ := e.taken(); return all == 0 })
	return open, early
}

// A drain resets a batch at a time, and the relay is asked before the first,
// between them, and once more when nothing is open.
func TestADrainAsksTheRelayBetweenBatchesAndOnceMoreAfterTheLast(t *testing.T) {
	for _, c := range []struct {
		tunnels int
		want    []int
	}{
		{1, []int{1, 0}},
		{batch, []int{batch, 0}},
		{2*batch + 1, []int{2*batch + 1, batch + 1, 1, 0}},
	} {
		open, early := drained(t, c.tunnels, 20*time.Second, func(context.Context, int) error { return nil })
		if !slices.Equal(open, c.want) {
			t.Errorf("the relay was asked with %v of %d tunnels open, want %v", open, c.tunnels, c.want)
		}
		if !early {
			t.Error("the drain took all the time it had, with a relay that answers")
		}
	}
}

// A drain resets the connections that have been open the longest first.
func TestADrainResetsTheOldestFirst(t *testing.T) {
	var proxy Preflight
	var all []*carriage
	for range batch + 1 {
		c := proxy.begin()
		all = append(all, c)
		go func() { <-c.life.Done(); proxy.end(c) }()
	}
	dials := 0
	proxy.DialRelay = func(context.Context) (net.Conn, error) {
		if dials++; dials == 2 {
			for i, c := range all {
				if reset := c.life.Err() != nil; reset != (i < batch) {
					t.Errorf("after the first batch, connection %d of %d is reset: %v", i+1, len(all), reset)
				}
			}
		}
		conn, _ := net.Pipe()
		return conn, nil
	}
	proxy.Drain(20 * time.Second)
}

// A proxy whose connections were over before it was stopped asks the relay
// once: what it said last may not have left yet.
func TestADrainWithNothingOpenAsksTheRelayOnce(t *testing.T) {
	dials := 0
	proxy := &Preflight{DialRelay: func(context.Context) (net.Conn, error) {
		dials++
		conn, _ := net.Pipe()
		return conn, nil
	}}
	proxy.end(proxy.begin())
	proxy.Drain(20 * time.Second)
	if dials != 1 {
		t.Errorf("the relay was asked %d times, want once", dials)
	}
}

// The answer to a dial says nothing of a connection that ends while it is made,
// and the relay is asked again.
func TestADrainAsksAgainWhereAConnectionEndsWhileItAsks(t *testing.T) {
	var proxy Preflight
	c, dials := proxy.begin(), 0
	proxy.DialRelay = func(context.Context) (net.Conn, error) {
		if dials++; dials == 1 {
			proxy.end(c)
		}
		conn, _ := net.Pipe()
		return conn, nil
	}
	proxy.Drain(20 * time.Second)
	if dials != 2 {
		t.Errorf("the relay was asked %d times, want twice", dials)
	}
}

// What the batches do not come to is reset before the drain's time is up, and
// waited for, and the relay is asked once more in what remains.
func TestWhatADrainHasNoTimeForIsResetBeforeItsEnd(t *testing.T) {
	const tunnels = 2*batch + 1
	for name, c := range map[string]struct {
		silent int
		want   []int
	}{
		"the first dial has no answer": {1, []int{tunnels, 0}},
		"the second has none":          {2, []int{tunnels, tunnels - batch, 0}},
	} {
		t.Run(name, func(t *testing.T) {
			open, early := drained(t, tunnels, 3*time.Second, func(ctx context.Context, dial int) error {
				if dial == c.silent {
					<-ctx.Done()
				}
				return ctx.Err()
			})
			if !slices.Equal(open, c.want) {
				t.Errorf("the relay was asked with %v tunnels open, want %v", open, c.want)
			}
			if !early {
				t.Error("the drain took all the time it had, with a relay that answered the last dial")
			}
		})
	}
}

// Once a drain has begun a program gets no tunnel, whenever it connected, and
// the relay is not dialled for it.
func TestAProgramThatAsksOnceADrainHasBegunGetsNoTunnel(t *testing.T) {
	e := newExit(t, 0, 0)
	asked, answers := make(chan struct{}), make(chan struct{})
	var dials atomic.Int32
	proxy, dial := behind(t, func(context.Context) (net.Conn, error) {
		if dials.Add(1) == 2 {
			close(asked)
			<-answers
		}
		return e.dial(clientAt(0)), nil
	})
	e.tunnel(dial)
	early := dial()
	say(t, early, asks[:len("CONNECT ")])

	over := make(chan struct{})
	go func() { defer close(over); proxy.Drain(20 * time.Second) }()
	<-asked
	say(t, early, asks[len("CONNECT "):])
	late := dial()
	say(t, late, asks)
	for when, program := range map[string]net.Conn{"before": early, "after": late} {
		if got, err := heard(t, program); err != nil || !strings.HasPrefix(got, "HTTP/1.1 502 ") {
			t.Errorf("a program that connected %s the drain began was answered %q, %v, want 502", when, got, err)
		}
	}
	if n := dials.Load(); n != 2 {
		t.Errorf("the relay was dialled %d times while programs asked, want 2: a tunnel's, and the drain's", n)
	}
	close(answers)
	<-over
}

// A drain ends at its bound, whether it is a connection that is not over or
// the relay that does not answer, and not before: until then the node may still
// be sending.
func TestADrainEndsAtItsBound(t *testing.T) {
	const bound = 200 * time.Millisecond
	for name, open := range map[string]bool{"a connection is not over": true, "the relay does not answer": false} {
		t.Run(name, func(t *testing.T) {
			proxy := &Preflight{DialRelay: func(context.Context) (net.Conn, error) {
				if !open {
					return nil, io.ErrUnexpectedEOF
				}
				conn, _ := net.Pipe()
				return conn, nil
			}}
			if c := proxy.begin(); !open {
				proxy.end(c)
			}
			began := time.Now()
			drained := make(chan struct{})
			go func() { defer close(drained); proxy.Drain(bound) }()
			select {
			case <-drained:
			case <-time.After(10 * time.Second):
				t.Fatal("the drain went on past its bound")
			}
			if took := time.Since(began); took < bound {
				t.Errorf("the drain ended after %s, want its bound of %s", took, bound)
			}
		})
	}
}

// A program that has connected and asked for nothing has nothing at the relay,
// and a proxy that is stopped does not wait for it.
func TestAProgramThatAskedForNothingDoesNotHoldUpADrain(t *testing.T) {
	proxy := &Preflight{DialRelay: func(context.Context) (net.Conn, error) {
		t.Error("the relay was dialled, and nothing had been said to it")
		return nil, io.ErrUnexpectedEOF
	}}
	program, here := net.Pipe()
	over := make(chan struct{})
	go func() { defer close(over); proxy.handle(here) }()
	// It has been read once this returns.
	say(t, program, "CONNECT ")

	const bound = 10 * time.Second
	began := time.Now()
	proxy.Drain(bound)
	if time.Since(began) >= bound {
		t.Error("the drain waited for a program that had asked for nothing")
	}
	_ = program.Close()
	<-over
}
