package gateway

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/tsnode"
)

// What the gateway does with a lease that is open already (open.go).

// testGrace is the grace the tests below give a lease, where the real one
// would make each of them three seconds long.
const testGrace = 300 * time.Millisecond

// pair is a TCP connection over loopback, both ends: what a lease's onward
// connection is in these tests, with the far end in the test's hands.
func pair(t *testing.T) (near, far net.Conn) {
	t.Helper()

	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listening for a pair: %v", err)
	}
	defer listener.Close()

	accepted := make(chan net.Conn, 1)
	go func() {
		conn, err := listener.Accept()
		if err != nil {
			close(accepted)
			return
		}
		accepted <- conn
	}()

	near, err = net.Dial("tcp", listener.Addr().String())
	if err != nil {
		t.Fatalf("dialling a pair: %v", err)
	}
	far, ok := <-accepted
	if !ok {
		t.Fatal("a pair was not accepted")
	}
	t.Cleanup(func() { near.Close(); far.Close() })

	return near, far
}

// order is what was closed, in the order it was.
type order struct {
	mu     sync.Mutex
	closed []string
}

func (o *order) note(what string) {
	o.mu.Lock()
	defer o.mu.Unlock()
	o.closed = append(o.closed, what)
}

func (o *order) String() string {
	o.mu.Lock()
	defer o.mu.Unlock()
	return strings.Join(o.closed, ", ")
}

// noted is a connection that says when it is closed.
type noted struct {
	net.Conn
	name  string
	order *order
	once  sync.Once
}

func (n *noted) Close() error {
	n.once.Do(func() { n.order.note(n.name) })
	return n.Conn.Close()
}

func (n *noted) Reset() error {
	n.once.Do(func() { n.order.note(n.name) })
	reset(n.Conn)
	return nil
}

func (n *noted) CloseWrite() error {
	if half, ok := n.Conn.(interface{ CloseWrite() error }); ok {
		return half.CloseWrite()
	}
	return nil
}

// carrying is a gateway with one directory, and what its leases dial.
type carrying struct {
	t         *testing.T
	lease     *Lease
	directory *Services
	api       string
	log       *leaseLog

	mu  sync.Mutex
	far []net.Conn
}

// dialled is how many onward dials the gateway has made.
func (c *carrying) dialled() int {
	c.mu.Lock()
	defer c.mu.Unlock()
	return len(c.far)
}

// carries builds a gateway whose directory holds what is given, with a grace
// of testGrace. Every onward dial opens a pair and keeps the far end.
func carries(t *testing.T, leasable ...config.Service) *carrying {
	t.Helper()

	c := &carrying{t: t, log: &leaseLog{}, directory: &Services{}}
	c.say(leasable)
	c.lease = NewLease([][]byte{testSecret}, c.directory, func(context.Context, netip.Addr, netip.AddrPort) (net.Conn, error) {
		near, far := pair(t)
		c.mu.Lock()
		c.far = append(c.far, far)
		c.mu.Unlock()
		return near, nil
	}, c.log.logf)
	c.lease.Grace = testGrace
	c.api = leaseAPI(t, c.lease).URL

	return c
}

// say gives the gateway a document whose directory is what is given. A nil
// directory is a document that carries none.
func (c *carrying) say(leasable []config.Service) {
	c.t.Helper()
	c.apply(&config.Document{Leasable: leasable}, gatewaySource)
}

func (c *carrying) apply(document *config.Document, source string) {
	c.t.Helper()

	grants, err := tsnode.ParseGrants([]tsnode.ConfigGrant{{Org: leasedOrg, Address: source, Label: "gateway"}})
	if err != nil {
		c.t.Fatalf("parsing the grants: %v", err)
	}
	c.directory.Apply(document, grants)
}

// opened asks for a lease to the service every test leases, connects to it,
// and answers the caller's end and the service's end once a line has gone
// each way.
func (c *carrying) opened() (caller, service net.Conn) {
	c.t.Helper()

	caller = c.connected(c.asked())
	service = c.farEnd()
	flows(c.t, caller, service)

	return caller, service
}

func (c *carrying) asked() leaseGranted {
	c.t.Helper()
	return c.askedFor(leasedService)
}

// openedTo is opened, for the service of the id given.
func (c *carrying) openedTo(id string) (caller, service net.Conn) {
	c.t.Helper()

	c.mu.Lock()
	dialled := len(c.far)
	c.mu.Unlock()

	caller = c.connected(c.askedFor(id))
	settled(c.t, "the lease dials onward", func() bool {
		c.mu.Lock()
		defer c.mu.Unlock()
		return len(c.far) > dialled
	})
	service = c.farEnd()
	flows(c.t, caller, service)

	return caller, service
}

func (c *carrying) askedFor(id string) leaseGranted {
	c.t.Helper()

	request, err := http.NewRequest(http.MethodPost, c.api+LeasePath,
		strings.NewReader(fmt.Sprintf(`{"node_service_id":%q}`, id)))
	if err != nil {
		c.t.Fatalf("building the lease request: %v", err)
	}
	request.Header.Set("Authorization", "Bearer "+mintLeaseBearer(c.t, testSecret, time.Now(), id))
	response, err := http.DefaultClient.Do(request)
	if err != nil {
		c.t.Fatalf("asking for a lease: %v", err)
	}
	defer response.Body.Close()

	return granted(c.t, response)
}

func (c *carrying) connected(answer leaseGranted) net.Conn {
	c.t.Helper()

	caller, err := net.DialTimeout("tcp", net.JoinHostPort(answer.Host, strconv.Itoa(answer.Port)), 2*time.Second)
	if err != nil {
		c.t.Fatalf("dialling the lease: %v", err)
	}
	c.t.Cleanup(func() { caller.Close() })

	return caller
}

// farEnd is the service's end of the onward connection dialled last.
func (c *carrying) farEnd() net.Conn {
	c.t.Helper()

	var far net.Conn
	settled(c.t, "the lease dials onward", func() bool {
		c.mu.Lock()
		defer c.mu.Unlock()
		if len(c.far) == 0 {
			return false
		}
		far = c.far[len(c.far)-1]
		return true
	})

	return far
}

// settled waits until what was asked for is so, and fails if it never is.
func settled(t *testing.T, what string, so func() bool) {
	t.Helper()
	for deadline := time.Now().Add(10 * time.Second); time.Now().Before(deadline); time.Sleep(2 * time.Millisecond) {
		if so() {
			return
		}
	}
	t.Fatalf("never so: %s", what)
}

// flows sends a line each way and fails unless both arrive.
func flows(t *testing.T, caller, service net.Conn) {
	t.Helper()

	for _, way := range []struct {
		name     string
		from, to net.Conn
	}{{"from the caller to the service", caller, service}, {"from the service to the caller", service, caller}} {
		if _, err := way.from.Write([]byte("line\n")); err != nil {
			t.Fatalf("writing %s: %v", way.name, err)
		}
		got := make([]byte, 5)
		_ = way.to.SetReadDeadline(time.Now().Add(5 * time.Second))
		if _, err := io.ReadFull(way.to, got); err != nil || string(got) != "line\n" {
			t.Fatalf("nothing arrived %s: %q, %v", way.name, got, err)
		}
		_ = way.to.SetReadDeadline(time.Time{})
	}
}

// ends reads conn until it ends, and answers how long that took and whether
// it did inside the time given. A connection that is closed ends with EOF or
// with a reset; one that is open ends with the deadline.
func ends(conn net.Conn, within time.Duration) (time.Duration, bool) {
	began := time.Now()
	_ = conn.SetReadDeadline(began.Add(within))
	defer conn.SetReadDeadline(time.Time{})

	_, err := io.Copy(io.Discard, conn)
	var timeout interface{ Timeout() bool }
	if errors.As(err, &timeout) && timeout.Timeout() {
		return time.Since(began), false
	}
	return time.Since(began), true
}

