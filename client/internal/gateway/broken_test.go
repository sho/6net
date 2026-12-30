package gateway

import (
	"bytes"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/config"
)

// An end of a lease is told that nothing more is coming only where the other
// end said so (pipe.go, caller.go).

// breaks closes conn with a reset, as a program that is killed or a host that
// refuses what it is sent does.
func breaks(t *testing.T, conn net.Conn) {
	t.Helper()
	if err := conn.(*net.TCPConn).SetLinger(0); err != nil {
		t.Fatal(err)
	}
	_ = conn.Close()
}

// slotBack waits for the door to hold no lease.
func (d *door) slotBack() {
	d.t.Helper()
	settled(d.t, "the slot of a lease that is over comes back", func() bool { return d.taken() == 0 })
}

// readsPart reads want from conn and then a reset.
func readsPart(t *testing.T, who string, conn net.Conn, want string) {
	t.Helper()
	_ = conn.SetReadDeadline(time.Now().Add(10 * time.Second))
	got, err := io.ReadAll(conn)
	if string(got) != want {
		t.Errorf("the %s read %q, want %q", who, got, want)
	}
	if err == nil || timedOut(err) {
		t.Errorf("the %s's reading ended with %v (nil is the end of the stream), want a reset", who, err)
	}
}

// Each end of a lease reads a reset after what it was sent, and not the end
// of the stream, where the other end's connection broke, and the lease is
// over then.
func TestAnEndWhoseOtherEndBrokeIsReset(t *testing.T) {
	t.Run("the service breaks partway through its answer", func(t *testing.T) {
		d := newDoor(t)
		caller, service := d.open(acmeDatabase)
		sends(t, service, "part of an answer")
		arrives(t, caller, "part")
		breaks(t, service)

		readsPart(t, "caller", caller, " of an answer")
		d.slotBack()
	})

	t.Run("the service breaks when its caller has ended its side", func(t *testing.T) {
		d := newDoor(t)
		caller, service := d.open(acmeDatabase)
		_ = caller.(*net.TCPConn).CloseWrite()
		if got, err := io.ReadAll(service); len(got) != 0 || err != nil {
			t.Fatalf("the service read %q and %v, want the end of what its caller sent", got, err)
		}
		breaks(t, service)

		readsPart(t, "caller", caller, "")
		d.slotBack()
	})

	t.Run("the caller breaks partway through its request", func(t *testing.T) {
		d := newDoor(t)
		caller, service := d.open(acmeDatabase)
		sends(t, caller, "part of a request")
		arrives(t, service, "part")
		breaks(t, caller)

		readsPart(t, "service", service, " of a request")
		d.slotBack()
	})

	t.Run("the caller breaks while the service is answering", func(t *testing.T) {
		d := newDoor(t)
		caller, service := d.open(acmeDatabase)
		// Until the gateway is waiting to write to the caller, and then no
		// more: the system tells one call of a reset, and here it is to be the
		// service's read and not a write of its own.
		sendsUntilFull(t, service)
		arrives(t, caller, "\x00")
		breaks(t, caller)

		readsPart(t, "service", service, "")
		d.slotBack()
	})
}

// sends writes what is given to conn.
func sends(t *testing.T, conn net.Conn, what string) {
	t.Helper()
	if _, err := conn.Write([]byte(what)); err != nil {
		t.Fatal(err)
	}
}

// arrives reads what is given from conn.
func arrives(t *testing.T, conn net.Conn, what string) {
	t.Helper()
	got := make([]byte, len(what))
	_ = conn.SetReadDeadline(time.Now().Add(10 * time.Second))
	if _, err := io.ReadFull(conn, got); err != nil || string(got) != what {
		t.Fatalf("read %q and %v, want %q", got, err, what)
	}
}

// A caller that ended its side and then broke had sent the whole of its
// request: its service reads the end of the stream, whatever was being
// answered.
func TestAServiceReadsTheEndOfARequestThatEnded(t *testing.T) {
	d := newDoor(t)
	caller, service := d.open(acmeDatabase)
	sends(t, caller, "a whole request")
	_ = caller.(*net.TCPConn).CloseWrite()
	arrives(t, service, "a whole request")
	if n, err := service.Read(make([]byte, 1)); n != 0 || err != io.EOF {
		t.Fatalf("the service read %d bytes and %v, want the end of the stream", n, err)
	}
	breaks(t, caller)
	floods(service)
	d.slotBack()
}

