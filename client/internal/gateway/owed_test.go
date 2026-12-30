package gateway

import (
	"context"
	"fmt"
	"io"
	"net"
	"net/netip"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/undelivered"
)

// What an end of a lease sent before its connection broke is delivered to the
// other, which is then reset (pipe.go).

// heedful is an onward connection that says when a read of it has found it
// over. As a node's does, it answers for itself how much of what was written is
// undelivered.
type heedful struct {
	*net.TCPConn
	once sync.Once
	over chan struct{}
	// got is how much has been read of it, and passed how much of that its reader
	// is done with: it has come back for more.
	got, passed atomic.Int64
}

func (h *heedful) Read(b []byte) (int, error) {
	h.passed.Store(h.got.Load())
	n, err := h.TCPConn.Read(b)
	h.got.Add(int64(n))
	if err != nil {
		h.once.Do(func() { close(h.over) })
	}
	return n, err
}

func (h *heedful) Queued() (int64, bool) { return undelivered.Bytes(h.TCPConn) }

// owing is a gateway with one lease open, both ends of it, and the gateway's
// connection to each.
type owing struct {
	*carrying
	caller, service *net.TCPConn
	toCaller        *net.TCPConn
	toService       *heedful
}

func owes(t *testing.T) *owing {
	t.Helper()
	o := &owing{carrying: carries(t, approvedService())}
	o.lease.Silence = time.Minute
	dialled := make(chan *heedful, 1)
	o.lease.dial = func(context.Context, netip.Addr, netip.AddrPort) (net.Conn, error) {
		near, far := pair(t)
		o.mu.Lock()
		o.far = append(o.far, far)
		o.mu.Unlock()
		conn := &heedful{TCPConn: near.(*net.TCPConn), over: make(chan struct{})}
		dialled <- conn
		return conn, nil
	}
	caller, service := o.opened()
	o.caller, o.service = caller.(*net.TCPConn), service.(*net.TCPConn)
	o.toCaller, o.toService = o.held().Conn.(*net.TCPConn), <-dialled
	return o
}

// says has from send more than to's system takes unread, by way of the
// gateway's connection to it, and then break. It answers what was sent, once
// the gateway's system has all of it and a part is still queued there.
func (o *owing) says(from, to, gateways *net.TCPConn) string {
	o.t.Helper()
	_ = to.SetReadBuffer(32 << 10)
	_ = gateways.SetWriteBuffer(1 << 20)
	said := tooLong()
	sends(o.t, from, said)
	// What its own system has not passed on is lost with it.
	if !undelivered.Wait(from, 10*time.Second, time.Time{}, nil) {
		o.t.Fatal("the gateway's system did not take what was sent")
	}
	breaks(o.t, from)
	return said
}

// tooLong is more than a system takes unread that was asked for a read buffer
// of 32 KiB.
func tooLong() string {
	// macOS keeps a window of some hundreds of kilobytes whatever read buffer
	// it is asked for.
	long := 200 << 10
	if runtime.GOOS == "darwin" {
		long = 1 << 20
	}
	return strings.Repeat("what was said. ", long/15)
}

// readsCut reads conn to its end and fails the test unless that is an error and
// what came before it is all of want, or, where part is set, less.
func readsCut(t *testing.T, who string, conn net.Conn, want string, part bool) {
	t.Helper()
	_ = conn.SetReadDeadline(time.Now().Add(20 * time.Second))
	got, err := io.ReadAll(conn)
	if err == nil || timedOut(err) {
		t.Errorf("the %s's reading ended with %v (nil is the end of the stream), want a reset", who, err)
	}
	if !strings.HasPrefix(want, string(got)) || (len(got) < len(want)) != part {
		t.Errorf("the %s read %d bytes of the %d sent, or not the same ones; want only a part: %t", who, len(got), len(want), part)
	}
}

// heardTheBreak waits until the gateway has read all that came from the service
// and that its connection is over.
func (o *owing) heardTheBreak() {
	o.t.Helper()
	select {
	case <-o.toService.over:
	case <-time.After(10 * time.Second):
		o.t.Fatal("the gateway has not read that the service broke")
	}
}

func (o *owing) slotBack() {
	o.t.Helper()
	settled(o.t, "the lease gives its slot back", func() bool { return o.lease.slotsTaken() == 0 })
}

