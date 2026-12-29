package gateway

import (
	"bytes"
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"io"
	"math/rand/v2"
	"net"
	"net/netip"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"time"
)

// A lease is not held open by an end that has stopped (pipe.go).

// testSilence is the time the tests below give a lease to go nowhere in,
// where the real one would make each of them ten minutes long.
const testSilence = 300 * time.Millisecond

// silent builds a door whose leases may go nowhere for testSilence.
func silent(t *testing.T) *door {
	t.Helper()
	d := newDoor(t)
	d.lease.Silence = testSilence
	return d
}

// readsAReset reads conn until it ends and reports whether it ended with an
// error that is not the end of the stream, inside the time given.
func readsAReset(conn net.Conn, within time.Duration) (reset bool, err error) {
	_ = conn.SetReadDeadline(time.Now().Add(within))
	defer conn.SetReadDeadline(time.Time{})

	_, err = io.Copy(io.Discard, conn)
	if err == nil {
		return false, io.EOF
	}
	var timeout interface{ Timeout() bool }
	if errors.As(err, &timeout) && timeout.Timeout() {
		return false, err
	}
	return true, err
}

// A lease whose caller is gone is not held open by a silent service. Once
// the caller's direction has ended, a service that says nothing for the
// whole of the limit is closed, the lease with it: the service's end is
// closed, a caller that is still there reads an error and not the end of
// the stream, the gateway says which lease and why, and the slot comes back.
func TestALeaseWhoseCallerIsGoneIsNotHeldOpenByASilentService(t *testing.T) {
	for name, leave := range map[string]func(caller net.Conn){
		"the caller ended its side and waits for an answer": func(caller net.Conn) {
			_ = caller.(*net.TCPConn).CloseWrite()
		},
		"the caller hung up": func(caller net.Conn) {
			_ = caller.Close()
		},
		// The gateway reads an error and not the end of the stream, and the
		// caller is as gone.
		"the caller hung up with a reset": func(caller net.Conn) {
			_ = caller.(*net.TCPConn).SetLinger(0)
			_ = caller.Close()
		},
	} {
		t.Run(name, func(t *testing.T) {
			d := silent(t)
			caller, service := d.open(acmeDatabase)

			// The service reads the end of what the caller sent, and says
			// nothing.
			began := time.Now()
			leave(caller)

			if strings.Contains(name, "waits") {
				if reset, err := readsAReset(caller, 10*time.Second); !reset {
					t.Errorf("a caller that was waiting for an answer read %v, want an error that is not the end of the stream: "+
						"an answer cut short must not read as a whole one", err)
				}
			}

			settled(t, "the slot of a lease that was given up comes back", func() bool {
				return d.charged("acme") == 0 && d.taken() == 0
			})
			took := time.Since(began)
			if took < testSilence || took > testSilence+5*time.Second {
				t.Errorf("the lease was closed %s after its caller's side ended, want the limit of %s", took.Round(time.Millisecond), testSilence)
			}

			// The service's end is closed too: it read the end of what the
			// caller sent long ago, and now what it writes goes nowhere.
			settled(t, "the service's end of a lease that was given up is closed", func() bool {
				_ = service.SetWriteDeadline(time.Now().Add(time.Second))
				_, err := service.Write([]byte{'.'})
				return err != nil
			})

			want := "gateway: closed the lease to [fd06:6e7:0:1::9]:5432 from fd06:6e7:0:1::1 in acme (node service " + acmeDatabase +
				"): its caller had ended its side, and the service said nothing for " + testSilence.String()
			if said := d.log.String(); !strings.Contains(said, want) {
				t.Errorf("the gateway did not say which lease it closed and why. It said:\n%s\nwant a line with:\n%s", said, want)
			}
			if said := d.log.String(); strings.Count(said, "gateway: closed") != 1 {
				t.Errorf("the gateway said more than once that it closed a lease:\n%s", said)
			}
		})
	}
}

// A service that goes on answering is not cut short, however long the
// answer: each byte it sends gives it the whole of the limit again. When it
// has finished, the caller reads the end of the stream.
func TestAServiceThatGoesOnAnsweringIsKept(t *testing.T) {
	d := silent(t)
	caller, service := d.open(acmeDatabase)
	_ = caller.(*net.TCPConn).CloseWrite()

	// A byte every third of the limit, for five limits.
	const sent = 15
	go func() {
		for range sent {
			time.Sleep(testSilence / 3)
			if _, err := service.Write([]byte{'.'}); err != nil {
				return
			}
		}
		_ = service.Close()
	}()

	_ = caller.SetReadDeadline(time.Now().Add(30 * time.Second))
	answer, err := io.ReadAll(caller)
	if err != nil {
		t.Fatalf("the caller's reading of a slow answer ended with %v after %d of %d bytes, want the end of the stream", err, len(answer), sent)
	}
	if len(answer) != sent {
		t.Errorf("the caller read %d bytes of an answer of %d", len(answer), sent)
	}
	if said := d.log.String(); strings.Contains(said, "gateway: closed") {
		t.Errorf("the gateway closed a lease whose service was answering:\n%s", said)
	}
}

// Each thing the service says gives it the whole of the limit again, and
// not what was left of the last one.
func TestTheServiceHasTheWholeLimitAfterEachThingItSays(t *testing.T) {
	d := silent(t)
	caller, service := d.open(acmeDatabase)
	_ = caller.(*net.TCPConn).CloseWrite()

	// Two bytes, the second well inside the limit of the first, and then
	// nothing.
	var last time.Time
	for _, after := range []time.Duration{testSilence / 5, testSilence * 2 / 5} {
		time.Sleep(after)
		if _, err := service.Write([]byte{'.'}); err != nil {
			t.Fatalf("the service's answer was cut short: %v", err)
		}
		last = time.Now()
	}

	settled(t, "the slot of a lease that was given up comes back", func() bool {
		return d.charged("acme") == 0 && d.taken() == 0
	})
	if quiet := time.Since(last); quiet < testSilence-20*time.Millisecond || quiet > testSilence+5*time.Second {
		t.Errorf("the lease was closed %s after the last thing its service said, want the whole limit of %s",
			quiet.Round(time.Millisecond), testSilence)
	}
}

// A lease the gateway gave up is closed and said once. A second finding
// that it goes nowhere, a look at the directory and a stop close nothing of
// it and say nothing more; and a lease the gateway closed for another
// reason is not then said to have been given up.
func TestALeaseTheGatewayGaveUpIsNotClosedOrSaidAgain(t *testing.T) {
	log := &leaseLog{}
	lease := NewLease([][]byte{testSecret}, reachable(), func(context.Context, netip.Addr, netip.AddrPort) (net.Conn, error) {
		return nil, errors.New("nothing to dial")
	}, log.logf)
	lease.Silence = testSilence

	carried := func() *carried {
		_, client := pair(t)
		near, _ := pair(t)
		held := heldLease(t, lease)
		if !lease.carry(held, client, func() {}) || !lease.onward(held, near) {
			t.Fatal("the lease was not carried")
		}
		return held
	}

	gaveUp := carried()
	lease.abandon(gaveUp, serviceSilent)
	lease.abandon(gaveUp, callerTookNothing)
	if closed, _ := lease.sever(gaveUp); closed {
		t.Error("a lease the gateway had given up was closed again")
	}

	withdrawn := carried()
	if closed, _ := lease.sever(withdrawn); !closed {
		t.Fatal("the lease was not closed")
	}
	lease.abandon(withdrawn, serviceSilent)

	if open := lease.Stop(); open != 0 {
		t.Errorf("the stop said %d lease(s) were open, and both had been closed", open)
	}
	said := log.String()
	if strings.Count(said, "gateway: closed the lease") != 1 || !strings.Contains(said, "the service said nothing for") ||
		strings.Contains(said, "took nothing") || strings.Contains(said, "were open") {
		t.Errorf("the gateway did not say once, and once only, that it gave one lease up:\n%s", said)
	}
}