// An answer that ended is read whole and to its end by a caller that is still
// sending when its service has answered and hung up.
func TestAnAnswerThatEndedIsNotCutByWhatItsCallerIsStillSending(t *testing.T) {
	d := newDoor(t)
	caller, service := d.open(acmeDatabase)

	// The service answers without reading, and hangs up.
	answer := bytes.Repeat([]byte("answer "), 8<<10)
	if _, err := service.Write(answer); err != nil {
		t.Fatal(err)
	}
	_ = service.(*net.TCPConn).CloseWrite()
	go func() {
		// Hung up only once there is something it has not read, so that what
		// its caller sends is refused.
		time.Sleep(50 * time.Millisecond)
		_ = service.Close()
	}()

	// The caller sends well past that, ends its side, and only then reads.
	chunk := make([]byte, 16<<10)
	for until := time.Now().Add(500 * time.Millisecond); time.Now().Before(until); time.Sleep(5 * time.Millisecond) {
		if _, err := caller.Write(chunk); err != nil {
			t.Fatalf("the caller was cut off while it was sending: %v", err)
		}
	}
	_ = caller.(*net.TCPConn).CloseWrite()

	_ = caller.SetReadDeadline(time.Now().Add(10 * time.Second))
	got, err := io.ReadAll(caller)
	if err != nil || !bytes.Equal(got, answer) {
		t.Errorf("the caller read %d bytes of an answer of %d and then %v, want all of it and the end of the stream", len(got), len(answer), err)
	}
	d.slotBack()
	if said := d.log.String(); strings.Contains(said, "gateway: closed") {
		t.Errorf("the gateway closed a lease whose ends had ended it:\n%s", said)
	}
}

// Such a caller does not hold its lease for ever: it has the limit from the
// end of its answer, and the gateway says that it closed the lease and why.
func TestACallerThatNeverEndsItsSideAfterItsServiceIsGoneHasTheLimit(t *testing.T) {
	d := silent(t)
	caller, service := d.open(acmeDatabase)
	sends(t, service, "a whole answer")
	_ = service.Close()

	arrives(t, caller, "a whole answer")
	if n, err := caller.Read(make([]byte, 1)); n != 0 || err != io.EOF {
		t.Fatalf("the caller read %d bytes and %v, want the end of the stream", n, err)
	}
	began := time.Now()
	go func() {
		for {
			if _, err := caller.Write([]byte("more")); err != nil {
				return
			}
			time.Sleep(testSilence / 30)
		}
	}()

	d.slotBack()
	if took := time.Since(began); took < testSilence*9/10 || took > testSilence+5*time.Second {
		t.Errorf("the lease was closed %s after the answer ended, want the limit of %s", took.Round(time.Millisecond), testSilence)
	}
	if said := d.log.String(); strings.Count(said, "gateway: closed") != 1 ||
		!strings.Contains(said, "the service had ended its answer and took no more, and its caller did not end its side for "+testSilence.String()) {
		t.Errorf("the gateway did not say once that it closed the lease, and why:\n%s", said)
	}
}

// The limit is from the end of the answer and not from when the service took
// no more: an answer that is still being read then is not cut.
func TestAnAnswerIsNotCutBecauseItsServiceTookNoMoreLongAgo(t *testing.T) {
	const limit = 200 * time.Millisecond
	near, caller := pair(t)
	answer := bytes.Repeat([]byte("."), 20)
	service := &gone{answer: answer, every: limit / 5}

	over := make(chan struct{})
	go func() {
		defer close(over)
		end := callers(near)
		pipe(end, service, limit, func(why stall) {
			t.Logf("given up: %d", why)
			_ = end.Reset()
		})
		_ = end.Close()
	}()
	sends(t, caller, "refused")

	_ = caller.SetReadDeadline(time.Now().Add(10 * time.Second))
	got, err := io.ReadAll(caller)
	if err != nil || !bytes.Equal(got, answer) {
		t.Errorf("the caller read %d bytes of an answer of %d and then %v, want all of it and the end of the stream", len(got), len(answer), err)
	}
	<-over
}

