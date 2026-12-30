package carry

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"runtime"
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
// filled too, so that the way conn writes stays full. It answers the error of
// the write that failed.
func pours(conn net.Conn) <-chan error {
	var took atomic.Int64
	failed := make(chan error, 1)
	go func() {
		for block := make([]byte, 64<<10); ; {
			n, err := conn.Write(block)
			took.Add(int64(n))
			if err != nil {
				failed <- err
				return
			}
		}
	}()
	for had := int64(-1); had != took.Load(); time.Sleep(200 * time.Millisecond) {
		had = took.Load()
	}
	return failed
}

// isBroken reads the rest of conn, which failed is the writing of (pours), and
// wants it reset. A system tells one call of a reset, whichever meets it first,
// and a read after that says the end of the stream. A write on a connection
// whose stream had ended says something else.
func isBroken(t *testing.T, who string, conn net.Conn, failed <-chan error) {
	t.Helper()
	got, err := rest(t, conn)
	if err != nil {
		return
	}
	select {
	case err = <-failed:
	case <-time.After(10 * time.Second):
	}
	if !errors.Is(err, syscall.ECONNRESET) {
		t.Errorf("the %s read %d bytes and the end of a stream that nobody ended, and its write said %v", who, len(got), err)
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
					both(ctx, first(), near, nil, most, func() {})
				} else {
					both(ctx, near, first(), nil, most, func() {})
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

// ending is a side that says when it is told that its stream has ended.
type ending struct {
	*scripted
	once sync.Once
	told chan struct{}
}

func (e *ending) CloseWrite() error { e.once.Do(func() { close(e.told) }); return nil }

// A side that has ended its stream is not read any more. When the other breaks
// it is given what that had said if it is there, however slow it is to begin, and
// is not waited for if it is gone.
func TestASideThatEndedItsStreamIsOwedOnlyWhileItIsThere(t *testing.T) {
	what := said[:200<<10]
	if runtime.GOOS == "darwin" {
		// It keeps a window of some hundreds of kilobytes whatever read buffer
		// it is asked for.
		what = said[:1<<20]
	}
	for _, who := range []string{"the program", "the peer"} {
		for _, gone := range []bool{false, true} {
			t.Run(fmt.Sprintf("%s ended, and is gone: %t", who, gone), func(t *testing.T) {
				far, near := pair(t)
				_ = far.SetReadBuffer(32 << 10)
				_ = near.SetWriteBuffer(1 << 20)
				// The other says it all, and breaks when it is let.
				other := &ending{scripted: saysAndBreaks(what), told: make(chan struct{})}
				says, all, breaks := other.read, make(chan struct{}), make(chan struct{})
				var once sync.Once
				left := len(what)
				other.read = func(b []byte) (int, error) {
					if left == 0 {
						once.Do(func() { close(all) })
						<-breaks
					}
					n, err := says(b)
					left -= n
					return n, err
				}
				done := make(chan struct{})
				go func() {
					defer close(done)
					if who == "the program" {
						both(t.Context(), near, other, nil, patient, func() {})
					} else {
						both(t.Context(), other, near, nil, patient, func() {})
					}
				}()

				finishes(t, far)
				soon(t, other.told)
				soon(t, all)
				if gone {
					_ = far.SetLinger(0)
					_ = far.Close()
				}
				close(breaks)
				if !gone {
					time.Sleep(100 * time.Millisecond)
					if got, err := rest(t, far); err == nil || got != string(what) {
						t.Errorf("read %d bytes and then %v (nil is the end of the stream), want all %d and an error", len(got), err, len(what))
					}
				}
				soon(t, done)
			})
		}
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
			go func() { defer close(done); both(ctx, saysAndBreaks([]byte("part")), there, nil, c.most, func() {}) }()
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
			first, other := c.program, c.peer
			if !programBreaks {
				first, other = other, first
			}
			failed := pours(other)
			pours(first)
			breaks(t, first)
			c.over()
			isBroken(t, "side that was not reading", other, failed)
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
		both(t.Context(), here, there, nil, patient, func() {})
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
	go func() { defer close(done); both(t.Context(), here, there, nil, patient, func() {}) }()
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
	go func() { defer close(done); both(t.Context(), here, there, nil, patient, func() {}) }()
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

// refusesAndOwes is a side that says nothing until it is closed, refuses what is written
// to it, and whose system never delivers what it holds.
func refusesAndOwes() owing {
	s := idle()
	s.write = func([]byte) (int, error) { return 0, system(syscall.EPIPE) }
	return owing{s, func() int64 { return 1000 }}
}

// A side that broke is closed at once, and not when the other has what it said.
func TestASideThatBrokeIsNotKeptForWhatItSaid(t *testing.T) {
	here := saysAndBreaks([]byte("part"))
	there := owing{idle(), func() int64 { return 1000 }}
	ctx, stop := context.WithCancel(t.Context())
	defer stop()
	done := make(chan struct{})
	go func() { defer close(done); both(ctx, here, there, nil, patient, func() {}) }()
	select {
	case <-here.closed:
	case <-time.After(10 * time.Second):
		t.Error("the side that broke is still open")
	}
	select {
	case <-done:
		t.Error("what is owed was not waited for")
	default:
	}
	stop()
	soon(t, done)
}

// A program that has stopped reading is reset when its peer breaks. Nothing is
// on its way to it, and it is not waited for.
func TestAProgramThatRefusedIsResetWhenItsPeerBreaks(t *testing.T) {
	here := refusesAndOwes()
	done := make(chan struct{})
	go func() {
		defer close(done)
		both(t.Context(), here, saysAndBreaks([]byte("a request")), nil, patient, func() {})
	}()
	soon(t, done)
	if here.first != "reset" {
		t.Errorf("the program was %s, want it reset", here.first)
	}
}

// refusing is a connection that takes nothing and can still be read.
type refusing struct{ *net.TCPConn }

func (refusing) Write([]byte) (int, error) { return 0, system(syscall.EPIPE) }

// A program that has stopped reading, and says nothing either, is given up.
func TestAProgramThatRefusesAndSaysNothingIsGivenUp(t *testing.T) {
	_, here := pair(t)
	peer, there := pair(t)
	done := make(chan struct{})
	go func() {
		defer close(done)
		both(t.Context(), refusing{here}, there, nil, limits{linger: long, silence: 300 * time.Millisecond}, func() {})
	}()
	says(t, peer, "a request")
	soon(t, done)
	isCut(t, "peer", peer)
}

// A program that stopped reading alone may take its time over what it says, for
// as long as its peer takes it: the whole there is is for one that is gone.
func TestAProgramThatStoppedReadingAloneIsHeardToItsEnd(t *testing.T) {
	dir, err := os.MkdirTemp("", "carry") // t.TempDir is too long a path for a socket
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(dir)
	ln, err := net.Listen("unix", filepath.Join(dir, "s"))
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	here, err := net.Dial("unix", ln.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	program, err := ln.Accept()
	if err != nil {
		t.Fatal(err)
	}
	defer program.Close()
	if err := program.(*net.UnixConn).CloseRead(); err != nil {
		t.Fatal(err)
	}

	// The peer asks, ends its side, and takes a byte at a time of the answer.
	there := idle()
	asked, refused := false, make(chan struct{})
	there.read = func(b []byte) (int, error) {
		if !asked {
			asked = true
			return copy(b, "a request"), nil
		}
		close(refused)
		return 0, io.EOF
	}
	var took []byte
	there.write = func(b []byte) (int, error) {
		time.Sleep(10 * time.Millisecond)
		took = append(took, b[0])
		if len(b) > 1 {
			return 1, os.ErrDeadlineExceeded
		}
		return 1, nil
	}
	done := make(chan struct{})
	go func() {
		defer close(done)
		both(t.Context(), here, there, nil, limits{linger: long, silence: 200 * time.Millisecond}, func() {})
	}()
	<-refused
	answer := bytes.Repeat([]byte("0123456789"), 6)
	if _, err := program.Write(answer); err != nil {
		t.Fatal(err)
	}
	_ = program.Close()
	soon(t, done)
	if !bytes.Equal(took, answer) || there.first != "closed" {
		t.Errorf("the peer took %d of %d bytes and was %s, want all of them and its end", len(took), len(answer), there.first)
	}
}

// What a program is owed is not waited for once the program is gone, though its
// peer was gone before it.
func TestAProgramThatBreaksIsOwedNothing(t *testing.T) {
	hung, broken := make(chan struct{}), make(chan struct{})
	here := owing{idle(), func() int64 { return 1000 }}
	said := false
	here.read = func(b []byte) (int, error) {
		if !said {
			said = true
			return copy(b, "to nobody"), nil
		}
		close(hung) // the peer has refused that
		<-broken
		return 0, system(syscall.ECONNRESET)
	}
	there := idle()
	there.write = func([]byte) (int, error) { return 0, system(syscall.EPIPE) }
	asked := false
	there.read = func(b []byte) (int, error) {
		if !asked {
			asked = true
			return copy(b, "a request"), nil
		}
		<-hung
		return 0, system(syscall.ECONNRESET)
	}
	done := make(chan struct{})
	go func() { defer close(done); both(t.Context(), here, there, nil, patient, func() {}) }()
	<-there.closed
	select {
	case <-done:
		t.Fatal("what the program is owed was not waited for")
	case <-time.After(100 * time.Millisecond):
	}
	close(broken)
	soon(t, done)
}

// A program that has finished, and takes nothing of what its peer goes on
// sending, is given up after the linger.
func TestAProgramThatHasFinishedAndTakesNothingIsGivenUp(t *testing.T) {
	c := carries(t, limits{linger: 300 * time.Millisecond, silence: long})
	pours(c.peer)
	finishes(t, c.program)
	c.over()
}

// A peer that is still taking its answer when the linger has passed has all of
// it before its connection is closed.
func TestWhatAPeerIsOwedAtTheLingerIsDelivered(t *testing.T) {
	here := idle()
	here.read = func([]byte) (int, error) { return 0, io.EOF }
	left := int64(10)
	there := owing{idle(), func() int64 { left = max(left-1, 0); return left }}
	done := make(chan struct{})
	go func() {
		defer close(done)
		both(t.Context(), here, there, nil, limits{linger: 50 * time.Millisecond, silence: long}, func() {})
	}()
	soon(t, done)
	if left != 0 {
		t.Errorf("the peer was closed with %d still owed to it", left)
	}
}

// A limit on what a side takes is only ever made shorter.
func TestALimitIsNotLoosened(t *testing.T) {
	e := endOf(idle())
	e.takesWithin(time.Second, time.Minute)
	first := *e.takes.Load()
	e.takesWithin(time.Hour, 0)
	if now := *e.takes.Load(); now != first {
		t.Errorf("the limit was %+v and is %+v", first, now)
	}
	e.takesWithin(time.Millisecond, time.Second)
	if now := *e.takes.Load(); now.quiet != time.Millisecond || !now.until.Before(first.until) {
		t.Errorf("a shorter limit left it at %+v", now)
	}
}