// A lease whose caller has not ended its direction is not touched, for all
// that nothing is said either way: a connection held open and idle stays
// open. So does one whose service has ended its own direction.
func TestALeaseWhoseCallerHasNotEndedItsSideIsNotTouched(t *testing.T) {
	for name, quiet := range map[string]func(service net.Conn){
		"nothing is said either way":          func(net.Conn) {},
		"the service has ended its direction": func(service net.Conn) { _ = service.(*net.TCPConn).CloseWrite() },
		"the service says something now and then": func(service net.Conn) {
			go func() {
				for range 3 {
					time.Sleep(testSilence)
					_, _ = service.Write([]byte{'.'})
				}
			}()
		},
	} {
		t.Run(name, func(t *testing.T) {
			d := silent(t)
			caller, service := d.open(acmeDatabase)
			quiet(service)

			time.Sleep(4 * testSilence)

			if _, err := caller.Write([]byte("still here\n")); err != nil {
				t.Fatalf("writing from the caller after four limits of nothing: %v", err)
			}
			got := make([]byte, len("still here\n"))
			_ = service.SetReadDeadline(time.Now().Add(5 * time.Second))
			if _, err := io.ReadFull(service, got); err != nil || string(got) != "still here\n" {
				t.Fatalf("the service read %q, %v from a lease that was idle with its caller there", got, err)
			}
			if !strings.Contains(name, "ended its direction") {
				// And the other way: the gateway has not told the caller
				// that the service is done.
				_ = caller.SetReadDeadline(time.Now().Add(5 * time.Second))
				if strings.Contains(name, "now and then") {
					if _, err := io.ReadFull(caller, make([]byte, 3)); err != nil {
						t.Fatalf("the caller's reading of what the service said ended with %v", err)
					}
				}
				if _, err := service.Write([]byte("and so am I\n")); err != nil {
					t.Fatalf("writing from the service after four limits of nothing: %v", err)
				}
				got := make([]byte, len("and so am I\n"))
				if _, err := io.ReadFull(caller, got); err != nil || string(got) != "and so am I\n" {
					t.Fatalf("the caller read %q, %v from a lease that was idle with its caller there", got, err)
				}
			}
			if said := d.log.String(); strings.Contains(said, "gateway: closed") {
				t.Errorf("the gateway closed a lease whose caller had not ended its side:\n%s", said)
			}
			if held := d.charged("acme"); held != 1 {
				t.Errorf("the lease holds %d slot(s), want 1", held)
			}
		})
	}
}

// floods writes to conn until a write fails, and answers how much went.
func floods(conn net.Conn) *atomic.Int64 {
	sent, _ := floodsUntil(conn)
	return sent
}

// floodsUntil is floods, and also answers the error the writing ended with,
// once it has.
func floodsUntil(conn net.Conn) (*atomic.Int64, <-chan error) {
	var sent atomic.Int64
	ended := make(chan error, 1)
	go func() {
		chunk := make([]byte, 64<<10)
		for {
			n, err := conn.Write(chunk)
			sent.Add(int64(n))
			if err != nil {
				ended <- err
				return
			}
		}
	}()
	return &sent, ended
}

// An end that takes nothing of what is waiting for it, for the whole of the
// limit, is not reading, and the lease is closed: a caller that never reads
// what the service sends, and a service that never reads what the caller
// sends. The gateway says which.
func TestAnEndThatTakesNothingIsGivenUp(t *testing.T) {
	for name, c := range map[string]struct {
		sends func(caller, service net.Conn) net.Conn
		said  string
		// stops says the sending end stops sending, with what it sent still
		// untaken, half a limit in, and waits.
		stops bool
		// callerWaits says the caller is only reading when the lease is
		// given up, so what its reading ends with is what the gateway closed
		// it with.
		callerWaits bool
	}{
		"the caller takes nothing of what the service sends": {
			sends:       func(_, service net.Conn) net.Conn { return service },
			said:        "its caller took nothing of what the service sent for " + testSilence.String(),
			callerWaits: true,
		},
		"the service takes nothing of what the caller sent, and the caller waits for its answer": {
			sends:       func(caller, _ net.Conn) net.Conn { return caller },
			said:        "the service took nothing of what its caller sent for " + testSilence.String(),
			stops:       true,
			callerWaits: true,
		},
		"the service takes nothing of what the caller is still sending": {
			sends: func(caller, _ net.Conn) net.Conn { return caller },
			said:  "the service took nothing of what its caller sent for " + testSilence.String(),
		},
	} {
		t.Run(name, func(t *testing.T) {
			d := silent(t)
			caller, service := d.open(acmeDatabase)

			sender := c.sends(caller, service)
			if c.stops {
				_ = sender.SetWriteDeadline(time.Now().Add(testSilence / 2))
			}
			sent, sending := floodsUntil(sender)
			if c.stops {
				select {
				case err := <-sending:
					var timeout interface{ Timeout() bool }
					if !errors.As(err, &timeout) || !timeout.Timeout() {
						t.Fatalf("the caller's sending ended with %v before it stopped of itself, "+
							"so it was not waiting when its lease was given up", err)
					}
				case <-time.After(10 * time.Second):
					t.Fatal("the caller did not stop sending")
				}
			}

			settled(t, "the slot of a lease one end of which takes nothing comes back", func() bool {
				return d.charged("acme") == 0 && d.taken() == 0
			})
			if said := d.log.String(); !strings.Contains(said, c.said) || strings.Count(said, "gateway: closed") != 1 {
				t.Errorf("the gateway did not say, once, which end took nothing. It said:\n%s\nwant a line with:\n%s", said, c.said)
			}
			if sent.Load() == 0 {
				t.Error("nothing was sent, so nothing was waiting to be taken")
			}
			// Both ends are closed, the caller's with a reset. A caller
			// that is waiting reads an error and not the end of the stream,
			// once it has read what had reached it: one that was taking
			// nothing of an answer, because the answer was cut short and
			// must not read as the whole of it, and one that had sent what
			// the service never took, because the end of the stream would be
			// an answer to it.
			//
			// One case is left in part to the caller's system, and it is
			// this one alone: a caller that was in the middle of sending
			// when its lease was given up. It has two calls on its
			// connection, and a system hands the error of a reset to the
			// first call that meets it. On Linux that is the sending, and
			// the read that comes after reads the end of the stream; on
			// macOS the sending ends with a broken pipe and the read is the
			// one told of the reset. Nothing the gateway sends can change
			// which of two calls on the caller's own connection is told, so
			// what is asked is what holds on both: the sending ends with an
			// error, and one of the two is told of a reset. Both are logged.
			if c.callerWaits {
				if reset, err := readsAReset(caller, 10*time.Second); !reset {
					t.Errorf("a caller that was waiting read %v when its lease was given up, "+
						"want an error that is not the end of the stream", err)
				}
			} else {
				var wrote error
				select {
				case wrote = <-sending:
					t.Logf("the caller's sending ended with: %v", wrote)
				case <-time.After(10 * time.Second):
					t.Error("a caller that was sending when its lease was given up was not told: its sending has not ended")
				}
				_, read := readsAReset(caller, 10*time.Second)
				t.Logf("and what it read after that ended with: %v", read)
				var timeout interface{ Timeout() bool }
				if errors.As(read, &timeout) && timeout.Timeout() {
					t.Error("the caller's end of a lease that was given up was left open")
				}
				if !errors.Is(wrote, syscall.ECONNRESET) && !errors.Is(read, syscall.ECONNRESET) {
					t.Errorf("neither call of a caller that was sending when its lease was given up was told of a reset: "+
						"its sending ended with %v and its reading with %v", wrote, read)
				}
			}
			if _, ended := ends(service, 10*time.Second); !ended {
				t.Error("the service's end of a lease that was given up was left open")
			}
		})
	}
}