// bothEnd fails unless the caller's end and the service's end are both ended
// inside the time given, and answers how long the later one took.
func bothEnd(t *testing.T, caller, service net.Conn, within time.Duration) time.Duration {
	t.Helper()

	type ended struct {
		took time.Duration
		did  bool
	}
	results := make(chan ended, 2)
	for _, conn := range []net.Conn{caller, service} {
		go func() {
			took, did := ends(conn, within)
			results <- ended{took, did}
		}()
	}
	first, second := <-results, <-results
	if !first.did || !second.did {
		t.Fatalf("the lease was not closed at both ends inside %s", within)
	}

	return max(first.took, second.took)
}

func moved(service config.Service, change func(*config.Service)) config.Service {
	change(&service)
	return service
}

// A lease is closed, at both ends, when the directory would no longer make
// it: after the grace and not before, and the gateway says which service. Its
// caller reads a reset.
func TestALeaseIsClosedAtBothEndsWhenItsServiceLeavesTheDirectory(t *testing.T) {
	another := moved(approvedService(), func(s *config.Service) { s.ID = "0198f3c1-0000-0000-0000-00000000000a"; s.Port = 4445 })

	for name, leaves := range map[string]func(*carrying){
		"the directory is empty":               func(c *carrying) { c.say([]config.Service{}) },
		"it holds other services and not this": func(c *carrying) { c.say([]config.Service{another}) },
		"the service is there and was removed": func(c *carrying) {
			c.say([]config.Service{moved(approvedService(), func(s *config.Service) { s.State = "removed" })})
		},
		"the service is there and waits": func(c *carrying) {
			c.say([]config.Service{moved(approvedService(), func(s *config.Service) { s.State = "declared" })})
		},
		"the service is at another address": func(c *carrying) {
			c.say([]config.Service{moved(approvedService(), func(s *config.Service) { s.Address = "fd06:6e7:0:1::a" })})
		},
		"the service is on another port": func(c *carrying) {
			c.say([]config.Service{moved(approvedService(), func(s *config.Service) { s.Port = 4445 })})
		},
		"the gateway has another address there": func(c *carrying) {
			c.apply(&config.Document{Leasable: []config.Service{approvedService()}}, "fd06:6e7:0:1::2")
		},
		"the service is at an address of the gateway's own": func(c *carrying) {
			c.say([]config.Service{moved(approvedService(), func(s *config.Service) { s.Address = gatewaySource })})
		},
		"another service has taken its id's row": func(c *carrying) {
			c.say([]config.Service{another, moved(approvedService(), func(s *config.Service) { s.State = "removed" })})
		},
		// A lease is to a service by its id. Another service at the address
		// and port this one had is another service.
		"another service is at its address and port": func(c *carrying) {
			c.say([]config.Service{moved(approvedService(), func(s *config.Service) { s.ID = another.ID })})
		},
		// The entry was read and so were the grants: this gateway holds no
		// address in the service's organization, so it would make no lease
		// there.
		"the gateway holds no grant in its organization": func(c *carrying) {
			c.directory.Apply(&config.Document{Leasable: []config.Service{approvedService()}}, nil)
		},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()

			c := carries(t, approvedService())
			caller, service := c.opened()

			left := time.Now()
			leaves(c)

			if took, did := ends(service, testGrace/2); did {
				t.Fatalf("the lease was closed %s after its service left, inside a grace of %s", took.Round(time.Millisecond), testGrace)
			}
			if _, did := ends(service, 5*time.Second); !did {
				t.Error("the lease was not closed at its service's end")
			}
			readsPart(t, "caller", caller, "")
			if took := time.Since(left); took < testGrace {
				t.Errorf("the lease was closed %s after its service left, before the grace of %s was over", took.Round(time.Millisecond), testGrace)
			}

			// Which lease, by its service's id and by where it went from and
			// to, and why: neither end of the lease is told, so this line is
			// where it is said.
			line := fmt.Sprintf("gateway: closed the lease to [%s]:%d from %s in %s (node service %s): the service was withdrawn, "+
				"and has been out of this gateway's directory for %s",
				leasedAddress, leasedPort, gatewaySource, leasedOrg, leasedService, testGrace)
			settled(t, "the gateway says which lease it closed and why", func() bool {
				return strings.Contains(c.log.String(), line)
			})
			if said := strings.Count(c.log.String(), "closed the lease"); said != 1 {
				t.Errorf("the gateway said %d time(s) that it closed a lease, want once:\n%s", said, c.log.String())
			}
			settled(t, "the lease gives its slot back", func() bool { return c.lease.slotsTaken() == 0 })
		})
	}
}

// What cannot be read is no change, never a withdrawal: a lease stays open,
// and goes on carrying, through everything that does not say its service has
// left.
func TestALeaseIsLeftOpenByWhatDoesNotSayItsServiceLeft(t *testing.T) {
	another := moved(approvedService(), func(s *config.Service) { s.ID = "0198f3c1-0000-0000-0000-00000000000a"; s.Port = 4445 })

	decoded := func(text string) func(*carrying) {
		return func(c *carrying) {
			var document config.Document
			if err := json.Unmarshal([]byte(text), &document); err != nil {
				c.t.Fatalf("decoding %s: %v", text, err)
			}
			c.apply(&document, gatewaySource)
		}
	}

	for name, happens := range map[string]func(*carrying){
		"no document comes at all":                 func(*carrying) {},
		"the same directory comes again":           func(c *carrying) { c.say([]config.Service{approvedService()}) },
		"the directory gains a service":            func(c *carrying) { c.say([]config.Service{another, approvedService()}) },
		"a document with no directory in it":       func(c *carrying) { c.say(nil) },
		"a document as text, with no leasable key": decoded(`{"revision": 7}`),
		"a document as text, with leasable null":   decoded(`{"revision": 7, "leasable": null}`),
		"no directory, and then none again":        func(c *carrying) { c.say(nil); c.say(nil) },
		"the entry's address cannot be read": func(c *carrying) {
			c.say([]config.Service{moved(approvedService(), func(s *config.Service) { s.Address = "" })})
		},
		"the entry's address is not an address": func(c *carrying) {
			c.say([]config.Service{moved(approvedService(), func(s *config.Service) { s.Address = "half a docu" })})
		},
		"the entry's port cannot be read": func(c *carrying) {
			c.say([]config.Service{moved(approvedService(), func(s *config.Service) { s.Port = 0 })})
		},
		"the entry's address is one no organization holds": func(c *carrying) {
			c.say([]config.Service{moved(approvedService(), func(s *config.Service) { s.Address = "2001:db8::9" })})
		},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()

			c := carries(t, approvedService())
			caller, service := c.opened()

			happens(c)

			if took, did := ends(service, 3*testGrace); did {
				t.Fatalf("the lease was closed %s after it", took.Round(time.Millisecond))
			}
			flows(t, caller, service)
			if said := c.log.String(); strings.Contains(said, "closed") {
				t.Errorf("the gateway says it closed a lease:\n%s", said)
			}
		})
	}
}

// A document with no directory in it changes nothing for a lease that is
// open, and it does not undo a directory that said the service had left
// either: the count that was running goes on.
func TestADocumentWithNoDirectoryNeitherStartsNorStopsTheCount(t *testing.T) {
	c := carries(t, approvedService())
	caller, service := c.opened()

	c.say([]config.Service{})
	c.say(nil)

	bothEnd(t, caller, service, 5*time.Second)
}