// gone is a service that takes nothing it is sent, and whose answer comes a
// byte at a time and then ends.
type gone struct {
	net.Conn
	answer []byte
	every  time.Duration
}

func (g *gone) Read(b []byte) (int, error) {
	time.Sleep(g.every)
	if len(g.answer) == 0 {
		return 0, io.EOF
	}
	n := copy(b[:1], g.answer)
	g.answer = g.answer[n:]
	return n, nil
}

func (g *gone) Write([]byte) (int, error)        { return 0, syscall.ECONNRESET }
func (g *gone) SetReadDeadline(time.Time) error  { return nil }
func (g *gone) SetWriteDeadline(time.Time) error { return nil }
func (g *gone) CloseWrite() error                { return nil }
func (g *gone) Close() error                     { return nil }

// blocked is a connection whose reading has ended and whose write waits until
// its deadline is brought forward, and then ends with the error given. A write
// after that one is taken.
type blocked struct {
	net.Conn
	begun chan struct{}
	due   chan struct{}
	once  sync.Once
	made  atomic.Int32
	fails error
}

func (b *blocked) Read([]byte) (int, error) { return 0, io.EOF }

func (b *blocked) Write(p []byte) (int, error) {
	if b.made.Add(1) > 1 {
		return len(p), nil
	}
	close(b.begun)
	<-b.due
	return 0, b.fails
}

func (b *blocked) SetWriteDeadline(at time.Time) error {
	if at.Before(time.Now()) {
		b.once.Do(func() { close(b.due) })
	}
	return nil
}

// The system gives a broken connection's error to one call only. Where a
// write had it, the read that says the stream ended is not taken at its word:
// not after the write has come back, and not while it is on its way.
func TestAnEndReadAfterAWriteWasToldOfABreakIsNotAnEnd(t *testing.T) {
	for name, c := range map[string]struct {
		fails error
		broke bool
	}{
		"the write was told of a reset":                        {fails: syscall.ECONNRESET, broke: true},
		"the write was told that the caller stopped answering": {fails: syscall.ETIMEDOUT, broke: true},
		"the write was told that nothing takes it":             {fails: syscall.EPIPE},
		"the write waited":                                     {fails: os.ErrDeadlineExceeded},
	} {
		for _, when := range []string{"before the read", "during it"} {
			if c.fails == os.ErrDeadlineExceeded && when == "before the read" {
				continue
			}
			t.Run(name+", "+when, func(t *testing.T) {
				conn := &blocked{begun: make(chan struct{}), due: make(chan struct{}), fails: &net.OpError{Op: "write", Err: c.fails}}
				end := callers(conn)
				wrote := make(chan struct{})
				go func() {
					defer close(wrote)
					_, _ = end.Write([]byte("answer"))
				}()
				<-conn.begun
				if when == "before the read" {
					conn.once.Do(func() { close(conn.due) })
					<-wrote
				}

				_, err := end.Read(make([]byte, 1))
				if broke := errors.Is(err, errCallerBroke); broke != c.broke || !broke && err != io.EOF {
					t.Errorf("the read said %v; the connection broke: %v", err, c.broke)
				}
				<-wrote
			})
		}
	}
}

