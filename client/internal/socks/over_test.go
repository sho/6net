package socks

import (
	"context"
	"fmt"
	"net"
	"net/netip"
	"slices"
	"sync"
	"testing"
	"time"
)

// Once a connection is over nothing of the proxy goes on for it, though its
// program had finished sending and was asked after.
func TestNothingGoesOnForAConnectionThatIsOver(t *testing.T) {
	onEach(t, func(t *testing.T, node *peers, proxy *Proxy, network, address string) {
		program, err := through(t, network, address, "", peer)
		if err != nil {
			t.Fatal(err)
		}
		far := <-node.far
		finishes(t, proxy, program, far)
		tell(t, far, "an answer")
		_ = far.Close()
		if got, err := ends(t, program); err != nil || got != "an answer" {
			t.Fatalf("the program read %q, %v", got, err)
		}
		_ = program.Close()
		over := make(chan struct{})
		go func() { proxy.each.Wait(); close(over) }()
		select {
		case <-over:
		case <-time.After(5 * time.Second):
			t.Error("something goes on for a connection that is over")
		}
	})
}

// reached is a peer that is closed upon as soon as it has been reached: then is
// called when it is first asked for its address.
type reached struct {
	*net.TCPConn
	then func()
}

func (c reached) LocalAddr() net.Addr {
	c.then()
	return c.TCPConn.LocalAddr()
}

// A peer that is reached as the proxy is closed is told, and so is the program.
func TestAPeerReachedAsItIsClosedIsTold(t *testing.T) {
	node := newPeers(t)
	var proxy *Proxy
	closed := make(chan struct{})
	proxy, err := Start(Spec{Network: "tcp", Address: "127.0.0.1:0"}, func(ctx context.Context, dst netip.AddrPort) (net.Conn, error) {
		conn, err := node.dial(ctx, dst)
		if err != nil {
			return nil, err
		}
		return reached{conn.(*net.TCPConn), sync.OnceFunc(func() {
			go func() { proxy.Close(); close(closed) }()
			<-proxy.life.Done()
		})}, nil
	}, nil)
	if err != nil {
		t.Fatal(err)
	}
	program := silent(t, fmt.Sprintf("127.0.0.1:%d", proxy.Port()))
	if err := greet(program, ""); err != nil {
		t.Fatal(err)
	}
	request, _ := asking(peer)
	tell(t, program, string(request))
	if got, err := ends(t, <-node.far); err == nil || got != "" {
		t.Errorf("the peer read %q and then %v, want a reset", got, err)
	}
	if _, err := ends(t, program); err == nil {
		t.Error("the program read the end of a stream, want a reset")
	}
	<-closed
}

// It is closed once everything it has ended is over: a dial that ends a little
// after it is told to, with a peer, has that peer told first.
func TestClosingItWaitsForADialThatIsEnding(t *testing.T) {
	node := newPeers(t)
	dialling := make(chan struct{})
	var mu sync.Mutex
	var told time.Time
	proxy, err := Start(Spec{Network: "tcp", Address: "127.0.0.1:0"}, func(ctx context.Context, dst netip.AddrPort) (net.Conn, error) {
		conn, err := node.dial(context.Background(), dst)
		if err != nil {
			return nil, err
		}
		close(dialling)
		<-ctx.Done()
		time.Sleep(300 * time.Millisecond)
		return resets{conn.(*net.TCPConn), func() {
			mu.Lock()
			defer mu.Unlock()
			told = time.Now()
		}}, nil
	}, nil)
	if err != nil {
		t.Fatal(err)
	}
	program := silent(t, fmt.Sprintf("127.0.0.1:%d", proxy.Port()))
	if err := greet(program, ""); err != nil {
		t.Fatal(err)
	}
	request, _ := asking(peer)
	tell(t, program, string(request))
	<-dialling
	proxy.Close()
	mu.Lock()
	defer mu.Unlock()
	if told.IsZero() {
		t.Error("it was closed before the peer of a dial that was ending had been told")
	}
}

// The sixteen are told together, the oldest first: one at a time a full proxy
// would hold up the client's stop.
func TestClosingItTellsSixteenTogetherAndTheOldestFirst(t *testing.T) {
	node := newPeers(t)
	var mu sync.Mutex
	var told []int
	next := 0
	proxy, err := Start(Spec{Network: "tcp", Address: "127.0.0.1:0"}, func(ctx context.Context, dst netip.AddrPort) (net.Conn, error) {
		conn, err := node.dial(ctx, dst)
		if err != nil {
			return nil, err
		}
		mu.Lock()
		defer mu.Unlock()
		which := next
		next++
		return resets{conn.(*net.TCPConn), func() {
			mu.Lock()
			defer mu.Unlock()
			told = append(told, which)
		}}, nil
	}, nil)
	if err != nil {
		t.Fatal(err)
	}
	for range 32 {
		if _, err := through(t, "tcp", fmt.Sprintf("127.0.0.1:%d", proxy.Port()), "", peer); err != nil {
			t.Fatal(err)
		}
		<-node.far
	}
	began := time.Now()
	proxy.Close()
	if took := time.Since(began); took > time.Second {
		t.Errorf("it took %s to tell 32 peers, want two pauses", took)
	}
	mu.Lock()
	defer mu.Unlock()
	if len(told) != 32 {
		t.Fatalf("%d peers were told, want 32", len(told))
	}
	if slices.Max(told[:16]) > 15 {
		t.Errorf("the first told are %v, want the sixteen that are oldest", told[:16])
	}
}