// The other end of a lease one of whose ends broke has all that the broken one
// sent, though it is slow to begin, and then reads a reset. The lease keeps its
// slot until then, and the gateway has nothing to say of it.
func TestWhatABrokenEndHadSentIsDeliveredBeforeTheOtherIsReset(t *testing.T) {
	t.Run("the service breaks", func(t *testing.T) {
		o := owes(t)
		answer := o.says(o.service, o.caller, o.toCaller)
		o.heardTheBreak()
		time.Sleep(50 * time.Millisecond)
		if n, known := undelivered.Bytes(o.toCaller); n == 0 || !known {
			t.Fatalf("%d bytes are queued for the caller, %t: this does not show that they are delivered", n, known)
		}
		if n := o.lease.slotsTaken(); n != 1 {
			t.Errorf("%d slot(s) are taken while the caller is owed its answer, want 1", n)
		}

		readsCut(t, "caller", o.caller, answer, false)
		o.slotBack()
		if said := o.log.String(); strings.Contains(said, "gateway: closed") {
			t.Errorf("the gateway said that it closed a lease whose end broke:\n%s", said)
		}
	})

	t.Run("the caller breaks", func(t *testing.T) {
		o := owes(t)
		request := o.says(o.caller, o.service, o.toService.TCPConn)
		time.Sleep(50 * time.Millisecond)

		readsCut(t, "service", o.service, request, false)
		o.slotBack()
	})
}

// A lease the gateway closes while it is delivering is closed at once: the
// caller has what had reached it and a reset, and the slot comes back.
func TestALeaseTheGatewayClosesDeliversNothingMore(t *testing.T) {
	for name, closes := range map[string]func(*owing){
		"its service left the directory": func(o *owing) { o.say([]config.Service{}) },
		"the gateway stops": func(o *owing) {
			if open := o.lease.Stop(); open != 1 {
				o.t.Errorf("the stop closed %d leases, want the one that was delivering", open)
			}
			began := time.Now()
			o.lease.Released(10 * time.Second)
			if took := time.Since(began); took > 5*time.Second {
				o.t.Errorf("the stop waited %s for a caller whose answer had not ended", took.Round(time.Millisecond))
			}
		},
	} {
		t.Run(name, func(t *testing.T) {
			o := owes(t)
			answer := o.says(o.service, o.caller, o.toCaller)
			o.heardTheBreak()
			closes(o)
			o.slotBack()
			readsCut(t, "caller", o.caller, answer, true)
		})
	}
}

// staged is an end of a lease that does what a test says. It takes all it is
// sent, or refuses it with refuses, or does with it what writes does.
type staged struct {
	net.Conn
	reads   func([]byte) (int, error)
	refuses error
	writes  func([]byte) (int, error)
	queued  func() int64

	once   sync.Once
	closed chan struct{}
	how    atomic.Value
}

func (s *staged) Read(b []byte) (int, error) { return s.reads(b) }
func (s *staged) Write(b []byte) (int, error) {
	if s.refuses != nil {
		return 0, &net.OpError{Op: "write", Net: "tcp", Err: s.refuses}
	}
	if s.writes != nil {
		return s.writes(b)
	}
	return len(b), nil
}
func (s *staged) Queued() (int64, bool)            { return s.queued(), true }
func (s *staged) CloseWrite() error                { return nil }
func (s *staged) SetReadDeadline(time.Time) error  { return nil }
func (s *staged) SetWriteDeadline(time.Time) error { return nil }
func (s *staged) Close() error                     { s.is("closed"); return nil }
func (s *staged) Reset() error                     { s.is("reset"); return nil }
func (s *staged) is(how string) {
	s.once.Do(func() { s.how.Store(how); close(s.closed) })
}

// stage is a staged end that says nothing until it is closed.
func stage() *staged {
	s := &staged{closed: make(chan struct{}), queued: func() int64 { return 0 }}
	s.reads = func([]byte) (int, error) { <-s.closed; return 0, net.ErrClosed }
	return s
}

// copies runs p's copy and answers when it is over.
func copies(t *testing.T, caller, service net.Conn, quiet, owed time.Duration) <-chan struct{} {
	p := &piped{caller: callers(caller), service: service, quiet: quiet, owed: owed,
		giveUp: func(why stall) { t.Errorf("the lease was given up: %d", why) }}
	over := make(chan struct{})
	go func() { defer close(over); p.copy() }()
	return over
}

func isOver(t *testing.T, over <-chan struct{}) {
	t.Helper()
	select {
	case <-over:
	case <-time.After(10 * time.Second):
		t.Fatal("the lease goes on")
	}
}

