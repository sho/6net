package gateway

import (
	"errors"
	"io"
	"net"
	"os"
	"sync"
	"sync/atomic"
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
// Progress is what the gateway's own connection to an end accepts, and that
// is not everything the end's program reads. A write that is waiting is
// woken only when a good part of what is queued has gone, and an end whose
// buffers are full takes more only in steps. So an end has to take enough
// for the gateway's connection to accept more within Silence: it is taking
// slowly and is left alone if it does, and it is closed as not reading if it
// does not. How much is enough depends on the buffers of the systems at both
// ends; at ten minutes it is of the order of a hundred bytes a second. It is
// why Silence may not be set under a minute (leaseSilenceMin).
//
// **Silence is counted from when the gateway took a byte, not from when the
// far end got it.** A service that has sent a whole answer, which the gateway
// took at once, and then says nothing, while its caller is still reading that
// answer slowly, is silent from when it sent the last of it. If the caller
// needs longer than Silence to take what the gateway and the connection hold,
// the lease is closed under it, and what it had not read is gone: it reads an
// error and not the end of the stream, so the answer is not taken for whole.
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
)

// pipeBuffer is how much one direction reads at a time, which is what
// io.Copy reads.
const pipeBuffer = 32 << 10

// piped is one lease's copy, both ways.
type piped struct {
	caller, service net.Conn

	// quiet is Silence. Zero is no limit at all.
	quiet time.Duration
	// giveUp is called once, when the copy finds the lease going nowhere. It
	// closes both connections, which is what ends the other direction.
	giveUp func(stall)
	gaveUp sync.Once

	// ended says the caller's direction has ended.
	ended atomic.Bool
}

// pipe copies both ways until both directions are done.
//
// Each direction closes only its own write half when its source reaches EOF,
// so a protocol that half-closes is not cut short in the direction that is
// still talking. Nothing here reads what it copies.
//
// A copy that ends because the gateway's node closed the onward connection
// for a withdrawal is not a half-close: nothing more goes either way. The
// caller is told the stream has ended and then both connections are closed,
// so the other copy ends too and the lease does not go on holding its slot
// for a caller that never hangs up.
//
// quiet is the limit the comment at the top of this file is about, and
// giveUp is called when it is passed. giveUp closes both connections.
func pipe(caller, service net.Conn, quiet time.Duration, giveUp func(stall)) {
	p := &piped{caller: caller, service: service, quiet: quiet, giveUp: giveUp}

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
// direction ends.
func (p *piped) fromCaller() {
	out := watch{set: p.service.SetWriteDeadline, quiet: p.quiet}
	buf := make([]byte, pipeBuffer)

	var err error
	for err == nil {
		var n int
		n, err = p.caller.Read(buf)
		if n > 0 {
			if werr := p.write(p.service, &out, buf[:n], serviceTookNothing); werr != nil {
				err = werr
			}
		}
	}

	// From here the service is listened to against the clock. A read of it
	// that is waiting already is given the whole of the limit, from now.
	if p.quiet > 0 {
		p.ended.Store(true)
		_ = p.service.SetReadDeadline(time.Now().Add(p.quiet))
	}

	p.done(p.service, err)
}

// fromService copies what the service sends to the caller, until the
// service's direction ends or the lease is given up.
func (p *piped) fromService() {
	in := watch{set: p.service.SetReadDeadline, quiet: p.quiet}
	out := watch{set: p.caller.SetWriteDeadline, quiet: p.quiet}
	buf := make([]byte, pipeBuffer)

	var err error
	for err == nil {
		var n int
		n, err = p.listen(&in, buf)
		if n > 0 {
			if werr := p.write(p.caller, &out, buf[:n], callerTookNothing); werr != nil {
				err = werr
			}
		}
	}

	p.done(p.caller, err)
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
// the limit gives the lease up; one that takes some of it begins again.
// What a write takes is what dst accepted (the top of this file).
func (p *piped) write(dst net.Conn, out *watch, b []byte, why stall) error {
	// When the wait for the next byte to be taken began. A deadline that
	// passes early does not begin it again; a byte taken does.
	var start time.Time

	for len(b) > 0 {
		// As in listen: a wait that has begun keeps the deadline over armed
		// for what is left of it.
		if p.quiet > 0 && start.IsZero() {
			start = out.begin()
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
			if n == 0 && out.over(start) {
				p.stalled(why)
				return err
			}
		default:
			return err
		}
	}
	return nil
}

// errWrote is the error of a write that answered a count it cannot have
// written. io.Copy answers an error for the same.
var errWrote = errors.New("gateway: a write answered a count that is not one it was given")

// done ends one direction: dst is told that nothing more is coming.
func (p *piped) done(dst net.Conn, err error) {
	if half, ok := dst.(interface{ CloseWrite() error }); ok {
		_ = half.CloseWrite()
		if withdrawn(err) {
			_ = p.caller.Close()
			_ = p.service.Close()
		}
		return
	}
	_ = dst.Close()
}

func (p *piped) stalled(why stall) {
	p.gaveUp.Do(func() {
		if p.giveUp != nil {
			p.giveUp(why)
		}
	})
}

// watch is the time limit on one direction of one connection: a read or a
// write that waits the whole of quiet with nothing done.
//
// The connection's deadline is not set again for every read and write. One
// that is armed is left until it is less than half of quiet away, so it may
// fire before a wait is quiet old, never after: over is asked, and arms what
// is left, and the wait goes on without begin being asked again, which
// would arm the whole of quiet from then.
type watch struct {
	set   func(time.Time) error
	quiet time.Duration
	until time.Time
}

// begin is called before a read or a write that may wait, and answers when
// the wait began.
func (w *watch) begin() time.Time {
	now := time.Now()
	if w.until.Sub(now) < w.quiet/2 {
		w.until = now.Add(w.quiet)
		_ = w.set(w.until)
	}
	return now
}

// over reports whether a wait that began at start, and has just timed out
// with nothing done, has lasted the whole of quiet. If it has not, the rest
// of it is armed.
func (w *watch) over(start time.Time) bool {
	if time.Since(start) >= w.quiet {
		return true
	}
	w.until = start.Add(w.quiet)
	_ = w.set(w.until)
	return false
}

// timedOut reports whether err is a deadline passing.
func timedOut(err error) bool {
	if err == nil {
		return false
	}
	if errors.Is(err, os.ErrDeadlineExceeded) {
		return true
	}
	var timeout net.Error
	return errors.As(err, &timeout) && timeout.Timeout()
}

// reset closes a connection so that its other end reads an error and not the
// end of the stream, where the connection can: a TCP connection closed with
// no linger is closed with a reset.
func reset(conn net.Conn) {
	if lingering, ok := conn.(interface{ SetLinger(int) error }); ok {
		_ = lingering.SetLinger(0)
	}
	_ = conn.Close()
}
