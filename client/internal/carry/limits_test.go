package carry

import (
	"bytes"
	"context"
	"errors"
	"io"
	"net"
	"os"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"time"
)

// scripted is a connection whose far side does what a test says.
type scripted struct {
	net.Conn
	read  func(b []byte) (int, error)
	write func(b []byte) (int, error)
	until func(time.Time)

	once   sync.Once
	closed chan struct{}
	mu     sync.Mutex
	first  string // how it was closed first
}

func (s *scripted) Read(b []byte) (int, error)      { return s.read(b) }
func (s *scripted) Write(b []byte) (int, error)     { return s.write(b) }
func (s *scripted) CloseWrite() error               { return nil }
func (s *scripted) Close() error                    { s.is("closed"); return nil }
func (s *scripted) Reset() error                    { s.is("reset"); return nil }
func (s *scripted) SetReadDeadline(time.Time) error { return nil }
func (s *scripted) SetWriteDeadline(at time.Time) error {
	if s.until != nil {
		s.until(at)
	}
	return nil
}

func (s *scripted) is(how string) {
	s.once.Do(func() {
		s.mu.Lock()
		s.first = how
		s.mu.Unlock()
		close(s.closed)
	})
}

func system(why error) error {
	return &net.OpError{Op: "write", Net: "tcp", Err: os.NewSyscallError("write", why)}
}

// saysAndBreaks is a side that says what, takes everything, and then breaks as
// a program does that hangs up with its request unread.
func saysAndBreaks(what []byte) *scripted {
	return &scripted{
		closed: make(chan struct{}),
		read: func(b []byte) (int, error) {
			if len(what) == 0 {
				return 0, system(syscall.ECONNRESET)
			}
			n := copy(b, what)
			what = what[n:]
			return n, nil
		},
		write: func(b []byte) (int, error) { return len(b), nil },
	}
}

// pours writes to conn until a write fails, and returns once nothing has been
// taken for a while. A system can make room after that, and what it makes is
// filled too, so that the way conn writes stays full.
func pours(conn net.Conn) {
	var took atomic.Int64
	go func() {
		for block := make([]byte, 64<<10); ; {
			n, err := conn.Write(block)
			took.Add(int64(n))
			if err != nil {
				return
			}
		}
	}()
	for had := int64(-1); had != took.Load(); time.Sleep(200 * time.Millisecond) {
		had = took.Load()
	}
}

// beside carries first with a TCP connection on the other side of it, first as
// the program and then as the peer.
func beside(t *testing.T, most limits, first func() *scripted, test func(t *testing.T, far *net.TCPConn, stop func(), done <-chan struct{})) {
	t.Helper()
	for _, who := range []string{"the program", "the peer"} {
		t.Run(who, func(t *testing.T) {
			far, near := pair(t)
			ctx, stop := context.WithCancel(t.Context())
			done := make(chan struct{})
			go func() {
				defer close(done)
				if who == "the program" {
					both(ctx, first(), near, nil, most)
				} else {
					both(ctx, near, first(), nil, most)
				}
			}()
			test(t, far, stop, done)
		})
	}
}

func soon(t *testing.T, done <-chan struct{}) {
	t.Helper()
	select {
	case <-done:
	case <-time.After(10 * time.Second):
		t.Fatal("the two connections are still carried")
	}
}

var said = bytes.Repeat([]byte("0123456789abcdef"), 1<<18)

// What a side said before it broke is delivered whole, to a far side that is
// slow to begin, and then the far side is reset.
func TestWhatASideSaidBeforeItBrokeIsDelivered(t *testing.T) {
	for _, size := range []int{700, 60 << 10, len(said)} {
		beside(t, patient, func() *scripted { return saysAndBreaks(said[:size]) },
			func(t *testing.T, far *net.TCPConn, _ func(), done <-chan struct{}) {
				time.Sleep(100 * time.Millisecond)
				if got, err := rest(t, far); err == nil || got != string(said[:size]) {
					t.Errorf("read %d bytes and then %v (nil is the end of the stream), want all %d and an error", len(got), err, size)
				}
				soon(t, done)
			})
	}
}

// owing is a connection whose system holds what owed says for its far side.
type owing struct {
	*scripted
	owed func() int64
}

func (c owing) Queued() (int64, bool) { return c.owed(), true }

// idle is a side that says nothing and takes everything until it is closed.
func idle() *scripted {
	s := &scripted{closed: make(chan struct{})}
	s.read = func([]byte) (int, error) { <-s.closed; return 0, net.ErrClosed }
	s.write = func(b []byte) (int, error) { return len(b), nil }
	return s
}

