package carry

import (
	"bytes"
	"context"
	"errors"
	"io"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"syscall"
	"testing"
	"testing/synctest"
	"time"

	"github.com/sho/6net/client/internal/undelivered"
	"github.com/sho/6net/client/internal/undelivered/undeliveredtest"
)

// balks is a side that says nothing, and takes nothing until it is told to.
type balks struct {
	net.Conn // the carrying's end of a pipe, which holds nothing
	far      net.Conn

	asked     chan struct{} // closed by the first write
	askedOnce sync.Once
	over      chan struct{} // closed once it was told how its stream came out
	overOnce  sync.Once
	how       string
}

func newBalks(t *testing.T) *balks {
	near, far := net.Pipe()
	t.Cleanup(func() { near.Close(); far.Close() })
	return &balks{Conn: near, far: far, asked: make(chan struct{}), over: make(chan struct{})}
}

func (b *balks) is(how string) { b.overOnce.Do(func() { b.how = how; close(b.over) }) }

func (b *balks) Write(p []byte) (int, error) {
	b.askedOnce.Do(func() { close(b.asked) })
	return b.Conn.Write(p)
}
func (b *balks) CloseWrite() error { b.is("ended"); return nil }
func (b *balks) Reset() error      { b.is("reset"); return b.Conn.Close() }
func (b *balks) Close() error      { b.is("closed"); return b.Conn.Close() }

// takes is everything that is still to come, and how it came out. Between two
// reads of some bytes it pauses.
func (b *balks) takes(t *testing.T, some int, pause time.Duration) ([]byte, string) {
	t.Helper()
	var got []byte
	read := make(chan struct{})
	go func() {
		defer close(read)
		for buf := make([]byte, some); ; time.Sleep(pause) {
			n, err := b.far.Read(buf)
			if got = append(got, buf[:n]...); err != nil {
				return
			}
		}
	}()
	select {
	case <-b.over:
	case <-time.After(30 * time.Second):
		t.Fatal("nobody said how its stream came out")
	}
	b.Conn.Close()
	<-read
	return got, b.how
}

func aPort(t *testing.T) (far, here net.Conn) { return pair(t) }

func aSocket(t *testing.T) (far, here net.Conn) {
	t.Helper()
	dir, err := os.MkdirTemp("", "carry") // t.TempDir is too long a path for a socket
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(dir) })
	ln, err := net.Listen("unix", filepath.Join(dir, "s"))
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	if here, err = net.Dial("unix", ln.Addr().String()); err != nil {
		t.Fatal(err)
	}
	if far, err = ln.Accept(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { far.Close(); here.Close() })
	return far, here
}

// quietly carries a connection, first as the program's and then as the peer's,
// with a side that takes nothing. test has the far end of the connection, which
// has said spoken: part of that waits in a write, and the rest is not read.
func quietly(t *testing.T, name string, open func(*testing.T) (far, here net.Conn), most limits,
	test func(t *testing.T, far, here net.Conn, to *balks, done <-chan struct{})) {
	for _, who := range []string{"the program", "the peer"} {
		t.Run(name+", "+who, func(t *testing.T) {
			t.Parallel()
			far, here := open(t)
			to := newBalks(t)
			ctx, stop := context.WithCancel(t.Context())
			done := make(chan struct{})
			go func() {
				defer close(done)
				if who == "the program" {
					both(ctx, here, to, nil, most, func() {})
				} else {
					both(ctx, to, here, nil, most, func() {})
				}
			}()
			t.Cleanup(func() { stop(); <-done })
			half := len(spoken) / 2
			says(t, far, spoken[:half])
			<-to.asked
			says(t, far, spoken[half:])
			test(t, far, here, to, done)
		})
	}
}

// saysSo is a port that says whether it broke, as Linux does of its own and the
// node's netstack does everywhere.
type saysSo struct{ *net.TCPConn }

func (s saysSo) Far() undelivered.Far {
	if undelivered.Gone(s.TCPConn) {
		return undelivered.Broke
	}
	return undelivered.There
}

func aPortThatSaysSo(t *testing.T) (far, here net.Conn) {
	far, port := pair(t)
	return far, saysSo{port}
}

// canTell is whether the system tells a port that broke from one that had
// finished and was reset later. Where it does not, the other side has what one
// that finished gives it, and reads of a break.
const canTell = runtime.GOOS == "linux"