// What an end is owed is kept while it takes some of it, and for no longer than
// Silence; for one that takes nothing, for no longer than the time there is for
// that; and not at all for one that is gone, or whose other end was withdrawn or
// closed by the gateway and did not break.
func TestWhatAnEndIsOwedIsNotKeptForEver(t *testing.T) {
	const short = 300 * time.Millisecond
	never := func() int64 { return 1000 }
	reset := error(&net.OpError{Op: "read", Net: "tcp", Err: syscall.ECONNRESET})
	for name, c := range map[string]struct {
		breaks      error
		trickles    bool
		quiet, owed time.Duration
		gone        bool
		least       time.Duration
	}{
		"it takes nothing":                      {breaks: reset, quiet: time.Minute, owed: short, least: short},
		"it takes a little at a time":           {breaks: reset, trickles: true, quiet: short, owed: time.Minute, least: short},
		"it takes nothing, and Silence is less": {breaks: reset, quiet: short, owed: time.Minute, least: short},
		"it is gone":                            {breaks: reset, quiet: time.Minute, owed: time.Minute, gone: true},
	} {
		for _, first := range []string{"the service", "the caller"} {
			t.Run(name+", and "+first+" broke", func(t *testing.T) {
				broke, other := stage(), stage()
				broke.reads = func([]byte) (int, error) { return 0, c.breaks }
				other.queued = never
				if c.trickles {
					var left atomic.Int64
					left.Store(1 << 40)
					other.queued = func() int64 { return left.Add(-1) }
				}
				goes := make(chan struct{})
				if c.gone {
					other.reads = func([]byte) (int, error) { <-goes; return 0, reset }
				}
				caller, service := broke, other
				if first == "the service" {
					caller, service = other, broke
				}
				began := time.Now()
				over := copies(t, caller, service, c.quiet, c.owed)
				if c.gone {
					select {
					case <-over:
						t.Fatal("what was owed was not waited for")
					case <-time.After(100 * time.Millisecond):
					}
					close(goes)
				}
				isOver(t, over)
				if took := time.Since(began); took < c.least {
					t.Errorf("it was given %s, want %s", took, c.least)
				}
				if how := other.how.Load(); how != "reset" {
					t.Errorf("it was %v, want it reset", how)
				}
			})
		}
	}

	for name, why := range map[string]error{
		"withdrawn by the node": fmt.Errorf("%w (a flow)", tsnode.ErrWithdrawn),
		"closed by the gateway": &net.OpError{Op: "read", Net: "tcp", Err: net.ErrClosed},
	} {
		t.Run("the service was "+name, func(t *testing.T) {
			caller, service := stage(), stage()
			caller.queued = never
			service.reads = func([]byte) (int, error) { return 0, why }
			isOver(t, copies(t, caller, service, time.Minute, time.Minute))
			if how := caller.how.Load(); how != "reset" {
				t.Errorf("the caller was %v, want it reset", how)
			}
		})
	}
}

// A service can have to say all it has before it reads. What it says once its
// caller has broken is read, so that it comes to what it is owed.
func TestAServiceIsReadWhileItIsOwedARequest(t *testing.T) {
	reset := &net.OpError{Op: "read", Net: "tcp", Err: syscall.ECONNRESET}
	caller, service := stage(), stage()
	caller.refuses = syscall.ECONNRESET
	answered := make(chan struct{})
	var once sync.Once
	caller.reads = func([]byte) (int, error) { <-answered; return 0, reset }

	var said atomic.Int64
	service.reads = func(b []byte) (int, error) {
		select {
		case <-service.closed:
			return 0, net.ErrClosed
		case <-time.After(time.Millisecond):
		}
		if said.Add(1) == 1 {
			once.Do(func() { close(answered) })
		}
		return len(b), nil
	}
	service.queued = func() int64 { return max(0, 20-said.Load()) }

	isOver(t, copies(t, caller, service, time.Minute, time.Minute))
	if n := said.Load(); n < 20 {
		t.Errorf("the service was reset after it had said %d things, want it heard to where it reads", n)
	}
	if how := service.how.Load(); how != "reset" {
		t.Errorf("the service was %v, want it reset", how)
	}
}

