package gateway

import (
	"errors"
	"io"
	"net"
	"os"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

// A lease's connection is copied both ways until both directions are done,
// and it is not held open by an end that has stopped.
//
// **Once the caller's direction has ended, the service has Silence to say
// something, and each time it does it has Silence again.** A caller that has
// sent what it had and ended its side is waiting for an answer or has gone,
// and the gateway cannot tell which: both are the end of the stream. A
// service that goes on answering is never cut short, however long the answer.
// One that says nothing for the whole of Silence is closed, and the lease is
// over.
//
// **A write that makes no progress for Silence closes the lease**, in either
// direction: an end to which the gateway's connection would take not one
// byte more in that time is not reading. This is also what ends a lease
// whose caller has gone while the service was not reading: the gateway is
// then waiting to write, and is not told that the caller left.
//
// **A write that waits is tried again, ten times in each Silence and once
// more at the end of it**, and its end is given up only if that last try
// takes nothing too. A write that is waiting is woken only when a good part
// of what is queued has gone, so the connection can have room the write was
// not told of: waiting does not show that there is none, and trying does.
// Only bytes the connection did not take are tried again, so nothing is sent
// twice.
//
// It is tried all through the wait, and not only at the end, so that
// progress is counted from about when it was made. An end that has stopped
// is given up at most Silence, a tenth of it and a second after the
// gateway's connection last had room.
//
// Progress is what the gateway's own connection to an end accepts, and that
// is not everything the end's program reads: an end whose buffers are full
// makes room only in steps. So an end has to take enough for the gateway's
// connection to accept more within Silence. How much is enough depends on
// the buffers of the systems at both ends, and the shorter Silence is the
// faster an end has to be, which is why it may not be set under a minute
// (leaseSilenceMin).
//
// **Silence is counted from when the gateway took a byte, not from when the
// far end got it.** A service that has sent a whole answer, which the gateway
// took at once, and then says nothing, while its caller is still reading that
// answer slowly, is silent from when it sent the last of it. If the caller
// needs longer than Silence to take what the gateway and the connection hold,
// the lease is closed under it, and what it had not read is gone: it reads an
// error and not the end of the stream, so the answer is not taken for whole.
//
// **Both ends of a lease that is given up are reset**: what was cut short must
// not read as the whole of it. The give-up itself tells neither end that the
// other has ended its side, and nothing that was queued for either end is kept
// (abandon, in open.go). The first call on an end that meets the reset, a read
// that has taken what had arrived or a write, gets the error. Only that call
// does: after it a read says the end of the stream, and a write fails.
//
// **An end is told that nothing more is coming only where the other end said
// so.** An end whose connection broke, or that the gateway's node closed
// because access to it was withdrawn, did not say so, and the other end is
// reset. Which of the two it was is what a read of it says: a write that
// fails is told that the connection is broken and not whether the end had
// finished first, so what the end had sent is read to its last byte before
// anything is made of it.
//
// **An answer that ended is not cut.** Once the caller has been told that its
// answer has ended, nothing that becomes of the service or of the lease
// resets the caller (callersEnd). And a caller that is still sending when its
// service has answered and gone is read, and what it sends is thrown away,
// until it ends its side, or for Silence from the end of its answer: a
// connection that is closed with something on it unread is closed by the
// system with a reset, and the answer that is queued on it is lost. Where it
// is the gateway that closes the lease, it is the same discarding that keeps
// the answer, until the caller has it (release, in open.go).
//
// **A request that ended is not cut either, and is not kept for ever.** When
// both directions are done, what is queued for the service is delivered, and
// the lease is over when the service's system has all of it, or has taken
// nothing for Silence. The service is then given up as above. What it says
// meanwhile is thrown away: its caller has gone (finish).
//
// **A lease whose caller has not ended its direction is not touched** for
// saying nothing, nor is the service: a connection held open and idle, as one
// in a pool is, stays open.
//
// The copy is written here and not left to io.Copy because io.Copy cannot
// tell a write that took some of the bytes from one that took none.

// stall is why the gateway gave up on a lease that was going nowhere.
type stall int

const (
	// serviceSilent: the caller's direction had ended and the service said
	// nothing for Silence.
	serviceSilent stall = iota + 1
	// serviceTookNothing: the service took nothing of what the caller sent
	// for Silence.
	serviceTookNothing
	// callerTookNothing: the caller took nothing of what the service sent
	// for Silence.
	callerTookNothing
	// callerWentOn: the service had ended its answer and took no more, and
	// the caller had not ended its side Silence later.
	callerWentOn
)

// pipeBuffer is how much one direction reads at a time, which is what
// io.Copy reads.
const pipeBuffer = 32 << 10

// piped is one lease's copy, both ways.
type piped struct {
	caller  *callersEnd
	service net.Conn

	// quiet is Silence. Zero is no limit at all.
	quiet time.Duration
	// giveUp is called once, when the copy finds the lease going nowhere. It
	// closes both connections, which is what ends the other direction.
	giveUp func(stall)

	// ended says the caller's direction has ended.
	ended atomic.Bool
	// answered says the caller has been told that its answer has ended, and
	// refused that the service takes no more of what the caller sends.
	answered, refused atomic.Bool
	// over says the lease has been given up, or an end of it broke. Both ends
	// are closed by whoever said so first, and nothing more is told to
	// either.
	over atomic.Bool
}

// pipe copies both ways until both directions are done.
//
// Each direction closes only its own write half when its source reaches EOF,
// so a protocol that half-closes is not cut short in the direction that is
// still talking. Nothing here reads what it copies.
//
// Where its source broke instead, or was closed by the gateway's node for a
// withdrawal, nothing more goes either way: the other end is reset and the
// lease is over, so it does not go on holding its slot for an end that never
// hangs up.
//
// quiet is the limit the comment at the top of this file is about, and
// giveUp is called when it is passed. giveUp closes both connections.
func pipe(caller, service net.Conn, quiet time.Duration, giveUp func(stall)) {
	p := &piped{caller: callers(caller), service: service, quiet: quiet, giveUp: giveUp}

	var wg sync.WaitGroup
	wg.Add(2)
	go func() {
		defer wg.Done()
		p.fromCaller()
	}()
	go func() {
		defer wg.Done()
		p.fromService()
	}()
	wg.Wait()
}

// fromCaller copies what the caller sends to the service, until the caller's
// direction ends or the service takes no more.
func (p *piped) fromCaller() {
	out := writing(p.service, p.quiet)
	buf := make([]byte, pipeBuffer)

	var err, refused error
	for err == nil && refused == nil {
		var n int
		n, err = p.caller.Read(buf)
		if n > 0 {
			refused = p.write(p.service, &out, buf[:n], serviceTookNothing)
		}
	}

	// From here the service is listened to against the clock. A read of it
	// that is waiting already is given the whole of the limit, from now.
	p.ended.Store(true)
	if p.quiet > 0 {
		_ = p.service.SetReadDeadline(time.Now().Add(p.quiet))
	}

	switch {
	case refused != nil:
		// What is made of it is for the copy that reads the service.
		if miswrote(refused) {
			p.broke(p.caller, p.service)
		}
		p.discard(err)
	case errors.Is(err, io.EOF):
		p.finished(p.service)
	case !errors.Is(err, net.ErrClosed):
		// Closed is what the gateway did itself, to both ends (open.go).
		p.broke(p.service, p.caller)
	}
}

// discard reads what the caller sends and throws it away, until its direction
// ends or it has gone on for the whole of the limit after its answer ended.
func (p *piped) discard(err error) {
	p.refused.Store(true)
	p.lastly()
	buf := make([]byte, pipeBuffer)
	for err == nil {
		_, err = p.caller.Read(buf)
	}
	if timedOut(err) {
		p.stalled(callerWentOn)
	}
}

// lastly gives a caller the limit to end its side in, once its answer has
// ended and its service takes no more. Each of the two calls it when it is so.
func (p *piped) lastly() {
	if p.quiet > 0 && p.answered.Load() && p.refused.Load() {
		_ = p.caller.SetReadDeadline(time.Now().Add(p.quiet))
	}
}

// fromService copies what the service sends to the caller, until the
// service's direction ends, the caller takes no more or the lease is given
// up.
func (p *piped) fromService() {
	in := reading(p.service, p.quiet)
	out := writing(p.caller, p.quiet)
	buf := make([]byte, pipeBuffer)

	var err, refused error
	for err == nil && refused == nil {
		var n int
		n, err = p.listen(&in, buf)
		if n > 0 {
			refused = p.write(p.caller, &out, buf[:n], callerTookNothing)
		}
	}

	switch {
	case refused != nil:
		// The caller is gone, or the gateway closed it. A caller that broke
		// without ending its side is known by the error, and its service is
		// reset. Where it had ended its side, or may have, it is for the copy
		// that reads the caller, which reads what had come from it first.
		unknown := p.ended.Load() || errors.Is(refused, syscall.EPIPE) || errors.Is(refused, net.ErrClosed)
		if miswrote(refused) || !unknown {
			p.broke(p.service, p.caller)
		}
	case errors.Is(err, io.EOF):
		p.finished(p.caller)
		p.answered.Store(true)
		p.lastly()
	default:
		p.broke(p.caller, p.service)
	}
}

// listen reads from the service. Once the caller's direction has ended, a
// read that waits the whole of the limit with nothing said gives the lease
// up.
func (p *piped) listen(in *watch, buf []byte) (int, error) {
	// When this wait began. A deadline that passes early does not begin it
	// again.
	var start time.Time

	for {
		// A wait that has begun is not begun again, and neither is its
		// deadline: over has armed what is left of it.
		if p.quiet > 0 && start.IsZero() && p.ended.Load() {
			start = in.begin()
		}

		n, err := p.service.Read(buf)
		if n > 0 || !timedOut(err) || !p.ended.Load() {
			return n, err
		}

		// A read that was waiting when the caller's direction ended has no
		// start of its own: the deadline that has passed is the one armed
		// then, for the whole of the limit.
		if start.IsZero() || in.over(start) {
			p.stalled(serviceSilent)
			return 0, err
		}
	}
}

// write writes all of b to dst. A write that takes nothing for the whole of
// the limit, and nothing when it is tried once more after it, gives the
// lease up; one that takes some of it begins again. What a write takes is
// what dst accepted (the top of this file).
func (p *piped) write(dst net.Conn, out *watch, b []byte, why stall) error {
	// When the wait for the next byte to be taken began. A deadline that
	// passes early does not begin it again; a byte taken does.
	var start time.Time
	// Whether the limit has passed and this is the try after it.
	var last bool

	for len(b) > 0 {
		// As in listen: a wait that has begun keeps the deadline over armed
		// for what is left of it.
		if p.quiet > 0 && start.IsZero() {
			start, last = out.begin(), false
		}

		n, err := dst.Write(b)
		if n < 0 || n > len(b) {
			// A connection that says it took more than it was given, or
			// less than nothing, is wrong about how much it took, and what
			// is left to write cannot be known from it.
			return errWrote
		}
		b = b[n:]
		if n > 0 {
			start = time.Time{}
		}
		switch {
		case err == nil && n == 0:
			return io.ErrShortWrite
		case err == nil:
		case p.quiet > 0 && timedOut(err):
			// Going round again is what tries the write again.
			if n > 0 || !out.over(start) {
				continue
			}
			if last {
				p.stalled(why)
				return err
			}
			last = true
			out.moment()
		default:
			return err
		}
	}
	return nil
}

// errWrote is the error of a write that answered a count it cannot have
// written. io.Copy answers an error for the same.
var errWrote = errors.New("gateway: a write answered a count that is not one it was given")

// miswrote reports whether err is a write that answered wrongly, which says
// nothing of whether its connection is still open.
func miswrote(err error) bool {
	return errors.Is(err, errWrote) || errors.Is(err, io.ErrShortWrite)
}

// finished tells dst that nothing more is coming: the other end said so.
func (p *piped) finished(dst net.Conn) {
	if p.over.Load() {
		return
	}
	if half, ok := dst.(interface{ CloseWrite() error }); ok {
		_ = half.CloseWrite()
		return
	}
	_ = dst.Close()
}

// broke ends the lease because the connection to one of its ends, gone, is
// no more. The other is reset: what it was being sent has been cut short, and
// must not read as the whole of it.
func (p *piped) broke(other, gone net.Conn) {
	if p.over.CompareAndSwap(false, true) {
		reset(other)
		_ = gone.Close()
	}
}

func (p *piped) stalled(why stall) {
	if p.over.CompareAndSwap(false, true) && p.giveUp != nil {
		p.giveUp(why)
	}
}

// writeTries is how many times in each limit a write that is waiting is
// tried again.
const writeTries = 10

// watch is the time limit on one direction of one connection: a read or a
// write that waits the whole of quiet with nothing done.
//
// The connection's deadline is never more than step away, and when it passes
// the read or the write is made again. It is not set again for every read
// and write: one that is armed is left until it is less than half of step
// away, so it may fire before a wait is step old, never after. over is asked
// then, and arms what comes next, and the wait goes on without begin being
// asked again.
type watch struct {
	set   func(time.Time) error
	quiet time.Duration
	step  time.Duration
	until time.Time
}

// reading is the watch on what is read from conn. A read that is waiting is
// woken by the first byte there is, so it waits the whole of quiet at once.
func reading(conn net.Conn, quiet time.Duration) watch {
	return watch{set: conn.SetReadDeadline, quiet: quiet, step: quiet}
}

// writing is the watch on what is written to conn. A write that is waiting
// is not told of all the room there is, so it is tried again at each step.
func writing(conn net.Conn, quiet time.Duration) watch {
	return watch{set: conn.SetWriteDeadline, quiet: quiet, step: quiet / writeTries}
}

// begin is called before a read or a write that may wait, and answers when
// the wait began.
func (w *watch) begin() time.Time {
	now := time.Now()
	if w.until.Sub(now) < w.step/2 {
		w.arm(now.Add(w.step))
	}
	return now
}

// over reports whether a wait that began at start, and has just timed out
// with nothing done, has lasted the whole of quiet. If it has not, the next
// step of it is armed, or the rest of it where that is less.
func (w *watch) over(start time.Time) bool {
	now := time.Now()
	left := w.quiet - now.Sub(start)
	if left <= 0 {
		return true
	}
	w.arm(now.Add(min(left, w.step)))
	return false
}

// moment arms the time a write has when it is tried after its limit: a step,
// and at most a second. What a connection has room for it takes at once, so
// this is not there to wait in. It is there because a write whose deadline
// has already passed is not tried at all.
func (w *watch) moment() {
	w.arm(time.Now().Add(min(w.step, time.Second)))
}

func (w *watch) arm(until time.Time) {
	w.until = until
	_ = w.set(until)
}

// timedOut reports whether err is a deadline passing. ETIMEDOUT is not one,
// for all that it says it is a timeout: it is the system's word that the far
// end stopped answering, and the connection is broken.
func timedOut(err error) bool {
	if err == nil || errors.Is(err, syscall.ETIMEDOUT) {
		return false
	}
	if errors.Is(err, os.ErrDeadlineExceeded) {
		return true
	}
	var timeout net.Error
	return errors.As(err, &timeout) && timeout.Timeout()
}

// finish closes the connection to a service, once it has all that was sent to
// it. It answers true where the service took nothing of it for the whole of
// quiet and was given up. A connection that was closed before, or is while it
// waits, is not waited for; what is queued on it is kept no longer than quiet
// all the same.
//
// The node's connections do this themselves (tsnode, Finish). Any other is
// closed, and what is queued on it is its system's.
func finish(conn net.Conn, quiet time.Duration) (gaveUp bool) {
	if c, ok := conn.(interface{ Finish(time.Duration) bool }); ok {
		return c.Finish(quiet)
	}
	_ = conn.Close()
	return false
}

// reset closes a connection so that its other end reads an error and not the
// end of the stream, and nothing that was queued for it is kept, where the
// connection can. One the gateway's node dialled says how itself; a kernel's
// TCP connection closed with no linger is closed with a reset.
func reset(conn net.Conn) {
	switch c := conn.(type) {
	case interface{ Reset() error }:
		_ = c.Reset()
		return
	case interface{ SetLinger(int) error }:
		_ = c.SetLinger(0)
	}
	_ = conn.Close()
}