// deaf is a service that takes nothing of what is sent to it, however
// little: a write to it waits for its deadline and has then written nothing.
// What it says is read as it is, which is nothing. Its close takes a moment,
// as a close that goes through the gateway's node does.
type deaf struct {
	net.Conn

	mu      sync.Mutex
	until   time.Time
	changed chan struct{}

	closed chan struct{}
	once   sync.Once
}

func hardOfHearing(conn net.Conn) net.Conn {
	return &deaf{Conn: conn, changed: make(chan struct{}), closed: make(chan struct{})}
}

func (d *deaf) Write([]byte) (int, error) {
	for {
		d.mu.Lock()
		at, changed := d.until, d.changed
		d.mu.Unlock()

		var passes <-chan time.Time
		if !at.IsZero() {
			timer := time.NewTimer(time.Until(at))
			defer timer.Stop()
			passes = timer.C
		}
		select {
		case <-passes:
			return 0, deadline{}
		case <-changed:
		case <-d.closed:
			return 0, net.ErrClosed
		}
	}
}

func (d *deaf) SetWriteDeadline(at time.Time) error {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.until = at
	close(d.changed)
	d.changed = make(chan struct{})
	return nil
}

func (d *deaf) CloseWrite() error { return d.Conn.(*net.TCPConn).CloseWrite() }

func (d *deaf) Close() error {
	d.once.Do(func() { close(d.closed) })
	err := d.Conn.Close()
	time.Sleep(50 * time.Millisecond)
	return err
}

// A caller whose request the service never took reads an error and not the
// end of the stream when the gateway gives the lease up. The caller sent a
// few bytes, all of which the gateway has read, and is waiting for its
// answer: the end of the stream would be an answer of nothing, to a request
// nobody had.
//
// Nothing is left unread at the gateway and nothing is on its way to the
// caller, so what the caller reads is what the gateway closed it with and
// nothing a system does of itself: a connection closed with something
// unread is closed with a reset whatever was asked for.
func TestACallerWhoseServiceTookNothingReadsAnErrorAndNotTheEndOfTheStream(t *testing.T) {
	d := silent(t)
	d.onward = hardOfHearing

	caller := (&carrying{t: t}).connected(d.granted(acmeDatabase))
	settled(t, "the lease dials onward", func() bool { return d.dialled() == 1 })

	if _, err := caller.Write([]byte("a small request")); err != nil {
		t.Fatalf("the caller's request was not sent: %v", err)
	}

	reset, err := readsAReset(caller, 10*time.Second)
	if !reset {
		t.Errorf("a caller whose request the service never took read %v when the lease was given up, "+
			"want an error that is not the end of the stream", err)
	}

	settled(t, "the slot of a lease that was given up comes back", func() bool {
		return d.charged("acme") == 0 && d.taken() == 0
	})
	want := "the service took nothing of what its caller sent for " + testSilence.String()
	if said := d.log.String(); !strings.Contains(said, want) || strings.Count(said, "gateway: closed") != 1 {
		t.Errorf("the gateway did not say, once, that the service took nothing. It said:\n%s\nwant a line with:\n%s", said, want)
	}
	// The service's end is closed too.
	d.mu.Lock()
	service := d.far[0]
	d.mu.Unlock()
	if _, ended := ends(service, 10*time.Second); !ended {
		t.Error("the service's end of a lease that was given up was left open")
	}
}

// An end that takes what is waiting for it slowly is left alone, where
// slowly is enough for the gateway's own connection to accept more inside
// the limit (the top of pipe.go). The service sends as fast as it can and
// the caller takes a megabyte ten times a second, for three limits: it is
// always behind, and in each limit it takes several times what the
// connection's buffers hold.
//
// The limit here is seconds and not the other tests' fraction of one. What
// the gateway sees a slow end take comes in lumps, each a good part of a
// buffer, and a limit short enough for one lump not to arrive inside it
// closes a lease whose end was taking.
func TestAnEndThatTakesSlowlyIsKept(t *testing.T) {
	const (
		limit = 2 * time.Second
		every = 100 * time.Millisecond
	)

	d := newDoor(t)
	d.lease.Silence = limit
	caller, service := d.open(acmeDatabase)

	sent := floods(service)

	var took int64
	little := make([]byte, 1<<20)
	for began := time.Now(); time.Since(began) < 3*limit; {
		time.Sleep(every)
		_ = caller.SetReadDeadline(time.Now().Add(10 * time.Second))
		n, err := io.ReadFull(caller, little)
		took += int64(n)
		if err != nil {
			t.Fatalf("the slow caller's reading ended with %v after %d bytes, %s in, of %d sent. The gateway said:\n%s",
				err, took, time.Since(began).Round(time.Millisecond), sent.Load(), d.log.String())
		}
	}

	if said := d.log.String(); strings.Contains(said, "gateway: closed") {
		t.Errorf("the gateway closed a lease whose caller was taking what was sent, slowly:\n%s", said)
	}
	if held := d.charged("acme"); held != 1 {
		t.Errorf("the lease holds %d slot(s), want 1", held)
	}
	if sent.Load() <= took {
		t.Errorf("%d bytes were sent and %d taken: the caller was not behind, so nothing was waiting", sent.Load(), took)
	}
}

// The limit is counted for each wait and not from when the lease began: a
// read or a write that began late has the whole of it.
func TestTheLimitIsCountedForEachWait(t *testing.T) {
	near, far := pair(t)
	w := reading(near, testSilence)

	// A deadline armed for one wait is not armed again for the next, and
	// fires before the second wait is the limit old.
	w.begin()
	time.Sleep(testSilence * 2 / 5)
	start := w.begin()

	buf := make([]byte, 1)
	_, err := near.Read(buf)
	if !timedOut(err) {
		t.Fatalf("a read with nothing to read ended with %v, want a deadline", err)
	}
	if early := time.Since(start); early >= testSilence {
		t.Skipf("the deadline fired %s into the wait: too late to show an early one", early)
	}
	if w.over(start) {
		t.Fatalf("a wait %s old was called over, with a limit of %s", time.Since(start).Round(time.Millisecond), testSilence)
	}

	// What is left of it was armed.
	_, err = near.Read(buf)
	if !timedOut(err) {
		t.Fatalf("a read with nothing to read ended with %v, want a deadline", err)
	}
	if !w.over(start) {
		t.Errorf("a wait %s old was not called over, with a limit of %s", time.Since(start).Round(time.Millisecond), testSilence)
	}
	if lasted := time.Since(start); lasted < testSilence || lasted > testSilence+2*time.Second {
		t.Errorf("the wait was called over %s after it began, want %s", lasted.Round(time.Millisecond), testSilence)
	}
	_ = far
}

