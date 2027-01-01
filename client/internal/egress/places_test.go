package egress

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/listening"
)

// portPeers says who a client is by the port it dialled from, so that one test
// has clients at many addresses.
type portPeers struct{ sync.Map }

func (p *portPeers) WhoIs(_ context.Context, remote net.Addr) (netip.Addr, error) {
	if addr, ok := p.Load(netip.MustParseAddrPort(remote.String()).Port()); ok {
		return addr.(netip.Addr), nil
	}
	return netip.Addr{}, errors.New("nobody is known at " + remote.String())
}

func clientAt(n int) netip.Addr {
	return netip.MustParseAddr(fmt.Sprintf("fd06:6e7:0:1::%x", n+1))
}

// exit is a relay to a host that keeps every connection it is given, with the
// clients it is asked by and how often it asked 6net.
type exit struct {
	*Relay
	t      *testing.T
	ln     net.Listener
	peers  *portPeers
	hosts  chan *net.TCPConn
	admits atomic.Int32
	closes atomic.Int32
}

func newExit(t *testing.T, most, each int, also ...func(*Relay)) *exit {
	t.Helper()
	host, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}

	relay, _, ln := newTestRelay(t, "")
	e := &exit{Relay: relay, t: t, ln: ln, peers: &portPeers{}, hosts: make(chan *net.TCPConn, 1024)}
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if strings.HasSuffix(r.URL.Path, "/close") {
			e.closes.Add(1)
			w.WriteHeader(http.StatusNoContent)
			return
		}
		e.admits.Add(1)
		_, _ = io.WriteString(w, `{"decision":"admit","fact_id":"f-1"}`)
	}))
	t.Cleanup(server.Close)
	relay.Admit = NewAdmitClient(server.Client(), server.URL, "cred")
	relay.Admit.Timeout = 30 * time.Second
	relay.Peers = e.peers
	relay.Hygiene = func([]netip.Addr) error { return nil }
	relay.Dial = func(ctx context.Context, _, _ string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, "tcp", host.Addr().String())
	}
	relay.max, relay.each = most, each
	for _, set := range also {
		set(relay)
	}

	var accepted []net.Conn
	done := make(chan struct{})
	go func() {
		defer close(done)
		arrivals := listening.Loop{Listener: host}
		for {
			conn, err := arrivals.Accept()
			if err != nil {
				return
			}
			accepted = append(accepted, conn)
			e.hosts <- conn.(*net.TCPConn)
		}
	}()
	// Every host there was is closed, also one that the test did not wait for: a
	// tunnel to one that stays would outlive the test.
	t.Cleanup(func() {
		host.Close()
		<-done
		for _, conn := range accepted {
			conn.Close()
		}
	})
	go relay.Serve(ln)
	return e
}

// dial is a connection to the relay from a client, or from nobody it knows.
func (e *exit) dial(from netip.Addr) *net.TCPConn {
	e.t.Helper()
	conn, err := net.Dial("tcp", e.ln.Addr().String())
	if err != nil {
		e.t.Fatal(err)
	}
	e.t.Cleanup(func() { conn.Close() })
	if from.IsValid() {
		e.peers.Store(netip.MustParseAddrPort(conn.LocalAddr().String()).Port(), from)
	}
	return conn.(*net.TCPConn)
}

const asks = "CONNECT example.test:443 HTTP/1.1\r\nHost: example.test:443\r\n\r\n"

// answer is the head of what the relay answers, a byte at a time: what comes
// after it is the tunnel's.
func answer(conn net.Conn) string {
	_ = conn.SetReadDeadline(time.Now().Add(20 * time.Second))
	defer conn.SetReadDeadline(time.Time{})
	head := ""
	for one := make([]byte, 1); !strings.HasSuffix(head, "\r\n\r\n"); head += string(one) {
		if _, err := io.ReadFull(conn, one); err != nil {
			return fmt.Sprintf("%s, and then %v", head, err)
		}
	}
	return head
}