// A caller that breaks while the copy that would read of it is waiting to write
// does not leave the lease to a service that takes nothing: that has as long as
// for the rest of what it is owed.
func TestACallerThatBreaksDoesNotLeaveItsLeaseToAServiceThatTakesNothing(t *testing.T) {
	// There is always more to read of the caller, and a write to it is told that
	// it broke. (Not every system's write is told so, and one that is told only
	// that nothing takes it leaves it open whether the request had ended.)
	caller := stage()
	caller.refuses = syscall.ECONNRESET
	caller.reads = func(b []byte) (int, error) {
		select {
		case <-caller.closed:
			return 0, net.ErrClosed
		default:
			return len(b), nil
		}
	}
	near, service := pair(t)
	const owed = 300 * time.Millisecond
	began := time.Now()
	over := copies(t, caller, &heedful{TCPConn: near.(*net.TCPConn), over: make(chan struct{})}, time.Minute, owed)
	// The service says something all the time and reads nothing. Its writer is
	// the only one that is told how its connection ended.
	_, told := floodsUntil(service)

	isOver(t, over)
	if took := time.Since(began); took < owed {
		t.Errorf("the service was given %s, want %s", took, owed)
	}
	select {
	case <-told:
	case <-time.After(10 * time.Second):
		t.Fatal("the service was not told that its caller is gone")
	}
}

// says makes the first read of s answer something, once when is closed, and the
// reads after it what then does.
func (s *staged) says(when <-chan struct{}, then func([]byte) (int, error)) {
	var said atomic.Bool
	s.reads = func(b []byte) (int, error) {
		if said.CompareAndSwap(false, true) {
			<-when
			return len(b), nil
		}
		return then(b)
	}
}

// ready is closed.
func ready() <-chan struct{} {
	c := make(chan struct{})
	close(c)
	return c
}

func brokenRead([]byte) (int, error) {
	return 0, &net.OpError{Op: "read", Net: "tcp", Err: syscall.ECONNRESET}
}

// An end that is owed something and goes is not waited for, whichever read finds
// it gone: also the one that throws away what it says, because the other end
// takes no more of it.
func TestAnEndThatGoesWhileWhatItSaysIsThrownAwayIsNotWaitedFor(t *testing.T) {
	for _, first := range []string{"the service", "the caller"} {
		t.Run(first+" broke", func(t *testing.T) {
			broke, other := stage(), stage()
			refused, goes := make(chan struct{}), make(chan struct{})
			var once sync.Once
			broke.writes = func([]byte) (int, error) {
				once.Do(func() { close(refused) })
				return 0, &net.OpError{Op: "write", Net: "tcp", Err: syscall.ECONNRESET}
			}
			broke.reads = func(b []byte) (int, error) { <-refused; return brokenRead(b) }
			other.queued = func() int64 { return 1000 }
			other.says(ready(), func(b []byte) (int, error) { <-goes; return brokenRead(b) })

			caller, service := broke, other
			if first == "the service" {
				caller, service = other, broke
			}
			over := copies(t, caller, service, time.Minute, time.Minute)
			select {
			case <-over:
				t.Fatal("what was owed was not waited for")
			case <-time.After(100 * time.Millisecond):
			}
			close(goes)
			isOver(t, over)
		})
	}
}

// Silence is counted once for all that an end is owed: for what was still to be
// written when its other end was found broken, and for what is queued after it.
func TestAnEndHasSilenceOnceForAllItIsOwed(t *testing.T) {
	const quiet = 2 * time.Second
	caller, service := stage(), stage()
	caller.refuses = syscall.ECONNRESET
	caller.says(ready(), brokenRead)
	writing := make(chan struct{})
	service.says(writing, func([]byte) (int, error) { <-service.closed; return 0, net.ErrClosed })
	service.writes = func(b []byte) (int, error) {
		close(writing)
		time.Sleep(quiet * 3 / 4)
		return len(b), nil
	}
	// It takes a little all the time, and never has it all.
	var left atomic.Int64
	left.Store(1 << 40)
	service.queued = func() int64 { return left.Add(-1) }

	began := time.Now()
	isOver(t, copies(t, caller, service, quiet, time.Minute))
	if took := time.Since(began); took < quiet || took > quiet*3/2 {
		t.Errorf("the service was given %s, want %s", took, quiet)
	}
	if how := service.how.Load(); how != "reset" {
		t.Errorf("the service was %v, want it reset", how)
	}
}