// afterABreak is the limits with which a side whose other side broke is given
// up after within.
func afterABreak(within time.Duration) limits {
	if canTell {
		return limits{linger: within, silence: long}
	}
	return limits{linger: long, silence: within}
}

// afterAReset is how the other side of a port comes out that had finished, and
// was reset before anybody saw that.
func afterAReset() string {
	if canTell {
		return "ended"
	}
	return "reset"
}

var spoken = string(bytes.Repeat([]byte("01234567"), 1<<9))

// looks is long enough for a waiting write's other side to have been looked at.
const looks = undelivered.Often + undelivered.Often/2

func becomes(t *testing.T, conn net.Conn, want undelivered.Far) {
	t.Helper()
	for deadline := time.Now().Add(20 * time.Second); undelivered.Look(conn) != want; time.Sleep(time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatalf("its far side is %v, want %v", undelivered.Look(conn), want)
		}
	}
}

// isOver waits until the system says that a connection is over.
func isOver(t *testing.T, conn net.Conn) {
	t.Helper()
	for deadline := time.Now().Add(20 * time.Second); !undelivered.Gone(conn); time.Sleep(time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatal("it is not over")
		}
	}
}

// A side that breaks while the other takes nothing and says nothing is missed,
// though nobody reads it then. The other has its time to take what it is owed,
// and is reset.
func TestABreakIsSeenWhileTheOtherSideTakesNothing(t *testing.T) {
	test := func(t *testing.T, far, _ net.Conn, to *balks, done <-chan struct{}) {
		breaks(t, far.(*net.TCPConn))
		soon(t, done)
		if to.how != "reset" {
			t.Errorf("the other was %s, want it reset", to.how)
		}
	}
	quietly(t, "a port", aPort, afterABreak(300*time.Millisecond), test)
	quietly(t, "a port that says so", aPortThatSaysSo, limits{linger: 300 * time.Millisecond, silence: long}, test)
}

// Between two of the system's own connections, with every buffer on the way
// full.
func TestABreakIsSeenWhereNothingFitsAnyMore(t *testing.T) {
	for _, who := range []string{"the program", "the peer"} {
		t.Run(who, func(t *testing.T) {
			t.Parallel()
			c := carries(t, afterABreak(300*time.Millisecond))
			far := c.program
			if who == "the peer" {
				far = c.peer
			}
			for wrote := 0; ; {
				_ = far.SetWriteDeadline(time.Now().Add(300 * time.Millisecond))
				n, err := far.Write(make([]byte, 64<<10))
				if wrote += n; err != nil {
					break
				}
				if wrote > noRoom {
					t.Fatal("there is room for all of it: this test needs a copy that waits")
				}
			}
			breaks(t, far)
			c.over()
		})
	}
}

// A side that finishes the ordinary way has said all it had to say, and the
// other may pause for longer than the linger and still has all of it, and its
// end. So it is where the system has forgotten the connection by then and
// resets it, and where a Unix socket does not say how it came to be closed.
func TestAnEndIsWholeForASideThatPauses(t *testing.T) {
	most := limits{linger: 100 * time.Millisecond, silence: long}
	whole := func(t *testing.T, to *balks) {
		t.Helper()
		select {
		case <-to.over:
			t.Fatalf("the other was %s before it had taken anything", to.how)
		case <-time.After(looks):
		}
		if got, how := to.takes(t, 512, 0); string(got) != spoken || how != "ended" {
			t.Errorf("the other had %d bytes and was %s, want %d and their end", len(got), how, len(spoken))
		}
	}
	quietly(t, "a port", aPort, most, func(t *testing.T, far, here net.Conn, to *balks, _ <-chan struct{}) {
		_ = far.Close()
		becomes(t, here, undelivered.Finished)
		whole(t, to)
	})
	quietly(t, "a socket", aSocket, most, func(t *testing.T, far, here net.Conn, to *balks, _ <-chan struct{}) {
		_ = far.Close()
		becomes(t, here, undelivered.Closed)
		whole(t, to)
	})
	// What a system does about a minute after its program closed: the end first,
	// and then a reset.
	quietly(t, "a port, reset afterwards", aPort, most, func(t *testing.T, far, here net.Conn, to *balks, _ <-chan struct{}) {
		finishes(t, far.(*net.TCPConn))
		time.Sleep(looks)
		breaks(t, far.(*net.TCPConn))
		isOver(t, here)
		whole(t, to)
	})
	// The other learns that the connection is over by saying something on it.
	quietly(t, "a port, reset afterwards and written to", aPort, most, func(t *testing.T, far, here net.Conn, to *balks, _ <-chan struct{}) {
		finishes(t, far.(*net.TCPConn))
		time.Sleep(looks)
		breaks(t, far.(*net.TCPConn))
		isOver(t, here)
		if _, err := to.far.Write([]byte("are you there")); err != nil {
			t.Fatal(err)
		}
		whole(t, to)
	})
	quietly(t, "a port that is forgotten", aPort, most, func(t *testing.T, far, here net.Conn, to *balks, _ <-chan struct{}) {
		undeliveredtest.HangsUp(t, far)
		time.Sleep(looks)
		undelivered.Ask(here)
		isOver(t, here)
		whole(t, to)
	})
}

