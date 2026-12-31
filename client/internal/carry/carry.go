// Package carry copies between two connections that a program on this node
// holds the ends of: a peer's, that came over the overlay, and the one that was
// opened for it, to a program on this machine or to a host on the internet.
//
// **An end is told that its stream has ended only where the other side ended
// it.** The end of a stream says that everything has been said. Where the other
// side broke instead (its connection was reset, it stopped answering, or access
// to it was withdrawn), or where the carrying was stopped, what an end has is a
// part, and it is reset: it reads an error. An end that had been told of the end
// before then is closed the ordinary way, and is still given what its system
// holds for it. What a node of ours holds is lost if the node is closed first.
//
// **What a side said is delivered first.** A reset drops what the system still
// holds for the far side, so an end whose other side broke is reset once its
// system has everything the other side said. It has to go on taking it: an end
// that takes nothing for Linger, or has not got it all in Silence, is reset
// with what it has. One that is gone is owed nothing, though it had ended its
// stream and nobody reads it any more. Stopping the carrying waits for nobody.
//
// **Nothing is carried for ever once a side is seen to be done.** While both
// sides are open a connection may be as quiet as it likes. When one has ended its
// stream, or takes no more, the other has the limits below. That holds too where
// the other takes nothing, so that what the first said last is not read yet:
// while a write waits, the side it came from is looked at every two seconds
// (lookout). And a peer is looked at before it is closed for going on too long
// (Linger).
//
// An end that has not arrived is not seen. A side can hang up with more still
// unsent than this end's system has room for, and that looks the same as one
// that is there and waits. Such a connection is carried for as long as the side
// that takes nothing is there.
//
// What cannot be seen cannot be passed on. A program that is killed with
// nothing unread is closed by its system the ordinary way, which reads as an
// end. A Unix socket has no reset: a program behind one reads the end of the
// stream whatever became of the peer.
//
// A gateway's leases keep the same rule with limits of their own, in
// internal/gateway.
package carry

import (
	"bytes"
	"context"
	"errors"
	"io"
	"net"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/sho/6net/client/internal/undelivered"
)

// Linger is how long the peer may go on sending once the program has finished
// sending. Then the connection is closed, whatever the peer is sending; one that
// is still taking what the program said is given that first.
//
// A peer that has finished by then goes on with nothing, though not all it said
// is read yet: the program is still taking it, and has Silence for that.
//
// What is owed after the program's last byte is what the peer had still to
// send when it heard that: the end of a reply, its own goodbye. Thirty seconds
// carries that over a relayed path that loses packets (four retransmissions
// take fifteen). It is not minutes, because a peer that says nothing and
// never closes would otherwise keep its connection for as long as it liked
// after the program had hung up on it, and a program's own time limits, sshd's
// two minutes to log in for one, would end nothing.
//
// It is also how long a side may take nothing of what is owed to it, once the
// other side is gone.
const Linger = 30 * time.Second

// Silence is how long one side may say nothing once the other has ended its
// stream, and how long the one that ended it may take nothing of the answer.
// Then both are closed. The side that had ended its stream is reset, because its
// answer has not ended. The other has the whole of what it was told, and its
// end, and is closed the ordinary way: it learns that nobody listens any more
// when it next says something.
//
// It is also how long a side may take nothing at a time while the other, which
// has ended its stream, still has something unread here. There is no limit on
// how long all of it takes. The same goes where the other's connection is over
// and the system does not say whether it had finished: a Unix socket, and a TCP
// connection on macOS (undelivered.Closed). To cut a whole answer is worse than
// to keep the place of a program that broke.
//
// A side that has ended its stream may have hung up, which looks the same from
// here, and nobody would say so again. Ten minutes is what a gateway gives the
// two sides of a lease.
//
// It is also the longest that a side is given to take what is owed to it, once
// the other side is gone.
const Silence = 10 * time.Minute

// limits are Linger and Silence, and shorter in a test.
type limits struct{ linger, silence time.Duration }

