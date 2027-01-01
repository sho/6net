package egress

import (
	"bytes"
	"context"
	"io"
	"maps"
	"net"
	"net/netip"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

// said is what the node has said so far.
func (d *door) said() []string {
	d.mu.Lock()
	defer d.mu.Unlock()
	return slices.Clone(d.lines)
}

// stub is a connection that is only counted.
type stub struct {
	net.Conn
	from   netip.Addr
	resets atomic.Int32
}

func (c *stub) RemoteAddr() net.Addr {
	return net.TCPAddrFromAddrPort(netip.AddrPortFrom(c.from, 1))
}
func (c *stub) Reset() error { c.resets.Add(1); return nil }

// place has a request of client's, on a connection of its own, ask for a place,
// and says why it has none.
func place(r *Relay, client netip.Addr) (full string) {
	c := &stub{from: client}
	r.mu.Lock()
	r.waitLocked(c, client)
	r.mu.Unlock()
	full, waits := r.take(c, client)
	if !waits {
		return "it was not waiting"
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	r.waitedLocked(c)
	return full
}

// What one address has waiting is counted against that address, and another
// may still have all of its own.
func TestEachAddressMayHaveItsOwnConnectionsWait(t *testing.T) {
	d := newDoor(t, 4, 2)
	go d.Serve(d.hands)
	a, b := clientAt(0), clientAt(1)
	d.client(a)
	d.client(a)
	wasReset(t, d.client(a), "a third connection from an address that may have two wait")
	first, second := d.client(b), d.client(b)
	eventually(t, "both addresses to have two waiting", func() bool {
		all, from := d.waits()
		return all == 4 && from[a] == 2 && from[b] == 2
	})
	for _, client := range []*net.TCPConn{first, second} {
		say(t, client, asks)
		if got := answer(client); !strings.HasPrefix(got, "HTTP/1.1 200 ") {
			t.Fatalf("a client whose address had room was answered %q, want 200", got)
		}
	}
}

// A line names the client whose connection was reset, and the limit it met or
// whom it gave way to.
func TestTheLogSaysWhoMayNotWaitAndWhy(t *testing.T) {
	d := newDoor(t, 3, 2)
	go d.Serve(d.hands)
	a, b, c, e := clientAt(0), clientAt(1), clientAt(2), clientAt(3)
	oldest := d.client(a)
	d.client(a)
	wasReset(t, d.client(a), "a third connection from an address that may have two wait")
	d.client(b)
	d.client(c)
	wasReset(t, oldest, "the oldest of the address that had the most waiting")
	wasReset(t, d.client(e), "a fourth connection where three addresses have one each")
	want := []string{
		"refused " + a.String() + " before its request: this address has 2 connections waiting already, which is the most one has at once",
		"refused " + a.String() + " before its request: this exit has 3 connections waiting already, which is the most at once, " +
			"and this address has the most of them, 2: its oldest gave way to one from " + c.String(),
		"refused " + e.String() + " before its request: this exit has 3 connections waiting already, which is the most at once",
	}
	if got := d.said(); !slices.Equal(got, want) {
		t.Errorf("the node said\n%s\nwant\n%s", strings.Join(got, "\n"), strings.Join(want, "\n"))
	}
}

// However many connections are turned away before their request, a tunnel that
// is refused is still in the log.
func TestALineAboutATunnelIsNotLostAmongThoseAboutWaiting(t *testing.T) {
	d := newDoor(t, 2, 1)
	d.max = 1
	place(d.Relay, clientAt(9))
	go d.Serve(d.hands)
	d.client(clientAt(0))
	for range 20 {
		wasReset(t, d.client(clientAt(0)), "a second connection from an address that may have one wait")
	}
	client := d.client(clientAt(1))
	say(t, client, asks)
	if got := answer(client); !strings.Contains(got, " 429 ") {
		t.Fatalf("a tunnel there was no place for was answered %q, want 429", got)
	}
	want := "refused " + clientAt(1).String() + ": this exit has 1 tunnels already, which is the most at once"
	if got := d.said(); !slices.Contains(got, want) {
		t.Errorf("the node said\n%s\nand not %q", strings.Join(got, "\n"), want)
	}
}

// A relay that is shut refuses nobody for waiting, and says nothing.
func TestARelayThatIsShutSaysNothingOfWhoComes(t *testing.T) {
	d := newDoor(t, 0, 0)
	if err := d.Shutdown(context.Background()); err != nil {
		t.Fatal(err)
	}
	client, here := d.comes(clientAt(0))
	if d.accept(here) {
		t.Fatal("a relay that is shut accepted a connection")
	}
	wasReset(t, client, "a connection to a relay that is shut")
	if got := d.said(); len(got) != 0 {
		t.Errorf("the node said %q, want nothing", got)
	}
}

// Four addresses that have everything there is leave a fifth its share, each
// giving up its oldest in turn, and no more than that.
func TestAFifthAddressGetsInWhereFourHaveEverythingThatWaits(t *testing.T) {
	d := newDoor(t, 16, 4)
	go d.Serve(d.hands)
	var first []*net.TCPConn
	for n := range 4 {
		first = append(first, d.client(clientAt(n)))
		for range 3 {
			d.client(clientAt(n))
		}
	}
	var fifth []*net.TCPConn
	for n := range 3 {
		fifth = append(fifth, d.client(clientAt(4)))
		wasReset(t, first[n], "the oldest connection of those that have the most waiting")
	}
	wasReset(t, d.client(clientAt(4)), "a connection from an address with three waiting where none has five")
	want := map[netip.Addr]int{clientAt(0): 3, clientAt(1): 3, clientAt(2): 3, clientAt(3): 4, clientAt(4): 3}
	if all, from := d.waits(); all != 16 || !maps.Equal(from, want) {
		t.Errorf("%d wait, from %v, want 16, from %v", all, from, want)
	}
	for _, client := range fifth {
		say(t, client, asks)
		if got := answer(client); !strings.HasPrefix(got, "HTTP/1.1 200 ") {
			t.Errorf("the fifth address was answered %q, want 200", got)
		}
	}
}

// Nobody gives way to an address that has as many as it, or one fewer, and no
// address to itself.
func TestNobodyGivesWayToAnAddressThatHasAboutAsMany(t *testing.T) {
	a, b, c := clientAt(0), clientAt(1), clientAt(2)
	for name, test := range map[string]struct {
		wait []netip.Addr
		come netip.Addr
	}{
		"one each, and it has none":     {[]netip.Addr{a, b}, c},
		"it has one fewer":              {[]netip.Addr{a, a, b}, b},
		"it has as many":                {[]netip.Addr{a, a, b, b}, b},
		"it has the most":               {[]netip.Addr{a, a, a, b}, a},
		"it has all, and may have more": {[]netip.Addr{a, a, a}, a},
	} {
		t.Run(name, func(t *testing.T) {
			relay := &Relay{maxWaiting: len(test.wait), eachWaiting: 10}
			var there []*stub
			for _, from := range test.wait {
				there = append(there, &stub{from: from})
				if !relay.accept(there[len(there)-1]) {
					t.Fatal("a connection there was room for was refused")
				}
			}
			come := &stub{from: test.come}
			if relay.accept(come) || come.resets.Load() != 1 {
				t.Errorf("it was let in, or not reset once (%d)", come.resets.Load())
			}
			for i, c := range there {
				if c.resets.Load() != 0 {
					t.Errorf("connection %d gave way", i+1)
				}
			}
		})
	}
}

// With many arriving together, every connection waits or was reset, once and
// never both, and once as many wait as may, as many do throughout.
func TestTheCountIsExactWhileConnectionsGiveWay(t *testing.T) {
	const most, ways, each = 12, 8, 60
	gaveWay := false
	for range 50 {
		relay := &Relay{maxWaiting: most, eachWaiting: most}
		var conns [ways][each]*stub
		over := make(chan struct{})
		var watcher, together, done sync.WaitGroup
		watcher.Go(func() {
			for full := false; ; {
				relay.mu.Lock()
				all, sum := len(relay.waiting), 0
				for _, from := range relay.waitingFrom {
					sum += from.Len()
				}
				relay.mu.Unlock()
				if all != sum || all > most || full && all != most {
					t.Errorf("%d wait, and %d by address, want %d", all, sum, most)
					return
				}
				full = all == most
				select {
				case <-over:
					return
				default:
				}
			}
		})
		together.Add(ways)
		var let atomic.Int32
		for way := range ways {
			done.Go(func() {
				together.Done()
				together.Wait()
				for i := range each {
					// The first address has half of the ways to itself.
					conns[way][i] = &stub{from: clientAt(max(0, way-ways/2))}
					if relay.accept(conns[way][i]) {
						let.Add(1)
					}
				}
			})
		}
		done.Wait()
		close(over)
		watcher.Wait()
		for _, way := range conns {
			for _, c := range way {
				_, waits := relay.waiting[c]
				if resets := c.resets.Load(); waits && resets != 0 || !waits && resets != 1 {
					t.Fatalf("a connection waits (%t), and was reset %d times", waits, resets)
				}
			}
		}
		if len(relay.waiting) != most {
			t.Fatalf("%d wait, want %d", len(relay.waiting), most)
		}
		gaveWay = gaveWay || let.Load() > most
	}
	if !gaveWay {
		t.Error("no connection gave way, so nothing was looked at")
	}
}

// The limit is looked at and a wait taken in one step.
func TestConnectionsThatArriveTogetherAreNeverOneTooMany(t *testing.T) {
	const come, limit, rounds = 32, 16, 400
	for name, c := range map[string]struct {
		most, each int
		from       func(i int) netip.Addr
	}{
		"in all":           {limit, come, clientAt},
		"from one address": {come, limit, func(int) netip.Addr { return clientAt(0) }},
	} {
		t.Run(name, func(t *testing.T) {
			for range rounds {
				relay := &Relay{maxWaiting: c.most, eachWaiting: c.each}
				var let atomic.Int32
				var together, done sync.WaitGroup
				together.Add(come)
				for i := range come {
					done.Go(func() {
						together.Done()
						together.Wait()
						if relay.accept(&stub{from: c.from(i)}) {
							let.Add(1)
						}
					})
				}
				done.Wait()
				if got := let.Load(); got != limit {
					t.Fatalf("%d came at once and %d wait, want %d", come, got, limit)
				}
			}
		})
	}
}

// A connection that is given a place is counted as waiting until it has it.
func TestAConnectionIsNeverCountedAsNeither(t *testing.T) {
	const many = 20000
	relay := &Relay{max: many, each: many}
	conns := make([]*stub, many)
	for i := range conns {
		conns[i] = &stub{from: clientAt(0)}
		relay.waitLocked(conns[i], conns[i].from)
	}
	var taking sync.WaitGroup
	over := make(chan struct{})
	taking.Go(func() {
		defer close(over)
		for _, c := range conns {
			if full, waits := relay.take(c, c.from); full != "" || !waits {
				t.Errorf("it was refused a place: %q, %t", full, waits)
				return
			}
		}
	})
	for {
		relay.mu.Lock()
		waiting, places := len(relay.waiting), relay.places
		relay.mu.Unlock()
		if waiting+places != many {
			t.Errorf("%d wait and %d have a place, want %d in all", waiting, places, many)
			break
		}
		select {
		case <-over:
			return
		default:
		}
	}
	taking.Wait()
}

// A connection that gave way while its request was being looked at is given no
// place, and 6net is not asked about it. What is said of it is that it was
// before its request, and nothing of a tunnel.
func TestAConnectionThatGaveWayGetsNoPlace(t *testing.T) {
	d := newDoor(t, 2, 2)
	who := inquiry{asked: make(chan struct{}), told: make(chan struct{})}
	d.Peers = who
	go d.Serve(d.hands)
	first := d.client(clientAt(0))
	say(t, first, asks)
	<-who.asked
	d.client(clientAt(0))
	d.client(clientAt(1))
	wasReset(t, first, "the oldest of the address that had the most waiting")
	close(who.told)
	eventually(t, "it to be over", func() bool {
		d.Relay.mu.Lock()
		defer d.Relay.mu.Unlock()
		return d.active == 2
	})
	if all, _ := d.taken(); all != 0 || d.admits.Load() != 0 {
		t.Errorf("it has a place (%d), or 6net was asked about it (%d)", all, d.admits.Load())
	}
	said := d.said()
	if len(said) == 0 {
		t.Error("the node said nothing of a connection that gave way")
	}
	for _, line := range said {
		if !strings.Contains(line, "before its request") {
			t.Errorf("the node said %q of a connection that only gave way", line)
		}
	}
}

// It is reset, also where its request comes to ask for a place before whoever had
// it give way has made the reset. Nothing closes it ahead of that.
func TestAConnectionThatGaveWayIsResetWhoeverIsFirst(t *testing.T) {
	d := newDoor(t, 2, 2)
	who := inquiry{asked: make(chan struct{}), told: make(chan struct{})}
	d.Peers = who
	go d.Serve(d.hands)
	first := d.slowly(clientAt(0))
	say(t, first, asks)
	<-who.asked
	d.client(clientAt(0))
	d.client(clientAt(1))
	// By now it waits no more, and its reset takes longer than what follows.
	eventually(t, "the newest to wait", func() bool { _, from := d.waits(); return from[clientAt(1)] == 1 })
	close(who.told)
	wasReset(t, first, "the oldest of the address that had the most waiting")
}

// long is a CONNECT request of that many bytes. It says all that a proxy would
// add, so it is as long when it is passed on.
func long(size int) string {
	const head, tail = "CONNECT example.test:443 HTTP/1.1\r\nHost: example.test:443\r\nUser-Agent: t\r\nX: ", "\r\n\r\n"
	return head + strings.Repeat("a", size-len(head)-len(tail)) + tail
}

// A request has a size, at the relay and at the loopback proxy, and one that is
// longer is ended.
func TestARequestMayBe64KiBLongAndNoLonger(t *testing.T) {
	d := newDoor(t, 0, 0)
	go d.Serve(d.hands)
	var dials atomic.Int32
	_, dial := behind(t, func(context.Context) (net.Conn, error) {
		dials.Add(1)
		return d.client(clientAt(0)), nil
	})
	for name, open := range map[string]func() *net.TCPConn{
		"the relay":          func() *net.TCPConn { return d.client(clientAt(0)) },
		"the loopback proxy": dial,
	} {
		t.Run(name, func(t *testing.T) {
			fits := open()
			say(t, fits, long(65536))
			if got := answer(fits); !strings.HasPrefix(got, "HTTP/1.1 200 ") {
				t.Errorf("a request of 64 KiB was answered %q, want 200", got)
			}
			asked, dialled := d.admits.Load(), dials.Load()
			over := open()
			_, _ = io.WriteString(over, long(65537))
			if got, _ := heard(t, over); got != "" {
				t.Errorf("a request one byte longer was answered %q", got)
			}
			if d.admits.Load() != asked || dials.Load() != dialled {
				t.Error("a request one byte longer went further")
			}
		})
	}
}

// One that has no end is over before its time is.
func TestARequestThatHasNoEndIsNotReadToIt(t *testing.T) {
	d := newDoor(t, 0, 0)
	d.HeaderDeadline = time.Minute
	go d.Serve(d.hands)
	_, dial := behind(t, func(context.Context) (net.Conn, error) { return nil, io.ErrClosedPipe })
	for name, client := range map[string]*net.TCPConn{"the relay": d.client(clientAt(0)), "the loopback proxy": dial()} {
		t.Run(name, func(t *testing.T) {
			say(t, client, "CONNECT h.test:443 HTTP/1.1\r\nX: ")
			_ = client.SetWriteDeadline(time.Now().Add(20 * time.Second))
			sent, more := 0, []byte(strings.Repeat("a", 64<<10))
			for sent < 64<<20 {
				n, err := client.Write(more)
				if sent += n; err != nil {
					break
				}
			}
			if sent >= 64<<20 {
				t.Errorf("%d bytes of one request were read, and more would have been", sent)
			}
		})
	}
	eventually(t, "it to wait no more", func() bool { all, _ := d.waits(); return all == 0 })
}

// The limit is the request's and not the tunnel's: what a client sends right
// behind its request, however much, arrives whole.
func TestWhatFollowsARequestHasNoLimit(t *testing.T) {
	follows := make([]byte, 1<<20)
	for i := range follows {
		follows[i] = byte(i * 7 / 5)
	}
	d := newDoor(t, 0, 0)
	go d.Serve(d.hands)
	_, dial := behind(t, func(context.Context) (net.Conn, error) { return d.client(clientAt(0)), nil })
	for name, open := range map[string]func() *net.TCPConn{
		"the relay":          func() *net.TCPConn { return d.client(clientAt(0)) },
		"the loopback proxy": dial,
	} {
		for size, request := range map[string]string{"a short request": asks, "one of 64 KiB": long(65536)} {
			t.Run(name+", "+size, func(t *testing.T) {
				client := open()
				sent := make(chan error, 1)
				go func() {
					_, err := client.Write(append([]byte(request), follows...))
					if err == nil {
						err = client.CloseWrite()
					}
					sent <- err
				}()
				if got := answer(client); !strings.HasPrefix(got, "HTTP/1.1 200 ") {
					t.Fatalf("the client was answered %q, want 200", got)
				}
				host := <-d.hosts
				got, err := heard(t, host)
				if err != nil || !bytes.Equal([]byte(got), follows) {
					t.Errorf("the host read %d bytes and then %v, want the %d that were sent", len(got), err, len(follows))
				}
				if err := <-sent; err != nil {
					t.Error(err)
				}
			})
		}
	}
}