// A write that waits is woken only when a good part of what is queued for
// its end has gone: on Linux, a third of a send buffer that is megabytes on
// loopback. An end that takes less than that in a limit, and far more than
// nothing, leaves the write waiting for the whole of the limit with room it
// was not told of. Such a write is tried again, takes, and its end is kept.
// (Where a waiting write is woken sooner, as on macOS, this passes without
// the write having to be tried again.)
func TestAWriteThatWasNotWokenIsTriedAgainBeforeItsEndIsGivenUp(t *testing.T) {
	const limit = 500 * time.Millisecond

	near, far := pair(t)

	// The far end holds little itself, and no more as it goes on: what
	// leaves the near end's queue is what the far end's reader took, and
	// not what its kernel had room to take ahead of it.
	_ = far.(*net.TCPConn).SetReadBuffer(32 << 10)

	// Everything the connection and its far end will hold, with nobody
	// reading: the next write has nowhere to go.
	chunk := make([]byte, 4<<10)
	for full := false; !full; {
		_ = near.SetWriteDeadline(time.Now().Add(200 * time.Millisecond))
		n, err := near.Write(chunk)
		switch {
		case err == nil:
		case !timedOut(err):
			t.Fatalf("filling the connection: %v", err)
		default:
			full = n == 0
		}
	}

	// The far end takes 128 KB five times in each limit.
	var took atomic.Int64
	stop := make(chan struct{})
	defer close(stop)
	go func() {
		little := make([]byte, 128<<10)
		for {
			select {
			case <-stop:
				return
			case <-time.After(limit / 5):
			}
			_ = far.SetReadDeadline(time.Now().Add(5 * time.Second))
			n, err := io.ReadFull(far, little)
			took.Add(int64(n))
			if err != nil {
				return
			}
		}
	}()

	var why []stall
	p := &piped{quiet: limit, giveUp: func(s stall) { why = append(why, s) }}
	out := writing(near, limit)

	began := time.Now()
	var wrote int64
	for time.Since(began) < 4*limit {
		if err := p.write(near, &out, chunk, callerTookNothing); err != nil || len(why) != 0 {
			t.Fatalf("%s in, with its end having taken %d bytes, a write ended with %v and the lease was given up for %v; want neither: the end was taking what it was sent",
				time.Since(began).Round(time.Millisecond), took.Load(), err, why)
		}
		wrote += int64(len(chunk))
	}
	if wrote == 0 || took.Load() == 0 {
		t.Errorf("%d bytes were written and %d taken: nothing was shown", wrote, took.Load())
	}
}

// scripted is a connection whose writes do what the test says, one after
// another: each takes so many bytes after so long, and ends with a deadline
// if it is told to.
type scripted struct {
	net.Conn
	writes []write
	took   int

	// reads are deadlines that pass with nothing read, each after so long.
	// When there are no more, a read waits for the test to end.
	reads []time.Duration
	over  chan struct{}

	// called is when the first read or write was asked for, and armed every
	// deadline set from then on.
	called time.Time
	armed  []time.Time

	// ahead is how far off every deadline was when it was set, those set
	// before the first read or write too.
	ahead []time.Duration
}

type write struct {
	after   time.Duration
	takes   int
	timeout bool

	// answers is the count the write answers where it is not what it took:
	// a connection that is wrong about how much it wrote.
	answers *int

	// fails is the error the write ends with, where it is not a deadline.
	fails error
}

type deadline struct{}

func (deadline) Error() string   { return "i/o timeout" }
func (deadline) Timeout() bool   { return true }
func (deadline) Temporary() bool { return true }

func (s *scripted) SetWriteDeadline(at time.Time) error { return s.arm(at) }
func (s *scripted) SetReadDeadline(at time.Time) error  { return s.arm(at) }

func (s *scripted) arm(at time.Time) error {
	s.ahead = append(s.ahead, time.Until(at))
	if !s.called.IsZero() {
		s.armed = append(s.armed, at)
	}
	return nil
}

// beyond answers the deadlines that were set for further off than limit. A
// wait is given the limit and no more, whenever it begins, so none is: this
// is what tells one limit from two without turning on how long anything
// took.
func beyond(ahead []time.Duration, limit time.Duration) []time.Duration {
	var beyond []time.Duration
	for _, off := range ahead {
		if off > limit {
			beyond = append(beyond, off.Round(time.Millisecond))
		}
	}
	return beyond
}

func (s *scripted) asked() {
	if s.called.IsZero() {
		s.called = time.Now()
	}
}

// late answers the deadlines armed, after the first read or write was asked
// for, for later than limit after it: a wait that began no later than that
// was given more than the limit.
func (s *scripted) late(limit time.Duration) []time.Duration {
	var late []time.Duration
	for _, at := range s.armed {
		if after := at.Sub(s.called); after > limit {
			late = append(late, after.Round(time.Millisecond))
		}
	}
	return late
}

func (s *scripted) Read([]byte) (int, error) {
	s.asked()
	if len(s.reads) == 0 {
		<-s.over
		return 0, io.EOF
	}
	after := s.reads[0]
	s.reads = s.reads[1:]
	time.Sleep(after)
	return 0, deadline{}
}

func (s *scripted) Write(b []byte) (int, error) {
	s.asked()
	if len(s.writes) == 0 {
		s.took += len(b)
		return len(b), nil
	}
	next := s.writes[0]
	s.writes = s.writes[1:]

	time.Sleep(next.after)
	n := min(next.takes, len(b))
	s.took += n
	if next.answers != nil {
		n = *next.answers
	}
	if next.timeout {
		return n, deadline{}
	}
	return n, next.fails
}

// A write is given up when it has taken nothing for the whole of the limit,
// nothing again when it is tried once more after it, and for nothing less:
// one that takes a byte is progress however long it took and whichever try
// took it, and one whose deadline passes early has the rest of its time.
func TestAWriteIsGivenUpOnlyWhenItTakesNothingForTheWholeLimit(t *testing.T) {
	const limit = 100 * time.Millisecond

	for name, c := range map[string]struct {
		writes []write
		gaveUp bool
	}{
		"it takes everything at once": {},
		"it takes a byte after longer than the limit, and its deadline has passed": {
			writes: []write{{after: limit * 3 / 2, takes: 1, timeout: true}},
		},
		"it takes a byte in each half limit, for three limits": {
			writes: []write{
				{after: limit / 2, takes: 1, timeout: true}, {after: limit / 2, takes: 1, timeout: true},
				{after: limit / 2, takes: 1, timeout: true}, {after: limit / 2, takes: 1, timeout: true},
				{after: limit / 2, takes: 1, timeout: true}, {after: limit / 2, takes: 1, timeout: true},
			},
		},
		"its deadline passes early with nothing taken, and then it takes everything": {
			writes: []write{{after: limit / 4, timeout: true}, {after: limit / 4, timeout: true}},
		},
		"it takes some after most of the limit, and the rest after most of it again": {
			writes: []write{{after: limit * 3 / 5, takes: 3, timeout: true}, {after: limit * 3 / 5, timeout: true}},
		},
		"it takes nothing for the whole of the limit, nor when it is tried after it": {
			writes: []write{{after: limit / 2, timeout: true}, {after: limit * 3 / 5, timeout: true}, {timeout: true}},
			gaveUp: true,
		},
		"it takes some, and then nothing for the whole of the limit, nor when it is tried after it": {
			writes: []write{{after: limit / 2, takes: 3, timeout: true}, {after: limit * 11 / 10, timeout: true}, {timeout: true}},
			gaveUp: true,
		},
		"it takes nothing for the whole of the limit, and everything when it is tried after it": {
			writes: []write{{after: limit / 2, timeout: true}, {after: limit * 3 / 5, timeout: true}},
		},
		"tried after the limit it takes a byte, and from then it has the whole of the limit again": {
			writes: []write{
				{after: limit * 11 / 10, timeout: true}, {takes: 1, timeout: true},
				{after: limit / 10, timeout: true}, {timeout: true}, {timeout: true},
			},
		},
		"tried after the limit it takes a byte, and then nothing for the whole of it, and then a byte when it is tried": {
			writes: []write{
				{after: limit * 11 / 10, timeout: true}, {takes: 1, timeout: true},
				{after: limit * 11 / 10, timeout: true}, {takes: 1, timeout: true},
			},
		},
		"tried after the limit it takes a byte, and then nothing for the whole of it, nor when it is tried": {
			writes: []write{
				{after: limit * 11 / 10, timeout: true}, {takes: 1, timeout: true},
				{after: limit * 11 / 10, timeout: true}, {timeout: true},
			},
			gaveUp: true,
		},
	} {
		t.Run(name, func(t *testing.T) {
			var why []stall
			conn := &scripted{writes: c.writes}
			p := &piped{quiet: limit, giveUp: func(s stall) { why = append(why, s) }}
			out := writing(conn, limit)

			sent := []byte("what the service sent")
			err := p.write(conn, &out, sent, callerTookNothing)

			if far := beyond(conn.ahead, limit/writeTries); len(far) != 0 || len(conn.ahead) == 0 {
				t.Errorf("of the %d deadlines the write set, these were for further off than a try of %s: %v; want one or more, and none further",
					len(conn.ahead), limit/writeTries, far)
			}
			if len(conn.writes) != 0 {
				t.Errorf("the write ended with %d of the tries it was to make not made", len(conn.writes))
			}
			if c.gaveUp {
				if err == nil || len(why) != 1 || why[0] != callerTookNothing {
					t.Fatalf("the write ended with %v and the lease was given up for %v, want an error and given up once, its caller having taken nothing", err, why)
				}
				return
			}
			if err != nil || len(why) != 0 {
				t.Fatalf("the write ended with %v and the lease was given up for %v, want neither", err, why)
			}
			if conn.took != len(sent) {
				t.Errorf("%d bytes were taken of %d", conn.took, len(sent))
			}
		})
	}
}