// A document that carries no directory says nothing of the directory, and
// what else it carries does not either: a lease is held to the last directory
// that was read with the grants that came with that one, and not with the
// grants of a document that had no directory to read them against.
func TestADocumentWithNoDirectoryAndOtherGrantsClosesNothing(t *testing.T) {
	c := carries(t, approvedService())
	caller, service := c.opened()

	// The gateway's address in the organisation is another one in this
	// document: with a directory, that closes the lease (the case "the
	// gateway has another address there"). Without one it is no change.
	c.apply(&config.Document{}, "fd06:6e7:0:1::2")

	if took, did := ends(service, 3*testGrace); did {
		t.Fatalf("the lease was closed %s after a document with no directory", took.Round(time.Millisecond))
	}
	flows(t, caller, service)
	if said := c.log.String(); strings.Contains(said, "closed the lease") {
		t.Errorf("the gateway said it closed a lease:\n%s", said)
	}

	// And the next directory is read with its own grants.
	c.apply(&config.Document{Leasable: []config.Service{approvedService()}}, "fd06:6e7:0:1::2")
	bothEnd(t, caller, service, 5*time.Second)
}

// The decoder is what tells a directory that is empty from a document that
// has none, so what it makes of each is pinned here: the control planes in
// the field (874aae7, e3335f2 and main) all write `leasable` as a list in
// every document, `[]` for a node that is not a gateway and for a gateway
// with nothing to reach. Only that reads as "every service left".
func TestOnlyADirectoryThatWasWrittenReadsAsADirectory(t *testing.T) {
	for text, carried := range map[string]bool{
		`{"revision": 3, "services": [], "leasable": []}`: true,
		`{"revision": 3, "services": [], "leasable": [{"id": "` + leasedService + `", "kind": "api", "org": "acme", "port": 4444, "state": "approved", "address": "fd06:6e7:0:1::9"}]}`: true,
		`{"revision": 3, "services": []}`:                   false,
		`{"revision": 3, "services": [], "leasable": null}`: false,
		`{}`: false,
	} {
		var document config.Document
		if err := json.Unmarshal([]byte(text), &document); err != nil {
			t.Fatalf("decoding %s: %v", text, err)
		}
		if got := document.Leasable != nil; got != carried {
			t.Errorf("%s reads as carrying a directory: %t, want %t", text, got, carried)
		}

		// And a document that was stored and read back says the same.
		stored, err := json.Marshal(&document)
		if err != nil {
			t.Fatalf("storing %s: %v", text, err)
		}
		var again config.Document
		if err := json.Unmarshal(stored, &again); err != nil {
			t.Fatalf("reading back %s: %v", stored, err)
		}
		if got := again.Leasable != nil; got != carried {
			t.Errorf("%s, stored and read back, reads as carrying a directory: %t, want %t", text, got, carried)
		}
	}
}

// The first document after a start has nothing to close: a gateway that has
// just started carries no lease, whatever its directory says, and the first
// lease made under it is held to it like any other.
func TestTheFirstDocumentAfterAStartClosesNothing(t *testing.T) {
	c := &carrying{t: t, log: &leaseLog{}, directory: &Services{}}
	c.lease = NewLease([][]byte{testSecret}, c.directory, func(context.Context, netip.Addr, netip.AddrPort) (net.Conn, error) {
		near, far := pair(t)
		c.mu.Lock()
		c.far = append(c.far, far)
		c.mu.Unlock()
		return near, nil
	}, c.log.logf)
	c.lease.Grace = testGrace
	c.api = leaseAPI(t, c.lease).URL

	// Before any document the directory keeps whatever it is asked about.
	if !c.directory.Keeps(leasedService, reachable().target) {
		t.Error("a directory that has read nothing says a service has left it")
	}

	c.say([]config.Service{})
	c.say([]config.Service{approvedService()})
	time.Sleep(2 * testGrace)
	if said := c.log.String(); said != "" {
		t.Errorf("the gateway said something of its first documents:\n%s", said)
	}

	caller, service := c.opened()
	if took, did := ends(service, 2*testGrace); did {
		t.Fatalf("the first lease was closed %s after it opened", took.Round(time.Millisecond))
	}
	flows(t, caller, service)
}

// A service that is back inside the grace closes nothing, and one that goes
// again starts the count again: it is the time out of the directory running
// that closes a lease.
func TestAServiceThatComesBackInsideTheGraceClosesNothing(t *testing.T) {
	const grace = time.Second

	c := carries(t, approvedService())
	c.lease.Grace = grace
	caller, service := c.opened()

	c.say([]config.Service{})
	time.Sleep(grace / 2)
	c.say([]config.Service{approvedService()})

	if took, did := ends(service, 2*grace); did {
		t.Fatalf("the lease was closed %s after its service came back", took.Round(time.Millisecond))
	}
	flows(t, caller, service)

	// Out, back, and out again: closed a grace after the last time it left.
	c.say([]config.Service{})
	time.Sleep(grace * 3 / 4)
	c.say([]config.Service{approvedService()})
	c.say([]config.Service{})
	left := time.Now()

	bothEnd(t, caller, service, 10*time.Second)
	if took := time.Since(left); took < grace {
		t.Errorf("the lease was closed %s after its service last left, and the grace is %s: the count did not start again", took.Round(time.Millisecond), grace)
	}
}

// otherService is a second service in the organization of the one every test
// leases, on the same node and another port.
func otherService() config.Service {
	return moved(approvedService(), func(s *config.Service) { s.ID = "0198f3c1-0000-0000-0000-00000000000a"; s.Port = 4445 })
}

// A lease is closed for its own service leaving and for no other's: the lease
// to a service that is still in the directory goes on carrying.
func TestALeaseIsNotClosedWhenAnotherServiceLeavesTheDirectory(t *testing.T) {
	c := carries(t, approvedService(), otherService())
	leftCaller, leftService := c.opened()
	keptCaller, keptService := c.openedTo(otherService().ID)

	c.say([]config.Service{otherService()})

	bothEnd(t, leftCaller, leftService, 5*time.Second)
	if took, did := ends(keptService, 3*testGrace); did {
		t.Fatalf("the lease to a service still in the directory was closed %s after another service left", took.Round(time.Millisecond))
	}
	flows(t, keptCaller, keptService)
	if said := strings.Count(c.log.String(), "closed the lease"); said != 1 {
		t.Errorf("the gateway said %d time(s) that it closed a lease, want once:\n%s", said, c.log.String())
	}
}

// Every lease to a service that left is closed, not the first one found.
func TestEveryLeaseToAServiceThatLeftIsClosed(t *testing.T) {
	c := carries(t, approvedService())
	firstCaller, firstService := c.opened()
	secondCaller, secondService := c.openedTo(leasedService)

	left := time.Now()
	c.say([]config.Service{})

	bothEnd(t, firstCaller, firstService, 5*time.Second)
	bothEnd(t, secondCaller, secondService, 5*time.Second)
	if took := time.Since(left); took > 2*time.Second {
		t.Errorf("two leases to one service that left took %s to be closed, and one look at the directory closes both", took.Round(time.Millisecond))
	}
	settled(t, "the gateway says it closed each", func() bool { return strings.Count(c.log.String(), "closed the lease") == 2 })
	settled(t, "both slots are given back", func() bool { return c.lease.slotsTaken() == 0 })
}