// open is a tunnel for a client, with the host's end of it.
func (e *exit) open(from netip.Addr) (client, host *net.TCPConn) {
	e.t.Helper()
	client = e.dial(from)
	say(e.t, client, asks)
	if got := answer(client); !strings.Contains(got, " 200 ") {
		e.t.Fatalf("a tunnel for %s was answered %q, want 200", from, got)
	}
	return client, <-e.hosts
}

// full is what a client is told that there is no place for.
func (e *exit) full(from netip.Addr) string {
	e.t.Helper()
	client := e.dial(from)
	say(e.t, client, asks)
	got, err := heard(e.t, client)
	if err != nil || !strings.HasPrefix(got, "HTTP/1.1 429 ") || !strings.HasSuffix(got, "\r\n\r\n") {
		e.t.Fatalf("%s was answered %q and then %v, want a whole 429 and the end of the stream", from, got, err)
	}
	return got
}

func (e *exit) taken() (all int, from map[netip.Addr]int) {
	e.mu.Lock()
	defer e.mu.Unlock()
	from = map[netip.Addr]int{}
	for client, n := range e.from {
		from[client] = n
	}
	return e.places, from
}

func (e *exit) nothingTaken(when string) {
	e.t.Helper()
	if all, from := e.taken(); all != 0 || len(from) != 0 {
		e.t.Errorf("%s: %d places are taken, by %v, want none", when, all, from)
	}
}

// The figures the README gives, on a relay nobody set others on.
func TestARelayHas1024PlacesAndAnAddress256OfThem(t *testing.T) {
	relay := &Relay{}
	for n := range 4 {
		for i := range 256 {
			if full := place(relay, clientAt(n)); full != "" {
				t.Fatalf("address %d was refused its place %d: %s", n+1, i+1, full)
			}
		}
		if n < 3 {
			if full := place(relay, clientAt(n)); !strings.Contains(full, "this address has 256 tunnels") {
				t.Fatalf("address %d asked for a 257th place and was told %q", n+1, full)
			}
		}
	}
	if full := place(relay, clientAt(4)); !strings.Contains(full, "this exit has 1024 tunnels") {
		t.Errorf("a fifth address asked for the 1025th place and was told %q", full)
	}
}

// meeting is who a client is, said to every client at once: none is told
// before all have asked.
type meeting struct {
	PeerResolver
	all sync.WaitGroup
}

func (m *meeting) WhoIs(ctx context.Context, remote net.Addr) (netip.Addr, error) {
	m.all.Done()
	m.all.Wait()
	return m.PeerResolver.WhoIs(ctx, remote)
}

// Requests that arrive together are carried up to the limit exactly, whichever
// of the two it is, and 6net is asked about those alone.
func TestManyRequestsAtOnceAreCarriedToTheLimitExactly(t *testing.T) {
	const asking, limit = 60, 20
	for name, c := range map[string]struct {
		most, each int
		from       func(i int) netip.Addr
	}{
		"in all, each from its own address": {limit, asking, clientAt},
		"from one address":                  {asking, limit, func(int) netip.Addr { return clientAt(0) }},
	} {
		t.Run(name, func(t *testing.T) {
			e := newExit(t, c.most, c.each)
			together := &meeting{PeerResolver: e.peers}
			together.all.Add(asking)
			e.Peers = together

			var clients []*net.TCPConn
			for i := range asking {
				clients = append(clients, e.dial(c.from(i)))
			}
			answers := make(chan string, asking)
			for _, client := range clients {
				go func() {
					_, _ = io.WriteString(client, asks)
					answers <- answer(client)
				}()
			}
			carried, refused := 0, 0
			for range asking {
				switch got := <-answers; {
				case strings.HasPrefix(got, "HTTP/1.1 200 "):
					carried++
				case strings.HasPrefix(got, "HTTP/1.1 429 "):
					refused++
				default:
					t.Errorf("a request was answered %q", got)
				}
			}
			if carried != limit || refused != asking-limit {
				t.Errorf("%d requests at once: %d carried and %d refused, want %d and %d", asking, carried, refused, limit, asking-limit)
			}
			if asked := e.admits.Load(); asked != limit {
				t.Errorf("6net was asked about %d requests, want the %d there was a place for", asked, limit)
			}
			if all, _ := e.taken(); all != limit {
				t.Errorf("%d places are taken, want %d", all, limit)
			}
		})
	}
}