// A caller that ends its side while its answer is waiting for it to read is
// not kept from the rest of it: the service is told at once that the request
// ended, and the write that was waiting goes on where it was.
func TestACallerThatEndsItsSideWithItsAnswerWaitingReadsAllOfIt(t *testing.T) {
	for name, quiet := range map[string]time.Duration{"with no limit": 0, "with a limit": time.Minute} {
		t.Run(name, func(t *testing.T) {
			near, caller := pair(t)
			onwardNear, service := pair(t)
			go func() {
				pipe(near, onward{onwardNear}, quiet, func(why stall) { t.Errorf("the lease was given up: %d", why) })
				_ = near.Close()
				_ = onwardNear.Close()
			}()

			const size = 32 << 20
			go func() {
				_, _ = io.Copy(service, stream(3, size))
				_ = service.(*net.TCPConn).CloseWrite()
			}()
			time.Sleep(300 * time.Millisecond) // until nothing more fits
			_ = caller.(*net.TCPConn).CloseWrite()

			_ = service.SetReadDeadline(time.Now().Add(5 * time.Second))
			if n, err := service.Read(make([]byte, 1)); n != 0 || err != io.EOF {
				t.Fatalf("the service read %d bytes and %v with its answer waiting, want the end of the request", n, err)
			}
			if got := (transfer{turn: answers}).runs(caller); got.err != nil || got.bytes != size || got.digest != digestOf(3, size) {
				t.Errorf("the caller read %d bytes of %d and then %v, or not the same ones", got.bytes, size, got.err)
			}
		})
	}
}

// resets is a connection that keeps whether it was reset.
type resets struct {
	onward
	reset atomic.Bool
}

func (r *resets) Reset() error {
	r.reset.Store(true)
	return r.Close()
}

// A caller's connection that the gateway closed is not one that broke: the
// service's was closed with it, by what closed both, and is not reset after.
func TestTheGatewaysOwnCloseOfACallerDoesNotResetItsService(t *testing.T) {
	for name, waits := range map[string]bool{"while it is read": false, "while it is written to": true} {
		t.Run(name, func(t *testing.T) {
			near, _ := pair(t)
			onwardNear, far := pair(t)
			service := &resets{onward: onward{onwardNear}}
			end := callers(near)
			over := make(chan struct{})
			go func() {
				defer close(over)
				pipe(end, service, 0, nil)
			}()
			if waits {
				sendsUntilFull(t, far)
			}

			_ = end.Reset()
			time.Sleep(100 * time.Millisecond)
			if service.reset.Load() {
				t.Error("the service's connection was reset because the gateway closed the caller's")
			}
			_ = service.Close()
			<-over
		})
	}
}

// held is the gateway's connection to the caller of the one lease it carries.
func (c *carrying) held() *callersEnd {
	c.t.Helper()
	c.lease.mu.Lock()
	defer c.lease.mu.Unlock()
	for held := range c.lease.leases {
		if end, ok := held.client.(*callersEnd); ok {
			return end
		}
	}
	c.t.Fatal("the gateway carries no lease")
	return nil
}

// A lease the gateway closes for its service's withdrawal, or because it is
// stopping, resets its caller, and a caller whose answer had ended reads all
// of it and its end. Its service is reset for a withdrawal, and reads the end
// of the stream at a stop.
func TestALeaseTheGatewayClosesResetsACallerWhoseAnswerHadNotEnded(t *testing.T) {
	for name, closes := range map[string]func(*carrying){
		"its service left the directory": func(c *carrying) { c.say([]config.Service{}) },
		"the gateway stops":              func(c *carrying) { c.lease.Stop() },
	} {
		t.Run(name+", partway through the answer", func(t *testing.T) {
			c := carries(t, approvedService())
			caller, service := c.opened()
			sends(t, service, "part of an answer")
			arrives(t, caller, "part")
			closes(c)

			readsPart(t, "caller", caller, " of an answer")
			if name == "the gateway stops" {
				_ = service.SetReadDeadline(time.Now().Add(10 * time.Second))
				if n, err := service.Read(make([]byte, 1)); n != 0 || err != io.EOF {
					t.Errorf("the service read %d bytes and %v, want the end of the stream", n, err)
				}
			} else {
				readsPart(t, "service", service, "")
			}
			settled(t, "the lease gives its slot back", func() bool { return c.lease.slotsTaken() == 0 })
		})

		t.Run(name+", after the answer", func(t *testing.T) {
			c := carries(t, approvedService())
			caller, service := c.opened()
			sends(t, service, "a whole answer")
			_ = service.(*net.TCPConn).CloseWrite()
			held := c.held()
			settled(t, "the caller is told that its answer has ended", func() bool {
				held.ending.Lock()
				defer held.ending.Unlock()
				return held.whole
			})
			closes(c)
			settled(t, "the lease gives its slot back", func() bool { return c.lease.slotsTaken() == 0 })

			arrives(t, caller, "a whole answer")
			if n, err := caller.Read(make([]byte, 1)); n != 0 || err != io.EOF {
				t.Errorf("the caller read %d bytes and %v, want the end of the stream", n, err)
			}
		})

		// The end of a short answer is at the caller already, and nothing that
		// comes after it changes what the caller reads. The end of a long one
		// is still queued at the gateway behind what the caller has not read,
		// and a reset would lose it: the gateway's own, or the system's, for a
		// caller that is still sending when its connection is closed.
		for _, sending := range []bool{false, true} {
			t.Run(fmt.Sprintf("%s, after a long answer the caller has not read, still sending: %t", name, sending), func(t *testing.T) {
				c := carries(t, approvedService())
				caller, service := c.opened()
				answer := c.answeredAtLength(caller, service)
				if sending {
					floods(caller)
				}
				closes(c)
				settled(t, "the lease is closed", func() bool { return c.lease.releasingNow() == 1 })
				if n := c.lease.slotsTaken(); n != 1 {
					t.Errorf("%d slot(s) are taken while the caller has not got its answer, want 1", n)
				}

				readsAll(t, caller, answer, sending)
				settled(t, "the lease gives its slot back", func() bool { return c.lease.slotsTaken() == 0 && c.lease.releasingNow() == 0 })
			})
		}
	}
}

