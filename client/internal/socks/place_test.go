package socks

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/carry"
	"github.com/sho/6net/client/internal/undelivered/undeliveredtest"
)

func count(p *Proxy) int {
	p.mu.Lock()
	defer p.mu.Unlock()
	return len(p.open)
}

// finishes has a program end its stream, and waits until its peer and the proxy
// know.
func finishes(t *testing.T, proxy *Proxy, program, far net.Conn) {
	t.Helper()
	known := func() (n int) {
		proxy.mu.Lock()
		defer proxy.mu.Unlock()
		for _, c := range proxy.open {
			if !c.finished.IsZero() {
				n++
			}
		}
		return n
	}
	before := known()
	if err := program.(interface{ CloseWrite() error }).CloseWrite(); err != nil {
		t.Fatal(err)
	}
	if got, err := ends(t, far); err != nil || got != "" {
		t.Fatalf("the peer read %q, %v", got, err)
	}
	soon(t, "the proxy to know that a program has finished", func() bool { return known() == before+1 })
}

func soon(t *testing.T, what string, is func() bool) {
	t.Helper()
	for deadline := time.Now().Add(20 * time.Second); !is(); time.Sleep(5 * time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatalf("waited 20 seconds for %s", what)
		}
	}
}

// nobodyListens is that what far says is taken by nobody any more.
func nobodyListens(t *testing.T, far net.Conn) {
	t.Helper()
	soon(t, "a peer to be told that nobody listens", func() bool {
		_ = far.SetWriteDeadline(time.Now().Add(time.Second))
		_, err := io.WriteString(far, "an answer")
		return err != nil
	})
}

// Where every place is taken, a new client is given that of the connection
// whose program finished sending the longest ago, and is turned away where no
// program has.
func TestWhereItIsFullTheProgramThatFinishedLongestAgoGivesWay(t *testing.T) {
	node, log := newPeers(t), &lines{}
	proxy, err := serve(Spec{Network: "tcp", Address: "127.0.0.1:0"}, node.dial, log.logf,
		limits{most: 3, handshake: time.Minute, linger: carry.Linger})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(proxy.Close)
	address := fmt.Sprintf("127.0.0.1:%d", proxy.Port())
	open := func() (program, far net.Conn) {
		t.Helper()
		program, err := through(t, "tcp", address, "", peer)
		if err != nil {
			t.Fatal(err)
		}
		return program, <-node.far
	}
	carries := func(program, far net.Conn) {
		t.Helper()
		tell(t, program, "a question")
		takes(t, far, "a question")
		tell(t, far, "an answer")
		takes(t, program, "an answer")
	}

	first, farFirst := open()
	second, farSecond := open()
	third, farThird := open()
	finishes(t, proxy, second, farSecond)
	finishes(t, proxy, first, farFirst)

	fourth, farFourth := open()
	if got, err := ends(t, second); err == nil || got != "" {
		t.Errorf("the program that had finished longest ago read %q and then %v, want a reset", got, err)
	}
	nobodyListens(t, farSecond)
	tell(t, farFirst, "a late answer")
	takes(t, first, "a late answer")

	fifth, farFifth := open()
	if got, err := ends(t, first); err == nil || got != "" {
		t.Errorf("the other that had finished read %q and then %v, want a reset", got, err)
	}
	if !closedWithin(silent(t, address), 5*time.Second) {
		t.Error("a new client was kept where nobody had finished")
	}
	carries(third, farThird)
	carries(fourth, farFourth)
	carries(fifth, farFifth)
	if n := count(proxy); n != 3 {
		t.Errorf("the proxy has %d clients, want 3", n)
	}
	says(t, log, "socks5: gave up a connection to "+peer+", whose program finished sending 0s ago, for a new one: 3 are open already, which is the most at once")
	says(t, log, "socks5: closed a new connection: 3 are open already, which is the most at once")
}

// The place is the new client's from when it is admitted, and not once the
// other connection is over: there are never more than there may be.
func TestAPlaceIsTakenInOneStep(t *testing.T) {
	proxy := &Proxy{limits: limits{most: 2}, logf: t.Logf, life: t.Context()}
	first, second := proxy.admit(&net.TCPConn{}), proxy.admit(&net.TCPConn{})
	first.finished = time.Now()
	third := proxy.admit(&net.TCPConn{})
	if third == nil || first.life.Err() == nil || !slices.Equal(proxy.open, []*connection{second, third}) {
		t.Fatalf("%d are open, want the second and the third", len(proxy.open))
	}
	proxy.over(first)
	if proxy.admit(&net.TCPConn{}) != nil || count(proxy) != 2 {
		t.Errorf("%d are open, want two, and no room for a fourth", count(proxy))
	}
}