// A side that finishes and is reset right after, before it is looked at, has
// finished: the other may pause for longer than the linger. That is ordinary: the
// other says one thing more to a program that has answered and closed. A Unix
// socket that is closed refuses that.
func TestAnEndIsWholeThoughTheConnectionIsOverBeforeItIsLookedAt(t *testing.T) {
	most := limits{linger: 100 * time.Millisecond, silence: long}
	whole := func(t *testing.T, to *balks, want string) {
		t.Helper()
		select {
		case <-to.over:
			t.Fatalf("the other was %s before it had taken anything", to.how)
		case <-time.After(2 * looks):
		}
		if got, how := to.takes(t, 512, 0); string(got) != spoken || how != want {
			t.Errorf("the other had %d bytes and was %s, want %d and it %s", len(got), how, len(spoken), want)
		}
	}
	speaks := func(t *testing.T, to *balks) {
		t.Helper()
		if _, err := to.far.Write([]byte("goodbye")); err != nil {
			t.Fatal(err)
		}
	}
	quietly(t, "a port, reset", aPort, most, func(t *testing.T, far, here net.Conn, to *balks, _ <-chan struct{}) {
		finishes(t, far.(*net.TCPConn))
		breaks(t, far.(*net.TCPConn))
		isOver(t, here)
		whole(t, to, afterAReset())
	})
	quietly(t, "a port, spoken to", aPort, most, func(t *testing.T, far, here net.Conn, to *balks, _ <-chan struct{}) {
		_ = far.Close()
		speaks(t, to)
		isOver(t, here)
		whole(t, to, afterAReset())
	})
	quietly(t, "a port, spoken to twice", aPort, most, func(t *testing.T, far, here net.Conn, to *balks, _ <-chan struct{}) {
		_ = far.Close()
		speaks(t, to)
		isOver(t, here)
		speaks(t, to) // and that is refused
		whole(t, to, afterAReset())
	})
	quietly(t, "a socket, spoken to", aSocket, most, func(t *testing.T, far, _ net.Conn, to *balks, _ <-chan struct{}) {
		_ = far.Close()
		speaks(t, to)
		whole(t, to, "ended")
	})
}

// A side that finished, and whose connection was reset while the other still
// took what it had said, has finished: the other may pause afterwards. No write
// waits for long enough to have it looked at before then.
func TestAnEndIsWholeThoughTheConnectionIsForgottenWhileTheOtherTakes(t *testing.T) {
	for _, who := range []string{"the program", "the peer"} {
		t.Run(who, func(t *testing.T) {
			t.Parallel()
			far, here := pair(t)
			_ = here.SetReadBuffer(4 << 20)
			to := newBalks(t)
			most := limits{linger: time.Second, silence: long}
			ctx, stop := context.WithCancel(t.Context())
			done := make(chan struct{})
			go func() {
				defer close(done)
				if who == "the program" {
					both(ctx, here, to, nil, most, func() {})
				} else {
					both(ctx, to, here, nil, most, func() {})
				}
			}()
			t.Cleanup(func() { stop(); <-done })
			said := bytes.Repeat([]byte("01234567"), 6*4096)
			says(t, far, string(said))
			finishes(t, far)
			got := make([]byte, 0, len(said))
			for i := range 4 { // a piece a second: no write waits for two
				b := make([]byte, 32<<10)
				if _, err := io.ReadFull(to.far, b); err != nil {
					t.Fatal(err)
				}
				got = append(got, b...)
				if i == 1 {
					breaks(t, far) // as a system does that has forgotten it
				}
				time.Sleep(time.Second)
			}
			time.Sleep(looks + 2*most.linger)
			rest, how := to.takes(t, 4096, 0)
			if got = append(got, rest...); !bytes.Equal(got, said) || how != afterAReset() {
				t.Errorf("the other had %d of %d bytes and was %s, want all and it %s", len(got), len(said), how, afterAReset())
			}
		})
	}
}