// unwoken is a connection with room for so many bytes, whose writes take what
// there is room for and then wait for their deadline: one that is waiting is
// not woken when room is made, and only the next write finds it.
type unwoken struct {
	net.Conn

	mu    sync.Mutex
	room  int
	until time.Time
}

func (u *unwoken) SetWriteDeadline(at time.Time) error {
	u.mu.Lock()
	defer u.mu.Unlock()
	u.until = at
	return nil
}

func (u *unwoken) makes(room int) {
	u.mu.Lock()
	defer u.mu.Unlock()
	u.room += room
}

func (u *unwoken) Write(b []byte) (int, error) {
	u.mu.Lock()
	until := u.until
	if !time.Now().Before(until) {
		u.mu.Unlock()
		return 0, deadline{}
	}
	n := min(u.room, len(b))
	u.room -= n
	u.mu.Unlock()

	if n == len(b) {
		return n, nil
	}
	time.Sleep(time.Until(until))
	return n, deadline{}
}

// An end that has stopped is given up a limit after its connection last had
// room, and not up to two: what it took is counted from about when it was
// taken, whether a write took it as it began to wait or the room was made
// while the write waited.
func TestAnEndThatStopsIsGivenUpALimitAfterItLastTook(t *testing.T) {
	const limit = 2 * time.Second

	for name, c := range map[string]struct {
		room int           // there is, when the write begins
		more time.Duration // after which there is room for a byte more
	}{
		"it took part of a write, and stopped":        {room: 5},
		"it made room as a write waited, and stopped": {more: limit * 3 / 10},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()

			var why []stall
			conn := &unwoken{room: c.room}
			p := &piped{quiet: limit, giveUp: func(s stall) { why = append(why, s) }}
			out := writing(conn, limit)

			began := time.Now()
			if c.more > 0 {
				time.AfterFunc(c.more, func() { conn.makes(1) })
			}
			err := p.write(conn, &out, []byte("what the service sent"), callerTookNothing)
			lasted := time.Since(began) - c.more

			if err == nil || len(why) != 1 {
				t.Fatalf("the write ended with %v and the lease was given up for %v, want an error and given up once", err, why)
			}
			// A limit, a try and the try after it are 2.4 s. Counted from
			// the end of the wait it would be 3.4 s or more.
			if lasted < limit || lasted > limit*8/5 {
				t.Errorf("the end was given up %s after it last took anything, want %s and little more", lasted.Round(time.Millisecond), limit)
			}
		})
	}
}

// The two directions are alike: an end that has stopped is given up a limit
// after its connection last had room, whether it is the caller, behind on
// what the service sends, or the service, behind on what the caller sends.
func TestAnEndThatStopsIsGivenUpInTimeInEitherDirection(t *testing.T) {
	const limit = 2 * time.Second

	for name, want := range map[string]stall{
		"the caller stops":  callerTookNothing,
		"the service stops": serviceTookNothing,
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()

			callersNear, callersFar := pair(t)
			servicesNear, servicesFar := pair(t)

			// The end that stops has room for part of what is sent to it.
			var caller, service net.Conn = callersNear, servicesNear
			sender := servicesFar
			if want == callerTookNothing {
				caller = &unwoken{Conn: callersNear, room: 5}
			} else {
				service = &unwoken{Conn: servicesNear, room: 5}
				sender = callersFar
			}

			gaveUp := make(chan stall, 1)
			began := time.Now()
			go pipe(caller, service, limit, func(why stall) {
				gaveUp <- why
				_ = caller.Close()
				_ = service.Close()
			})
			if _, err := sender.Write([]byte("more than there is room for")); err != nil {
				t.Fatal(err)
			}

			select {
			case why := <-gaveUp:
				// A limit, a try and the try after it are 2.4 s.
				if took := time.Since(began); why != want || took < limit || took > limit*8/5 {
					t.Errorf("the lease was given up for %v after %s, want %v after %s and little more", why, took.Round(time.Millisecond), want, limit)
				}
			case <-time.After(5 * limit):
				t.Error("the lease was not given up in five limits")
			}
		})
	}
}

// The try after the limit has a step to be made in, and a second at most
// however long the limit is.
func TestTheTryAfterTheLimitHasASecondAtMost(t *testing.T) {
	for limit, want := range map[time.Duration]time.Duration{
		leaseSilence:    time.Second,
		leaseSilenceMin: time.Second,
		5 * time.Second: 500 * time.Millisecond,
	} {
		conn := &scripted{}
		out := writing(conn, limit)
		out.moment()

		if len(conn.ahead) != 1 || conn.ahead[0] > want || conn.ahead[0] < want/2 {
			t.Errorf("with a limit of %s the try after it was given %v, want one deadline %s away", limit, conn.ahead, want)
		}
	}
}

// A write that ends with an error that is not a deadline ends its direction
// with that error. It has not been shown to take nothing, so the lease is
// not given up for it, on the try after the limit as on any other.
func TestAWriteThatFailsIsNotAnEndThatTookNothing(t *testing.T) {
	const limit = 100 * time.Millisecond

	for name, before := range map[string][]write{
		"on the first try":                 nil,
		"when it is tried again":           {{after: limit / 10, timeout: true}},
		"when it is tried after the limit": {{after: limit * 11 / 10, timeout: true}},
	} {
		t.Run(name, func(t *testing.T) {
			var why []stall
			conn := &scripted{writes: append(before, write{fails: syscall.ECONNRESET})}
			p := &piped{quiet: limit, giveUp: func(s stall) { why = append(why, s) }}
			out := writing(conn, limit)

			err := p.write(conn, &out, []byte("what the service sent"), callerTookNothing)
			if !errors.Is(err, syscall.ECONNRESET) || len(why) != 0 {
				t.Errorf("the write ended with %v and the lease was given up for %v, want %v and not given up", err, why, syscall.ECONNRESET)
			}
			if len(conn.writes) != 0 || conn.took != 0 {
				t.Errorf("the write was made again after it failed: %d bytes were taken after it", conn.took)
			}
		})
	}
}