// An address that has all it may have is refused one more, and the others are
// not, until there is no place at all.
func TestAnAddressWithAllItsPlacesLeavesTheRestToOthers(t *testing.T) {
	e := newExit(t, 5, 2)
	a, b, c := clientAt(0), clientAt(1), clientAt(2)

	first, _ := e.open(a)
	e.open(a)
	if got := e.full(a); !strings.Contains(got, "X-Egress-Reason: this address has 2 tunnels already") {
		t.Errorf("an address with all its places was told %q", got)
	}
	e.open(b)
	e.open(b)
	e.open(c)
	if got := e.full(c); !strings.Contains(got, "X-Egress-Reason: this exit has 5 tunnels already") {
		t.Errorf("an address with a place left was told %q by an exit with none", got)
	}

	_ = first.SetLinger(0)
	_ = first.Close()
	eventually(t, "the place of a tunnel whose client broke it", func() bool { all, _ := e.taken(); return all == 4 })
	e.open(c)
	if asked := e.admits.Load(); asked != 6 {
		t.Errorf("6net was asked %d times, want 6: once for each tunnel, and not for what was refused", asked)
	}
}

func eventually(t *testing.T, what string, is func() bool) {
	t.Helper()
	for end := time.Now().Add(10 * time.Second); !is(); time.Sleep(5 * time.Millisecond) {
		if time.Now().After(end) {
			t.Fatalf("waited ten seconds for %s", what)
		}
	}
}

// A tunnel's place is given back however the tunnel ends, and the next request
// has it.
func TestATunnelsPlaceIsGivenBackHoweverItEnds(t *testing.T) {
	finish := func(t *testing.T, conn *net.TCPConn) {
		t.Helper()
		if err := conn.CloseWrite(); err != nil {
			t.Fatal(err)
		}
	}
	for name, end := range map[string]func(t *testing.T, client, host *net.TCPConn){
		"both ends finish": func(t *testing.T, client, host *net.TCPConn) {
			finish(t, client)
			finish(t, host)
		},
		"the client breaks": func(_ *testing.T, client, _ *net.TCPConn) {
			_ = client.SetLinger(0)
			_ = client.Close()
		},
		"the host breaks": func(_ *testing.T, _, host *net.TCPConn) {
			_ = host.SetLinger(0)
			_ = host.Close()
		},
		// The client neither finishes nor breaks: its time runs out.
		"the host finishes and the client does nothing": func(t *testing.T, _, host *net.TCPConn) {
			finish(t, host)
		},
	} {
		t.Run(name, func(t *testing.T) {
			e := newExit(t, 1, 1)
			e.Linger = 300 * time.Millisecond
			client, host := e.open(clientAt(0))
			e.full(clientAt(0))
			end(t, client, host)
			e.WaitIdle()
			e.nothingTaken("the tunnel is over")
			e.open(clientAt(0))
		})
	}
}

// While one end has finished and the other may still go on, the tunnel is open
// and keeps its place.
func TestATunnelWithOneEndFinishedKeepsItsPlace(t *testing.T) {
	e := newExit(t, 1, 1)
	client, host := e.open(clientAt(0))
	if err := client.CloseWrite(); err != nil {
		t.Fatal(err)
	}
	if got, err := heard(t, host); err != nil || got != "" {
		t.Fatalf("the host heard %q, %v, want the client's end", got, err)
	}
	e.full(clientAt(0))
}