// After a break the other has the silence for all of it, though it goes on
// taking a little at a time. Where a break cannot be told from an end that was
// reset, it has the silence for each little.
func TestABreakGivesTheOtherSideTheSilenceForAllOfIt(t *testing.T) {
	most := limits{linger: 2 * time.Second, silence: 3 * time.Second}
	test := func(tells bool) func(t *testing.T, far, _ net.Conn, to *balks, _ <-chan struct{}) {
		return func(t *testing.T, far, _ net.Conn, to *balks, _ <-chan struct{}) {
			breaks(t, far.(*net.TCPConn))
			time.Sleep(looks)
			got, how := to.takes(t, len(spoken)/8, 700*time.Millisecond)
			if all := len(got) == len(spoken); all == tells || how != "reset" {
				t.Errorf("the other had %d bytes of %d and was %s, want it reset with all of them: %t", len(got), len(spoken), how, !tells)
			}
		}
	}
	quietly(t, "a port", aPort, most, test(canTell))
	quietly(t, "a port that says so", aPortThatSaysSo, most, test(true))
}

// The look may be the first that is told of a break. A write that is refused
// after it, and a read that says the end of the stream, are not believed then.
func TestABreakThatALookWasToldOfIsRemembered(t *testing.T) {
	e := endOf(&scripted{closed: make(chan struct{}), read: func([]byte) (int, error) { return 0, io.EOF }})
	e.isBroken.Store(true)
	e.failed = system(syscall.EPIPE)
	if _, err := e.Read(nil); err == nil || errors.Is(err, io.EOF) {
		t.Errorf("a read said %v, want a break", err)
	}
	_, here := pair(t)
	e = endOf(here)
	e.failed = system(syscall.EPIPE)
	if !e.mayHaveFinished() {
		t.Error("a port that refused as one that had finished had not")
	}
	e.isBroken.Store(true)
	if e.mayHaveFinished() {
		t.Error("a port that was seen to break had finished")
	}
	// So is an end that a look saw.
	e = endOf(&scripted{closed: make(chan struct{})})
	e.failed = system(syscall.ECONNRESET)
	if e.mayHaveFinished() {
		t.Error("a side that nobody saw finish had finished")
	}
	e.finished.Store(true)
	if !e.mayHaveFinished() {
		t.Error("a side that was seen to finish had not")
	}
}

// A side that takes nothing for the silence, once the other is seen to have
// finished, is given up. One that takes a little at a time may take longer than
// that over all of it.
func TestAnEndGivesTheOtherSideTheSilenceToTakeSomethingIn(t *testing.T) {
	for name, open := range map[string]func(*testing.T) (far, here net.Conn){"a port": aPort, "a socket": aSocket} {
		quietly(t, name+", nothing is taken", open, limits{linger: long, silence: time.Second},
			func(t *testing.T, far, _ net.Conn, to *balks, done <-chan struct{}) {
				_ = far.Close()
				soon(t, done)
				if to.how != "reset" {
					t.Errorf("the other was %s, want it reset", to.how)
				}
			})
		quietly(t, name+", a little is", open, limits{linger: long, silence: 3 * time.Second},
			func(t *testing.T, far, _ net.Conn, to *balks, _ <-chan struct{}) {
				_ = far.Close()
				time.Sleep(looks)
				began := time.Now()
				got, how := to.takes(t, len(spoken)/8, 700*time.Millisecond)
				if string(got) != spoken || how != "ended" {
					t.Errorf("the other had %d bytes and was %s, want %d and their end", len(got), how, len(spoken))
				}
				if took := time.Since(began); took < 3*time.Second {
					t.Fatalf("it took %s over it: this test needs more than the silence", took)
				}
			})
	}
}

// answers is a connection that says for itself what has become of its far side,
// and keeps when it was asked.
type answers struct {
	net.Conn
	began time.Time
	far   undelivered.Far
	when  []time.Duration
}

func (a *answers) Far() undelivered.Far {
	a.when = append(a.when, time.Since(a.began))
	return a.far
}