// A write that answers a count it cannot have written ends its direction
// with an error, as io.Copy's does, and is not gone on with: one that says
// it wrote nothing and has no error to give is not a write that is done,
// and one that says it wrote more than it was given, or less than nothing,
// does not say how much is left. No real connection answers so. A copy that
// went on would lose what was not written or, for a count too large, stop
// the whole gateway, a copy being a goroutine nothing recovers.
func TestAWriteThatAnswersACountItCannotHaveWrittenEndsWithAnError(t *testing.T) {
	const limit = 100 * time.Millisecond

	sent := []byte("what the service sent")
	more, less := len(sent)+1, -1

	for name, c := range map[string]struct {
		write write
		want  error
	}{
		"nothing, and no error":                          {write: write{}, want: io.ErrShortWrite},
		"more than it was given":                         {write: write{answers: &more}, want: errWrote},
		"more than it was given, as its deadline passes": {write: write{answers: &more, timeout: true}, want: errWrote},
		"less than nothing":                              {write: write{answers: &less}, want: errWrote},
	} {
		for _, quiet := range []time.Duration{limit, 0} {
			t.Run(fmt.Sprintf("%s, with a limit of %s", name, quiet), func(t *testing.T) {
				var why []stall
				conn := &scripted{writes: []write{c.write}}
				p := &piped{quiet: quiet, giveUp: func(s stall) { why = append(why, s) }}
				out := writing(conn, quiet)

				err := p.write(conn, &out, sent, callerTookNothing)
				if !errors.Is(err, c.want) {
					t.Errorf("the write ended with %v, want %v", err, c.want)
				}
				if len(why) != 0 {
					t.Errorf("the lease was given up for %v: an end that answers a wrong count has not been shown to take nothing", why)
				}
				if len(conn.writes) != 0 || conn.took != 0 {
					t.Errorf("the write was asked again after the count it could not have written: %d bytes were taken after it", conn.took)
				}
			})
		}

		// The same of the try a write has after its limit.
		t.Run(name+", when it is tried after the limit", func(t *testing.T) {
			var why []stall
			conn := &scripted{writes: []write{{after: limit * 11 / 10, timeout: true}, c.write}}
			p := &piped{quiet: limit, giveUp: func(s stall) { why = append(why, s) }}
			out := writing(conn, limit)

			err := p.write(conn, &out, sent, callerTookNothing)
			if !errors.Is(err, c.want) || len(why) != 0 {
				t.Errorf("the write ended with %v and the lease was given up for %v, want %v and not given up", err, why, c.want)
			}
			if len(conn.writes) != 0 || conn.took != 0 {
				t.Errorf("the write was asked again after the count it could not have written: %d bytes were taken after it", conn.took)
			}
		})
	}
}

// A deadline that passes early gives a wait what is left of the limit, and
// not the whole of it again: the limit is the limit, and not up to one and a
// half times it. The deadlines the copy arms are what is looked at, so that
// the test does not turn on how long anything took.
func TestAWaitWhoseDeadlinePassesEarlyHasWhatIsLeftOfTheLimit(t *testing.T) {
	const limit = 200 * time.Millisecond

	t.Run("a write", func(t *testing.T) {
		var why []stall
		// Less than a try is left when the first deadline passes, so what is
		// armed then is what is left. After it comes the one try more.
		conn := &scripted{writes: []write{{after: limit * 19 / 20, timeout: true}, {after: limit / 10, timeout: true}, {timeout: true}}}
		p := &piped{quiet: limit, giveUp: func(s stall) { why = append(why, s) }}
		out := writing(conn, limit)

		if err := p.write(conn, &out, []byte("what the service sent"), callerTookNothing); err == nil || len(why) != 1 {
			t.Fatalf("the write ended with %v and the lease was given up for %v, want an error and given up once", err, why)
		}
		if late := conn.late(limit); len(late) != 1 {
			t.Errorf("of the %d deadlines armed once the write was waiting, these were for later than %s after it began: %v; want one, for the try after the limit",
				len(conn.armed), limit, late)
		}
	})

	t.Run("a read of the service", func(t *testing.T) {
		var why []stall
		conn := &scripted{reads: []time.Duration{limit * 3 / 5, limit / 2}, over: make(chan struct{})}
		p := &piped{service: conn, quiet: limit, giveUp: func(s stall) { why = append(why, s) }}
		p.ended.Store(true)
		in := reading(conn, limit)
		in.until = time.Now().Add(limit * 3 / 5)

		done := make(chan error, 1)
		go func() {
			_, err := p.listen(&in, make([]byte, 8))
			done <- err
		}()
		select {
		case err := <-done:
			if err == nil || len(why) != 1 {
				t.Fatalf("the listening ended with %v and the lease was given up for %v, want an error and given up once", err, why)
			}
		case <-time.After(5 * time.Second):
			close(conn.over)
			<-done
			t.Fatalf("the service said nothing for more than the limit, over two deadlines, and the lease was not given up")
		}
		if late := conn.late(limit); len(late) != 0 || len(conn.armed) == 0 {
			t.Errorf("of the %d deadlines armed once the read was waiting, these were for later than %s after it began: %v; want one or more, and none later",
				len(conn.armed), limit, late)
		}
	})
}

// waiting is a service that says nothing: a read of it waits for its deadline
// and for nothing else, and it counts the deadlines that passed.
type waiting struct {
	net.Conn

	mu       sync.Mutex
	deadline time.Time
	changed  chan struct{}
	passed   int
	// ahead is how far off each deadline was when it was set.
	ahead []time.Duration

	reading chan struct{}
	closed  chan struct{}
	once    sync.Once
	shut    sync.Once
}

func newWaiting() *waiting {
	return &waiting{changed: make(chan struct{}), reading: make(chan struct{}), closed: make(chan struct{})}
}

func (w *waiting) Read([]byte) (int, error) {
	w.once.Do(func() { close(w.reading) })
	for {
		w.mu.Lock()
		at, changed := w.deadline, w.changed
		w.mu.Unlock()

		var passes <-chan time.Time
		if !at.IsZero() {
			timer := time.NewTimer(time.Until(at))
			defer timer.Stop()
			passes = timer.C
		}
		select {
		case <-passes:
			w.mu.Lock()
			w.passed++
			w.mu.Unlock()
			return 0, deadline{}
		case <-changed:
		case <-w.closed:
			return 0, net.ErrClosed
		}
	}
}

func (w *waiting) SetReadDeadline(at time.Time) error {
	w.mu.Lock()
	defer w.mu.Unlock()
	w.deadline = at
	w.ahead = append(w.ahead, time.Until(at))
	close(w.changed)
	w.changed = make(chan struct{})
	return nil
}

func (w *waiting) SetWriteDeadline(time.Time) error { return nil }
func (w *waiting) Write(b []byte) (int, error)      { return len(b), nil }
func (w *waiting) CloseWrite() error                { return nil }
func (w *waiting) Close() error {
	w.shut.Do(func() { close(w.closed) })
	return nil
}