// Both copies each way until both sides have finished, and then closes both.
// It answers how many bytes each was given. early is what the peer said before
// this began, which the program is given first.
//
// A side that has sent all it has to send, and says so by closing its sending
// half, is still owed the reply: a request sent with `nc -N` works that way. So
// when one direction ends only that direction is ended on the other connection,
// and the other direction goes on until it ends too. Where a connection cannot
// end one direction alone, both end at once.
//
// A side that takes no more may have answered before it stopped: a program can
// refuse a request without reading all of it, and hang up. What it said is
// still delivered, and what it said last, an end or a break, is what the other
// side is told. What the other side goes on sending is thrown away meanwhile.
//
// The two sides are not held to the same thing. The program may be Silence over
// each thing it says once the peer has finished. The peer has linger, and no
// longer, once the program has finished: a program that has hung up looks the
// same from here as one that has only finished sending, and a peer that then
// says nothing would keep the connection for ever. That is no reason to cut short
// what a peer said that has finished too, so it is not held to that.
//
// **When ctx ends the carrying is stopped**: each side is reset at once, except
// one whose stream had ended, which is closed the ordinary way. Whoever holds
// the two connections stops the carrying that way and does not close them:
// closing one tells its far side of an end that nobody said.
func Both(ctx context.Context, program, peer net.Conn, early []byte, linger time.Duration) (toProgram, toPeer int64) {
	return both(ctx, program, peer, early, limits{linger: linger, silence: Silence}, func() {})
}

// Noting is Both, and calls finished once the peer has ended its stream, if it
// does, while the program may still answer. Whoever can find out whether the
// peer is still there, or has a better use for its connection, starts then, and
// stops the carrying by ending ctx.
func Noting(ctx context.Context, program, peer net.Conn, early []byte, linger time.Duration, finished func()) (toProgram, toPeer int64) {
	return both(ctx, program, peer, early, limits{linger: linger, silence: Silence}, finished)
}

func both(ctx context.Context, program, peer net.Conn, early []byte, most limits, finished func()) (toProgram, toPeer int64) {
	here, there := endOf(program), endOf(peer)
	stopped := context.AfterFunc(ctx, func() {
		here.cut()
		there.cut()
	})
	defer stopped()

	peerDone := make(chan struct{})
	var wg sync.WaitGroup
	wg.Go(func() {
		defer close(peerDone)
		n, how := pass(io.MultiReader(bytes.NewReader(early), there), &lookout{from: there, to: here, most: most})
		toProgram = n
		if how == refused {
			// What the program had still to say, and how it ended, is the
			// other direction's.
			gone(here, there, most)
			if how = discard(there); how == ended {
				finished()
				waits(there, here, most)
				return
			}
		}
		if how == ended {
			finished()
		}
		over(here, there, how, most)
	})
	wg.Go(func() {
		n, how := pass(here, &lookout{from: here, to: there, most: most})
		toPeer = n
		if how == refused {
			// The peer is gone, and the other direction finds out how. Until
			// then the program is not left waiting to be read.
			gone(there, here, most)
			wg.Go(func() { discard(here) })
			<-peerDone
			here.deliver(most)
			there.cut()
			return
		}
		// Before it is told an end itself: a system can say of a side that had
		// finished that it broke, once both have ended and it is reset.
		there.look()
		over(there, here, how, most)
		timer := time.NewTimer(most.linger)
		defer timer.Stop()
		select {
		case <-peerDone:
		case <-timer.C:
			if there.hasSaidAll() {
				// It is only still to be read, as the program takes it. The
				// program has its limit (waits).
				<-peerDone
				break
			}
			// What it has not taken yet, and then no more of what it says.
			there.deliver(most)
			here.takesWithin(most.linger, most.silence)
			<-peerDone
		}
		here.cut()
		there.cut()
	})
	wg.Wait()
	return toProgram, toPeer
}

// outcome is how one direction came to its end.
type outcome int