// The other side is looked at every two seconds while a write waits, and at no
// other time, and once there is something to see no more.
func TestTheOtherSideIsLookedAtOnlyWhileAWriteWaits(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		near, far := net.Pipe()
		defer near.Close()
		defer far.Close()
		from := &answers{began: time.Now()}
		out := &lookout{from: endOf(from), to: endOf(near), most: patient}
		writes := func(waits time.Duration) {
			t.Helper()
			go func() {
				time.Sleep(waits)
				_, _ = io.ReadFull(far, make([]byte, 1))
			}()
			if _, err := out.Write([]byte("x")); err != nil {
				t.Fatal(err)
			}
		}
		writes(0)
		time.Sleep(time.Minute)
		for range 10 {
			writes(time.Second)
		}
		if len(from.when) != 0 {
			t.Fatalf("it was looked at after %v, though no write waited for two seconds", from.when)
		}
		from.began = time.Now()
		writes(5 * time.Second)
		time.Sleep(time.Minute)
		if len(from.when) != 2 || from.when[0] != 2*time.Second || from.when[1] != 4*time.Second {
			t.Errorf("it was looked at after %v, want 2s and 4s", from.when)
		}
		from.far, from.when = undelivered.Finished, nil
		writes(5 * time.Second)
		writes(5 * time.Second)
		if len(from.when) != 1 {
			t.Errorf("once it had finished it was looked at %d times, want once", len(from.when))
		}

		// A side that was told its own end has a connection that says it is over
		// when both have finished. The other has its limit from its own end.
		from.far, from.when = undelivered.Broke, nil
		near, far = net.Pipe() // the first has a limit by now
		defer near.Close()
		defer far.Close()
		out = &lookout{from: endOf(from), to: endOf(near), most: patient}
		out.from.whole = true
		writes(5 * time.Second)
		if len(from.when) != 0 {
			t.Errorf("a side that was told its end was looked at after %v", from.when)
		}

		// What the look was told of a break is kept.
		near, far = net.Pipe()
		defer near.Close()
		defer far.Close()
		out = &lookout{from: endOf(from), to: endOf(near), most: patient}
		writes(5 * time.Second)
		if !out.from.isBroken.Load() {
			t.Error("a side that was seen to break is not remembered to have")
		}
	})
}

// A look that was told of a break was the only one that was. Whoever takes the
// rest in good time reads all of it, and that it broke.
func TestABreakThatALookMetIsNotReadAsAnEnd(t *testing.T) {
	if !canTell {
		t.Skip("this system does not tell a break from an end that was reset")
	}
	for _, who := range []string{"the program", "the peer"} {
		t.Run(who, func(t *testing.T) {
			t.Parallel()
			c, first, other := heldBack(t, patient, who)
			breaks(t, first)
			time.Sleep(looks)
			if got, err := rest(t, other); err == nil || len(got) != len(heldAnswer) {
				t.Errorf("the other read %d bytes of %d and %v, want all of them and a break", len(got), len(heldAnswer), err)
			}
			c.over()
		})
	}
}

// What a side said that has finished is all here, and the other has the silence
// to take something of it, though it has ended its own stream too and pauses for
// longer than the linger. Which of them ended first is all the same.
func TestAnEndIsWholeForASideThatHasEndedItsOwnStream(t *testing.T) {
	const a = 100 * time.Millisecond
	for _, who := range []string{"the program", "the peer"} {
		for when, wait := range map[string][2]time.Duration{"just before": {0, -1}, "before": {a, -1}, "after": {-1, a}} {
			t.Run(who+", the other had ended "+when, func(t *testing.T) {
				t.Parallel()
				most := limits{linger: time.Second, silence: long}
				c, from, to := heldBack(t, most, who)
				if wait[0] >= 0 {
					finishes(t, to)
					time.Sleep(wait[0])
				}
				finishes(t, from)
				if who == "the program" {
					hasArrived(t, c.here)
				} else {
					hasArrived(t, c.there)
				}
				if wait[1] >= 0 {
					time.Sleep(wait[1])
					finishes(t, to)
				}
				time.Sleep(3 * most.linger)
				isEnded(t, "side that paused", to, heldAnswer)
				c.over()
			})
		}
	}
}