// A read of the service that was waiting already when the caller's direction
// ended is given the limit once, from then: the first deadline that passes
// is the whole of it. Deadlines are counted, so that the test does not turn
// on how long anything took.
func TestAReadThatWasWaitingWhenTheCallersDirectionEndedHasTheLimitOnce(t *testing.T) {
	const limit = 100 * time.Millisecond

	service := newWaiting()
	caller, far := net.Pipe()
	defer far.Close()

	var why []stall
	done := make(chan struct{})
	go func() {
		defer close(done)
		pipe(caller, service, limit, func(s stall) {
			why = append(why, s)
			_ = service.Close()
			_ = caller.Close()
		})
	}()

	select {
	case <-service.reading:
	case <-time.After(5 * time.Second):
		t.Fatal("the service was never read")
	}
	// Longer than a goroutine takes to be waiting in the read it has begun.
	time.Sleep(limit / 2)
	_ = far.Close()

	select {
	case <-done:
	case <-time.After(5 * time.Second):
		_ = service.Close()
		_ = caller.Close()
		<-done
		t.Fatal("the service said nothing after its caller's direction ended, and the lease was not given up")
	}

	service.mu.Lock()
	passed, ahead := service.passed, service.ahead
	service.mu.Unlock()
	if passed != 1 || len(why) != 1 || why[0] != serviceSilent {
		t.Errorf("the lease was given up for %v after %d deadlines passed, want given up once, the service having said nothing, after one", why, passed)
	}
	// And that one was the limit off, not more: once is once.
	if far := beyond(ahead, limit); len(far) != 0 || len(ahead) != 1 {
		t.Errorf("the deadlines set on the service were %v off, these further than the limit of %s: %v; want one, and it no further", ahead, limit, far)
	}
}

// The service is given up when it has said nothing for the whole of the
// limit since the caller's direction ended, and not before: a deadline that
// passes early, as one armed for an earlier wait does, is not the limit.
func TestTheServiceIsGivenUpOnlyWhenItSaysNothingForTheWholeLimit(t *testing.T) {
	const limit = 100 * time.Millisecond

	for name, c := range map[string]struct {
		reads  []time.Duration
		gaveUp bool
	}{
		"a deadline passes early, twice":                 {reads: []time.Duration{limit / 4, limit / 4}},
		"deadlines pass early until the limit is over":   {reads: []time.Duration{limit / 2, limit * 3 / 5}, gaveUp: true},
		"the deadline passes when the limit is over":     {reads: []time.Duration{limit * 11 / 10}, gaveUp: true},
		"three deadlines pass early, then the limit too": {reads: []time.Duration{limit / 3, limit / 3, limit / 4, limit / 5}, gaveUp: true},
	} {
		t.Run(name, func(t *testing.T) {
			var why []stall
			conn := &scripted{reads: c.reads, over: make(chan struct{})}
			p := &piped{service: conn, quiet: limit, giveUp: func(s stall) { why = append(why, s) }}
			p.ended.Store(true)
			in := reading(conn, limit)

			done := make(chan error, 1)
			go func() {
				_, err := p.listen(&in, make([]byte, 8))
				done <- err
			}()

			if !c.gaveUp {
				select {
				case err := <-done:
					t.Fatalf("the listening ended with %v and the lease was given up for %v, with the limit not over", err, why)
				case <-time.After(limit / 2):
				}
				close(conn.over)
				<-done
				if len(why) != 0 {
					t.Errorf("the lease was given up for %v, with the limit not over", why)
				}
				return
			}

			began := time.Now()
			select {
			case err := <-done:
				if err == nil || len(why) != 1 || why[0] != serviceSilent {
					t.Fatalf("the listening ended with %v and the lease was given up for %v, want an error and given up once, the service having said nothing", err, why)
				}
			case <-time.After(5 * time.Second):
				close(conn.over)
				t.Fatalf("the service said nothing for %s and the lease was not given up", time.Since(began).Round(time.Millisecond))
			}
			if far := beyond(conn.ahead, limit); len(far) != 0 || len(conn.ahead) == 0 {
				t.Errorf("of the %d deadlines the listening set, these were for further off than the limit of %s: %v; want one or more, and none further",
					len(conn.ahead), limit, far)
			}
		})
	}
}

// copied is the copy as it was before pipe had a limit: io.Copy each way,
// each direction closing its own write half. It is kept here to hold pipe
// to it.
func copied(a, b net.Conn) {
	var wg sync.WaitGroup
	wg.Add(2)
	oneWay := func(dst, src net.Conn) {
		defer wg.Done()
		_, _ = io.Copy(dst, src)
		if half, ok := dst.(interface{ CloseWrite() error }); ok {
			_ = half.CloseWrite()
			return
		}
		_ = dst.Close()
	}
	go oneWay(a, b)
	go oneWay(b, a)
	wg.Wait()
}

// What one end of a copied connection does with its own direction: send
// first and then read, read everything and then answer, or both at once.
type turn int

const (
	sendsFirst turn = iota
	answers
	atOnce
)

// transfer is what one end does: it sends so many bytes of the stream its
// seed makes and ends its direction, and reads what the other end sends
// until that ends.
type transfer struct {
	seed  uint64
	bytes int64
	turn  turn
}

// received is what an end read: how much, its digest, and how it ended.
type received struct {
	bytes  int64
	digest [sha256.Size]byte
	err    error
}

func stream(seed uint64, n int64) io.Reader {
	return io.LimitReader(rand.NewChaCha8([32]byte{byte(seed), 1}), n)
}

func digestOf(seed uint64, n int64) [sha256.Size]byte {
	h := sha256.New()
	_, _ = io.Copy(h, stream(seed, n))
	return [sha256.Size]byte(h.Sum(nil))
}

// runs has conn do what the transfer says, and answers what it read.
func (tr transfer) runs(conn net.Conn) received {
	var got received
	h := sha256.New()

	send := func() {
		_, _ = io.Copy(conn, stream(tr.seed, tr.bytes))
		_ = conn.(*net.TCPConn).CloseWrite()
	}
	read := func() { got.bytes, got.err = io.Copy(h, conn) }

	_ = conn.SetDeadline(time.Now().Add(30 * time.Second))
	switch tr.turn {
	case sendsFirst:
		send()
		read()
	case answers:
		read()
		send()
	case atOnce:
		sent := make(chan struct{})
		go func() {
			defer close(sent)
			send()
		}()
		read()
		<-sent
	}
	got.digest = [sha256.Size]byte(h.Sum(nil))
	return got
}

// carriedThrough runs a caller and a service against each other through a copy,
// and answers what each read.
func carriedThrough(t *testing.T, copy func(caller, service net.Conn), caller, service transfer) (atCaller, atService received) {
	t.Helper()

	callersEnd, gatewaysCaller := pair(t)
	gatewaysService, servicesEnd := pair(t)

	done := make(chan struct{})
	go func() {
		defer close(done)
		copy(gatewaysCaller, gatewaysService)
	}()

	var wg sync.WaitGroup
	wg.Add(2)
	go func() { defer wg.Done(); atCaller = caller.runs(callersEnd) }()
	go func() { defer wg.Done(); atService = service.runs(servicesEnd) }()
	wg.Wait()

	select {
	case <-done:
	case <-time.After(30 * time.Second):
		t.Fatal("both directions had ended and the copy had not")
	}
	return atCaller, atService
}