// releasingNow is how many callers the gateway is releasing.
func (l *Lease) releasingNow() int {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.releasing
}

// answeredAtLength has the service send an answer longer than its caller's
// system takes unread, and end it, and answers what was sent once the gateway
// has told the caller that it ended.
func (c *carrying) answeredAtLength(caller, service net.Conn) string {
	c.t.Helper()
	held := c.held()
	_ = caller.(*net.TCPConn).SetReadBuffer(32 << 10)
	_ = held.Conn.(*net.TCPConn).SetWriteBuffer(1 << 20)

	// macOS keeps a window of some hundreds of kilobytes whatever read buffer
	// it is asked for.
	long := 200 << 10
	if runtime.GOOS == "darwin" {
		long = 1 << 20
	}
	answer := strings.Repeat("a long answer. ", long/15)
	sends(c.t, service, answer)
	_ = service.(*net.TCPConn).CloseWrite()
	settled(c.t, "the caller is told that its answer has ended", func() bool {
		held.ending.Lock()
		defer held.ending.Unlock()
		return held.whole
	})
	if has(held.Conn) {
		c.t.Fatal("the caller's system has all of the answer: nothing is queued at the gateway")
	}
	return answer
}

// readsAll fails the test unless conn reads all of want and the end of the
// stream.
//
// sending says that conn is still sending. It is reset then, once its system
// has all of the answer and its end. macOS may tell a read that comes after
// that of the reset and not of the end, and there that is taken for the end.
func readsAll(t *testing.T, conn net.Conn, want string, sending bool) {
	t.Helper()
	_ = conn.SetReadDeadline(time.Now().Add(10 * time.Second))
	got, err := io.ReadAll(conn)
	if runtime.GOOS == "darwin" && sending && errors.Is(err, syscall.ECONNRESET) {
		t.Logf("the caller read %d bytes of %d and then a reset", len(got), len(want))
		err = nil
	}
	if err != nil || string(got) != want {
		t.Errorf("the caller read %d bytes and %v, want all %d and the end of the stream", len(got), err, len(want))
	}
}

// A lease that is over does not cut an answer that ended. Both ends have ended
// their sides, the gateway has closed the caller's connection and given the
// slot back, and what the caller has not read yet is still its to read.
func TestALeaseThatIsOverDoesNotCutAnAnswerThatEnded(t *testing.T) {
	c := carries(t, approvedService())
	caller, service := c.opened()
	held := c.held()
	answer := c.answeredAtLength(caller, service)
	_ = caller.(*net.TCPConn).CloseWrite()
	settled(t, "the lease gives its slot back", func() bool { return c.lease.slotsTaken() == 0 })
	if err := held.SetDeadline(time.Time{}); !errors.Is(err, net.ErrClosed) {
		t.Errorf("the caller's connection of a lease that is over answers %v, want that it is closed", err)
	}

	readsAll(t, caller, answer, false)
}