// Two services that leave at different times each have their own grace: the
// lease to the one that left first is closed a grace after it left, and is
// not kept waiting for the other's.
func TestEachLeaseIsClosedAGraceAfterItsOwnServiceLeft(t *testing.T) {
	const grace = 2 * time.Second

	c := carries(t, approvedService(), otherService())
	c.lease.Grace = grace
	firstCaller, firstService := c.opened()
	secondCaller, secondService := c.openedTo(otherService().ID)

	firstLeft := time.Now()
	c.say([]config.Service{otherService()})
	time.Sleep(grace / 2)
	secondLeft := time.Now()
	c.say([]config.Service{})

	bothEnd(t, firstCaller, firstService, 5*time.Second)
	if took := time.Since(firstLeft); took < grace || took > grace+grace/3 {
		t.Errorf("the lease whose service left first was closed %s after it left, want a grace of %s", took.Round(time.Millisecond), grace)
	}
	if took, did := ends(secondService, time.Until(secondLeft.Add(grace*9/10))); did {
		t.Fatalf("the lease whose service left second was closed %s on, before its own grace was over", took.Round(time.Millisecond))
	}
	bothEnd(t, secondCaller, secondService, 5*time.Second)
	if took := time.Since(secondLeft); took < grace || took > grace+grace/3 {
		t.Errorf("the lease whose service left second was closed %s after it left, want a grace of %s", took.Round(time.Millisecond), grace)
	}
}

// The directory can change between a lease being asked for and its caller
// connecting, and while the onward dial is being made. The lease is held to
// the directory from the moment it is asked for, so its grace is counted from
// when its service left and not from when its caller came.
func TestALeaseWhoseServiceLeftBeforeItWasOpenIsClosed(t *testing.T) {
	// A caller that comes after the grace finds the lease gone: nothing is
	// dialled for it, the gateway says which lease it closed, and the slot
	// was given back when the grace was over.
	t.Run("a grace and more before its caller came", func(t *testing.T) {
		c := carries(t, approvedService())
		answer := c.asked()
		c.say([]config.Service{})

		settled(t, "the slot is given back when the grace is over", func() bool { return c.lease.slotsTaken() == 0 })
		time.Sleep(4 * testGrace)

		// The listener is closed, so the caller is refused; one that was
		// taken all the same would be closed with nothing dialled.
		if late, err := net.DialTimeout("tcp", net.JoinHostPort(answer.Host, strconv.Itoa(answer.Port)), 2*time.Second); err == nil {
			defer late.Close()
			if took, did := ends(late, 5*time.Second); !did {
				t.Errorf("a caller that came four graces after the service left was still connected %s on", took.Round(time.Millisecond))
			}
		}
		time.Sleep(testGrace)
		if n := c.dialled(); n != 0 {
			t.Errorf("the gateway dialled onward %d time(s) for a lease whose service left four graces before its caller came", n)
		}

		line := fmt.Sprintf("gateway: closed a lease nobody had connected to yet, to [%s]:%d from %s in %s (node service %s): the service was withdrawn, "+
			"and has been out of this gateway's directory for %s",
			leasedAddress, leasedPort, gatewaySource, leasedOrg, leasedService, testGrace)
		if said := c.log.String(); !strings.Contains(said, line) {
			t.Errorf("the gateway did not say which lease it closed and why:\n%s", said)
		}
	})

	// A caller that comes inside the grace is carried, and the lease is
	// closed a grace after the service left: the time before the caller came
	// counts.
	t.Run("inside the grace, before its caller came", func(t *testing.T) {
		const grace = 2 * time.Second

		c := carries(t, approvedService())
		c.lease.Grace = grace
		answer := c.asked()
		left := time.Now()
		c.say([]config.Service{})

		time.Sleep(grace * 6 / 10)
		caller := c.connected(answer)
		service := c.farEnd()
		flows(t, caller, service)

		bothEnd(t, caller, service, 5*time.Second)
		if took := time.Since(left); took < grace || took > grace+grace/3 {
			t.Errorf("the lease was closed %s after its service left, want a grace of %s counted from then", took.Round(time.Millisecond), grace)
		}
	})

	// A service that leaves and is back inside the grace, all before the
	// caller comes, costs the caller nothing: the lease is dialled and stays
	// open.
	t.Run("and came back inside the grace, before its caller came", func(t *testing.T) {
		const grace = time.Second

		c := carries(t, approvedService())
		c.lease.Grace = grace
		answer := c.asked()
		c.say([]config.Service{})
		time.Sleep(grace / 2)
		c.say([]config.Service{approvedService()})
		time.Sleep(grace)

		caller := c.connected(answer)
		service := c.farEnd()
		flows(t, caller, service)
		if took, did := ends(service, 2*grace); did {
			t.Fatalf("the lease was closed %s on, and its service was back inside the grace", took.Round(time.Millisecond))
		}
		flows(t, caller, service)
		if said := c.log.String(); strings.Contains(said, "closed") {
			t.Errorf("the gateway says it closed a lease:\n%s", said)
		}
	})

	t.Run("before its caller connected", func(t *testing.T) {
		c := carries(t, approvedService())
		answer := c.asked()
		c.say([]config.Service{})

		caller := c.connected(answer)
		service := c.farEnd()
		bothEnd(t, caller, service, 5*time.Second)
	})

	t.Run("while it was being dialled", func(t *testing.T) {
		directory := documented(t, approvedService())
		// The dial answers nothing. Each attempt says how it ended: given up
		// by the gateway, or run out of its own time, after which the gateway
		// would try again.
		var began sync.Once
		dialling := make(chan struct{})
		abandoned := make(chan error, 16)
		log := &leaseLog{}
		lease := NewLease([][]byte{testSecret}, directory, func(ctx context.Context, _ netip.Addr, _ netip.AddrPort) (net.Conn, error) {
			began.Do(func() { close(dialling) })
			<-ctx.Done()
			select {
			case abandoned <- ctx.Err():
			default:
			}
			return nil, ctx.Err()
		}, log.logf)
		lease.Grace = testGrace
		c := &carrying{t: t, lease: lease, directory: directory, log: log, api: leaseAPI(t, lease).URL}

		caller := c.connected(c.asked())
		<-dialling
		c.say([]config.Service{})

		// An attempt that ran out its own time first, on a slow machine, is
		// not the giving up: the one the gateway ended is.
		ranOut := 0
		for given, deadline := false, time.After(5*time.Second); !given; {
			select {
			case how := <-abandoned:
				if given = errors.Is(how, context.Canceled); !given {
					ranOut++
				}
			case <-deadline:
				t.Fatalf("the onward dial was not given up when the lease's service left: %d attempt(s) ran out their own time meanwhile", ranOut)
			}
		}
		if took, did := ends(caller, 5*time.Second); !did {
			t.Fatalf("the caller's connection was still open %s on", took.Round(time.Millisecond))
		}
		settled(t, "the lease gives its slot back", func() bool { return lease.slotsTaken() == 0 })
		if said := log.String(); strings.Contains(said, "could not be dialled") {
			t.Errorf("the gateway says the dial failed, of a lease it closed itself:\n%s", said)
		}
	})
}

// quiet is a directory that makes every lease and tells nobody when what it
// keeps changes: what it keeps is what the test says.
type quiet struct {
	stubDirectory
	mu    sync.Mutex
	keeps bool
}

func (q *quiet) Keeps(string, Target) bool {
	q.mu.Lock()
	defer q.mu.Unlock()
	return q.keeps
}

func (q *quiet) keep(keeps bool) {
	q.mu.Lock()
	defer q.mu.Unlock()
	q.keeps = keeps
}

func (*quiet) Changed(func()) {}

