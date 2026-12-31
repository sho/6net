package egress

import (
	"bytes"
	"context"
	"io"
	"net"
	"runtime"
	"strings"
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"

	"github.com/sho/6net/client/internal/undelivered"
)

// toHost is the relay's connection to a host, which says when the host was told
// that its stream has ended.
type toHost struct {
	*net.TCPConn
	ended chan struct{}
}

func (c toHost) Queued() (int64, bool) { return undelivered.Bytes(c.TCPConn) }

func (c toHost) CloseWrite() error {
	defer close(c.ended)
	return c.TCPConn.CloseWrite()
}

// What a client said before it went is all the host's, though the host is slow
// to read it and says something meanwhile, and the place is taken until then.
func TestAHostThatSpeaksHasAllThatAClientSaidBeforeItWent(t *testing.T) {
	e := newExit(t, 1, 1)
	dial, conn := e.Relay.Dial, toHost{ended: make(chan struct{})}
	e.Relay.Dial = func(ctx context.Context, network, addr string) (net.Conn, error) {
		up, err := dial(ctx, network, addr)
		if err != nil {
			return nil, err
		}
		conn.TCPConn = up.(*net.TCPConn)
		if runtime.GOOS == "darwin" {
			// Linux makes the room by itself, and less where it is told.
			_ = conn.SetWriteBuffer(2 << 20)
		}
		return conn, nil
	}
	client, host := e.open(clientAt(0))
	_ = host.SetReadBuffer(64 << 10)
	said := bytes.Repeat([]byte("0123456789abcdef"), 1<<16)
	if _, err := client.Write(said); err != nil {
		t.Fatal(err)
	}
	if err := client.CloseWrite(); err != nil {
		t.Fatal(err)
	}
	// The relay has it all, and its system holds what the host has not taken.
	select {
	case <-conn.ended:
	case <-time.After(20 * time.Second):
		t.Fatal("the relay's system never had all that the client said")
	}
	if n, known := conn.Queued(); n == 0 || !known {
		t.Fatalf("the host's system has all of it (%d, %t), so this tests nothing", n, known)
	}
	breaks(t, client)
	time.Sleep(2*undelivered.Often + undelivered.Often/2)
	if all, _ := e.taken(); all != 1 {
		t.Errorf("%d places are taken while the host is owed something, want 1", all)
	}
	say(t, host, "go on")
	time.Sleep(100 * time.Millisecond)
	_ = host.SetReadDeadline(time.Now().Add(20 * time.Second))
	if n, err := io.Copy(io.Discard, host); err != nil || n != int64(len(said)) {
		t.Errorf("the host read %d bytes and then %v, want %d and the end", n, err, len(said))
	}
	eventually(t, "the place, once the host has it all", func() bool { all, _ := e.taken(); return all == 0 })
}

// owing is a tunnel's connection whose far side takes nothing until it is told
// to: toRelay, already queued.
func owing() *toRelay {
	conn := &toRelay{ended: make(chan struct{}), reset: make(chan struct{})}
	conn.queued.Store(1000)
	return conn
}

// A relay that takes nothing for a while has not been given up: its host may be
// slow, or the way to it out. It has the whole limit, and then it is reset.
func TestARelayThatTakesNothingHasTheWholeLimit(t *testing.T) {
	const limit = 3 * time.Second
	_, conn, program := ahead(t, limit)
	_ = program.CloseWrite()
	<-conn.ended
	breaks(t, program)
	select {
	case <-conn.reset:
		t.Error("the relay was reset while its node had something to come")
	case <-time.After(limit):
	}
	select {
	case <-conn.reset:
	case <-time.After(20 * time.Second):
		t.Error("a relay that takes nothing was never given up")
	}
}

// A tunnel that is ended while the relay is waited for is not waited for any
// longer, and is not reset after it was closed.
func TestATunnelThatIsEndedIsWaitedForNoLonger(t *testing.T) {
	watches, waits := fromNow("(*carriage).watch("), fromNow("undelivered.WaitEnd(")
	proxy, conn, program := ahead(t, 0)
	_ = program.CloseWrite()
	<-conn.ended
	breaks(t, program)
	eventually(t, "the relay to be waited for", func() bool { return watches() && waits() })
	for _, c := range proxy.left(1) {
		c.cut()
	}
	eventually(t, "nobody to wait", func() bool { return !watches() })
	select {
	case <-conn.reset:
		t.Error("the relay was reset, though its stream had ended and the tunnel was closed")
	default:
	}
}

