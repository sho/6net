package egress

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
)

// Places that are asked for at the same moment are given to the limit exactly,
// whichever of the two it is, time after time.
func TestPlacesAskedForTogetherAreNeverOneTooMany(t *testing.T) {
	const asking, limit, rounds = 32, 16, 400
	for name, c := range map[string]struct {
		most, each int
		from       func(i int) netip.Addr
	}{
		"in all":           {limit, asking, clientAt},
		"from one address": {asking, limit, func(int) netip.Addr { return clientAt(0) }},
	} {
		t.Run(name, func(t *testing.T) {
			for range rounds {
				relay := &Relay{max: c.most, each: c.each}
				var given atomic.Int32
				var together, done sync.WaitGroup
				together.Add(asking)
				for i := range asking {
					done.Go(func() {
						together.Done()
						together.Wait()
						if place(relay, c.from(i)) == "" {
							given.Add(1)
						}
					})
				}
				done.Wait()
				if got := given.Load(); got != limit {
					t.Fatalf("%d asked at once and %d were given a place, want %d", asking, got, limit)
				}
			}
		})
	}
}

// looksAsItIsAnswered is a client's connection that says when it is written to,
// before anything can be read of it.
type looksAsItIsAnswered struct {
	*net.TCPConn
	look func()
}

func (c *looksAsItIsAnswered) Write(b []byte) (int, error) {
	c.look()
	return c.TCPConn.Write(b)
}

// A request that is refused gives its place back before the first byte of the
// refusal is written, so a client that has read any of it can ask again.
func TestARefusalIsWrittenOnlyOnceThePlaceIsGivenBack(t *testing.T) {
	e := newExit(t, 1, 1)
	e.Lookup = func(ctx context.Context, _ string) ([]netip.Addr, error) {
		if all, _ := e.taken(); all != 1 {
			t.Errorf("%d places are taken while the request is decided, want its own", all)
		}
		return nil, errors.New("no such name")
	}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	client, err := net.Dial("tcp", ln.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	accepted, err := ln.Accept()
	if err != nil {
		t.Fatal(err)
	}
	e.peers.Store(netip.MustParseAddrPort(client.LocalAddr().String()).Port(), clientAt(0))

	written := 0
	conn := &looksAsItIsAnswered{TCPConn: accepted.(*net.TCPConn), look: func() {
		written++
		e.nothingTaken("the refusal is being written")
	}}
	say(t, client, asks)
	if !e.accept(conn) {
		t.Fatal("the only connection there is was not accepted")
	}
	defer e.unaccept(conn)
	e.handle(conn)
	if got := answer(client); !strings.Contains(got, " 502 ") || written == 0 {
		t.Errorf("the client was answered %q in %d writes, want a 502", got, written)
	}
}