// What is owed is kept for a far side that takes nothing for no longer than the
// linger, for one that takes a little at a time for no longer than the whole
// there is, and for nobody once the carrying is stopped or the far side is gone.
func TestWhatIsOwedIsNotKeptForEver(t *testing.T) {
	const short = 300 * time.Millisecond
	never := func() int64 { return 1000 }
	little := func() func() int64 { left := int64(1 << 40); return func() int64 { left--; return left } }()
	for name, c := range map[string]struct {
		owed       func() int64
		most       limits
		stop, gone bool
		least      time.Duration
	}{
		"it takes nothing":     {owed: never, most: limits{linger: short, silence: long}, least: short},
		"it takes a little":    {owed: little, most: limits{linger: long, silence: short}, least: short},
		"it is stopped":        {owed: never, most: patient, stop: true},
		"the far side is gone": {owed: never, most: patient, gone: true},
	} {
		t.Run(name, func(t *testing.T) {
			there := owing{idle(), c.owed}
			broken := make(chan struct{})
			if c.gone {
				there.read = func([]byte) (int, error) { <-broken; return 0, system(syscall.ECONNRESET) }
			}
			ctx, stop := context.WithCancel(t.Context())
			defer stop()
			done := make(chan struct{})
			began := time.Now()
			go func() { defer close(done); both(ctx, saysAndBreaks([]byte("part")), there, nil, c.most) }()
			if c.stop || c.gone {
				select {
				case <-done:
					t.Fatal("what is owed was not waited for")
				case <-time.After(100 * time.Millisecond):
				}
				if c.stop {
					stop()
				} else {
					close(broken)
				}
			}
			soon(t, done)
			if took := time.Since(began); took < c.least {
				t.Errorf("the far side was given %s, want %s", took, c.least)
			}
			if there.first != "reset" {
				t.Errorf("the far side was %s, want it reset", there.first)
			}
		})
	}
}

// Once one side has ended its stream, the other is reset when it has said
// nothing for the limit, and so is the first, whose answer has no end.
func TestASideThatSaysNothingOnceTheOtherHasEndedIsGivenUp(t *testing.T) {
	c := carries(t, limits{linger: long, silence: 500 * time.Millisecond})
	time.Sleep(700 * time.Millisecond)
	says(t, c.peer, "a request")
	finishes(t, c.peer)
	isEnded(t, "program", c.program, "a request")
	// Each thing it says begins the limit again.
	for range 5 {
		time.Sleep(200 * time.Millisecond)
		says(t, c.program, ".")
	}
	hears(t, c.peer, ".....")
	began := time.Now()
	isCut(t, "peer", c.peer)
	if took := time.Since(began); took > 5*time.Second {
		t.Errorf("given up after %s, want about the limit of 500ms", took)
	}
	c.over()
	if _, err := c.here.Write([]byte(".")); !errors.Is(err, net.ErrClosed) {
		t.Errorf("the program's connection: %v, want it closed", err)
	}
}

// Nor may a side that has ended its stream take nothing of the answer for ever.
func TestASideThatTakesNothingOfItsAnswerIsGivenUp(t *testing.T) {
	c := carries(t, limits{linger: long, silence: 500 * time.Millisecond})
	says(t, c.peer, "a request")
	finishes(t, c.peer)
	isEnded(t, "program", c.program, "a request")
	block := make([]byte, 64<<10)
	for until := time.Now().Add(10 * time.Second); ; {
		_ = c.program.SetWriteDeadline(time.Now().Add(time.Second))
		if _, err := c.program.Write(block); err != nil && !errors.Is(err, os.ErrDeadlineExceeded) {
			break
		}
		if time.Now().After(until) {
			t.Fatal("the program goes on answering a peer that takes nothing")
		}
	}
	c.over()
	if got, err := rest(t, c.peer); err == nil {
		t.Errorf("the peer read %d bytes and the end of a stream that nobody ended", len(got))
	}
}

// A break reaches a side that is not reading, though the copy that would read
// of the break is waiting to write to that side.
func TestABreakReachesASideThatIsNotReading(t *testing.T) {
	most := limits{linger: 300 * time.Millisecond, silence: long}
	for name, programBreaks := range map[string]bool{"the program breaks": true, "the peer breaks": false} {
		t.Run(name, func(t *testing.T) {
			c := carries(t, most)
			pours(c.peer)
			pours(c.program)
			first, other := c.program, c.peer
			if !programBreaks {
				first, other = other, first
			}
			breaks(t, first)
			c.over()
			if got, err := rest(t, other); err == nil {
				t.Errorf("the side that was not reading read %d bytes and the end of a stream that broke", len(got))
			}
		})
	}
}