// What goes through pipe is what goes through io.Copy: a large transfer each
// way, with the half-close of each side, arrives whole and in order, each
// end reads the end of the stream, and the copy ends when both directions
// have. With a limit and with none.
func TestTheCopyCarriesWhatIoCopyCarries(t *testing.T) {
	const large, other = 16 << 20, 8<<20 + 12345

	copies := []struct {
		name string
		copy func(t *testing.T) func(caller, service net.Conn)
	}{
		{"io.Copy", func(*testing.T) func(caller, service net.Conn) { return copied }},
		{"pipe with no limit", func(*testing.T) func(caller, service net.Conn) {
			return func(caller, service net.Conn) { pipe(caller, service, 0, nil) }
		}},
		{"pipe with a limit", func(t *testing.T) func(caller, service net.Conn) {
			return func(caller, service net.Conn) {
				pipe(caller, service, time.Minute, func(stall) { t.Error("the copy gave the lease up") })
			}
		}},
	}

	for name, c := range map[string]struct{ caller, service transfer }{
		"the caller sends and ends its side, then the service answers": {
			caller:  transfer{seed: 1, bytes: large, turn: sendsFirst},
			service: transfer{seed: 2, bytes: other, turn: answers},
		},
		"the service sends and ends its side, then the caller answers": {
			caller:  transfer{seed: 3, bytes: other, turn: answers},
			service: transfer{seed: 4, bytes: large, turn: sendsFirst},
		},
		"both send at once": {
			caller:  transfer{seed: 5, bytes: large, turn: atOnce},
			service: transfer{seed: 6, bytes: other, turn: atOnce},
		},
		"the caller sends nothing and ends its side": {
			caller:  transfer{seed: 7, bytes: 0, turn: sendsFirst},
			service: transfer{seed: 8, bytes: large, turn: answers},
		},
	} {
		t.Run(name, func(t *testing.T) {
			wantAtCaller, wantAtService := digestOf(c.service.seed, c.service.bytes), digestOf(c.caller.seed, c.caller.bytes)

			for _, how := range copies {
				atCaller, atService := carriedThrough(t, how.copy(t), c.caller, c.service)
				if atCaller.err != nil || atService.err != nil {
					t.Errorf("%s: the caller's reading ended with %v and the service's with %v, want the end of the stream at both",
						how.name, atCaller.err, atService.err)
				}
				if atCaller.bytes != c.service.bytes || atCaller.digest != wantAtCaller {
					t.Errorf("%s: the caller read %d bytes of the %d the service sent, or not the same ones", how.name, atCaller.bytes, c.service.bytes)
				}
				if atService.bytes != c.caller.bytes || atService.digest != wantAtService {
					t.Errorf("%s: the service read %d bytes of the %d the caller sent, or not the same ones", how.name, atService.bytes, c.caller.bytes)
				}
			}
		})
	}
}

// onward is a connection that is not the kernel's to copy, as a lease's
// onward connection is not: it is the node's. Without it io.Copy between
// two loopback sockets is done inside the kernel on Linux, which no lease
// is.
type onward struct{ net.Conn }

func (o onward) CloseWrite() error { return o.Conn.(*net.TCPConn).CloseWrite() }

// BenchmarkCopy is the throughput of pipe beside io.Copy's, one way over
// loopback: `go test -run '^$' -bench Copy ./internal/gateway`.
func BenchmarkCopy(b *testing.B) {
	const size = 256 << 20
	block := bytes.Repeat([]byte{0xa5}, 1<<20)

	for _, c := range []struct {
		name string
		copy func(caller, service net.Conn)
	}{
		{"io.Copy", copied},
		{"pipe", func(caller, service net.Conn) { pipe(caller, service, 10*time.Minute, func(stall) {}) }},
	} {
		b.Run(c.name, func(b *testing.B) {
			b.SetBytes(size)
			for b.Loop() {
				callersEnd, gatewaysCaller := benchPair(b)
				gatewaysService, servicesEnd := benchPair(b)

				done := make(chan struct{})
				go func() {
					defer close(done)
					c.copy(gatewaysCaller, onward{gatewaysService})
				}()
				go func() {
					for range size / len(block) {
						if _, err := callersEnd.Write(block); err != nil {
							return
						}
					}
					_ = callersEnd.(*net.TCPConn).CloseWrite()
				}()

				n, _ := io.Copy(io.Discard, servicesEnd)
				if n != size {
					b.Fatalf("%d bytes arrived of %d", n, size)
				}
				_ = servicesEnd.Close()
				_, _ = io.Copy(io.Discard, callersEnd)
				<-done
				for _, conn := range []net.Conn{callersEnd, gatewaysCaller, gatewaysService, servicesEnd} {
					_ = conn.Close()
				}
			}
		})
	}
}

func benchPair(b *testing.B) (near, far net.Conn) {
	b.Helper()

	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		b.Fatal(err)
	}
	defer listener.Close()

	accepted := make(chan net.Conn, 1)
	go func() {
		conn, _ := listener.Accept()
		accepted <- conn
	}()
	near, err = net.Dial("tcp", listener.Addr().String())
	if err != nil {
		b.Fatal(err)
	}
	return near, <-accepted
}

// A lease the gateway gives up is closed towards its service then, and not
// when the service next says something or the limit has passed again: with a
// service that neither takes nor says anything, the lease is over and its
// slot is back at once. The limit here is an hour, so that nothing else
// ends it.
func TestALeaseTheGatewayGivesUpIsClosedTowardsItsServiceThen(t *testing.T) {
	d := newDoor(t)
	d.lease.Silence = time.Hour
	d.open(acmeDatabase)

	var held *carried
	d.lease.mu.Lock()
	for c := range d.lease.leases {
		held = c
	}
	d.lease.mu.Unlock()
	if held == nil {
		t.Fatal("the gateway holds no lease, with one open")
	}

	d.lease.abandon(held, serviceTookNothing)
	settled(t, "the slot of a lease the gateway gave up comes back, with its service saying nothing", func() bool {
		return d.taken() == 0 && d.charged("acme") == 0
	})
	if said := d.log.String(); !strings.Contains(said, "the service took nothing of what its caller sent for 1h0m0s") {
		t.Errorf("the gateway did not say that it gave the lease up, and why; it said:\n%s", said)
	}
}

// told is a connection that keeps whether it was told that nothing more is
// coming, and that takes nothing if it is deaf.
type told struct {
	net.Conn
	deaf  bool
	ended atomic.Bool
}

func (c *told) CloseWrite() error {
	c.ended.Store(true)
	return c.Conn.(*net.TCPConn).CloseWrite()
}

func (c *told) Write(b []byte) (int, error) {
	if c.deaf {
		time.Sleep(testSilence / writeTries)
		return 0, deadline{}
	}
	return c.Conn.Write(b)
}

// Once the lease is given up neither end is told that nothing more is
// coming, whichever of the two is closed first: closing one ends the copy
// that was reading it, and that copy says nothing to the other.
func TestNeitherEndOfALeaseGivenUpIsToldTheOtherHasEnded(t *testing.T) {
	for name, want := range map[string]stall{
		"the caller takes nothing":  callerTookNothing,
		"the service takes nothing": serviceTookNothing,
	} {
		for _, first := range []string{"caller", "service"} {
			t.Run(name+", and the "+first+" is closed first", func(t *testing.T) {
				callersNear, callersFar := pair(t)
				servicesNear, servicesFar := pair(t)
				caller := &told{Conn: callersNear, deaf: want == callerTookNothing}
				service := &told{Conn: servicesNear, deaf: want == serviceTookNothing}

				sender := servicesFar
				if want == serviceTookNothing {
					sender = callersFar
				}
				if _, err := sender.Write([]byte("part")); err != nil {
					t.Fatal(err)
				}

				var why stall
				pipe(caller, service, testSilence, func(s stall) {
					why = s
					ends := []net.Conn{caller, service}
					if first == "service" {
						ends = []net.Conn{service, caller}
					}
					_ = ends[0].Close()
					// Long enough for the copy that was reading it to end.
					time.Sleep(200 * time.Millisecond)
					_ = ends[1].Close()
				})
				if why != want {
					t.Fatalf("the lease was given up for %v, want %v", why, want)
				}
				if caller.ended.Load() || service.ended.Load() {
					t.Errorf("after the lease was given up the caller was told nothing more is coming: %v, and the service: %v; want neither",
						caller.ended.Load(), service.ended.Load())
				}
			})
		}
	}
}
