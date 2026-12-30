package egress

import (
	"context"
	"io"
	"net"
	"net/netip"
	"strings"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
)

// The figures the README gives, on a relay nobody set others on.
func TestAClientThatIsGoneIsFoundInAboutTwoMinutes(t *testing.T) {
	soonest := clientAlive.idle + time.Duration(clientAlive.count)*clientAlive.interval
	if latest := soonest + clientAlive.spread; soonest != 110*time.Second || latest != 130*time.Second {
		t.Errorf("a client that is gone is found in %s to %s, want 110 to 130 seconds", soonest, latest)
	}
	// From the first question to the last, all of which have to be missed.
	if rides := time.Duration(clientAlive.count-1) * clientAlive.interval; rides < 30*time.Second {
		t.Errorf("a client that is there is lost to a path that loses everything for %s, want 30 seconds at least", rides)
	}
}

// told is a connection that keeps what it was told of keep-alive, and by when.
type told struct {
	net.Conn
	configs chan net.KeepAliveConfig
}

func (c told) SetKeepAliveConfig(config net.KeepAliveConfig) error {
	c.configs <- config
	return nil
}

// accepts is a listener with connections to hand on.
type accepts chan net.Conn

func (l accepts) Accept() (net.Conn, error) {
	conn, ok := <-l
	if !ok {
		return nil, net.ErrClosed
	}
	return conn, nil
}
func (accepts) Close() error   { return nil }
func (accepts) Addr() net.Addr { return &net.TCPAddr{} }

// Every connection is asked from when it is accepted, though no request has
// come on it, and connections accepted together are not asked together.
func TestEveryAcceptedConnectionIsAskedInItsOwnTime(t *testing.T) {
	const many = 100
	ln, configs := make(accepts), make(chan net.KeepAliveConfig, many)
	defer close(ln)
	relay := &Relay{}
	go relay.Serve(ln)
	idles := map[time.Duration]bool{}
	for range many {
		client, here := net.Pipe()
		defer client.Close()
		ln <- told{here, configs}
		var config net.KeepAliveConfig
		select {
		case config = <-configs:
		case <-time.After(10 * time.Second):
			t.Fatal("a connection that was accepted was told nothing")
		}
		if !config.Enable || config.Interval != clientAlive.interval || config.Count != clientAlive.count ||
			config.Idle < clientAlive.idle || config.Idle > clientAlive.idle+clientAlive.spread {
			t.Fatalf("a connection was told %+v, want what %+v says", config, clientAlive)
		}
		idles[config.Idle.Truncate(time.Second)] = true
	}
	if len(idles) < 10 {
		t.Errorf("%d connections are asked at %d different seconds, want them spread", many, len(idles))
	}
}

// A tunnel that is quiet keeps its place for as long as its client is there,
// and one whose client's machine goes without a word gives it back.
func TestATunnelKeepsItsPlaceWhileItsClientIsThereAndNoLonger(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
	defer cancel()
	at, from := netip.MustParseAddr("fd06:6e7:0:1::a"), netip.MustParseAddr("fd06:6e7:0:1::b")
	relay, client, vanish := tsnodetest.Pair(t, ctx, at, from)
	client.SetGrants([]tsnode.Grant{{Org: "acme", Address: from}})
	ln, err := relay.Listen(at, 8443)
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()

	asks := asking{idle: 400 * time.Millisecond, spread: 100 * time.Millisecond, interval: 400 * time.Millisecond, count: 5}
	found := asks.idle + time.Duration(asks.count)*asks.interval
	e := newExit(t, 1, 1)
	e.Relay.alive, e.Relay.Peers = asks, fakePeers{from}
	go e.Serve(ln)

	program, err := client.DialInOrg(ctx, netip.AddrPortFrom(at, 8443))
	if err != nil {
		t.Fatal(err)
	}
	defer program.Close()
	say(t, program, "CONNECT example.test:443 HTTP/1.1\r\nHost: example.test:443\r\n\r\n")
	if got := answer(program); !strings.Contains(got, " 200 ") {
		t.Fatalf("the program was answered %q, want 200", got)
	}
	host := <-e.hosts

	// Several times what it takes to give up a client that is gone.
	time.Sleep(2 * found)
	if all, _ := e.taken(); all != 1 {
		t.Fatalf("%d places are taken by a quiet tunnel whose client is there, want 1", all)
	}
	say(t, program, "still here")
	takes(t, host, "still here")
	say(t, host, "and here")
	takes(t, program, "and here")
	// Until what was said last is acknowledged nothing is asked.
	time.Sleep(200 * time.Millisecond)

	vanish()
	gone := time.Now()
	eventually(t, "the place of a client that is gone", func() bool { all, _ := e.taken(); return all == 0 })
	if took := time.Since(gone); took < asks.interval {
		t.Errorf("the place was given back in %s, before the client can have been found gone", took)
	}
	if _, err := heard(t, host); err == nil || err == io.EOF {
		t.Errorf("the host of a client that is gone read %v, want a reset", err)
	}
}