// A service that has all that was written to it is not one that has all it is
// owed: what the gateway holds of a broken caller's request is written first.
func TestAServiceThatKeepsUpHasAllOfABrokenCallersRequest(t *testing.T) {
	const parts = 10
	caller, service := stage(), stage()
	caller.refuses = syscall.ECONNRESET
	writing := make(chan struct{})
	var read, wrote atomic.Int64
	caller.reads = func(b []byte) (int, error) {
		if read.Add(1) > parts {
			return brokenRead(b)
		}
		return len(b), nil
	}
	service.says(writing, func([]byte) (int, error) { <-service.closed; return 0, net.ErrClosed })
	service.writes = func(b []byte) (int, error) {
		if wrote.Load() == 0 {
			close(writing)
		}
		select {
		case <-service.closed:
			return 0, net.ErrClosed
		case <-time.After(5 * deliverLook):
		}
		wrote.Add(1)
		return len(b), nil
	}

	isOver(t, copies(t, caller, service, time.Minute, time.Minute))
	if n := wrote.Load(); n != parts {
		t.Errorf("the service has %d parts of the request, want the %d the gateway had", n, parts)
	}
	if how := service.how.Load(); how != "reset" {
		t.Errorf("the service was %v, want it reset", how)
	}
}

// A caller that is found gone without being found broken may have ended its
// request. Its service has the limits of one whose caller did: it may take
// nothing for longer than one that is owed a broken caller's.
func TestACallerThatIsGoneIsNotTakenToHaveBroken(t *testing.T) {
	const owed = 100 * time.Millisecond
	caller, service := stage(), stage()
	caller.refuses = syscall.EPIPE
	caller.says(ready(), func([]byte) (int, error) { return 0, io.EOF })
	writing := make(chan struct{})
	service.says(writing, func([]byte) (int, error) { return 0, io.EOF })
	service.queued = func() int64 { return 1000 }
	service.writes = func(b []byte) (int, error) {
		close(writing)
		select {
		case <-service.closed:
			return 0, net.ErrClosed
		case <-time.After(5 * owed):
			return len(b), nil
		}
	}

	isOver(t, copies(t, caller, service, time.Minute, owed))
	if how := service.how.Load(); how != nil {
		t.Errorf("the service was %v, want it left to take the request", how)
	}
}

// A lease whose caller is gone does not wait for its service to say something
// more: once the request is written and its end told, the copy is over.
func TestAServiceWithNothingToSayDoesNotKeepALeaseWhoseCallerIsGone(t *testing.T) {
	caller := stage()
	refused := make(chan struct{})
	var once sync.Once
	caller.writes = func([]byte) (int, error) {
		once.Do(func() { close(refused) })
		return 0, &net.OpError{Op: "write", Net: "tcp", Err: syscall.EPIPE}
	}
	caller.reads = func([]byte) (int, error) {
		<-refused
		// Time for the service to be read again.
		time.Sleep(100 * time.Millisecond)
		return 0, io.EOF
	}
	near, service := pair(t)
	sends(t, service, "a part of an answer")

	isOver(t, copies(t, caller, near, time.Minute, time.Minute))
	_ = service.SetReadDeadline(time.Now().Add(10 * time.Second))
	if got, err := io.ReadAll(service); len(got) > 0 || err != nil {
		t.Errorf("the service read %q and %v, want the end of the request", got, err)
	}
}

// answersOneThatEnded has the caller end its side and the service answer it at
// such length that a part of the answer stays queued for the caller at the
// gateway. It returns once nobody reads the caller any more and nobody writes to
// it, so that only the caller's connection can say what becomes of the caller.
func (o *owing) answersOneThatEnded() string {
	o.t.Helper()
	_ = o.caller.SetReadBuffer(32 << 10)
	_ = o.toCaller.SetWriteBuffer(1 << 20)
	if err := o.caller.CloseWrite(); err != nil {
		o.t.Fatal(err)
	}
	_ = o.service.SetReadDeadline(time.Now().Add(10 * time.Second))
	if got, err := io.ReadAll(o.service); len(got) > 0 || err != nil {
		o.t.Fatalf("the service read %q and %v, want the end of the request", got, err)
	}
	answer := tooLong()
	before := o.toService.got.Load()
	sends(o.t, o.service, answer)
	settled(o.t, "the gateway has written all of the answer", func() bool {
		return o.toService.passed.Load() == before+int64(len(answer))
	})
	return answer
}