// ahead is a program that has asked a proxy for a tunnel, by a connection to the
// relay that takes nothing and is given silence for it.
func ahead(t *testing.T, silence time.Duration) (proxy *Preflight, conn *toRelay, program *net.TCPConn) {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close() })
	conn = owing()
	proxy, dial := behind(t, func(context.Context) (net.Conn, error) {
		up, err := net.Dial("tcp", ln.Addr().String())
		if err != nil {
			return nil, err
		}
		conn.TCPConn = up.(*net.TCPConn)
		return conn, nil
	})
	proxy.silence = silence
	program = dial()
	say(t, program, asks)
	relay, err := ln.Accept()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { relay.Close() })
	return proxy, conn, program
}

// A host that takes nothing has the whole limit too, and the client's place is
// taken until then.
func TestAHostThatTakesNothingHasTheWholeLimit(t *testing.T) {
	const limit = 3 * time.Second
	e := newExit(t, 1, 1)
	e.Relay.silence = limit
	dial, conn := e.Relay.Dial, owing()
	e.Relay.Dial = func(ctx context.Context, network, addr string) (net.Conn, error) {
		up, err := dial(ctx, network, addr)
		if err != nil {
			return nil, err
		}
		conn.TCPConn = up.(*net.TCPConn)
		return conn, nil
	}
	client, host := e.open(clientAt(0))
	finishes(t, client, host)
	breaks(t, client)
	for began := time.Now(); time.Since(began) < limit; time.Sleep(50 * time.Millisecond) {
		if all, _ := e.taken(); all != 1 {
			t.Fatalf("%d places are taken %s after the client went, want 1 for %s", all, time.Since(began), limit)
		}
	}
	eventually(t, "the place, once the host has had its time", func() bool { all, _ := e.taken(); return all == 0 })
}

// never is a far side that takes nothing.
type never struct{ net.Conn }

func (never) Queued() (int64, bool) { return 1, true }

// The limit is that of a tunnel one side of which has finished: ten minutes.
func TestAFarSideIsOwedWhatWasSaidForTenMinutes(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		began := time.Now()
		hasAll(never{}, 0, nil)
		if took := time.Since(began).Round(time.Second); took != 10*time.Minute {
			t.Errorf("a far side that takes nothing was given %s, want ten minutes", took)
		}
	})
}

// little is a far side that takes a byte whenever it is asked.
type little struct {
	net.Conn
	left atomic.Int64
}

func (l *little) Queued() (int64, bool) { return l.left.Add(-1), true }

// Ten minutes is all the time there is, also for a far side that goes on taking
// a little.
func TestAFarSideThatTakesALittleHasTenMinutesToo(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		far := &little{}
		far.left.Store(1 << 40)
		began := time.Now()
		hasAll(far, 0, nil)
		if took := time.Since(began).Round(time.Second); took != 10*time.Minute {
			t.Errorf("a far side that takes a little at a time was given %s, want ten minutes", took)
		}
	})
}

// running is the goroutines that have a function of this name on their stacks, by
// the numbers they have for as long as the process lives.
func running(name string) map[string]bool {
	all := make([]byte, 1<<20)
	n := runtime.Stack(all, true)
	for ; n == len(all); n = runtime.Stack(all, true) {
		all = make([]byte, 2*len(all)) // it was cut short
	}
	those := map[string]bool{}
	for _, one := range strings.Split(string(all[:n]), "\n\n") {
		if strings.Contains(one, name) {
			those[strings.Fields(one)[1]] = true
		}
	}
	return those
}

// fromNow is whether a goroutine that does not run a function of this name yet
// does so when it is asked. What another test left running is not counted.
func fromNow(name string) func() bool {
	before := running(name)
	return func() bool {
		for one := range running(name) {
			if !before[one] {
				return true
			}
		}
		return false
	}
}

// Nobody looks after a tunnel that is over, at the proxy or at the relay.
func TestNobodyLooksAfterATunnelThatIsOver(t *testing.T) {
	looking := fromNow("undelivered.UntilGone(")
	_, program, host := through(t)
	finishes(t, program, host)
	eventually(t, "a program that has finished to be looked after", looking)
	say(t, host, "an answer")
	_ = host.Close()
	if got, err := heard(t, program); err != nil || got != "an answer" {
		t.Fatalf("the program read %q and then %v", got, err)
	}
	_ = program.Close()
	time.Sleep(2 * undelivered.Often)
	if looking() {
		t.Error("a tunnel that is over is still looked after")
	}
}
