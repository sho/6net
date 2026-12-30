package egress

import (
	"context"
	"net"
	"net/netip"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
	"github.com/sho/6net/client/internal/undelivered"
	"github.com/sho/6net/client/internal/undelivered/undeliveredtest"
)

func breaks(t *testing.T, conn net.Conn) {
	t.Helper()
	_ = conn.(*net.TCPConn).SetLinger(0)
	_ = conn.Close()
}

// finishes ends what conn sends, and waits until the host has been told.
func finishes(t *testing.T, conn net.Conn, host net.Conn) {
	t.Helper()
	if err := conn.(interface{ CloseWrite() error }).CloseWrite(); err != nil {
		t.Fatal(err)
	}
	if got, err := heard(t, host); got != "" || err != nil {
		t.Fatalf("the host read %q and then %v, want the end", got, err)
	}
}

// A program behind the proxy that has finished sending and is then gone gives
// its tunnel's place back at the relay, though its host says nothing. One that
// waits to be answered keeps its tunnel, and has its answer.
func TestAProgramThatIsGoneGivesItsPlaceAtTheRelayBackAndOneThatWaitsKeepsIt(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 2*time.Minute)
	defer cancel()
	at, from := netip.MustParseAddr("fd06:6e7:0:1::a"), netip.MustParseAddr("fd06:6e7:0:1::b")
	relay, client, _ := tsnodetest.Pair(t, ctx, at, from)
	client.SetGrants([]tsnode.Grant{{Org: "acme", Address: from}})
	ln, err := relay.Listen(at, 8443)
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	e := newExit(t, 1, 1)
	e.Relay.Peers = fakePeers{from}
	go e.Serve(ln)
	proxy, dial := behind(t, func(ctx context.Context) (net.Conn, error) {
		return client.DialInOrg(ctx, netip.AddrPortFrom(at, 8443))
	})
	proxy.DialTimeout = 30 * time.Second

	for name, goes := range map[string]func(*testing.T, net.Conn){
		"it breaks":   breaks,
		"it hangs up": undeliveredtest.HangsUp,
		"it waits":    nil,
	} {
		t.Run(name, func(t *testing.T) {
			program, host := e.tunnel(dial)
			finishes(t, program, host)
			t.Cleanup(func() {
				_ = program.SetLinger(0)
				_ = program.Close()
				eventually(t, "the place, for the next program", func() bool { all, _ := e.taken(); return all == 0 })
			})
			if goes != nil {
				goes(t, program)
				eventually(t, "the place of a program that is gone", func() bool { all, _ := e.taken(); return all == 0 })
				return
			}
			// It is asked, and looked at, several times at both ends.
			time.Sleep(3*undelivered.Often + undelivered.Often/2)
			if all, _ := e.taken(); all != 1 {
				t.Fatalf("%d places are taken by a program that waits, want 1", all)
			}
			say(t, host, "a late answer")
			_ = host.Close()
			if got, err := heard(t, program); err != nil || got != "a late answer" {
				t.Errorf("a program that waited read %q and then %v", got, err)
			}
			eventually(t, "the place of a tunnel that is over", func() bool { all, _ := e.taken(); return all == 0 })
		})
	}
}

// The relay looks for itself, whoever its client is, and one with an interface
// of its own has the system's connections.
func TestAClientThatFinishedAndIsGoneGivesItsPlaceBack(t *testing.T) {
	e := newExit(t, 1, 1)
	client, host := e.open(clientAt(0))
	finishes(t, client, host)
	time.Sleep(undelivered.Often + undelivered.Often/2)
	if all, _ := e.taken(); all != 1 {
		t.Fatalf("%d places are taken by a client that waits, want 1", all)
	}
	breaks(t, client)
	eventually(t, "the place of a client that is gone", func() bool { all, _ := e.taken(); return all == 0 })
	e.nothingTaken("once its client is gone")
}

// toRelay is the proxy's connection to a relay, whose node holds queued bytes for
// it. It says when its stream was ended, and when it was reset.
type toRelay struct {
	*net.TCPConn
	queued       atomic.Int64
	ended, reset chan struct{}
	once         sync.Once
}

func (c *toRelay) Queued() (int64, bool) { return c.queued.Load(), true }

func (c *toRelay) CloseWrite() error {
	defer close(c.ended)
	return c.TCPConn.CloseWrite()
}

func (c *toRelay) Reset() error {
	c.once.Do(func() { close(c.reset) })
	_ = c.SetLinger(0)
	return c.TCPConn.Close()
}

// What a program said before it went is the relay's before its connection is
// reset, however long the relay is about it.
func TestTheRelayHasWhatAProgramSaidBeforeItWent(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	conn := &toRelay{ended: make(chan struct{}), reset: make(chan struct{})}
	conn.queued.Store(1000)
	_, dial := behind(t, func(context.Context) (net.Conn, error) {
		up, err := net.Dial("tcp", ln.Addr().String())
		if err != nil {
			return nil, err
		}
		conn.TCPConn = up.(*net.TCPConn)
		return conn, nil
	})
	program := dial()
	say(t, program, asks)
	relay, err := ln.Accept()
	if err != nil {
		t.Fatal(err)
	}
	defer relay.Close()
	_ = program.CloseWrite()
	select {
	case <-conn.ended:
	case <-time.After(20 * time.Second):
		t.Fatal("the proxy never ended the relay's stream")
	}
	breaks(t, program)
	select {
	case <-conn.reset:
		t.Fatal("the relay was reset while its node had something to come")
	case <-time.After(2*undelivered.Often + undelivered.Often/2):
	}
	conn.queued.Store(0)
	select {
	case <-conn.reset:
	case <-time.After(20 * time.Second):
		t.Error("the relay was not told that the program is gone")
	}
}