// A caller that ended its side and is then gone is owed nothing, though nobody
// reads it any more and so nobody is told: when its service breaks the lease is
// over, and its slot comes back.
func TestACallerThatEndedItsSideAndIsGoneIsOwedNothing(t *testing.T) {
	for name, goes := range map[string]func(*testing.T, *net.TCPConn){
		"it breaks":                    func(t *testing.T, caller *net.TCPConn) { breaks(t, caller) },
		"it hangs up with some unread": func(_ *testing.T, caller *net.TCPConn) { _ = caller.Close() },
	} {
		t.Run(name, func(t *testing.T) {
			o := owes(t)
			o.answersOneThatEnded()
			goes(t, o.caller)
			if n := o.lease.slotsTaken(); n != 1 {
				t.Fatalf("%d slot(s) are taken while the service has not ended its answer, want 1", n)
			}
			breaks(t, o.service)
			// Well within the thirty seconds of one that takes nothing.
			o.slotBack()
		})
	}
}

// One that ended its side and is there is owed its answer as any other is.
func TestACallerThatEndedItsSideAndIsThereHasItsAnswer(t *testing.T) {
	o := owes(t)
	answer := o.answersOneThatEnded()
	breaks(t, o.service)
	o.heardTheBreak()
	time.Sleep(50 * time.Millisecond)
	if n := o.lease.slotsTaken(); n != 1 {
		t.Errorf("%d slot(s) are taken while the caller is owed its answer, want 1", n)
	}
	readsCut(t, "caller", o.caller, answer, false)
	o.slotBack()
}

// The same with nothing arranged: the caller ends its side, reads some of its
// answer and hangs up, while the service answers and breaks. Whichever is first,
// the lease is over.
func TestALeaseBothOfWhoseEndsGoIsOver(t *testing.T) {
	for range 20 {
		o := owes(t)
		_ = o.caller.SetReadBuffer(32 << 10)
		_ = o.toCaller.SetWriteBuffer(1 << 20)
		var gone sync.WaitGroup
		gone.Go(func() {
			_ = o.caller.CloseWrite()
			_ = o.caller.SetReadDeadline(time.Now().Add(10 * time.Second))
			_, _ = io.ReadFull(o.caller, make([]byte, 1<<10))
			_ = o.caller.Close()
		})
		gone.Go(func() {
			_ = o.service.SetDeadline(time.Now().Add(10 * time.Second))
			_, _ = io.Copy(io.Discard, o.service)
			_, _ = io.WriteString(o.service, tooLong())
			_ = o.service.SetLinger(0)
			_ = o.service.Close()
		})
		gone.Wait()
		o.slotBack()
	}
}

// A caller that ended its side, is there and takes nothing has the whole of the
// time there is for that, and one that takes a little at a time the whole of
// Silence, by what its system says of its connection.
func TestACallerThatIsThereHasTheTimeThereIs(t *testing.T) {
	const short = 500 * time.Millisecond
	for name, c := range map[string]struct {
		quiet, owed time.Duration
		reads       bool
	}{
		"it takes nothing":            {quiet: time.Minute, owed: short},
		"it takes a little at a time": {quiet: short, owed: time.Minute, reads: true},
	} {
		t.Run(name, func(t *testing.T) {
			near, far := pair(t)
			_ = far.(*net.TCPConn).SetReadBuffer(32 << 10)
			_ = near.(*net.TCPConn).SetWriteBuffer(1 << 20)
			if err := far.(*net.TCPConn).CloseWrite(); err != nil {
				t.Fatal(err)
			}
			answer := tooLong()
			left, broke := []byte(answer), make(chan time.Time, 1)
			service := stage()
			service.reads = func(b []byte) (int, error) {
				if len(left) == 0 {
					broke <- time.Now()
					return brokenRead(b)
				}
				n := copy(b, left)
				left = left[n:]
				return n, nil
			}
			over := copies(t, near, service, c.quiet, c.owed)
			began := <-broke

			got := int64(0)
			for going := c.reads; going; {
				n, err := io.CopyN(io.Discard, far, 256)
				got += n
				select {
				case <-over:
					going = false
				case <-time.After(10 * time.Millisecond):
					going = err == nil
				}
			}
			isOver(t, over)
			if took := time.Since(began); took < short {
				t.Errorf("it was given %s, want %s", took, short)
			}
			_ = far.SetReadDeadline(time.Now().Add(10 * time.Second))
			rest, _ := io.Copy(io.Discard, far)
			if got += rest; got >= int64(len(answer)) {
				t.Errorf("the caller read all %d bytes: this does not show one that was still owed some", got)
			}
		})
	}
}
