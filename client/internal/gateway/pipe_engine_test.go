package gateway

import (
	"context"
	"io"
	"net"
	"net/netip"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
	"github.com/sho/6net/client/internal/undelivered"
)

// The same rules over a real node. A lease's onward connection is the
// node's and not the kernel's, and what its deadlines do to a read and to a
// write that has taken part of what it was given is the node's own: the
// tests in pipe_test.go, which dial onward over loopback, do not show it.

// engineSilence is the limit these tests give a lease. A connection inside a
// node takes longer to say anything than one over loopback.
const engineSilence = time.Second

// overANode is a lease door whose onward dial is a real node's, to a
// listener on another of the same node's addresses.
type overANode struct {
	t     *testing.T
	lease *Lease
	api   string
	log   *leaseLog

	mu  sync.Mutex
	far []net.Conn
}

func (o *overANode) farEnd(n int) net.Conn {
	o.t.Helper()
	var far net.Conn
	settled(o.t, "the service accepts the lease's onward connection", func() bool {
		o.mu.Lock()
		defer o.mu.Unlock()
		if len(o.far) < n {
			return false
		}
		far = o.far[n-1]
		return true
	})
	return far
}

func TestOverARealNodeALeaseIsNotHeldOpenByAnEndThatHasStopped(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 120*time.Second)
	defer cancel()

	const gatewaysAddress, servicesAddress = "fd06:6e7:0:1::1", "fd06:6e7:0:1::9"
	node := tsnodetest.GatewayNode(t, ctx, []string{gatewaysAddress, servicesAddress}, nil)
	defer node.Close()
	source, service := netip.MustParseAddr(gatewaysAddress), netip.MustParseAddr(servicesAddress)
	grants := []tsnode.Grant{{Org: leasedOrg, Address: source}, {Org: leasedOrg, Address: service}}
	node.SetGrants(grants)

	listener, err := node.Listen(service, leasedPort)
	if err != nil {
		t.Fatalf("listening on the node as the service: %v", err)
	}
	defer listener.Close()

	o := &overANode{t: t, log: &leaseLog{}}
	go func() {
		for {
			conn, err := listener.Accept()
			if err != nil {
				return
			}
			t.Cleanup(func() { conn.Close() })
			o.mu.Lock()
			o.far = append(o.far, conn)
			o.mu.Unlock()
		}
	}()

	// The onward connections are in a record, as those of a gateway's node are:
	// the record knows whether the gateway had ended a connection's side.
	recorded := tsnode.Seamed(node.DialBound, nil, tsnode.Options{})
	defer recorded.Close()
	recorded.SetGrants(grants)

	directory := stubDirectory{target: Target{Org: leasedOrg, Source: source, Dest: netip.AddrPortFrom(service, leasedPort)}}
	o.lease = NewLease([][]byte{testSecret}, directory, recorded.DialBound, o.log.logf)
	o.lease.Silence = engineSilence
	o.api = leaseAPI(t, o.lease).URL
	c := &carrying{t: t, lease: o.lease, log: o.log, api: o.api}

	// open is a lease with a line gone each way, and the gateway's log from
	// then on.
	leases := 0
	open := func(t *testing.T) (caller, far net.Conn, said func() string) {
		t.Helper()
		caller = c.connected(c.asked())
		leases++
		far = o.farEnd(leases)
		flows(t, caller, far)
		before := len(o.log.String())
		return caller, far, func() string { return o.log.String()[before:] }
	}
	back := func(t *testing.T) {
		t.Helper()
		settled(t, "the slot of a lease that is over comes back", func() bool { return o.lease.slotsTaken() == 0 })
	}

	t.Run("a service that says nothing after its caller's side has ended", func(t *testing.T) {
		caller, _, said := open(t)

		began := time.Now()
		_ = caller.(*net.TCPConn).CloseWrite()
		if reset, err := readsAReset(caller, 20*time.Second); !reset {
			t.Errorf("the caller read %v, want an error that is not the end of the stream", err)
		}
		if took := time.Since(began); took < engineSilence || took > engineSilence+10*time.Second {
			t.Errorf("the lease was closed %s after its caller's side ended, want the limit of %s", took.Round(time.Millisecond), engineSilence)
		}
		back(t)
		if said := said(); !strings.Contains(said, "its caller had ended its side, and the service said nothing for "+engineSilence.String()) {
			t.Errorf("the gateway did not say why it closed the lease:\n%s", said)
		}
	})

	t.Run("a service that goes on answering", func(t *testing.T) {
		caller, far, said := open(t)
		_ = caller.(*net.TCPConn).CloseWrite()

		const sent = 12
		go func() {
			for range sent {
				time.Sleep(engineSilence / 3)
				if _, err := far.Write([]byte{'.'}); err != nil {
					return
				}
			}
			_ = far.Close()
		}()

		_ = caller.SetReadDeadline(time.Now().Add(60 * time.Second))
		answer, err := io.ReadAll(caller)
		if err != nil || len(answer) != sent {
			t.Fatalf("the caller read %d of %d bytes of a slow answer and then %v, want all of it and the end of the stream", len(answer), sent, err)
		}
		back(t)
		if said := said(); strings.Contains(said, "gateway: closed") {
			t.Errorf("the gateway closed a lease whose service was answering:\n%s", said)
		}
	})

	t.Run("a service that takes nothing of what its caller sends", func(t *testing.T) {
		caller, _, said := open(t)

		sent := floods(caller)
		back(t)
		if said := said(); !strings.Contains(said, "the service took nothing of what its caller sent for "+engineSilence.String()) {
			t.Errorf("the gateway did not say why it closed the lease:\n%s", said)
		}
		if sent.Load() == 0 {
			t.Error("nothing was sent, so nothing was waiting to be taken")
		}
	})

	t.Run("a caller that takes nothing of what the service sends", func(t *testing.T) {
		_, far, said := open(t)

		sent := floods(far)
		back(t)
		if said := said(); !strings.Contains(said, "its caller took nothing of what the service sent for "+engineSilence.String()) {
			t.Errorf("the gateway did not say why it closed the lease:\n%s", said)
		}
		if sent.Load() == 0 {
			t.Error("nothing was sent, so nothing was waiting to be taken")
		}
	})

	// The node's own stack wakes a write that is waiting only when half of
	// what it holds for the service has gone. A service that takes less than
	// that in a limit is still taking.
	t.Run("a service that takes slowly what its caller sends", func(t *testing.T) {
		caller, far, said := open(t)

		sent := floods(caller)
		var took int64
		little := make([]byte, 32<<10)
		for range 16 {
			time.Sleep(engineSilence / 4)
			_ = far.SetReadDeadline(time.Now().Add(5 * time.Second))
			n, err := io.ReadFull(far, little)
			took += int64(n)
			if err != nil {
				t.Fatalf("the slow service's reading ended with %v after %d bytes; the gateway said:\n%s", err, took, said())
			}
		}
		if said := said(); strings.Contains(said, "gateway: closed") {
			t.Errorf("the gateway closed a lease whose service was taking what was sent, slowly:\n%s", said)
		}
		if sent.Load() <= took {
			t.Errorf("%d bytes were sent and %d taken: the service was not behind, so nothing was waiting", sent.Load(), took)
		}

		// Over, so that the next lease is the only one.
		_ = caller.Close()
		_ = far.Close()
		back(t)
	})

	// upstream is the gateway's connection to the service of the one lease
	// there is.
	upstream := func(t *testing.T) (*carried, net.Conn) {
		t.Helper()
		o.lease.mu.Lock()
		defer o.lease.mu.Unlock()
		for held := range o.lease.leases {
			if held.upstream != nil {
				return held, held.upstream
			}
		}
		t.Fatal("the gateway holds no lease with a service")
		return nil, nil
	}

	// What a lease leaves behind when the gateway gives it up: nothing is
	// queued at the gateway, and the service, when it reads again, reads an
	// error after what had reached it, and not the end of a stream its
	// caller did not end or that it was not given all of.
	for name, c := range map[string]struct {
		send func(t *testing.T, caller, far net.Conn)
		// queues says the service is behind, with something queued for it.
		queues bool
	}{
		"its service stopped reading what its caller is still sending": {
			send: func(_ *testing.T, caller, _ net.Conn) { floods(caller) }, queues: true,
		},
		"its service stopped reading what its caller sent before it ended its side": {
			send: func(t *testing.T, caller, _ net.Conn) {
				sendsUntilFull(t, caller)
				_ = caller.(*net.TCPConn).CloseWrite()
			}, queues: true,
		},
		"its caller stopped reading what its service sent": {
			send: func(t *testing.T, _, far net.Conn) { sendsUntilFull(t, far) },
		},
	} {
		t.Run("a lease that is given up: "+name, func(t *testing.T) {
			caller, far, _ := open(t)
			_, conn := upstream(t)
			queued := tsnodetest.Queued(t, conn)

			c.send(t, caller, far)
			if c.queues {
				settled(t, "the gateway has a megabyte queued for the service", func() bool { return queued() >= 1<<20 })
			}
			back(t)
			settled(t, "nothing is queued for the service of a lease that is over", func() bool { return queued() == 0 })

			_ = far.SetReadDeadline(time.Now().Add(10 * time.Second))
			got, err := io.Copy(io.Discard, far)
			if err == nil || timedOut(err) {
				t.Errorf("the service read %d bytes and then %v (nil is the end of the stream), want a reset", got, err)
			}
			_ = far.Close()
			_ = caller.Close()
		})
	}

	// A service that hangs up with something it has not read hangs up with a
	// reset, which the gateway's two copies meet at once: one is reading the
	// service and the other is waiting to write to it. Whichever is told, a
	// caller whose answer had not ended is reset, and one whose answer had
	// reads all of it and its end.
	for name, ended := range map[string]bool{
		"partway through its answer": false,
		"after its answer":           true,
	} {
		t.Run("a service that breaks "+name, func(t *testing.T) {
			for range 5 {
				caller, far, said := open(t)
				sendsUntilFull(t, caller)
				if _, err := far.Write([]byte("answer")); err != nil {
					t.Fatal(err)
				}
				if ended {
					_ = far.(interface{ CloseWrite() error }).CloseWrite()
				}
				_ = far.Close()

				_ = caller.SetReadDeadline(time.Now().Add(10 * time.Second))
				got, err := io.ReadAll(caller)
				if string(got) != "answer" {
					t.Errorf("the caller read %q, want what the service sent", got)
				}
				if ended && err != nil {
					t.Errorf("the reading of an answer that ended ended with %v", err)
				}
				if !ended && (err == nil || timedOut(err)) {
					t.Errorf("the reading of an answer that was cut ended with %v (nil is the end of the stream), want a reset", err)
				}
				_ = caller.Close()
				back(t)
				if said := said(); strings.Contains(said, "gateway: closed") {
					t.Errorf("the gateway closed a lease whose ends had ended it:\n%s", said)
				}
			}
		})
	}

	t.Run("a caller that breaks", func(t *testing.T) {
		caller, far, _ := open(t)
		sends(t, caller, "part of a request")
		arrives(t, far, "part")
		breaks(t, caller)
		readsPart(t, "service", far, " of a request")
		_ = far.Close()
		back(t)
	})

	// Where its caller ended its side, or the gateway stops, the service reads
	// the end of the stream.
	for name, ends := range map[string]func(caller net.Conn, held *carried){
		"its caller ended its side": func(caller net.Conn, _ *carried) { _ = caller.(*net.TCPConn).CloseWrite() },
		"the gateway stops":         func(_ net.Conn, held *carried) { o.lease.sever(held, net.Conn.Close) },
	} {
		t.Run("a service reads the end of the stream: "+name, func(t *testing.T) {
			caller, far, _ := open(t)
			held, _ := upstream(t)
			ends(caller, held)

			_ = far.SetReadDeadline(time.Now().Add(10 * time.Second))
			if got, err := io.Copy(io.Discard, far); got != 0 || err != nil {
				t.Errorf("the service read %d bytes and then %v, want the end of the stream", got, err)
			}
			if strings.Contains(name, "stops") {
				readsPart(t, "caller", caller, "")
			}
			_ = far.Close()
			_ = caller.Close()
			back(t)
		})
	}

	// leaves has the caller of a lease send its service a request its system
	// has no room for all of, so that the rest is queued at the gateway. All
	// of it fits in what the node takes for a service that does not read, so
	// none is left waiting for the gateway to take it. It answers what is
	// queued.
	const request = 1 << 20
	leaves := func(t *testing.T, caller net.Conn) (queued func() int) {
		t.Helper()
		_, conn := upstream(t)
		queued = tsnodetest.Queued(t, conn)
		_ = caller.SetWriteDeadline(time.Now().Add(10 * time.Second))
		if _, err := caller.Write(make([]byte, request)); err != nil {
			t.Fatalf("the caller's sending ended with %v", err)
		}
		settled(t, "a good part of the request is queued at the gateway", func() bool { return queued() >= request/4 })
		return queued
	}
	// callerEnds ends the caller's side, and returns once the gateway has
	// passed that on, and so has taken all that came before it.
	callerEnds := func(t *testing.T, caller net.Conn) {
		t.Helper()
		_, conn := upstream(t)
		ended := tsnodetest.Ended(t, conn)
		_ = caller.(*net.TCPConn).CloseWrite()
		settled(t, "the gateway ends its side towards the service", ended)
	}
	// whole fails the test unless the service reads all that was sent and its
	// end.
	whole := func(t *testing.T, far net.Conn) {
		t.Helper()
		_ = far.SetReadDeadline(time.Now().Add(20 * time.Second))
		if got, err := io.Copy(io.Discard, far); got != request || err != nil {
			t.Errorf("the service read %d of %d bytes and then %v, want all of them and the end of the stream", got, request, err)
		}
	}
	// parted fails the test unless the service reads part of it and an error.
	parted := func(t *testing.T, far net.Conn) {
		t.Helper()
		_ = far.SetReadDeadline(time.Now().Add(20 * time.Second))
		if got, err := io.Copy(io.Discard, far); err == nil || timedOut(err) || got >= request {
			t.Errorf("the service read %d of %d bytes and then %v (nil is the end of the stream), want part of them and a reset", got, request, err)
		}
	}

	// Both ends have ended their sides, and the service has not read all of
	// its request. The lease is not over until it has, or has taken none of
	// it for the limit. Whose end is first is not the same to the node's
	// stack, which keeps a connection that ended its own side first for a
	// while after both have ended.
	for name, c := range map[string]struct{ reads, callerFirst bool }{
		"and does not read the rest":                               {},
		"and does not read the rest, its caller ending first":      {callerFirst: true},
		"and reads the rest in good time":                          {reads: true},
		"and reads the rest in good time, its caller ending first": {reads: true, callerFirst: true},
	} {
		reads := c.reads
		t.Run("a service that answers before it has read its request "+name, func(t *testing.T) {
			caller, far, said := open(t)
			queued := leaves(t, caller)
			answers := func() {
				_ = far.(interface{ CloseWrite() error }).CloseWrite()
				_ = caller.SetReadDeadline(time.Now().Add(10 * time.Second))
				if got, err := io.Copy(io.Discard, caller); got != 0 || err != nil {
					t.Errorf("the caller read %d bytes and then %v, want the end of its answer", got, err)
				}
			}
			if c.callerFirst {
				callerEnds(t, caller)
				answers()
			} else {
				answers()
				callerEnds(t, caller)
			}
			if taken := o.lease.slotsTaken(); taken != 1 || queued() == 0 {
				t.Errorf("%d slots are taken with %d bytes queued, want the lease to hold its slot while something is", taken, queued())
			}

			if reads {
				whole(t, far)
			}
			back(t)
			if left := queued(); left != 0 {
				t.Errorf("%d bytes are queued for the service of a lease that is over", left)
			}
			const line = "the service took nothing of what its caller sent for "
			if said := said(); strings.Contains(said, line) == reads {
				t.Errorf("the gateway said, of a service that read the rest (%t):\n%s", reads, said)
			}
			if !reads {
				parted(t, far)
			}
		})
	}

	// What a caller sent before it ended its side is whole, though its
	// connection breaks while its service is still answering.
	t.Run("a caller that ends its side and breaks while it is answered", func(t *testing.T) {
		caller, far, _ := open(t)
		leaves(t, caller)
		callerEnds(t, caller)
		// The caller reads none of it, so some of it is waiting at the gateway
		// when the caller breaks.
		sendsUntilFull(t, far)
		breaks(t, caller)
		time.Sleep(engineSilence / 4)

		_ = far.SetReadDeadline(time.Now().Add(20 * time.Second))
		if got, err := io.CopyN(io.Discard, far, request); err != nil {
			t.Errorf("the service read %d of the %d bytes of a request that had ended, and then %v", got, request, err)
		}
		back(t)
	})

	// What an end sent before it broke is delivered: at the caller, where it is
	// queued on the kernel's connection, and at the service, on the node's.
	t.Run("a service that breaks with its answer still queued", func(t *testing.T) {
		o.lease.Silence = time.Minute
		defer func() { o.lease.Silence = engineSilence }()
		caller, far, _ := open(t)
		_ = caller.(*net.TCPConn).SetReadBuffer(32 << 10)
		_ = c.held().Conn.(*net.TCPConn).SetWriteBuffer(1 << 20)
		answer := tooLong()
		_ = far.SetWriteDeadline(time.Now().Add(20 * time.Second))
		sends(t, far, answer)
		// What its own system has not passed on is lost with it.
		if !undelivered.Wait(far, 20*time.Second, time.Time{}, nil) {
			t.Fatal("the answer never left the service")
		}
		reset(far)
		time.Sleep(engineSilence / 4)

		readsCut(t, "caller", caller, answer, false)
		back(t)
	})

	// The caller had ended its side, so nobody reads it, and it is gone with its
	// answer unread when the service breaks.
	t.Run("a caller that is gone when its service breaks", func(t *testing.T) {
		o.lease.Silence = time.Minute
		defer func() { o.lease.Silence = engineSilence }()
		caller, far, _ := open(t)
		_ = caller.(*net.TCPConn).SetReadBuffer(32 << 10)
		toCaller := c.held().Conn.(*net.TCPConn)
		_ = toCaller.SetWriteBuffer(1 << 20)
		callerEnds(t, caller)
		_ = far.SetWriteDeadline(time.Now().Add(20 * time.Second))
		sends(t, far, tooLong())
		if !undelivered.Wait(far, 20*time.Second, time.Time{}, nil) {
			t.Fatal("the answer never left the service")
		}
		_ = caller.Close()
		reset(far)
		back(t)
	})

	t.Run("a caller that breaks with its request still queued", func(t *testing.T) {
		o.lease.Silence = time.Minute
		defer func() { o.lease.Silence = engineSilence }()
		caller, far, _ := open(t)
		leaves(t, caller)
		if !undelivered.Wait(caller, 10*time.Second, time.Time{}, nil) {
			t.Fatal("the gateway's system did not take the request")
		}
		breaks(t, caller)
		time.Sleep(engineSilence / 4)

		_ = far.SetReadDeadline(time.Now().Add(20 * time.Second))
		if got, err := io.Copy(io.Discard, far); got != request || err == nil || timedOut(err) {
			t.Errorf("the service read %d of %d bytes and then %v (nil is the end of the stream), want all of them and a reset", got, request, err)
		}
		back(t)
	})

	// A service that is withdrawn is reset where its caller had not ended its
	// side, and nothing that was queued for it is kept. Its caller is reset
	// too.
	t.Run("a lease that is withdrawn partway through its request", func(t *testing.T) {
		caller, far, _ := open(t)
		queued := leaves(t, caller)
		held, _ := upstream(t)
		o.lease.sever(held, cut)
		if left := queued(); left != 0 {
			t.Errorf("%d bytes are queued for a service that was withdrawn", left)
		}
		parted(t, far)
		readsPart(t, "caller", caller, "")
		back(t)
	})

	// A gateway that stops keeps what is queued for a service that reads, and
	// the end of the stream comes after it.
	t.Run("a lease that is closed at a stop partway through its request", func(t *testing.T) {
		caller, far, _ := open(t)
		queued := leaves(t, caller)
		held, _ := upstream(t)
		left := queued()
		o.lease.sever(held, net.Conn.Close)
		_ = far.SetReadDeadline(time.Now().Add(20 * time.Second))
		if got, err := io.Copy(io.Discard, far); got < int64(left) || err != nil {
			t.Errorf("the service read %d bytes and then %v, want the %d that were queued for it at least and the end of the stream", got, err, left)
		}
		readsPart(t, "caller", caller, "")
		back(t)
	})

	// The request of a caller that had ended its side is whole, and its
	// service is given it though it is withdrawn. A withdrawal does not wait
	// for its service, and what is queued for one that does not read is not
	// kept past the limit.
	t.Run("a lease that is withdrawn after its request", func(t *testing.T) {
		caller, far, _ := open(t)
		leaves(t, caller)
		callerEnds(t, caller)
		held, _ := upstream(t)
		o.lease.sever(held, cut)
		whole(t, far)
		back(t)
	})

	t.Run("a lease that is withdrawn after its request, its service not reading", func(t *testing.T) {
		caller, far, _ := open(t)
		queued := leaves(t, caller)
		callerEnds(t, caller)
		held, _ := upstream(t)
		o.lease.sever(held, cut)
		settled(t, "the slot of a lease that was withdrawn comes back", func() bool { return o.lease.slotsTaken() == 0 })
		if queued() == 0 {
			t.Error("nothing was queued when the slot came back, so this did not show that it is not waited for")
		}
		settled(t, "nothing is queued for a service that does not read", func() bool { return queued() == 0 })
		parted(t, far)
	})

	t.Run("a lease that is idle with its caller there", func(t *testing.T) {
		caller, far, said := open(t)

		time.Sleep(3 * engineSilence)
		flows(t, caller, far)
		if said := said(); strings.Contains(said, "gateway: closed") {
			t.Errorf("the gateway closed a lease whose caller had not ended its side:\n%s", said)
		}

		// Over, so that the next lease is the only one.
		_ = caller.Close()
		_ = far.Close()
		back(t)
	})

	t.Run("a large answer after the caller's side has ended", func(t *testing.T) {
		caller, far, said := open(t)
		_ = caller.(*net.TCPConn).CloseWrite()

		const size = 8 << 20
		want := digestOf(9, size)
		go func() {
			_, _ = io.Copy(far, stream(9, size))
			_ = far.Close()
		}()

		got := transfer{turn: answers}.runs(caller)
		if got.err != nil || got.bytes != size || got.digest != want {
			t.Fatalf("the caller read %d bytes of an answer of %d and then %v, or not the same ones", got.bytes, size, got.err)
		}
		back(t)
		if said := said(); strings.Contains(said, "gateway: closed") {
			t.Errorf("the gateway closed a lease whose service was answering:\n%s", said)
		}
	})

	// Last, for no lease is made once the gateway has begun to stop. A lease
	// that waits for its service is open still, and the stop closes it and
	// does not wait. Its service has the rest for as long as the node is up.
	t.Run("a gateway that stops with something queued", func(t *testing.T) {
		o.lease.Silence = time.Minute // so that no limit ends it first
		caller, far, _ := open(t)
		queued := leaves(t, caller)
		callerEnds(t, caller)
		_ = far.(interface{ CloseWrite() error }).CloseWrite()
		_ = caller.SetReadDeadline(time.Now().Add(10 * time.Second))
		if got, err := io.Copy(io.Discard, caller); got != 0 || err != nil {
			t.Errorf("the caller read %d bytes and then %v, want the end of its answer", got, err)
		}

		if closed := o.lease.Stop(); closed != 1 {
			t.Errorf("the stop closed %d leases, want the one that waits for its service", closed)
		}
		back(t)
		if queued() == 0 {
			t.Error("nothing was queued when the slot came back, so this did not show that it is not waited for")
		}
		whole(t, far)
	})
}

// sendsUntilFull writes to conn until nothing more is taken for a while.
func sendsUntilFull(t *testing.T, conn net.Conn) {
	t.Helper()
	chunk := make([]byte, 64<<10)
	for {
		_ = conn.SetWriteDeadline(time.Now().Add(engineSilence / 4))
		if _, err := conn.Write(chunk); err != nil {
			if !timedOut(err) {
				t.Fatalf("filling the connection: %v", err)
			}
			_ = conn.SetWriteDeadline(time.Time{})
			return
		}
	}
}