// A program that has finished sending and then goes gives its place back, though
// its peer says nothing. One that waits to be answered keeps it.
func TestAProgramThatIsGoneGivesItsPlaceBackAndOneThatWaitsKeepsIt(t *testing.T) {
	for name, c := range map[string]struct {
		network string
		goes    func(t *testing.T, program net.Conn)
	}{
		"on a port, it breaks":     {"tcp", breaks},
		"on a port, it hangs up":   {"tcp", undeliveredtest.HangsUp},
		"on a socket, it hangs up": {"unix", func(_ *testing.T, program net.Conn) { _ = program.Close() }},
		"on a port, it waits":      {"tcp", nil},
		"on a socket, it waits":    {"unix", nil},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			spec := Spec{Network: c.network, Address: "127.0.0.1:0"}
			if c.network == "unix" {
				spec.Address = filepath.Join(short(t), "s")
			}
			node := newPeers(t)
			proxy, err := Start(spec, node.dial, nil)
			if err != nil {
				t.Fatal(err)
			}
			t.Cleanup(proxy.Close)
			address := spec.Address
			if c.network == "tcp" {
				address = fmt.Sprintf("127.0.0.1:%d", proxy.Port())
			}
			program, err := through(t, c.network, address, "", peer)
			if err != nil {
				t.Fatal(err)
			}
			far := <-node.far
			finishes(t, proxy, program, far)
			if c.goes != nil {
				c.goes(t, program)
				went := time.Now()
				soon(t, "the place of a program that is gone", func() bool { return count(proxy) == 0 })
				if took := time.Since(went); took > 12*time.Second {
					t.Errorf("a program that is gone was found out after %s, want it asked every two seconds", took)
				}
				nobodyListens(t, far)
				return
			}
			// It is asked, and looked at, several times.
			time.Sleep(7 * time.Second)
			tell(t, far, "a late answer")
			_ = far.Close()
			if got, err := ends(t, program); err != nil || got != "a late answer" {
				t.Errorf("a program that waited read %q, %v", got, err)
			}
		})
	}
}

// resets is a connection that writes down when it was reset.
type resets struct {
	*net.TCPConn
	at func()
}

func (c resets) Reset() error {
	c.at()
	_ = c.SetLinger(0)
	return c.TCPConn.Close()
}

// When it is closed the peers are told sixteen at a time, with a pause once each
// sixteen have been told and after the last, so that what they are told can leave.
// A client that has no peer is not kept for that.
func TestClosingItTellsThePeersAFewAtATime(t *testing.T) {
	for name, late := range map[string]int32{
		"each is told at once":                                  0,
		"the first of a batch is told later than a pause lasts": 1,
		"the last of a batch is told later than a pause lasts":  batch,
	} {
		t.Run(name, func(t *testing.T) { tellsAFewAtATime(t, late) })
	}
}

// tellsAFewAtATime has the peer that was connected to as number late, where there
// is one, told only after three pauses.
func tellsAFewAtATime(t *testing.T, late int32) {
	node := newPeers(t)
	var mu sync.Mutex
	var told []time.Time
	var dialled atomic.Int32
	var dialLife atomic.Pointer[context.Context]
	dialling := make(chan struct{})
	const never = "[fd06:6e7:0:a::9]:9999"
	proxy, err := Start(Spec{Network: "tcp", Address: "127.0.0.1:0"}, func(ctx context.Context, dst netip.AddrPort) (net.Conn, error) {
		if dst.String() == never {
			dialLife.Store(&ctx)
			close(dialling)
			<-ctx.Done()
			return nil, ctx.Err()
		}
		conn, err := node.dial(ctx, dst)
		if err != nil {
			return nil, err
		}
		slow := dialled.Add(1) == late
		return resets{conn.(*net.TCPConn), func() {
			if life := dialLife.Load(); life == nil || (*life).Err() == nil {
				t.Error("a peer was told before the dial that was under way was given up")
			}
			if slow {
				time.Sleep(3 * pause)
			}
			mu.Lock()
			defer mu.Unlock()
			told = append(told, time.Now())
		}}, nil
	}, nil)
	if err != nil {
		t.Fatal(err)
	}
	address := fmt.Sprintf("127.0.0.1:%d", proxy.Port())
	for range 40 {
		if _, err := through(t, "tcp", address, "", peer); err != nil {
			t.Fatal(err)
		}
		<-node.far
	}
	waits := silent(t, address)
	if err := greet(waits, ""); err != nil {
		t.Fatal(err)
	}
	request, _ := asking(never)
	tell(t, waits, string(request))
	<-dialling

	began := time.Now()
	proxy.Close()
	closed := time.Now()
	mu.Lock()
	defer mu.Unlock()
	if len(told) != 40 {
		t.Fatalf("%d peers were told, want 40", len(told))
	}
	slices.SortFunc(told, time.Time.Compare)
	for _, next := range []int{16, 32} {
		if apart := told[next].Sub(told[next-1]); apart < pause {
			t.Errorf("peer %d was told %s after peer %d, want %s", next+1, apart, next, pause)
		}
	}
	if after := closed.Sub(told[39]); after < pause {
		t.Errorf("it was closed %s after the last peer was told, want %s", after, pause)
	}
	if took := closed.Sub(began); took > 3*time.Second {
		t.Errorf("it took %s to close", took)
	}
}