// A relay that is shut has no place taken, by a tunnel or by a request that is
// still being decided.
func TestARelayThatIsShutHasNoPlaceTaken(t *testing.T) {
	e := newExit(t, 2, 2)
	e.open(clientAt(0))
	h := newHeld()
	e.Lookup = func(ctx context.Context, _ string) ([]netip.Addr, error) { return nil, h.wait(ctx) }
	say(t, e.dial(clientAt(0)), asks)
	<-h.reached
	if all, _ := e.taken(); all != 2 {
		t.Fatalf("%d places are taken, want the tunnel's and the undecided request's", all)
	}
	ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
	defer cancel()
	if err := e.Shutdown(ctx); err != nil {
		t.Fatal(err)
	}
	e.nothingTaken("the relay is shut")
}

// A tunnel that is over has given its place back before 6net has taken the
// report of it.
func TestAPlaceDoesNotWaitForTheReport(t *testing.T) {
	e := newExit(t, 1, 1)
	reporting, taken := make(chan struct{}, 2), make(chan struct{})
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if strings.HasSuffix(r.URL.Path, "/close") {
			reporting <- struct{}{}
			<-taken
			return
		}
		_, _ = io.WriteString(w, `{"decision":"admit","fact_id":"f-1"}`)
	}))
	t.Cleanup(server.Close)
	t.Cleanup(func() { close(taken) })
	e.Admit = NewAdmitClient(server.Client(), server.URL, "cred")
	e.Admit.Timeout = 30 * time.Second

	client, _ := e.open(clientAt(0))
	_ = client.SetLinger(0)
	_ = client.Close()
	<-reporting
	e.open(clientAt(0))
}

// A request that is refused after it took its place has given it back by the
// time its client can read the refusal.
func TestARefusedRequestHasGivenItsPlaceBackWhenItIsAnswered(t *testing.T) {
	answers := func(body string) func(*testing.T, *exit) {
		return func(t *testing.T, e *exit) {
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				_, _ = io.WriteString(w, body)
			}))
			t.Cleanup(server.Close)
			e.Admit = NewAdmitClient(server.Client(), server.URL, "cred")
		}
	}
	for name, c := range map[string]struct {
		status string
		set    func(*testing.T, *exit)
	}{
		"6net refuses":     {" 403 ", answers(`{"decision":"refuse","reason":"not_allowlisted"}`)},
		"6net says nought": {" 502 ", answers(`nothing that can be read`)},
		"the name has no address": {" 502 ", func(_ *testing.T, e *exit) {
			e.Lookup = func(context.Context, string) ([]netip.Addr, error) { return nil, errors.New("no such name") }
		}},
		"the address is out of bounds": {" 403 ", func(_ *testing.T, e *exit) {
			e.Hygiene = func([]netip.Addr) error { return errors.New("out of bounds") }
		}},
		"the host does not answer": {" 502 ", func(_ *testing.T, e *exit) {
			e.Dial = func(context.Context, string, string) (net.Conn, error) { return nil, errors.New("refused") }
		}},
	} {
		t.Run(name, func(t *testing.T) {
			e := newExit(t, 1, 1)
			c.set(t, e)
			// Twice, so that a place that was kept is missed.
			for range 2 {
				client := e.dial(clientAt(0))
				say(t, client, asks)
				if got := answer(client); !strings.Contains(got, c.status) {
					t.Fatalf("the request was answered %q, want%s", got, c.status)
				}
				e.nothingTaken("the refusal was read")
			}
		})
	}
}

// What cannot be read, or asked for, or said to be anybody's, is never given a
// place: it has its own refusal from an exit that has none left.
func TestWhatIsNoRequestOfAKnownClientTakesNoPlace(t *testing.T) {
	e := newExit(t, 1, 1)
	e.open(clientAt(0))
	for name, c := range map[string]struct {
		from       netip.Addr
		says, want string
	}{
		"another method":     {clientAt(0), "GET http://example.test/ HTTP/1.1\r\nHost: example.test\r\n\r\n", "HTTP/1.1 405 "},
		"no port":            {clientAt(0), "CONNECT example.test HTTP/1.1\r\nHost: example.test\r\n\r\n", "HTTP/1.1 400 "},
		"a literal":          {clientAt(0), "CONNECT 192.0.2.1:443 HTTP/1.1\r\nHost: 192.0.2.1:443\r\n\r\n", "HTTP/1.1 403 "},
		"nobody it knows":    {netip.Addr{}, asks, "HTTP/1.1 403 "},
		"what is no request": {clientAt(0), "nothing it can read\r\n\r\n", ""},
	} {
		t.Run(name, func(t *testing.T) {
			client := e.dial(c.from)
			say(t, client, c.says)
			got, err := heard(t, client)
			if err != nil || !strings.HasPrefix(got, c.want) || c.want == "" && got != "" {
				t.Errorf("it was answered %q and then %v, want %q", got, err, c.want)
			}
		})
	}
	if all, from := e.taken(); all != 1 || from[clientAt(0)] != 1 {
		t.Errorf("%d places are taken, by %v, want the one tunnel's", all, from)
	}
}

