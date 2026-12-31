package forward

import (
	"context"
	"net"
	"net/netip"
	"sync"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/config"
)

// asked is an Ask that every node answers once it is let go on, and what it was
// asked.
type asked struct {
	mu   sync.Mutex
	from map[[2]netip.Addr]int
	on   chan struct{}
}

func (a *asked) ask(ctx context.Context, local, far netip.Addr) bool {
	a.mu.Lock()
	if a.from == nil {
		a.from = map[[2]netip.Addr]int{}
	}
	a.from[[2]netip.Addr{local, far}]++
	a.mu.Unlock()
	select {
	case <-a.on:
		return true
	case <-ctx.Done():
		return false
	}
}

func (a *asked) times(local, far string) int {
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.from[[2]netip.Addr{netip.MustParseAddr(local), netip.MustParseAddr(far)}]
}

func (a *asked) nobody() bool {
	a.mu.Lock()
	defer a.mu.Unlock()
	return len(a.from) == 0
}

// stopped is a share or a forward with some connections open through it.
type stopped struct {
	asked *asked
	apply func(context.Context, *config.Document)
	stop  func()
	// connect is another connection, from the peer at far.
	connect func() net.Conn
	far     string
	at      *config.Document
}

func toStop() map[string]func(t *testing.T) stopped {
	return map[string]func(t *testing.T) stopped{
		"shares": func(t *testing.T) stopped {
			h, a := newShared(t), &asked{on: make(chan struct{})}
			h.shares.Ask = a.ask
			return stopped{
				asked: a, apply: h.shares.Apply, stop: h.shares.Stop, far: otherAddress,
				connect: func() net.Conn { return h.connect(nodeAddress, 8080) },
				at:      document(share("api", 8080, "approved")),
			}
		},
		"a forward": func(t *testing.T) stopped {
			h, a := newHarness(t), &asked{on: make(chan struct{})}
			h.echo()
			h.forwarder.Ask = a.ask
			listen := h.forwarder.Listen
			h.forwarder.Listen = func(addr netip.Addr, port uint16) (net.Listener, error) {
				ln, err := listen(addr, port)
				if err != nil {
					return nil, err
				}
				return overlaid{Listener: ln, at: netip.AddrPortFrom(addr, port), peer: func(uint16) string { return gatewayAddress }}, nil
			}
			return stopped{
				asked: a, apply: h.forwarder.Apply, stop: h.forwarder.Stop, far: gatewayAddress,
				connect: h.connect, at: document(vmrunner("approved", true)),
			}
		},
	}
}

// open is n connections that are each carried.
func (s stopped) open(t *testing.T, n int) (conns []net.Conn) {
	t.Helper()
	for range n {
		conn := s.connect()
		if _, err := roundTrip(conn, "hello"); err != nil {
			t.Fatal(err)
		}
		conns = append(conns, conn)
	}
	return conns
}

// isOpen is whether a connection still carries.
func isOpen(conn net.Conn) bool {
	_, err := roundTrip(conn, "still")
	return err == nil
}

func soon(t *testing.T, what string, is func() bool) {
	t.Helper()
	for deadline := time.Now().Add(10 * time.Second); !is(); time.Sleep(time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatalf("never: %s", what)
		}
	}
}

// The daemon's context ends when it is told to stop. What is open goes on being
// carried until Stop ends it, and Stop asks the peers' nodes, from this node's
// address on the connection, before it cuts anything and after each few.
func TestAStopTellsThePeersAFewAtATime(t *testing.T) {
	for name, start := range toStop() {
		t.Run(name, func(t *testing.T) {
			s := start(t)
			daemon, told := context.WithCancel(t.Context())
			defer told()
			s.apply(daemon, s.at)
			conns := s.open(t, 20)

			told()
			for i, conn := range conns {
				if !isOpen(conn) {
					t.Fatalf("connection %d ended with the daemon's context", i)
				}
			}

			over := make(chan struct{})
			go func() { defer close(over); s.stop() }()
			soon(t, "the peer's node was asked", func() bool { return s.asked.times(nodeAddress, s.far) == 1 })
			for i, conn := range conns {
				if !isOpen(conn) {
					t.Fatalf("connection %d ended before its node had answered", i)
				}
			}
			s.asked.on <- struct{}{}
			soon(t, "the node was asked after the first few", func() bool { return s.asked.times(nodeAddress, s.far) == 2 })
			for i, conn := range conns {
				if i < 16 {
					wasReset(t, conn)
				} else if !isOpen(conn) {
					t.Fatalf("connection %d ended before the node had answered for the first few", i)
				}
			}
			close(s.asked.on)
			<-over
			for _, conn := range conns[16:] {
				wasReset(t, conn)
			}
			if got := s.asked.times(nodeAddress, s.far); got != 3 {
				t.Errorf("the node was asked %d times, want 3: the last few too", got)
			}
		})
	}
}