const (
	// ended: the side that was read ended its stream.
	ended outcome = iota
	// broke: it had more to say, or may have had, and cannot, or it said
	// nothing for its limit, or this end closed it.
	broke
	// refused: the side that was written to takes no more.
	refused
)

// pass copies from src to a side until one of them is done with.
func pass(src io.Reader, dst *lookout) (n int64, how outcome) {
	buf := make([]byte, 32<<10)
	for {
		got, err := src.Read(buf)
		if got > 0 {
			wrote, err := dst.Write(buf[:got])
			n += int64(wrote)
			if err != nil {
				return n, refused
			}
		}
		if err != nil {
			return n, whyRead(err)
		}
	}
}

// lookout writes to one side what the other said, and looks after the other
// while a write waits. Nobody reads it then, so that it has finished, or broke,
// would not be noticed for as long as the first takes nothing.
//
// It only looks, and only then: a side that is read says itself what becomes of
// it. What it sees sets a limit on the writes, and nothing is closed here. (Both
// looks at the peer twice besides, whether or not a write waits: hasSaidAll.)
type lookout struct {
	from, to *end
	most     limits

	mu      sync.Mutex
	timer   *time.Timer
	waiting bool
	// over says there is no more to look for.
	over bool
}

func (l *lookout) Write(b []byte) (int, error) {
	l.wait(true)
	defer l.wait(false)
	return l.to.Write(b)
}

func (l *lookout) wait(waiting bool) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.waiting = waiting
	switch {
	case l.over:
	case !waiting:
		l.timer.Stop()
	case l.timer == nil:
		l.timer = time.AfterFunc(undelivered.Often, l.look)
	default:
		l.timer.Reset(undelivered.Often)
	}
}

func (l *lookout) look() {
	l.mu.Lock()
	defer l.mu.Unlock()
	if !l.waiting || l.over {
		return
	}
	l.over = true
	if l.from.toldItsEnd() {
		// The side that takes nothing has ended its own stream, and has its
		// limit already (waits).
		return
	}
	switch l.from.look() {
	case undelivered.There:
		l.over = false
		l.timer.Reset(undelivered.Often)
	case undelivered.Finished, undelivered.Closed:
		l.to.takesWithin(l.most.silence, 0)
	case undelivered.Broke:
		l.to.takesWithin(l.most.linger, l.most.silence)
	}
}

// discard reads src to its end and throws away what it says.
func discard(src *end) outcome {
	_, err := io.Copy(io.Discard, src)
	return whyRead(err)
}

// whyRead is what the error that ended the reading of a side says of it.
func whyRead(err error) outcome {
	if err == nil || errors.Is(err, io.EOF) {
		return ended
	}
	return broke
}

// over tells dst how the stream it was given came to its end: src's.
func over(dst, src *end, how outcome, most limits) {
	if how == ended && dst.finish() {
		waits(src, dst, most)
		return
	}
	// Either src is done for, or dst could not be told of an end and stay open,
	// and then all of it is over and src was told no end.
	src.cut()
	dst.deliver(most)
}

// waits sets the limits of two sides one of which has ended its stream and
// waits for the other's.
func waits(finished, other *end, most limits) {
	other.saysWithin(most.silence)
	finished.takesWithin(most.silence, 0)
}

// gone sets the limits of two sides one of which takes no more. What it said
// before is still on its way to the other, and it may have stopped reading
// alone and be saying more.
//
// Only a Unix socket can do that. A TCP connection that takes no more is over,
// and what is left of it is what this end's system has. Where it broke there is a
// time by which that has been taken. Where it had finished, or that cannot be
// told, the other is owed all of it.
func gone(refuses, other *end, most limits) {
	refuses.refuses.Store(true)
	if other.refuses.Load() {
		// Neither can be told anything more, however much either says.
		refuses.cut()
		other.cut()
		return
	}
	refuses.saysWithin(most.silence)
	if refuses.mayHaveFinished() {
		other.takesWithin(most.silence, 0)
		return
	}
	other.takesWithin(most.linger, most.silence)
}

