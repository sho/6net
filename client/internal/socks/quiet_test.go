package socks

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/carry"
	"github.com/sho/6net/client/internal/listening/listeningtest"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/tsnode/tsnodetest"
)

// A proxy that could accept nobody, because the process could open no file,
// serves again when it can.
func TestAProxyThatCouldNotAcceptServesLater(t *testing.T) {
	address, _, log := loopback(t, "")
	conn := listeningtest.Later(t, address, func() bool {
		return strings.Contains(log.all(), "socks5: could not accept a connection, and is trying again: ")
	})
	if err := errors.Join(greet(conn, ""), connect(conn, "[fd06:6e7:0:a::9]:8080")); err != nil {
		t.Fatal(err)
	}
	shout(t, conn)
}

// told is a connection that keeps what it was told of keep-alive.
type told struct {
	net.Conn
	configs chan net.KeepAliveConfig
}

func (c told) SetKeepAliveConfig(config net.KeepAliveConfig) error {
	c.configs <- config
	return nil
}

// Every peer is asked after from when it is reached, by the figures an exit's
// tunnel has, and peers reached together are not asked together.
func TestEveryPeerIsAskedAfterInItsOwnTime(t *testing.T) {
	const many = 100
	node, configs := newPeers(t), make(chan net.KeepAliveConfig, many)
	proxy, err := Start(Spec{Network: "tcp", Address: "127.0.0.1:0"}, func(ctx context.Context, to netip.AddrPort) (net.Conn, error) {
		conn, err := node.dial(ctx, to)
		if err != nil {
			return nil, err
		}
		return told{conn, configs}, nil
	}, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer proxy.Close()
	idles := map[time.Duration]bool{}
	for range many {
		program, err := through(t, "tcp", fmt.Sprintf("127.0.0.1:%d", proxy.Port()), "", "[fd06:6e7:0:a::9]:8080")
		if err != nil {
			t.Fatal(err)
		}
		// It has its answer, so its peer was told already.
		select {
		case config := <-configs:
			if !config.Enable || config.Interval != 20*time.Second || config.Count != 12 ||
				config.Idle < 40*time.Second || config.Idle > time.Minute {
				t.Fatalf("a peer is asked %+v, want first after 40 to 60 seconds, then every 20, 12 times", config)
			}
			idles[config.Idle.Truncate(time.Second)] = true
		default:
			t.Fatal("a peer is not asked after")
		}
		program.Close()
		(<-node.far).Close()
	}
	if len(idles) < 10 {
		t.Errorf("%d peers are asked at %d different seconds, want them spread", many, len(idles))
	}
}

// Over two nodes: a program that only waits to be told something is left
// waiting while its peer is there, and is told when nothing is heard from the
// peer any more.
func TestAProgramThatOnlyReadsIsToldThatItsPeerIsNotHeard(t *testing.T) {
	quick := carry.Asking{Idle: 400 * time.Millisecond, Spread: 100 * time.Millisecond, Interval: 400 * time.Millisecond, Count: 5}
	ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
	defer cancel()
	at, from := netip.MustParseAddr("fd06:6e7:0:1::a"), netip.MustParseAddr("fd06:6e7:0:1::b")
	other, here, vanish := tsnodetest.Pair(t, ctx, at, from)
	here.SetGrants([]tsnode.Grant{{Org: "acme", Address: from}})
	ln, err := other.Listen(at, 8080)
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	proxy, err := serve(Spec{Network: "tcp", Address: "127.0.0.1:0"}, here.DialPeer, t.Logf,
		limits{most: MaxConnections, handshake: HandshakeTimeout, linger: carry.Linger, alive: quick})
	if err != nil {
		t.Fatal(err)
	}
	defer proxy.Close()
	program, err := through(t, "tcp", fmt.Sprintf("127.0.0.1:%d", proxy.Port()), "", netip.AddrPortFrom(at, 8080).String())
	if err != nil {
		t.Fatal(err)
	}
	peer, err := ln.Accept()
	if err != nil {
		t.Fatal(err)
	}
	defer peer.Close()

	// Several times what it takes to give up a peer that is not heard.
	time.Sleep(2 * (quick.Idle + time.Duration(quick.Count)*quick.Interval))
	tell(t, peer, "still here")
	takes(t, program, "still here")
	// Until what was said last is acknowledged nothing is asked.
	time.Sleep(200 * time.Millisecond)

	vanish()
	gone := time.Now()
	_ = program.SetReadDeadline(time.Now().Add(30 * time.Second))
	if got, err := io.ReadAll(program); err == nil || os.IsTimeout(err) || len(got) != 0 {
		t.Errorf("the program read %q and then %v, want a reset", got, err)
	}
	if took := time.Since(gone); took < quick.Interval {
		t.Errorf("the program was told in %s, before the peer can have been found silent", took)
	}
}