// What a document takes away ends at once, and nobody is asked: access that is
// withdrawn is not kept open for the peers to hear of it.
func TestWhatADocumentTakesAwayEndsAtOnce(t *testing.T) {
	for name, start := range toStop() {
		t.Run(name, func(t *testing.T) {
			s := start(t)
			s.apply(t.Context(), s.at)
			conns := s.open(t, 20)
			s.apply(t.Context(), document())
			for _, conn := range conns {
				wasReset(t, conn)
			}
			if !s.asked.nobody() {
				t.Error("a node was asked")
			}
		})
	}
}

// Nobody new is taken once a stop has begun.
func TestAStopTakesNoNewConnections(t *testing.T) {
	b := &binding{conns: map[net.Conn]bool{}, unlisten: func() {}}
	peer, program := net.Pipe()
	defer peer.Close()
	defer program.Close()
	l := b.begin(t.Context(), peer)
	if l == nil {
		t.Fatal("a peer was refused before the stop")
	}
	if open := b.leave(); len(open) != 1 {
		t.Fatalf("%d connections are to be ended, want 1", len(open))
	}
	if b.begin(t.Context(), program) != nil {
		t.Error("a peer was taken after the stop had begun")
	}
	b.end(l)
}

// A peer that is still being let in when a stop begins is told too, and nothing
// is dialled for it afterwards.
func TestAPeerThatIsNotCarriedYetIsAmongThoseAStopTells(t *testing.T) {
	h, a := newShared(t), &asked{on: make(chan struct{})}
	close(a.on)
	h.shares.Ask = a.ask
	dialling := make(chan struct{})
	h.shares.Dial = func(ctx context.Context, _ uint16) (net.Conn, error) {
		close(dialling)
		<-ctx.Done()
		return nil, ctx.Err()
	}
	h.apply(document(share("api", 8080, "approved")))
	peer := h.connect(nodeAddress, 8080)
	<-dialling
	h.shares.Stop()
	wasReset(t, peer)
	if got := a.times(nodeAddress, otherAddress); got != 2 {
		t.Errorf("its node was asked %d times, want 2", got)
	}
}

// A forward's stop has the time it is given.
func TestAForwardsStopHasALimitOfItsOwn(t *testing.T) {
	h := newHarness(t)
	h.echo()
	a := &asked{on: make(chan struct{})}
	h.forwarder.Ask, h.forwarder.StopWithin = a.ask, 100*time.Millisecond
	h.apply(document(vmrunner("approved", true)))
	conn := h.connect()
	if _, err := roundTrip(conn, "hello"); err != nil {
		t.Fatal(err)
	}
	began := time.Now()
	h.forwarder.Stop()
	if took := time.Since(began); took > 900*time.Millisecond {
		t.Errorf("the stop took %s, want its own 100ms and not a node's second", took)
	}
	wasReset(t, conn)
}

// A connection that is over is not among those a stop ends.
func TestAConnectionThatIsOverIsForgotten(t *testing.T) {
	h := newShared(t)
	h.apply(document(share("api", 8080, "approved")))
	conn := h.connect(nodeAddress, 8080)
	if _, err := roundTrip(conn, "hello"); err != nil {
		t.Fatal(err)
	}
	_ = conn.Close()
	for _, b := range h.shares.bound {
		soon(t, "the connection was forgotten", func() bool {
			b.mu.Lock()
			defer b.mu.Unlock()
			return len(b.lives) == 0 && len(b.conns) == 0
		})
	}
}

// A forward that is dropped ends what it carries at once, asks nobody, and is
// bound again by the next document.
func TestAForwardThatIsDroppedEndsAtOnceAndBindsAgain(t *testing.T) {
	h, a := newHarness(t), &asked{on: make(chan struct{})}
	h.echo()
	h.forwarder.Ask = a.ask
	t.Cleanup(h.forwarder.Drop)
	for range 2 {
		h.forwarder.Apply(t.Context(), document(vmrunner("approved", true)))
		conn := h.connect()
		if _, err := roundTrip(conn, "hello"); err != nil {
			t.Fatal(err)
		}
		h.forwarder.Drop()
		wasReset(t, conn)
	}
	if !a.nobody() {
		t.Error("a peer was asked")
	}
}