// end is one of the two connections, as it is read, written and closed here.
//
// **A read says the end of the stream only where the far side ended it.** The
// system gives the error of a connection that broke to the first call that
// meets it, and every read after that says the end of the stream. The first may
// be the look at a side that is not read, which remembers it (isBroken), or the
// write of the copy going the other way. So a read that is told the stream has
// ended asks what became of the writes first (brokeWriting).
//
// A far side that was seen to have ended its stream (finished) has ended it,
// whatever the system says of the connection by the time all of it is read: a
// system forgets a connection its program has closed, and resets it when it is
// asked about it.
//
// One copy reads it and one writes it, and it may be ended from either.
type end struct {
	net.Conn

	// writing is held through each write, and failed is the system's error one
	// ended with.
	writing sync.Mutex
	failed  error
	// asked says the reading half wants to know what became of the writes,
	// answered is closed when it does, and broken is the answer. It asks once:
	// a stream ends once.
	asks     sync.Once
	asked    atomic.Bool
	answered chan struct{}
	broken   bool

	// hears is how long a read may wait, and zero is for ever. takes is how
	// long the writes may, and nil is for ever. Each is only ever made shorter,
	// under limiting.
	limiting sync.Mutex
	hears    atomic.Int64
	takes    atomic.Pointer[patience]

	// looking is held through each look, until what it was told is remembered in
	// finished or isBroken.
	looking sync.Mutex
	// finished says the far side was seen to have ended its stream before that
	// was read.
	finished atomic.Bool
	// isBroken says the far side was seen to have broken. A system says that
	// once, so neither a read nor a write is told it afterwards.
	isBroken atomic.Bool

	// refuses says a write was refused, so nothing is on its way to the far
	// side.
	refuses atomic.Bool

	// ending is held through finish and cut. whole says the far side has been
	// told that its stream has ended, and shut that the connection was closed
	// here.
	ending sync.Mutex
	whole  bool
	shut   bool
	// done is closed when the connection is, or when a read finds it over.
	isDone sync.Once
	done   chan struct{}
}

// patience is how long a far side is given to take what is written to it.
type patience struct {
	// quiet is how long it may take nothing, and since is from when, at the
	// earliest.
	quiet time.Duration
	since time.Time
	// until is when it has had all the time there is. Zero is never.
	until time.Time
}

func endOf(conn net.Conn) *end {
	return &end{Conn: conn, answered: make(chan struct{}), done: make(chan struct{})}
}

var (
	// errBroke is what a read ends with where the connection broke and a write
	// was told how.
	errBroke = errors.New("carry: the connection broke before its far side ended the stream")
	// errTookNothing is what a write ends with where the far side was given all
	// the time it has.
	errTookNothing = errors.New("carry: the far side took nothing for its limit")
)

// saysWithin gives each read from here on, and one that is waiting, quiet to be
// told something in.
func (e *end) saysWithin(quiet time.Duration) {
	e.limiting.Lock()
	defer e.limiting.Unlock()
	if had := e.hears.Load(); had != 0 && had <= int64(quiet) {
		return
	}
	e.hears.Store(int64(quiet))
	_ = e.Conn.SetReadDeadline(time.Now().Add(quiet))
}

// takesWithin gives the writes from here on, and one that is waiting, quiet to
// have something taken in, and longest over everything. A longest of zero is
// none.
func (e *end) takesWithin(quiet, longest time.Duration) {
	e.limiting.Lock()
	defer e.limiting.Unlock()
	now := time.Now()
	want := patience{quiet: quiet, since: now}
	if longest > 0 {
		want.until = now.Add(longest)
	}
	if had := e.takes.Load(); had != nil {
		if had.quiet <= want.quiet {
			want.quiet, want.since = had.quiet, had.since
		}
		if want.until.IsZero() || !had.until.IsZero() && had.until.Before(want.until) {
			want.until = had.until
		}
	}
	e.takes.Store(&want)
	// A write that is waiting is called back, and goes on with its limit.
	_ = e.Conn.SetWriteDeadline(time.Unix(1, 0))
}

