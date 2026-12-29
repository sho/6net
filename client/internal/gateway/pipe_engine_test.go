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
	node.SetGrants([]tsnode.Grant{{Org: leasedOrg, Address: source}, {Org: leasedOrg, Address: service}})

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

	directory := stubDirectory{target: Target{Org: leasedOrg, Source: source, Dest: netip.AddrPortFrom(service, leasedPort)}}
	o.lease = NewLease([][]byte{testSecret}, directory, node.DialBound, o.log.logf)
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
}