// A client is told that it is connected once the proxy has it down as one with a
// peer, so Close ends it in a batch and pauses after it, however soon Close comes.
func TestAClientIsDownAsConnectedBeforeItIsTold(t *testing.T) {
	node := newPeers(t)
	proxy, err := Start(Spec{Network: "tcp", Address: "127.0.0.1:0"}, node.dial, nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(proxy.Close)
	client := silent(t, fmt.Sprintf("127.0.0.1:%d", proxy.Port()))
	if err := greet(client, ""); err != nil {
		t.Fatal(err)
	}
	// Nothing can be put down while the proxy's list is held here.
	proxy.mu.Lock()
	held := sync.OnceFunc(proxy.mu.Unlock)
	defer held()
	request, _ := asking(peer)
	tell(t, client, string(request))
	<-node.far
	_ = client.SetReadDeadline(time.Now().Add(100 * time.Millisecond))
	if n, err := client.Read(make([]byte, 1)); n != 0 || !errors.Is(err, os.ErrDeadlineExceeded) {
		t.Fatalf("a client that is not down as connected was told %d bytes, %v, want nothing yet", n, err)
	}
	held()
	_ = client.SetReadDeadline(time.Now().Add(10 * time.Second))
	if _, err := io.ReadFull(client, make([]byte, 10)); err != nil {
		t.Fatalf("a client that is down as connected: %v, want it told", err)
	}
}

// Peers that cannot be told take one bound together from the client's stop, and
// the others are told all the same.
func TestPeersThatCannotBeToldHoldAStopUpOnce(t *testing.T) {
	node, let := newPeers(t), make(chan struct{})
	var dialled, told atomic.Int32
	proxy, err := Start(Spec{Network: "tcp", Address: "127.0.0.1:0"}, func(ctx context.Context, dst netip.AddrPort) (net.Conn, error) {
		conn, err := node.dial(ctx, dst)
		if err != nil {
			return nil, err
		}
		stuck := dialled.Add(1)%batch == 1 // one of each batch
		return resets{conn.(*net.TCPConn), func() {
			if stuck {
				<-let
			}
			told.Add(1)
		}}, nil
	}, nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { close(let); proxy.each.Wait() })
	for range 3 * batch {
		if _, err := through(t, "tcp", fmt.Sprintf("127.0.0.1:%d", proxy.Port()), "", peer); err != nil {
			t.Fatal(err)
		}
		<-node.far
	}
	began := time.Now()
	proxy.Close()
	if took := time.Since(began); took < closing || took >= 2*closing {
		t.Errorf("it took %s to close, want %s and three pauses", took, closing)
	}
	soon(t, "the peers that can be told", func() bool { return told.Load() == 3*(batch-1) })
}

// Whatever does not end when it is told to does not hold up the client's stop.
func TestClosingItHasABound(t *testing.T) {
	dialling, let := make(chan struct{}), make(chan struct{})
	proxy, err := Start(Spec{Network: "tcp", Address: "127.0.0.1:0"}, func(context.Context, netip.AddrPort) (net.Conn, error) {
		close(dialling)
		<-let
		return nil, net.ErrClosed
	}, nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { close(let); proxy.each.Wait() })
	program := silent(t, fmt.Sprintf("127.0.0.1:%d", proxy.Port()))
	if err := greet(program, ""); err != nil {
		t.Fatal(err)
	}
	request, _ := asking(peer)
	tell(t, program, string(request))
	<-dialling
	began := time.Now()
	proxy.Close()
	if took := time.Since(began); took > 5*time.Second {
		t.Errorf("it took %s to close, want about two seconds", took)
	}
	if got, err := ends(t, program); err == nil || strings.TrimSpace(got) != "" {
		t.Errorf("the program read %q and then %v, want a reset", got, err)
	}
}