func (e *end) Read(b []byte) (int, error) {
	if quiet := time.Duration(e.hears.Load()); quiet > 0 {
		_ = e.Conn.SetReadDeadline(time.Now().Add(quiet))
	}
	n, err := e.Conn.Read(b)
	var system syscall.Errno
	switch {
	case e.finished.Load():
		if errors.As(err, &system) {
			err = io.EOF
		}
	case errors.Is(err, io.EOF) && (e.wasSeenToBreak() || e.brokeWriting()):
		err = errBroke
	}
	if err != nil && !errors.Is(err, io.EOF) {
		e.isDone.Do(func() { close(e.done) })
	}
	return n, err
}

// brokeWriting reports whether a write was told that the connection broke, for
// a read that has just been told that the stream ended.
//
// A write that is under way may have been told and not have come back with it
// yet, so it is waited for. On a connection that is open it could be a long
// wait, for a far side that is slow to read, so its deadline is brought forward
// and it goes on afterwards (Write).
//
// Only the system's own errors count. A connection of the node's netstack says
// what it was in the read itself. And EPIPE is not such an error: a system
// answers it to a write on a connection whose far side had already ended its
// stream when it was reset.
func (e *end) brokeWriting() bool {
	e.asks.Do(func() {
		e.asked.Store(true)
		_ = e.Conn.SetWriteDeadline(time.Unix(1, 0))
		e.writing.Lock()
		var system syscall.Errno
		e.broken = errors.As(e.failed, &system) && system != syscall.EPIPE
		_ = e.Conn.SetWriteDeadline(time.Time{})
		e.writing.Unlock()
		close(e.answered)
	})
	return e.broken
}

// look is what has become of the far side by now. Once it has finished or broken
// that is remembered, and not asked again.
func (e *end) look() undelivered.Far {
	e.looking.Lock()
	defer e.looking.Unlock()
	switch {
	case e.finished.Load():
		return undelivered.Finished
	case e.isBroken.Load():
		return undelivered.Broke
	}
	far := undelivered.Look(e.Conn)
	switch far {
	case undelivered.Finished:
		e.finished.Store(true)
	case undelivered.Broke:
		e.isBroken.Store(true)
	}
	return far
}

// wasSeenToBreak reports whether a look was told that the far side broke. A look
// that is under way may have been told and not have said so yet, so it is waited
// for: whoever asks here has been told less for that.
func (e *end) wasSeenToBreak() bool {
	e.looking.Lock()
	defer e.looking.Unlock()
	return e.isBroken.Load()
}

// hasSaidAll reports whether all that the far side will ever say has arrived,
// though it is not all read yet: it has finished, or its connection is over and
// the system does not say that it broke. How its stream ended is for the read to
// say.
func (e *end) hasSaidAll() bool {
	// In this order: a connection that is over stays so.
	gone := undelivered.Gone(e.Conn)
	switch e.look() {
	case undelivered.Finished, undelivered.Closed:
		return true
	case undelivered.There:
		// Where both sides have ended their streams Linux closes the connection,
		// and has no error to tell of it.
		return gone && e.toldItsEnd()
	}
	return false
}

// mayHaveFinished reports, for a far side that takes no more, whether it had ended
// its stream before, or the system does not say that it had not.
func (e *end) mayHaveFinished() bool {
	if e.finished.Load() || e.wasSeenToBreak() {
		return e.finished.Load()
	}
	e.writing.Lock()
	defer e.writing.Unlock()
	switch undelivered.Refused(e.Conn, e.failed) {
	case undelivered.Finished, undelivered.Closed:
		return true
	}
	return false
}