// So has a program behind a Unix socket, which could not be told from an end that
// it has only a part.
func TestAnEndIsWholeForAProgramBehindAUnixSocketThatHasEndedItsOwnStream(t *testing.T) {
	for _, first := range []string{"the program", "the peer"} {
		t.Run(first+" ends first", func(t *testing.T) {
			t.Parallel()
			program, here := aSocket(t)
			peer, there := pair(t)
			_ = here.(*net.UnixConn).SetWriteBuffer(4 << 10)
			_ = program.(*net.UnixConn).SetReadBuffer(4 << 10)
			_ = peer.SetWriteBuffer(400 << 10)
			_ = there.SetReadBuffer(400 << 10)
			most := limits{linger: time.Second, silence: long}
			done := make(chan struct{})
			go func() { defer close(done); both(t.Context(), here, there, nil, most, func() {}) }()
			ends := []func(){
				func() { _ = program.(*net.UnixConn).CloseWrite() },
				func() { finishes(t, peer) },
			}
			if first == "the peer" {
				ends[0], ends[1] = ends[1], ends[0]
			}
			says(t, peer, heldAnswer)
			time.Sleep(100 * time.Millisecond)
			ends[0]()
			time.Sleep(100 * time.Millisecond)
			ends[1]()
			hasArrived(t, there)
			time.Sleep(3 * most.linger)
			isEnded(t, "program", program, heldAnswer)
			soon(t, done)
		})
	}
}

// hasArrived waits until the end of what a side said is here. One that is not is
// not seen, and that is not what these tests are about: there has to be room for
// all of it, though nobody reads it.
func hasArrived(t *testing.T, conn net.Conn) {
	t.Helper()
	for deadline := time.Now().Add(500 * time.Millisecond); undelivered.Look(conn) != undelivered.Finished && !undelivered.Gone(conn); time.Sleep(time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatal("the end has not arrived: this test needs more room for what is not read")
		}
	}
}

var heldAnswer = strings.Repeat("01234567", 150<<7)

// heldBack is a connection on which first has said heldAnswer, and other has
// taken nothing: a part of it is not read here yet.
func heldBack(t *testing.T, most limits, who string) (c *carried, first, other *net.TCPConn) {
	t.Helper()
	c = carries(t, most)
	first, other, from, to := c.program, c.peer, c.here, c.there
	if who == "the peer" {
		first, other, from, to = c.peer, c.program, c.there, c.here
	}
	_ = from.SetReadBuffer(400 << 10)
	_ = to.SetWriteBuffer(4 << 10)
	_ = other.SetReadBuffer(4 << 10)
	_ = first.SetWriteBuffer(400 << 10)
	says(t, first, heldAnswer)
	time.Sleep(100 * time.Millisecond)
	return c, first, other
}

// hasEnded is a program that has ended its stream, and takes what it is told to.
type hasEnded struct{ *balks }

func (hasEnded) Read([]byte) (int, error) { return 0, io.EOF }

// tells is a peer that answers for itself, a look at a time, and once more of the
// last.
type tells struct {
	*scripted
	fars []undelivered.Far
	gone bool
}

func (s *tells) Gone() bool { return s.gone }
func (s *tells) Far() undelivered.Far {
	far := s.fars[0]
	if len(s.fars) > 1 {
		s.fars = s.fars[1:]
	}
	return far
}

// A peer that has not ended its stream in the linger is closed, unless it can
// have no more to say than is here. It is looked at as the program ends its own
// stream, and at the end of the linger.
func TestAPeerIsLookedAtBeforeItIsClosedAtTheLinger(t *testing.T) {
	const there, finished, closed, broke = undelivered.There, undelivered.Finished, undelivered.Closed, undelivered.Broke
	for name, c := range map[string]struct {
		fars  []undelivered.Far
		gone  bool
		ends  error
		whole bool
		how   string
	}{
		"it is there":                          {[]undelivered.Far{there}, false, io.EOF, false, "reset"},
		"it breaks":                            {[]undelivered.Far{there, broke}, true, io.EOF, false, "reset"},
		"it finishes in the linger":            {[]undelivered.Far{there, finished}, false, io.EOF, true, "ended"},
		"it had finished, and is reset":        {[]undelivered.Far{finished, broke}, true, io.EOF, true, "ended"},
		"it had finished, and a read is told":  {[]undelivered.Far{finished}, true, system(syscall.ECONNRESET), true, "ended"},
		"both have ended, and that is all":     {[]undelivered.Far{there}, true, io.EOF, true, "ended"},
		"it is over, and nobody can say how":   {[]undelivered.Far{closed}, true, system(syscall.ECONNRESET), true, "reset"},
		"it is over, and had ended its stream": {[]undelivered.Far{closed}, true, io.EOF, true, "ended"},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			what := spoken
			peer := &tells{scripted: idle(), fars: c.fars, gone: c.gone}
			peer.read = func(b []byte) (int, error) {
				if what == "" {
					return 0, c.ends
				}
				n := copy(b[:512], what)
				what = what[n:]
				return n, nil
			}
			program := hasEnded{newBalks(t)}
			done := make(chan struct{})
			go func() {
				defer close(done)
				both(t.Context(), program, peer, nil, limits{linger: 100 * time.Millisecond, silence: long}, func() {})
			}()
			time.Sleep(500 * time.Millisecond)
			got, how := program.takes(t, 512, 0)
			if whole := string(got) == spoken; whole != c.whole || how != c.how {
				t.Errorf("the program had %d bytes of %d and was %s, want all of them: %t, and it %s", len(got), len(spoken), how, c.whole, c.how)
			}
			soon(t, done)
		})
	}
}