// A lease is held to the directory from the moment it is asked for. One the
// directory stopped making between being asked and the lease being held is
// closed a grace later, with nobody connected and no change told since: its
// listener is closed and its slot comes back, long before its own time is up.
func TestALeaseIsHeldToTheDirectoryFromTheMomentItIsAskedFor(t *testing.T) {
	directory := &quiet{stubDirectory: reachable()}
	log := &leaseLog{}
	lease := NewLease([][]byte{testSecret}, directory, func(context.Context, netip.Addr, netip.AddrPort) (net.Conn, error) {
		return nil, errors.New("nothing to dial")
	}, log.logf)
	lease.Grace = testGrace
	lease.TTL = time.Minute
	c := &carrying{t: t, lease: lease, log: log, api: leaseAPI(t, lease).URL}

	asked := time.Now()
	answer := c.asked()
	if held := lease.slotsTaken(); held != 1 {
		t.Fatalf("a lease that was asked for holds %d slot(s), want 1", held)
	}

	settled(t, "the slot of a lease the directory no longer makes is given back", func() bool { return lease.slotsTaken() == 0 })
	if took := time.Since(asked); took < testGrace || took > 5*time.Second {
		t.Errorf("the lease was closed %s after it was asked for, want a grace of %s", took.Round(time.Millisecond), testGrace)
	}
	if !refusesConnections(t, net.JoinHostPort(answer.Host, strconv.Itoa(answer.Port))) {
		t.Error("the listener of a lease the gateway closed still takes a connection")
	}
	if said := log.String(); !strings.Contains(said, "closed a lease nobody had connected to yet,") {
		t.Errorf("the gateway did not say that it closed the lease:\n%s", said)
	}
}

// The gateway looks at a lease again when its grace is over, and a caller
// can come between the grace ending and that look. It is not dialled: the
// lease is held to the directory when its caller connects as well.
func TestACallerThatComesAfterTheGraceAndBeforeTheNextLookIsNotDialled(t *testing.T) {
	directory := &quiet{stubDirectory: reachable(), keeps: true}
	dialled := make(chan struct{}, 4)
	log := &leaseLog{}
	lease := NewLease([][]byte{testSecret}, directory, func(context.Context, netip.Addr, netip.AddrPort) (net.Conn, error) {
		dialled <- struct{}{}
		return nil, errors.New("nothing to dial")
	}, log.logf)
	// No look comes by itself within the test.
	lease.Grace = time.Hour
	c := &carrying{t: t, lease: lease, log: log, api: leaseAPI(t, lease).URL}

	answer := c.asked()

	// The service left two hours ago, by the lease's own record, and nothing
	// has looked since.
	directory.keep(false)
	lease.mu.Lock()
	for held := range lease.leases {
		held.gone = time.Now().Add(-2 * time.Hour)
	}
	lease.mu.Unlock()

	// It is reset, and that can be before the caller's connect has returned.
	caller, err := net.DialTimeout("tcp", net.JoinHostPort(answer.Host, strconv.Itoa(answer.Port)), 2*time.Second)
	switch {
	case err == nil:
		defer caller.Close()
		if took, did := ends(caller, 5*time.Second); !did {
			t.Fatalf("the caller's connection was still open %s on", took.Round(time.Millisecond))
		}
	case !errors.Is(err, syscall.ECONNRESET):
		t.Fatalf("dialling the lease: %v", err)
	}
	settled(t, "the slot is given back", func() bool { return lease.slotsTaken() == 0 })
	select {
	case <-dialled:
		t.Error("the gateway dialled onward for a lease whose service had been gone for longer than the grace")
	default:
	}
	if said := log.String(); !strings.Contains(said, "closed the lease to") || strings.Contains(said, "could not be dialled") {
		t.Errorf("the gateway did not say that it closed the lease, or said it could not be dialled:\n%s", said)
	}
}

// A directory that cannot say whether it still makes a lease closes none.
func TestADirectoryThatCannotSayKeepsEveryLease(t *testing.T) {
	near, far := pair(t)
	lease := NewLease([][]byte{testSecret}, reachable(), func(context.Context, netip.Addr, netip.AddrPort) (net.Conn, error) {
		return near, nil
	}, nil)
	lease.Grace = testGrace
	c := &carrying{t: t, lease: lease, log: &leaseLog{}, api: leaseAPI(t, lease).URL}

	caller := c.connected(c.asked())
	flows(t, caller, far)
	lease.settle()
	if took, did := ends(far, 2*testGrace); did {
		t.Fatalf("the lease was closed %s on", took.Round(time.Millisecond))
	}
}

// A gateway told to leave withdrawn connections open leaves a lease open
// whose service has left its directory. Its stop still closes it.
func TestTheSwitchLeavesALeaseOpenWhoseServiceLeftAndAStopStillClosesIt(t *testing.T) {
	c := carries(t, approvedService())
	c.lease.LeaveWithdrawnOpen = true
	caller, service := c.opened()

	c.say([]config.Service{})
	if took, did := ends(service, 3*testGrace); did {
		t.Fatalf("the lease was closed %s after its service left, on a gateway told to leave it open", took.Round(time.Millisecond))
	}
	flows(t, caller, service)

	if open := c.lease.Stop(); open != 1 {
		t.Errorf("Stop says %d lease(s) were open, want 1", open)
	}
	bothEnd(t, caller, service, 5*time.Second)
}

// At a stop every open lease is closed at both ends, the far end first, and
// the gateway carries nothing new.
func TestAStopClosesEveryLeaseTheFarEndFirst(t *testing.T) {
	closes := &order{}
	directory := documented(t, approvedService())
	var (
		mu  sync.Mutex
		far []net.Conn
	)
	log := &leaseLog{}
	lease := NewLease([][]byte{testSecret}, directory, func(context.Context, netip.Addr, netip.AddrPort) (net.Conn, error) {
		near, service := pair(t)
		mu.Lock()
		far = append(far, service)
		n := len(far)
		mu.Unlock()
		return &noted{Conn: near, name: fmt.Sprintf("far end %d", n), order: closes}, nil
	}, log.logf)
	c := &carrying{t: t, lease: lease, directory: directory, log: log, api: leaseAPI(t, lease).URL}

	// Two leases open, and one asked for that nobody has connected to.
	callers := []net.Conn{c.connected(c.asked()), nil}
	settled(t, "the first lease dials", func() bool { mu.Lock(); defer mu.Unlock(); return len(far) == 1 })
	callers[1] = c.connected(c.asked())
	settled(t, "the second lease dials", func() bool { mu.Lock(); defer mu.Unlock(); return len(far) == 2 })
	for i := range callers {
		flows(t, callers[i], far[i])
	}
	unused := c.asked()

	// Each lease's own caller's end is the gateway's to close as well; it is
	// noted through the table the gateway holds.
	lease.mu.Lock()
	for held := range lease.leases {
		if held.client == nil {
			continue
		}
		held.client = &noted{Conn: held.client, name: "caller of " + held.upstream.(*noted).name, order: closes}
	}
	lease.mu.Unlock()

	if open := lease.Stop(); open != 2 {
		t.Errorf("Stop says %d lease(s) were open, want 2", open)
	}

	for i := range callers {
		if _, did := ends(far[i], 5*time.Second); !did {
			t.Errorf("lease %d was not closed at its service's end", i+1)
		}
		readsPart(t, "caller", callers[i], "")
	}
	got := closes.String()
	for _, n := range []string{"1", "2"} {
		farEnd, caller := strings.Index(got, "far end "+n), strings.Index(got, "caller of far end "+n)
		if farEnd < 0 || caller < 0 || farEnd > caller {
			t.Errorf("lease %s was closed in the order %q, want its far end and then its caller", n, got)
		}
	}
	if said := log.String(); !strings.Contains(said, "2 lease(s) were open when this gateway began to stop") {
		t.Errorf("the gateway did not say how many leases it closed:\n%s", said)
	}

	// The lease nobody connected to has no listener any more.
	if !refusesConnections(t, net.JoinHostPort(unused.Host, strconv.Itoa(unused.Port))) {
		t.Error("the listener of an unused lease still takes a connection after the stop")
	}

	// Nothing new is carried, and a second stop has nothing to close.
	response := askForLease(t, leaseAPI(t, lease), leasedService)
	if response.StatusCode != http.StatusServiceUnavailable {
		t.Errorf("a lease asked for after the stop was answered %d, want 503", response.StatusCode)
	}
	if open := lease.Stop(); open != 0 {
		t.Errorf("a second Stop says %d lease(s) were open, want none", open)
	}
	settled(t, "every slot is given back", func() bool { return lease.slotsTaken() == 0 })
}

