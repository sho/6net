package egress

import (
	"context"
	"io"
	"net"
	"strings"
	"testing"
	"time"
)

// behind is a preflight proxy in front of an exit, whose connections end with
// ctx, and what a program dials it by.
func behind(t *testing.T, ctx context.Context, relay func(context.Context) (net.Conn, error)) (dial func() *net.TCPConn) {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close() })
	go (&Preflight{DialRelay: relay, Context: ctx}).Serve(ln)
	return func() *net.TCPConn {
		t.Helper()
		program, err := net.Dial("tcp", ln.Addr().String())
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { program.Close() })
		return program.(*net.TCPConn)
	}
}

// through is a program's tunnel to a host, by the proxy and the exit.
func through(t *testing.T, ctx context.Context) (program, host *net.TCPConn) {
	t.Helper()
	e := newExit(t, 1, 1)
	program = behind(t, ctx, func(context.Context) (net.Conn, error) { return e.dial(clientAt(0)), nil })()
	say(t, program, asks)
	if got := answer(program); !strings.Contains(got, " 200 ") {
		t.Fatalf("the program was answered %q, want 200", got)
	}
	return program, <-e.hosts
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
	program := behind(t, nil, func(context.Context) (net.Conn, error) { return e.dial(clientAt(0)), nil })()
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
	program, host := through(t, nil)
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
	ctx, stop := context.WithCancel(t.Context())
	defer stop()
	program, host := through(t, ctx)
	say(t, host, "part")
	takes(t, program, "part")
	say(t, program, "ask")
	takes(t, host, "ask")
	stop()
	for who, conn := range map[string]net.Conn{"program": program, "host": host} {
		if got, err := heard(t, conn); err == nil || got != "" {
			t.Errorf("the %s heard %q and then %v (nil is the end of the stream), want a reset", who, got, err)
		}
	}
}

// A relay that is gone before it could be asked has given no answer, and the
// program is not told that one had ended.
func TestAProgramWhoseRequestNeverReachedTheRelayIsReset(t *testing.T) {
	program := behind(t, nil, func(context.Context) (net.Conn, error) {
		gone, _ := net.Pipe()
		_ = gone.Close()
		return gone, nil
	})()
	say(t, program, asks)
	if got, err := heard(t, program); err == nil || got != "" {
		t.Errorf("the program heard %q and then %v (nil is the end of the stream), want a reset", got, err)
	}
}

// A proxy that is stopped is drained: its connections are over, and only then
// is the relay asked for the answer that says it has heard so.
func TestAStoppedPreflightIsDrainedOnceItsConnectionsAreOver(t *testing.T) {
	e := newExit(t, 1, 1)
	ctx, stop := context.WithCancel(t.Context())
	defer stop()
	dials := 0
	proxy := &Preflight{Context: ctx}
	proxy.DialRelay = func(context.Context) (net.Conn, error) {
		proxy.mu.Lock()
		defer proxy.mu.Unlock()
		if dials++; dials == 2 && proxy.open != 0 {
			t.Errorf("the relay was asked with %d connections not over", proxy.open)
		}
		return e.dial(clientAt(0)), nil
	}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	go proxy.Serve(ln)
	program, err := net.Dial("tcp", ln.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer program.Close()
	say(t, program, asks)
	if got := answer(program); !strings.Contains(got, " 200 ") {
		t.Fatalf("the program was answered %q, want 200", got)
	}

	stop()
	bound, cancel := context.WithTimeout(t.Context(), 10*time.Second)
	defer cancel()
	proxy.Drain(bound)
	if bound.Err() != nil {
		t.Error("the drain took all the time it had, with a relay that answers")
	}
	proxy.mu.Lock()
	open := proxy.open
	proxy.mu.Unlock()
	if open != 0 || dials != 2 {
		t.Errorf("after the drain %d connections are open and the relay was dialled %d times, want none, and twice", open, dials)
	}
	eventually(t, "the place of a proxy that was stopped", func() bool { all, _ := e.taken(); return all == 0 })
}

// A drain ends at its bound, whether it is a connection that is not over or
// the relay that does not answer, and not before: until then the node may still
// be sending.
func TestADrainEndsAtItsBound(t *testing.T) {
	const bound = 200 * time.Millisecond
	for name, open := range map[string]bool{"a connection is not over": true, "the relay does not answer": false} {
		t.Run(name, func(t *testing.T) {
			proxy := &Preflight{DialRelay: func(context.Context) (net.Conn, error) { return nil, io.ErrUnexpectedEOF }}
			proxy.begin()
			if !open {
				proxy.end()
			}
			ctx, cancel := context.WithTimeout(t.Context(), bound)
			defer cancel()
			began := time.Now()
			drained := make(chan struct{})
			go func() { defer close(drained); proxy.Drain(ctx) }()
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

	ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
	defer cancel()
	proxy.Drain(ctx)
	if ctx.Err() != nil {
		t.Error("the drain waited for a program that had asked for nothing")
	}
	_ = program.Close()
	<-over
}
