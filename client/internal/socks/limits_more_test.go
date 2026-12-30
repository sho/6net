package socks

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/carry"
)

// A dial has five seconds, and none once the proxy is closed.
func TestADialHasFiveSecondsAndEndsWithTheProxy(t *testing.T) {
	had := make(chan time.Duration, 1)
	proxy, err := Start(Spec{Network: "tcp", Address: "127.0.0.1:0"}, func(ctx context.Context, _ netip.AddrPort) (net.Conn, error) {
		until, ok := ctx.Deadline()
		if !ok {
			until = time.Now().Add(time.Hour)
		}
		had <- time.Until(until)
		<-ctx.Done()
		return nil, ctx.Err()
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
	if got := <-had; got <= 4*time.Second || got > 5*time.Second {
		t.Errorf("a dial has %s, want five seconds", got)
	}
	began := time.Now()
	proxy.Close()
	if took := time.Since(began); took >= closing {
		t.Errorf("the proxy took %s to close with a dial under way", took)
	}
}

// A client that is still asking when the proxy is closed is not one that failed.
func TestNothingIsLoggedOfAClientThatAsksWhenItIsClosed(t *testing.T) {
	log := &lines{}
	proxy, err := Start(Spec{Network: "tcp", Address: "127.0.0.1:0"}, (&overlay{}).dial, log.logf)
	if err != nil {
		t.Fatal(err)
	}
	if err := greet(silent(t, fmt.Sprintf("127.0.0.1:%d", proxy.Port())), ""); err != nil {
		t.Fatal(err)
	}
	before := log.all()
	proxy.Close()
	if after := log.all(); after != before {
		t.Errorf("when it closed the log went from\n%s\nto\n%s", before, after)
	}
}

// Once one side has finished, a program has no more than the linger, and a peer
// may take longer than that to answer.
func TestOnceOneSideHasFinishedTheOtherHasItsOwnLimit(t *testing.T) {
	node := newPeers(t)
	proxy, err := serve(Spec{Network: "tcp", Address: "127.0.0.1:0"}, node.dial, nil,
		limits{most: MaxConnections, handshake: HandshakeTimeout, linger: 300 * time.Millisecond})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(proxy.Close)
	address := fmt.Sprintf("127.0.0.1:%d", proxy.Port())

	program, err := through(t, "tcp", address, "", peer)
	if err != nil {
		t.Fatal(err)
	}
	far := <-node.far
	_ = program.(*net.TCPConn).CloseWrite()
	time.Sleep(time.Second)
	tell(t, far, "a late answer")
	_ = far.Close()
	if got, err := ends(t, program); err != nil || got != "a late answer" {
		t.Errorf("a program that had finished read %q, %v", got, err)
	}

	if _, err = through(t, "tcp", address, "", peer); err != nil {
		t.Fatal(err)
	}
	far = <-node.far
	_ = far.CloseWrite()
	began := time.Now()
	got, err := ends(t, far)
	if took := time.Since(began); err == nil || errors.Is(err, net.ErrClosed) || took > 5*time.Second {
		t.Errorf("a peer that had finished read %q and then %v after %s, want a reset", got, err, took)
	}
}

// A program that goes on sending after its peer has finished has the time that
// carry gives such a side.
func TestAProxyThatIsStartedHasTheUsualLinger(t *testing.T) {
	proxy, err := Start(Spec{Network: "tcp", Address: "127.0.0.1:0"}, newPeers(t).dial, nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(proxy.Close)
	if proxy.limits.linger != carry.Linger {
		t.Errorf("it has %s, want %s", proxy.limits.linger, carry.Linger)
	}
}