// Where a side breaks while the other's bytes are on their way to it, the other
// is reset, and closed no other way first.
func TestTheOtherSideOfABreakIsClosedNoOtherWay(t *testing.T) {
	for range 200 {
		writing := make(chan struct{})
		var began sync.Once
		here := &scripted{closed: make(chan struct{})}
		here.write = func([]byte) (int, error) {
			began.Do(func() { close(writing) })
			<-here.closed
			return 0, net.ErrClosed
		}
		here.read = func([]byte) (int, error) { <-writing; return 0, system(syscall.ECONNRESET) }
		there := &scripted{closed: make(chan struct{})}
		there.read = func(b []byte) (int, error) {
			select {
			case <-there.closed:
				return 0, net.ErrClosed
			default:
				return len(b), nil
			}
		}
		there.write = func(b []byte) (int, error) { return len(b), nil }
		both(t.Context(), here, there, nil, patient)
		if there.first != "reset" {
			t.Fatalf("the peer of a program that broke was %s first, want it reset", there.first)
		}
	}
}

// A write that is told the system gave the connection up, while a read asks
// what became of the writes, was told of a break and did not run out of time.
func TestAWriteThatIsToldOfABreakAsItIsAskedDidNotRunOutOfTime(t *testing.T) {
	peer, there := pair(t)
	writing, asked := make(chan struct{}), make(chan struct{})
	var began, asks sync.Once
	here := &scripted{closed: make(chan struct{})}
	here.until = func(at time.Time) {
		if !at.IsZero() {
			asks.Do(func() { close(asked) })
		}
	}
	tries := 0
	here.write = func([]byte) (int, error) {
		began.Do(func() { close(writing) })
		<-asked
		if tries++; tries == 1 {
			return 0, system(syscall.ETIMEDOUT)
		}
		return 0, system(syscall.EPIPE)
	}
	here.read = func([]byte) (int, error) { <-writing; return 0, io.EOF }
	done := make(chan struct{})
	go func() { defer close(done); both(t.Context(), here, there, nil, patient) }()
	says(t, peer, "a request")
	if _, err := rest(t, peer); err == nil {
		t.Error("the peer read the end of a stream that broke")
	}
	_ = peer.Close()
	soon(t, done)
}

// An error that is not the system's says nothing of how the far side ended: a
// connection of the node's says that in its reads, and they are believed.
func TestAnEndIsBelievedWhereTheWritesErrorIsNotTheSystems(t *testing.T) {
	peer, there := pair(t)
	refused := make(chan struct{})
	var once sync.Once
	here := &scripted{closed: make(chan struct{})}
	here.write = func([]byte) (int, error) {
		once.Do(func() { close(refused) })
		return 0, &net.OpError{Op: "write", Net: "tcp", Err: errors.New("endpoint is closed for send")}
	}
	here.read = func([]byte) (int, error) { <-refused; time.Sleep(20 * time.Millisecond); return 0, io.EOF }
	done := make(chan struct{})
	go func() { defer close(done); both(t.Context(), here, there, nil, patient) }()
	says(t, peer, "a request")
	isEnded(t, "peer", peer, "")
	_ = peer.Close()
	soon(t, done)
}

// A program that says all it has to say before it reads is not kept waiting by
// a peer that broke, though what the peer sent it is unread.
func TestAProgramThatIsStillSayingItIsReadOnceItsPeerIsGone(t *testing.T) {
	c := carries(t, patient)
	much := bytes.Repeat([]byte("0123456789abcdef"), noRoom/16)
	go func() { _, _ = c.peer.Write(much) }()
	wrote := make(chan error, 1)
	go func() { _, err := c.program.Write(much); wrote <- err }()
	select {
	case err := <-wrote:
		t.Fatalf("%d bytes found room with nobody reading: %v", len(much), err)
	case <-time.After(300 * time.Millisecond):
	}
	breaks(t, c.peer)
	select {
	case <-wrote:
	case <-time.After(10 * time.Second):
		t.Fatal("the program still waits to say the rest to a peer that is gone")
	}
	_ = c.program.Close()
	c.over()
}

// What a program took before it refused the rest is counted.
func TestWhatAProgramTookBeforeItRefusedIsCounted(t *testing.T) {
	c := carries(t, patient)
	says(t, c.peer, "a request")
	hears(t, c.program, "a request")
	says(t, c.program, "no")
	finishes(t, c.program)
	arrives(t, c.peer)
	breaks(t, c.program)
	for range 20 {
		if _, err := c.peer.Write([]byte(".")); err != nil {
			break
		}
		time.Sleep(5 * time.Millisecond)
	}
	isEnded(t, "peer", c.peer, "no")
	_ = c.peer.Close()
	c.over()
	if least := int64(len("a request")); c.toProgram < least {
		t.Errorf("counted %d bytes to the program, which had taken %d", c.toProgram, least)
	}
}