// slowToClose is an onward connection whose close says it has begun and then
// waits to be let go.
type slowToClose struct {
	net.Conn
	closing chan struct{}
	release chan struct{}
	once    sync.Once
}

func (s *slowToClose) Close() error {
	s.once.Do(func() { close(s.closing) })
	<-s.release
	return s.Conn.Close()
}

// The gateway is stopping from the moment the stop begins, not from when it
// has closed what was open: a lease asked for while the stop is closing the
// others is refused, so nothing is left carried when the stop is over.
func TestALeaseAskedForWhileTheGatewayIsStoppingIsRefused(t *testing.T) {
	closing, release := make(chan struct{}), make(chan struct{})
	var (
		mu  sync.Mutex
		far []net.Conn
	)
	lease := NewLease([][]byte{testSecret}, documented(t, approvedService()), func(context.Context, netip.Addr, netip.AddrPort) (net.Conn, error) {
		near, service := pair(t)
		mu.Lock()
		defer mu.Unlock()
		far = append(far, service)
		if len(far) == 1 {
			return &slowToClose{Conn: near, closing: closing, release: release}, nil
		}
		return near, nil
	}, nil)
	api := leaseAPI(t, lease)
	c := &carrying{t: t, lease: lease, log: &leaseLog{}, api: api.URL}

	caller := c.connected(c.asked())
	settled(t, "the lease dials", func() bool { mu.Lock(); defer mu.Unlock(); return len(far) == 1 })
	flows(t, caller, far[0])

	// The stop is held in the middle of closing the one lease that is open.
	stopped := make(chan int, 1)
	go func() { stopped <- lease.Stop() }()
	select {
	case <-closing:
	case <-time.After(5 * time.Second):
		t.Fatal("the stop did not begin to close the open lease")
	}

	response := askForLease(t, api, leasedService)
	if response.StatusCode != http.StatusServiceUnavailable {
		t.Errorf("a lease asked for while the gateway was stopping was answered %d, want 503", response.StatusCode)
	}
	if response.StatusCode == http.StatusOK {
		// It was given: its caller comes, and the stop ends without it.
		late := c.connected(granted(t, response))
		defer late.Close()
	}

	close(release)
	select {
	case open := <-stopped:
		if open != 1 {
			t.Errorf("Stop says %d lease(s) were open, want 1", open)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("the stop did not end")
	}

	settled(t, "nothing is held once the stop is over", func() bool {
		lease.mu.Lock()
		defer lease.mu.Unlock()
		return len(lease.leases) == 0 && lease.taken == 0
	})
	mu.Lock()
	defer mu.Unlock()
	if len(far) != 1 {
		t.Errorf("the gateway dialled onward %d time(s), want only the lease that was open before the stop", len(far))
	}
}

// A lease that is being dialled when the gateway stops is given up, and its
// caller is told.
func TestAStopGivesUpALeaseThatIsBeingDialled(t *testing.T) {
	dialling := make(chan struct{})
	lease := NewLease([][]byte{testSecret}, documented(t, approvedService()), func(ctx context.Context, _ netip.Addr, _ netip.AddrPort) (net.Conn, error) {
		close(dialling)
		<-ctx.Done()
		return nil, ctx.Err()
	}, nil)
	c := &carrying{t: t, lease: lease, log: &leaseLog{}, api: leaseAPI(t, lease).URL}

	caller := c.connected(c.asked())
	<-dialling
	if open := lease.Stop(); open != 1 {
		t.Errorf("Stop says %d lease(s) were open, want the one being dialled", open)
	}
	if took, did := ends(caller, 5*time.Second); !did {
		t.Fatalf("the caller's connection was still open %s after the stop", took.Round(time.Millisecond))
	}
	settled(t, "the slot is given back", func() bool { return lease.slotsTaken() == 0 })
}

// A dial that comes back with a connection after the gateway closed the lease
// has made a connection nobody holds: it is closed, so the service is not
// left with an end that no caller is behind, and the slot is given back.
func TestAConnectionDialledAfterItsLeaseWasClosedIsClosed(t *testing.T) {
	for name, closes := range map[string]func(c *carrying){
		"the gateway stops": func(c *carrying) {
			if open := c.lease.Stop(); open != 1 {
				c.t.Errorf("Stop says %d lease(s) were open, want the one being dialled", open)
			}
		},
		"the service leaves the directory": func(c *carrying) {
			c.say([]config.Service{})
			time.Sleep(2 * testGrace)
		},
	} {
		t.Run(name, func(t *testing.T) {
			dialling, answer := make(chan struct{}), make(chan struct{})
			near, far := pair(t)

			c := &carrying{t: t, log: &leaseLog{}, directory: &Services{}}
			c.say([]config.Service{approvedService()})
			// A dial that does not hear that it was given up, and answers
			// when the test lets it.
			c.lease = NewLease([][]byte{testSecret}, c.directory, func(context.Context, netip.Addr, netip.AddrPort) (net.Conn, error) {
				close(dialling)
				<-answer
				return near, nil
			}, c.log.logf)
			c.lease.Grace = testGrace
			c.api = leaseAPI(t, c.lease).URL

			caller := c.connected(c.asked())
			<-dialling
			closes(c)
			if took, did := ends(caller, 5*time.Second); !did {
				t.Fatalf("the caller's connection was still open %s after the lease was closed", took.Round(time.Millisecond))
			}

			close(answer)
			if took, did := ends(far, 5*time.Second); !did {
				t.Fatalf("the connection the dial came back with was still open %s on, with no caller behind it", took.Round(time.Millisecond))
			}
			settled(t, "the slot is given back", func() bool { return c.lease.slotsTaken() == 0 })
			if said := c.log.String(); strings.Contains(said, "could not be dialled") {
				t.Errorf("the gateway said the lease could not be dialled, and it closed it itself:\n%s", said)
			}
		})
	}
}

// heldLease is a lease to the service every test leases, in the gateway's
// hands as one that was asked for is, with a listener of its own.
func heldLease(t *testing.T, lease *Lease) *carried {
	t.Helper()

	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("binding a lease listener: %v", err)
	}
	t.Cleanup(func() { listener.Close() })

	held, ok := lease.awaits(leasedService, reachable().target, listener)
	if !ok {
		t.Fatal("the lease was not held")
	}

	return held
}

// A caller that connects to a lease as the gateway stops is not carried.
func TestALeaseThatBeginsAfterTheStopIsNotCarried(t *testing.T) {
	dialled := make(chan struct{}, 1)
	lease := NewLease([][]byte{testSecret}, documented(t, approvedService()), func(context.Context, netip.Addr, netip.AddrPort) (net.Conn, error) {
		dialled <- struct{}{}
		return nil, errors.New("nothing to dial")
	}, nil)

	held := heldLease(t, lease)
	lease.mu.Lock()
	lease.stopped = true
	lease.mu.Unlock()

	near, far := pair(t)
	lease.forward(t.Context(), held, far)

	select {
	case <-dialled:
		t.Fatal("a lease that began after the stop was dialled onward")
	default:
	}
	if took, did := ends(near, 5*time.Second); !did {
		t.Fatalf("its caller's connection was still open %s on", took.Round(time.Millisecond))
	}
}