// A caller that does not take its answer is released when the limit is over
// and not before, and one line says that the lease was closed. The gateway's
// stop waits for such a caller no longer than it is told to.
func TestACallerThatDoesNotTakeItsAnswerIsReleasedAtTheLimit(t *testing.T) {
	const limit = time.Second
	for name, sending := range map[string]bool{"and is still sending": true, "and says nothing": false} {
		t.Run(name, func(t *testing.T) {
			c := carries(t, approvedService())
			c.lease.Silence = limit
			caller, service := c.opened()
			c.answeredAtLength(caller, service)
			if sending {
				floods(caller)
			}
			c.say([]config.Service{})
			settled(t, "the lease is closed", func() bool { return c.lease.releasingNow() == 1 })
			began := time.Now()

			c.lease.Released(limit / 4)
			if took := time.Since(began); took < limit/4 || took > limit*3/4 {
				t.Errorf("Released waited %s for a caller that takes nothing, want the %s it was given", took.Round(time.Millisecond), limit/4)
			}
			settled(t, "the lease gives its slot back", func() bool { return c.lease.slotsTaken() == 0 })
			if took := time.Since(began); took < limit*8/10 || took > limit+2*time.Second {
				t.Errorf("the slot came back %s after the lease was closed, want the limit of %s", took.Round(time.Millisecond), limit)
			}
			if said := c.log.String(); strings.Count(said, "gateway: closed") != 1 || !strings.Contains(said, "the service was withdrawn") {
				t.Errorf("the gateway did not say once that it closed the lease, and why:\n%s", said)
			}
		})
	}
}

// A lease given up because its service takes nothing is closed in the same way
// towards a caller whose answer had ended.
func TestALeaseGivenUpForItsServiceDoesNotCutAnAnswerThatEnded(t *testing.T) {
	c := carries(t, approvedService())
	c.lease.Silence = time.Second
	caller, service := c.opened()
	answer := c.answeredAtLength(caller, service)
	floods(caller)
	settled(t, "the lease is given up", func() bool {
		return strings.Contains(c.log.String(), "the service took nothing of what its caller sent")
	})

	readsAll(t, caller, answer, true)
	settled(t, "the lease gives its slot back", func() bool { return c.lease.slotsTaken() == 0 })
	if said := c.log.String(); strings.Count(said, "gateway: closed") != 1 {
		t.Errorf("the gateway did not say once that it closed the lease:\n%s", said)
	}
}

// asked is a caller that sent its request and ended its side, and whose
// connection was then reset: a write to it says so. Linux says EPIPE there,
// and not every system does.
type asked struct{ net.Conn }

func (asked) Read([]byte) (int, error)         { return 0, io.EOF }
func (asked) Write([]byte) (int, error)        { return 0, syscall.ECONNRESET }
func (asked) SetReadDeadline(time.Time) error  { return nil }
func (asked) SetWriteDeadline(time.Time) error { return nil }
func (asked) Close() error                     { return nil }

// What an end sent before it ended its side is whole, whatever becomes of its
// connection afterwards: the service of a caller that ended its request and
// then broke is not reset.
func TestACallerThatBreaksAfterItsRequestEndedDoesNotResetItsService(t *testing.T) {
	near, far := pair(t)
	service := &resets{onward: onward{near}}
	over := make(chan struct{})
	go func() {
		defer close(over)
		pipe(asked{}, service, 0, nil)
	}()

	_ = far.SetReadDeadline(time.Now().Add(10 * time.Second))
	if n, err := far.Read(make([]byte, 1)); n != 0 || err != io.EOF {
		t.Fatalf("the service read %d bytes and %v, want the end of the request", n, err)
	}
	sends(t, far, "an answer")
	select {
	case <-over:
	case <-time.After(10 * time.Second):
		t.Fatal("the lease went on after its caller's connection broke")
	}
	if service.reset.Load() {
		t.Error("the service of a caller whose request had ended was reset")
	}
}
