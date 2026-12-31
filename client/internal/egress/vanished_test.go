package egress

import (
	"context"
	"io"
	"net"
	"net/netip"
	"strings"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/carry"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
)

// The system takes the figures as they are, on a connection of its own too.
func TestTheSystemTakesTheFigures(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	conn, err := net.Dial("tcp", ln.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	kernel := &refusing{TCPConn: conn.(*net.TCPConn)}
	carry.Asking{}.Ask(kernel)
	if !kernel.asked || kernel.err != nil {
		t.Errorf("it was told (%t), and answered %v", kernel.asked, kernel.err)
	}
}

// refusing keeps what the system answered to what it was told of keep-alive.
type refusing struct {
	*net.TCPConn
	asked bool
	err   error
}

func (c *refusing) SetKeepAliveConfig(config net.KeepAliveConfig) error {
	c.asked, c.err = true, c.TCPConn.SetKeepAliveConfig(config)
	return c.err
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
	ln := make(accepts)
	defer close(ln)
	relay := &Relay{}
	go relay.Serve(ln)
	inTheirOwnTime(t, func(configs chan net.KeepAliveConfig) {
		client, here := net.Pipe()
		t.Cleanup(func() { client.Close() })
		ln <- told{here, configs}
	})
}

// So is every connection the loopback proxy dials to the relay.
func TestEveryConnectionToTheRelayIsAskedInItsOwnTime(t *testing.T) {
	inTheirOwnTime(t, func(configs chan net.KeepAliveConfig) {
		relay, there := net.Pipe()
		program, here := net.Pipe()
		t.Cleanup(func() { relay.Close(); program.Close() })
		proxy := &Preflight{DialRelay: func(context.Context) (net.Conn, error) { return told{there, configs}, nil }}
		go proxy.handle(here)
		say(t, program, "CONNECT example.test:443 HTTP/1.1\r\nHost: example.test:443\r\n\r\n")
	})
}

// inTheirOwnTime makes many connections, and holds that each was told the
// figures and that they are spread.
func inTheirOwnTime(t *testing.T, connect func(chan net.KeepAliveConfig)) {
	t.Helper()
	const many = 100
	configs, idles := make(chan net.KeepAliveConfig, many), map[time.Duration]bool{}
	for range many {
		connect(configs)
		var config net.KeepAliveConfig
		select {
		case config = <-configs:
		case <-time.After(10 * time.Second):
			t.Fatal("a connection was told nothing")
		}
		if !config.Enable || config.Interval != carry.Alive.Interval || config.Count != carry.Alive.Count ||
			config.Idle < carry.Alive.Idle || config.Idle > carry.Alive.Idle+carry.Alive.Spread {
			t.Fatalf("a connection was told %+v, want what %+v says", config, carry.Alive)
		}
		idles[config.Idle.Truncate(time.Second)] = true
	}
	if len(idles) < 10 {
		t.Errorf("%d connections are asked at %d different seconds, want them spread", many, len(idles))
	}
}

// soon is asking as carry.Alive does, in seconds and not minutes.
var soon = carry.Asking{Idle: 400 * time.Millisecond, Spread: 100 * time.Millisecond, Interval: 400 * time.Millisecond, Count: 5}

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

	found := soon.Idle + time.Duration(soon.Count)*soon.Interval
	e := newExit(t, 1, 1)
	e.Relay.alive, e.Relay.Peers = soon, fakePeers{from}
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
	if took := time.Since(gone); took < soon.Interval {
		t.Errorf("the place was given back in %s, before the client can have been found gone", took)
	}
	if _, err := heard(t, host); err == nil || err == io.EOF {
		t.Errorf("the host of a client that is gone read %v, want a reset", err)
	}
}

// A program that only waits to be told something is left waiting while the
// relay is there, and is told when nothing is heard from it any more. The relay
// has said nothing then: it still has the tunnel.
func TestAProgramThatOnlyReadsIsToldThatTheRelayIsNotHeard(t *testing.T) {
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
	e := newExit(t, 1, 1)
	e.Relay.Peers = fakePeers{from}
	go e.Serve(ln)

	loopback, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer loopback.Close()
	proxy := &Preflight{alive: soon, DialTimeout: 30 * time.Second, DialRelay: func(ctx context.Context) (net.Conn, error) {
		return client.DialInOrg(ctx, netip.AddrPortFrom(at, 8443))
	}}
	go proxy.Serve(loopback)

	program, err := net.Dial("tcp", loopback.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer program.Close()
	say(t, program, "CONNECT example.test:443 HTTP/1.1\r\nHost: example.test:443\r\n\r\n")
	if got := answer(program); !strings.Contains(got, " 200 ") {
		t.Fatalf("the program was answered %q, want 200", got)
	}
	host := <-e.hosts

	// Several times what it takes to give up a relay that is not heard.
	time.Sleep(2 * (soon.Idle + time.Duration(soon.Count)*soon.Interval))
	say(t, host, "still here")
	takes(t, program, "still here")
	// Until what was said last is acknowledged nothing is asked.
	time.Sleep(200 * time.Millisecond)

	vanish()
	gone := time.Now()
	if got, err := heard(t, program); err == nil || err == io.EOF {
		t.Errorf("the program read %q and then %v, want a reset", got, err)
	}
	if took := time.Since(gone); took < soon.Interval {
		t.Errorf("the program was told in %s, before the relay can have been found silent", took)
	}
	if all, _ := e.taken(); all != 1 {
		t.Errorf("the relay has %d tunnels, want the one it has not given up yet", all)
	}
}