// goesAfterALook is a peer that is there when it is looked at, and breaks right
// after.
type goesAfterALook struct {
	*scripted
	looks int
}

func (s *goesAfterALook) Gone() bool { return s.looks > 1 }
func (s *goesAfterALook) Far() undelivered.Far {
	s.looks++
	return undelivered.There
}

// A system says once that a peer broke. And one that was there as it was looked
// at may break right after. Neither has said all it had to say.
func TestAPeerThatBrokeHasNotSaidAll(t *testing.T) {
	broke := endOf(&tells{scripted: idle(), fars: []undelivered.Far{undelivered.Broke, undelivered.There}, gone: true})
	broke.whole = true
	broke.look()
	if broke.hasSaidAll() {
		t.Error("a peer that was seen to break had said all")
	}
	breaks := endOf(&goesAfterALook{scripted: idle()})
	breaks.whole = true
	breaks.look()
	if breaks.hasSaidAll() {
		t.Error("a peer that broke right after the look had said all")
	}
}

// Nor does that wait go on for ever: the program has the silence to take
// something, and the carrying can be stopped.
func TestAProgramIsWaitedForNoLongerThanTheSilenceThoughItsPeerHasFinished(t *testing.T) {
	for name, c := range map[string]struct {
		silence time.Duration
		stop    bool
	}{"it takes nothing": {silence: 500 * time.Millisecond}, "it is stopped": {silence: long, stop: true}} {
		t.Run(name, func(t *testing.T) {
			peer := &tells{scripted: idle(), fars: []undelivered.Far{undelivered.Finished}}
			said := false
			peer.read = func(b []byte) (int, error) {
				if said {
					return 0, io.EOF
				}
				said = true
				return copy(b, spoken), nil
			}
			program := hasEnded{newBalks(t)}
			ctx, stop := context.WithCancel(t.Context())
			defer stop()
			done := make(chan struct{})
			go func() {
				defer close(done)
				both(ctx, program, peer, nil, limits{linger: 50 * time.Millisecond, silence: c.silence}, func() {})
			}()
			select {
			case <-done:
				t.Fatal("the program was not waited for")
			case <-time.After(250 * time.Millisecond):
			}
			if c.stop {
				stop()
			}
			soon(t, done)
			if program.how != "reset" {
				t.Errorf("the program was %s, want it reset", program.how)
			}
		})
	}
}

// slowToSay is a peer whose break is told to a look, which is slow to say so. A
// read meanwhile is told the end of the stream.
type slowToSay struct {
	*scripted
	told chan struct{}
	once sync.Once
}

func (s *slowToSay) Gone() bool { return true }
func (s *slowToSay) Far() undelivered.Far {
	s.once.Do(func() { close(s.told) })
	time.Sleep(100 * time.Millisecond)
	return undelivered.Broke
}

func TestABreakThatALookIsStillBeingToldOfIsNotReadAsAnEnd(t *testing.T) {
	peer := &slowToSay{scripted: idle(), told: make(chan struct{})}
	peer.read = func([]byte) (int, error) { <-peer.told; return 0, io.EOF }
	program := hasEnded{newBalks(t)}
	both(t.Context(), program, peer, nil, patient, func() {})
	if program.how != "reset" {
		t.Errorf("the program of a peer that broke was %s, want it reset", program.how)
	}
}