// Write writes all of b. Where the far side has a limit it ends with
// errTookNothing once that has passed, and the connection is reset: the far
// side has only a part of what it was owed.
func (e *end) Write(b []byte) (wrote int, err error) {
	took := time.Now()
	for {
		n, again, err := e.write(b[wrote:])
		wrote += n
		if !again {
			return wrote, err
		}
		if n > 0 {
			took = time.Now()
		}
		if e.asked.Load() {
			<-e.answered
		}
		if limit := e.takes.Load(); limit != nil && limit.passed(took) {
			e.cut()
			return wrote, errTookNothing
		}
	}
}

// passed reports whether a far side that last took something at took has had
// its time.
func (p *patience) passed(took time.Time) bool {
	if took.Before(p.since) {
		took = p.since
	}
	now := time.Now()
	return now.Sub(took) >= p.quiet || !p.until.IsZero() && !now.Before(p.until)
}

// writeTries is how many times in its limit a write that is waiting is tried
// again: it is not told of all the room there is.
const writeTries = 10

// write is one write, and whether it is to be made again: because the reading
// half asked what had become of the writes, or because it was given a limit,
// which is looked at a step at a time. Nothing else sets a deadline on a write.
func (e *end) write(b []byte) (n int, again bool, err error) {
	e.writing.Lock()
	defer e.writing.Unlock()
	if limit := e.takes.Load(); limit != nil {
		_ = e.Conn.SetWriteDeadline(time.Now().Add(limit.quiet / writeTries))
		// The deadline that asks may have been the one just replaced.
		if e.asked.Load() {
			select {
			case <-e.answered:
			default:
				return 0, true, nil
			}
		}
	}
	n, err = e.Conn.Write(b)
	if err == nil {
		return n, false, nil
	}
	var timeout net.Error
	if errors.As(err, &timeout) && timeout.Timeout() && !errors.Is(err, syscall.ETIMEDOUT) &&
		(e.asked.Load() || e.takes.Load() != nil) {
		return n, true, nil
	}
	if e.failed == nil {
		e.failed = err
	}
	return n, false, err
}

// finish tells the far side that its stream has ended, and answers false where
// the connection cannot do that and stay open.
//
// Where the system refuses, the connection is over already, and the reading of
// it says so.
func (e *end) finish() bool {
	e.ending.Lock()
	defer e.ending.Unlock()
	if e.shut {
		return true
	}
	e.whole = true
	half, ok := e.Conn.(interface{ CloseWrite() error })
	if ok {
		_ = half.CloseWrite()
	}
	return ok
}

// toldItsEnd reports whether the far side has been told that its stream has
// ended.
func (e *end) toldItsEnd() bool {
	e.ending.Lock()
	defer e.ending.Unlock()
	return e.whole
}

// deliver is cut once the far side's system has all that was written, or the
// far side has had its time to take it, or is gone. Whatever else the far side
// says is for whoever reads it meanwhile.
func (e *end) deliver(most limits) {
	defer e.cut()
	if e.refuses.Load() {
		return
	}
	e.takesWithin(most.linger, most.silence)
	limit := e.takes.Load()
	undelivered.Wait(e.Conn, limit.quiet, limit.until, e.done)
}

// cut closes the connection now, so that a far side whose stream has not ended
// reads an error and not its end (Reset). A far side whose stream has ended is
// closed the ordinary way. It is closed once: how it was closed first is how it was closed.
func (e *end) cut() {
	e.ending.Lock()
	defer e.ending.Unlock()
	if e.shut {
		return
	}
	e.shut = true
	e.isDone.Do(func() { close(e.done) })
	if e.whole {
		_ = e.Conn.Close()
		return
	}
	Reset(e.Conn)
}

// Reset closes a connection whose far side is to read an error and not the end
// of a stream, where the connection can say so: one of the node's says how
// itself, and a kernel's TCP connection closed with no linger is closed with a
// reset. It is for a connection that is not carried, or not yet: Both closes
// the ones it is given.
func Reset(conn net.Conn) {
	switch c := conn.(type) {
	case interface{ Reset() error }:
		_ = c.Reset()
		return
	case interface{ SetLinger(int) error }:
		_ = c.SetLinger(0)
	}
	_ = conn.Close()
}