// A caller whose lease reaches no service reads a reset, and not the end of a
// stream that no service ended: whether the dial failed or the gateway closed
// the lease first, and whether or not the caller had ended its own side.
func TestACallerWhoseLeaseReachesNoServiceIsReset(t *testing.T) {
	// closes is what the gateway does first when it closes a lease (sever),
	// and all it has done where the dial comes back before the rest.
	closes := func(lease *Lease, held *carried) {
		lease.mu.Lock()
		defer lease.mu.Unlock()
		held.closed = true
	}
	refused := errors.New("connection was refused")

	for name, c := range map[string]struct {
		before func(*Lease, *carried)
		dial   func(*testing.T, context.Context, *Lease, *carried) (net.Conn, error)
		says   string
	}{
		"the service refuses it": {
			dial: func(*testing.T, context.Context, *Lease, *carried) (net.Conn, error) { return nil, refused },
			says: "could not be dialled in 1 attempt(s): connection was refused",
		},
		"the service does not answer": {
			dial: func(_ *testing.T, ctx context.Context, _ *Lease, _ *carried) (net.Conn, error) {
				return unanswered(ctx)
			},
			says: "could not be dialled in",
		},
		"the gateway is stopping": {
			before: func(lease *Lease, _ *carried) {
				lease.mu.Lock()
				defer lease.mu.Unlock()
				lease.stopped = true
			},
		},
		"the lease was closed before its caller came": {before: closes},
		"the lease is closed and its dial given up": {
			dial: func(_ *testing.T, _ context.Context, lease *Lease, held *carried) (net.Conn, error) {
				closes(lease, held)
				return nil, context.Canceled
			},
		},
		"the lease is closed and its dial answered": {
			dial: func(t *testing.T, _ context.Context, lease *Lease, held *carried) (net.Conn, error) {
				closes(lease, held)
				near, far := pair(t)
				t.Cleanup(func() {
					if _, did := ends(far, 5*time.Second); !did {
						t.Error("the connection the dial came back with was left open")
					}
				})
				return near, nil
			},
		},
	} {
		for how, ended := range map[string]bool{"": false, ", the caller having ended its side": true} {
			t.Run(name+how, func(t *testing.T) {
				var held *carried
				var lease *Lease
				dialled := false
				log := &leaseLog{}
				lease = NewLease([][]byte{testSecret}, documented(t, approvedService()), func(ctx context.Context, _ netip.Addr, _ netip.AddrPort) (net.Conn, error) {
					dialled = true
					if c.dial == nil {
						return nil, errors.New("nothing to dial")
					}
					return c.dial(t, ctx, lease, held)
				}, log.logf)
				lease.DialAttempt = 50 * time.Millisecond
				lease.DialTimeout = 120 * time.Millisecond
				held = heldLease(t, lease)
				if c.before != nil {
					c.before(lease, held)
				}

				caller, client := pair(t)
				if ended {
					if err := caller.(*net.TCPConn).CloseWrite(); err != nil {
						t.Fatal(err)
					}
				}
				lease.forward(t.Context(), held, client)

				readsPart(t, "caller", caller, "")
				if dialled != (c.dial != nil) {
					t.Errorf("whether the lease was dialled onward is %t, want %t", dialled, c.dial != nil)
				}
				if said := log.String(); c.says == "" && said != "" || !strings.Contains(said, c.says) {
					t.Errorf("the gateway said %q, want %q in it, and nothing where that is empty", said, c.says)
				}
			})
		}
	}
}

// A lease that was asked for, and that nobody has connected to yet, is given
// up at a stop: its listener is closed, so a caller that comes later finds
// nothing there, and its slot comes back without waiting out the lease's time.
func TestAStopClosesTheListenerOfALeaseNobodyConnectedTo(t *testing.T) {
	c := carries(t, approvedService())
	answer := c.asked()
	if held := c.lease.slotsTaken(); held != 1 {
		t.Fatalf("a lease that was asked for holds %d slot(s), want 1", held)
	}

	if open := c.lease.Stop(); open != 0 {
		t.Errorf("the stop said %d lease(s) were open, and none had begun", open)
	}

	settled(t, "the slot of a lease nobody connected to is given back", func() bool { return c.lease.slotsTaken() == 0 })
	late, err := net.DialTimeout("tcp", net.JoinHostPort(answer.Host, strconv.Itoa(answer.Port)), 2*time.Second)
	if err == nil {
		late.Close()
		t.Fatal("the lease's listener still took a connection after the gateway stopped")
	}
	if said := c.log.String(); strings.Contains(said, "were open when this gateway began to stop") {
		t.Errorf("the gateway said leases were open, and none had begun:\n%s", said)
	}
}

// A lease that ends on its own, by both its ends hanging up, is out of the
// gateway's hands from then on: nothing of it is kept, its listener is
// forgotten, and a stop afterwards finds no lease open.
func TestALeaseThatEndsOnItsOwnLeavesNothingBehind(t *testing.T) {
	c := carries(t, approvedService())
	caller, service := c.opened()

	kept := func() int {
		c.lease.mu.Lock()
		defer c.lease.mu.Unlock()
		return len(c.lease.leases)
	}
	if held := kept(); held != 1 {
		t.Fatalf("the gateway holds %d lease(s) with one open, want 1", held)
	}

	// Both ends hang up: one end closing is a half-close the gateway carries,
	// and the lease is over when neither has more to say.
	caller.Close()
	service.Close()
	settled(t, "the lease that ended is out of the gateway's hands", func() bool {
		return kept() == 0 && c.lease.slotsTaken() == 0
	})

	if open := c.lease.Stop(); open != 0 {
		t.Errorf("the stop said %d lease(s) were open, and the one there had been was over", open)
	}
	if said := c.log.String(); strings.Contains(said, "closed") {
		t.Errorf("the gateway said it closed a lease, and it closed none:\n%s", said)
	}
}

// A lease that is over is no longer the gateway's to close. A look at the
// directory that had already picked it out, and a stop, find it gone: they
// close nothing of it, end no dial of it, and say nothing about it.
func TestALeaseThatIsOverIsNotClosedOrSaidAgain(t *testing.T) {
	log := &leaseLog{}
	lease := NewLease([][]byte{testSecret}, documented(t, approvedService()), func(context.Context, netip.Addr, netip.AddrPort) (net.Conn, error) {
		return nil, errors.New("nothing to dial")
	}, log.logf)

	caller, client := pair(t)
	ended := false
	held := heldLease(t, lease)
	if !lease.carry(held, client, func() { ended = true }) {
		t.Fatal("the lease was not carried")
	}
	lease.drop(held)

	if closed, _ := lease.sever(held); closed {
		t.Error("the gateway closed a lease that was already over")
	}
	if open := lease.Stop(); open != 0 {
		t.Errorf("the stop said %d lease(s) were open, and the one there had been was over", open)
	}
	if ended {
		t.Error("the dial of a lease that was over was ended")
	}
	// Its caller's connection is whoever's it now is, and is as it was.
	flows(t, caller, client)
	if said := log.String(); said != "" {
		t.Errorf("the gateway said something of a lease that was over:\n%s", said)
	}
}

// withdrawing is an onward connection the gateway's node closes for a
// withdrawal: reading it then gives the node's error for that, and so does
// writing to it.
type withdrawing struct {
	net.Conn
	gone chan struct{}
	once sync.Once
}

func (w *withdrawing) withdraw() { w.once.Do(func() { close(w.gone); w.Conn.Close() }) }

func (w *withdrawing) Read(p []byte) (int, error) {
	n, err := w.Conn.Read(p)
	select {
	case <-w.gone:
		return n, fmt.Errorf("%w (a flow)", tsnode.ErrWithdrawn)
	default:
		return n, err
	}
}