// A request there is no place for is refused without 6net being asked or told.
func TestARequestThereIsNoPlaceForIsNotReported(t *testing.T) {
	e := newExit(t, 1, 1)
	client, _ := e.open(clientAt(0))
	e.full(clientAt(0))
	e.full(clientAt(1))
	_ = client.SetLinger(0)
	_ = client.Close()
	e.WaitIdle()
	if asked, told := e.admits.Load(), e.closes.Load(); asked != 1 || told != 1 {
		t.Errorf("6net was asked %d times and told %d times, want once each, for the tunnel", asked, told)
	}
}

// A program that goes through this node's own proxy reads the relay's refusal
// as the relay gave it.
func TestAProgramBehindThePreflightReadsThatThereIsNoPlace(t *testing.T) {
	e := newExit(t, 1, 1)
	e.open(clientAt(0))

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	proxy := &Preflight{DialRelay: func(context.Context) (net.Conn, error) { return e.dial(clientAt(0)), nil }}
	go proxy.Serve(ln)

	program, err := net.Dial("tcp", ln.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer program.Close()
	say(t, program, asks)
	got, err := heard(t, program)
	if err != nil || !strings.HasPrefix(got, "HTTP/1.1 429 ") || !strings.Contains(got, "this address has 1 tunnels already") {
		t.Errorf("the program read %q and then %v, want the relay's 429 and the end of the stream", got, err)
	}
}

// The node says which of its exits had no place, and for whom, and says it only
// so often.
func TestTheNodeSaysWhichExitHadNoPlace(t *testing.T) {
	e := newExit(t, 0, 0)
	var mu sync.Mutex
	var lines []string
	factory := &loopbackListeners{}
	relays := &Relays{
		Listen: factory,
		Wire: func(*config.Document) Config {
			return Config{
				Services:  []ServiceConfig{{Kind: "egress", Org: "acme", Port: 8443, State: "approved"}},
				Addresses: map[string]string{"acme": "fd06:6e7:0:1::a"},
				Admit:     e.Admit,
				Peers:     func(netip.Addr) PeerResolver { return e.peers },
				Dial:      e.Dial,
				Lookup:    e.Lookup,
			}
		},
		Log: func(format string, args ...any) {
			mu.Lock()
			defer mu.Unlock()
			lines = append(lines, fmt.Sprintf(format, args...))
		},
	}
	t.Cleanup(relays.StopAll)
	l := listener{org: "acme", address: "fd06:6e7:0:1::a", port: 8443}
	relays.bind(relays.Wire(nil), []listener{l}, nil)

	relay := relays.running[l].Relay
	for range MaxClientTunnels {
		if full := place(relay, clientAt(0)); full != "" {
			t.Fatal(full)
		}
	}
	e.ln = factory.ln
	for range 12 {
		e.full(clientAt(0))
	}

	mu.Lock()
	defer mu.Unlock()
	const want = "egress: acme [fd06:6e7:0:1::a]:8443: refused fd06:6e7:0:1::1: this address has 256 tunnels already, which is the most one has at once"
	said := 0
	for _, line := range lines {
		if line == want {
			said++
		}
	}
	if said < 1 || said > 6 {
		t.Errorf("twelve refusals were said %d times, want the first five or so: %q", said, lines)
	}
}