func (w *withdrawing) Write(p []byte) (int, error) {
	select {
	case <-w.gone:
		return 0, fmt.Errorf("%w (a flow)", tsnode.ErrWithdrawn)
	default:
		return w.Conn.Write(p)
	}
}

func (w *withdrawing) CloseWrite() error {
	if half, ok := w.Conn.(interface{ CloseWrite() error }); ok {
		return half.CloseWrite()
	}
	return nil
}

// A lease whose onward connection the node closed for a withdrawal is reset
// towards its caller too, and gives its slot back, though the caller never
// hangs up. A far end that ends its stream in the ordinary way still leaves
// the other direction open.
func TestALeaseTheNodeClosedForAWithdrawalIsClosedTowardsItsCaller(t *testing.T) {
	open := func(t *testing.T) (*Lease, net.Conn, net.Conn, *withdrawing) {
		near, far := pair(t)
		onward := &withdrawing{Conn: near, gone: make(chan struct{})}
		lease := NewLease([][]byte{testSecret}, reachable(), func(context.Context, netip.Addr, netip.AddrPort) (net.Conn, error) {
			return onward, nil
		}, nil)
		c := &carrying{t: t, lease: lease, log: &leaseLog{}, api: leaseAPI(t, lease).URL}
		caller := c.connected(c.asked())
		flows(t, caller, far)
		return lease, caller, far, onward
	}

	t.Run("withdrawn", func(t *testing.T) {
		lease, caller, _, onward := open(t)
		onward.withdraw()

		readsPart(t, "caller", caller, "")
		settled(t, "the lease gives its slot back with its caller still connected", func() bool { return lease.slotsTaken() == 0 })
	})

	t.Run("the far end ends its stream", func(t *testing.T) {
		lease, caller, far, _ := open(t)
		if err := far.(*net.TCPConn).CloseWrite(); err != nil {
			t.Fatalf("ending the far end's stream: %v", err)
		}

		if took, did := ends(caller, 5*time.Second); !did {
			t.Fatalf("the caller was not told the stream had ended, %s on", took.Round(time.Millisecond))
		}
		// The caller can still send, and the service still hears it.
		if _, err := caller.Write([]byte("line\n")); err != nil {
			t.Fatalf("the caller could not write after the far end ended its stream: %v", err)
		}
		got := make([]byte, 5)
		_ = far.SetReadDeadline(time.Now().Add(5 * time.Second))
		if _, err := io.ReadFull(far, got); err != nil {
			t.Fatalf("the service did not hear the caller after ending its own stream: %v", err)
		}
		if lease.slotsTaken() != 1 {
			t.Error("the lease gave its slot back while its caller could still send")
		}
	})
}

// The gateway closes a lease by two rules: its node's, which is the head's
// word, and the directory's, which is the control plane's. They are the same
// length, and what one keeps the other keeps: a service that is back inside
// the grace keeps its lease under both, and one that stays away loses it
// under both, at about the same time. Each sequence below is run twice, once
// with only the node's rule changing and once with only the directory.
func TestTheDirectoryAndTheNodesRuleKeepAndCloseTheSameLeases(t *testing.T) {
	if DirectoryGrace != tsnode.Grace {
		t.Fatalf("the directory's grace is %s and the node's rule's is %s: one would close what the other keeps", DirectoryGrace, tsnode.Grace)
	}

	type step struct {
		after   time.Duration
		present bool
	}
	// back is how long a service is there before it goes away, the first time
	// and the second. The node reads its rules once a second, and does not see
	// one that came and went between two readings.
	const back = 2 * time.Second
	sequences := map[string]struct {
		steps []step
		// closed is whether the lease is closed by the end, and since is the
		// step that closes it.
		closed bool
		since  int
	}{
		"away for a second and back":                 {steps: []step{{0, false}, {time.Second, true}}},
		"away twice for a second, two seconds apart": {steps: []step{{0, false}, {time.Second, true}, {back, false}, {time.Second, true}}},
		"away for good":                              {steps: []step{{0, false}}, closed: true, since: 0},
		"away, back, and away for good":              {steps: []step{{0, false}, {time.Second, true}, {back, false}}, closed: true, since: 2},
	}

	admitting := []tsnode.SeamedRule{{
		From: netip.MustParseAddr(gatewaySource), To: netip.MustParseAddr(leasedAddress), Port: leasedPort,
	}}

	// run plays one sequence against one of the two rules, and answers
	// whether the lease was closed and how long after the step that should
	// have closed it.
	run := func(t *testing.T, byDirectory bool, steps []step, since int) (bool, time.Duration) {
		var (
			mu  sync.Mutex
			far net.Conn
		)
		node, rule := tsnode.SeamedRuled(func(context.Context, netip.Addr, netip.AddrPort) (net.Conn, error) {
			near, service := pair(t)
			mu.Lock()
			far = service
			mu.Unlock()
			return near, nil
		}, nil, tsnode.Options{})
		t.Cleanup(node.Close)
		grants, err := tsnode.ParseGrants([]tsnode.ConfigGrant{{Org: leasedOrg, Address: gatewaySource, Label: "gateway"}})
		if err != nil {
			t.Fatalf("parsing the grants: %v", err)
		}
		node.SetGrants(grants)
		if err := rule(admitting); err != nil {
			t.Fatalf("giving the node its rules: %v", err)
		}

		directory := documented(t, approvedService())
		lease := NewLease([][]byte{testSecret}, directory, node.DialBound, nil)
		c := &carrying{t: t, lease: lease, directory: directory, log: &leaseLog{}, api: leaseAPI(t, lease).URL}

		caller := c.connected(c.asked())
		settled(t, "the lease dials onward", func() bool { mu.Lock(); defer mu.Unlock(); return far != nil })
		flows(t, caller, far)
		// The node has read its rules and admits the connection before
		// anything is taken away: a connection it never admitted is not its
		// to close.
		time.Sleep(back)

		var decisive time.Time
		for i, s := range steps {
			time.Sleep(s.after)
			switch {
			case byDirectory && s.present:
				c.say([]config.Service{approvedService()})
			case byDirectory:
				c.say([]config.Service{})
			case s.present:
				err = rule(admitting)
			default:
				err = rule(nil)
			}
			if err != nil {
				t.Fatalf("giving the node its rules: %v", err)
			}
			if i == since {
				decisive = time.Now()
			}
		}

		took, did := ends(far, tsnode.Grace+4*time.Second)
		_ = took
		return did, time.Since(decisive)
	}

	for name, sequence := range sequences {
		t.Run(name, func(t *testing.T) {
			t.Parallel()

			type outcome struct {
				closed bool
				after  time.Duration
			}
			outcomes := make(chan outcome, 2)
			for _, byDirectory := range []bool{false, true} {
				go func() {
					closed, after := run(t, byDirectory, sequence.steps, sequence.since)
					outcomes <- outcome{closed, after}
				}()
			}
			one, other := <-outcomes, <-outcomes

			if one.closed != other.closed {
				t.Fatalf("one rule closed the lease and the other kept it")
			}
			if one.closed != sequence.closed {
				t.Fatalf("both rules closed the lease: %t, want %t", one.closed, sequence.closed)
			}
			if !sequence.closed {
				return
			}
			for _, o := range []outcome{one, other} {
				if o.after < tsnode.Grace || o.after > tsnode.Grace+3*time.Second {
					t.Errorf("a rule closed the lease %s after its service left for good, want between %s and %s",
						o.after.Round(10*time.Millisecond), tsnode.Grace, tsnode.Grace+3*time.Second)
				}
			}
		})
	}
}
