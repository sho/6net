package gateway

import (
	"context"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"
)

// Whose slots a lease takes, how many one organization may hold, and that
// each comes back when its lease is over, however it ends.

// The services these tests lease to: two of one organization, at two
// addresses in it, one of another, and one the platform owns, which callers
// of any organization are given leases to.
const (
	acmeDatabase  = "0198f3c1-6f2a-7b3c-9d4e-5f6a7b8c9d01"
	acmeCache     = "0198f3c1-6f2a-7b3c-9d4e-5f6a7b8c9d02"
	betaDatabase  = "0198f3c1-6f2a-7b3c-9d4e-5f6a7b8c9d03"
	platformsDoor = "0198f3c1-6f2a-7b3c-9d4e-5f6a7b8c9d04"
)

// Where each of those organizations' services are: the eighth byte of an
// address is its organization's, so each has a /80 of its own.
const (
	acmeHost     = 1
	betaHost     = 2
	platformHost = 3
)

// serviceAt is a service of the organization at host, under the label the
// document gives it.
func serviceAt(label string, host byte, port uint16) Target {
	return Target{
		Org:    label,
		Source: netip.AddrFrom16([16]byte{0xfd, 0x06, 0x06, 0xe7, 0, 0, 0, host, 15: 1}),
		Dest:   netip.AddrPortFrom(netip.AddrFrom16([16]byte{0xfd, 0x06, 0x06, 0xe7, 0, 0, 0, host, 15: 9}), port),
	}
}

// another is the same service at another address in its organization.
func another(target Target) Target {
	address := target.Dest.Addr().As16()
	address[14] = 1
	target.Dest = netip.AddrPortFrom(netip.AddrFrom16(address), target.Dest.Port())
	return target
}

// orgAt is the /80 of the organization at host, worked out here and not by
// the code under test.
func orgAt(host byte) netip.Prefix {
	return netip.PrefixFrom(netip.AddrFrom16([16]byte{0xfd, 0x06, 0x06, 0xe7, 0, 0, 0, host}), 80)
}

// several is a directory of services in several organizations. It keeps
// every lease until the test says a service was withdrawn.
type several struct {
	mu        sync.Mutex
	targets   map[string]Target
	withdrawn map[string]bool
	changed   func()
	// panics has the directory panic when it is asked whether it keeps a
	// lease.
	panics bool
}

func services() *several {
	return &several{
		targets: map[string]Target{
			acmeDatabase:  serviceAt("acme", acmeHost, 5432),
			acmeCache:     another(serviceAt("acme", acmeHost, 6379)),
			betaDatabase:  serviceAt("beta", betaHost, 5432),
			platformsDoor: serviceAt("platform", platformHost, 7470),
		},
		withdrawn: map[string]bool{},
	}
}

func (s *several) Lookup(id string) (Target, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	target, ok := s.targets[id]
	if !ok || s.withdrawn[id] {
		return Target{}, ErrUnknownService
	}
	return target, nil
}

func (s *several) Keeps(id string, _ Target) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.panics {
		panic("the directory could not even be asked")
	}
	return !s.withdrawn[id]
}

func (s *several) panicking(panics bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.panics = panics
}

func (s *several) Changed(f func()) { s.changed = f }

// names has the directory answer target for id from now on.
func (s *several) names(id string, target Target) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.targets[id] = target
}

func (s *several) withdraw(id string) {
	s.mu.Lock()
	s.withdrawn[id] = true
	s.mu.Unlock()
	s.changed()
}

// door is a gateway's lease door over that directory. Every onward dial
// opens a pair and keeps the far end, unless the test has the dial fail.
type door struct {
	t         *testing.T
	lease     *Lease
	directory *several
	api       string
	log       *leaseLog

	mu      sync.Mutex
	far     []net.Conn
	dialErr error
	// onward, where it is set, is given each onward connection as it is
	// dialled, and what it answers is the connection the gateway is given.
	onward func(net.Conn) net.Conn
}

func newDoor(t *testing.T) *door {
	t.Helper()

	d := &door{t: t, log: &leaseLog{}, directory: services()}
	d.lease = NewLease([][]byte{testSecret}, d.directory, func(context.Context, netip.Addr, netip.AddrPort) (net.Conn, error) {
		d.mu.Lock()
		err := d.dialErr
		d.mu.Unlock()
		if err != nil {
			return nil, err
		}

		near, far := pair(t)
		d.mu.Lock()
		d.far = append(d.far, far)
		onward := d.onward
		d.mu.Unlock()
		if onward != nil {
			return onward(near), nil
		}
		return near, nil
	}, d.log.logf)
	d.lease.Grace = testGrace
	d.api = leaseAPI(t, d.lease).URL

	return d
}

// ask asks for a lease to the service of that id, as the caller with that
// client, and answers the status and the lease, if one was granted.
func (d *door) ask(client *http.Client, id string) (int, leaseGranted) {
	d.t.Helper()

	request, err := http.NewRequest(http.MethodPost, d.api+LeasePath,
		strings.NewReader(fmt.Sprintf(`{"node_service_id":%q}`, id)))
	if err != nil {
		d.t.Fatalf("building the lease request: %v", err)
	}
	request.Header.Set("Authorization", "Bearer "+mintLeaseBearer(d.t, testSecret, time.Now(), id))
	response, err := client.Do(request)
	if err != nil {
		d.t.Fatalf("asking for a lease: %v", err)
	}
	defer response.Body.Close()

	if response.StatusCode != http.StatusOK {
		body, _ := io.ReadAll(response.Body)
		if len(body) != 0 {
			d.t.Errorf("a lease refused with %d was refused with a body, %q: a refusal is a status and nothing else", response.StatusCode, body)
		}
		// Nothing else is nothing in a header either: a refusal says
		// neither whose leases were counted nor how many.
		for name, values := range response.Header {
			if name != "Date" && name != "Content-Length" {
				d.t.Errorf("a lease refused with %d was refused with the header %s: %q: a refusal is a status and nothing else",
					response.StatusCode, name, values)
			}
		}
		return response.StatusCode, leaseGranted{}
	}
	return response.StatusCode, granted(d.t, response)
}

// granted asks for a lease that the test expects to be given.
func (d *door) granted(id string) leaseGranted {
	d.t.Helper()

	status, answer := d.ask(http.DefaultClient, id)
	if status != http.StatusOK {
		d.t.Fatalf("a lease to %s was answered %d, want 200", id, status)
	}
	return answer
}

// open asks for a lease, connects to it, and answers both ends once a line
// has gone each way.
func (d *door) open(id string) (caller, service net.Conn) {
	d.t.Helper()

	before := d.dialled()
	caller = (&carrying{t: d.t}).connected(d.granted(id))
	settled(d.t, "the lease dials onward", func() bool { return d.dialled() > before })
	d.mu.Lock()
	service = d.far[len(d.far)-1]
	d.mu.Unlock()
	flows(d.t, caller, service)

	return caller, service
}

func (d *door) dialled() int {
	d.mu.Lock()
	defer d.mu.Unlock()
	return len(d.far)
}

// charged is how many slots the leases to that organization's services
// hold, and taken how many are held in all.
func (d *door) charged(org string) int {
	host, known := map[string]byte{"acme": acmeHost, "beta": betaHost, "platform": platformHost}[org]
	if !known {
		d.t.Fatalf("the test asks what %q is charged, which is none of the organizations it leases to", org)
	}
	return d.chargedAt(host)
}

// chargedAt is how many slots the leases to the services of the
// organization at host hold.
func (d *door) chargedAt(host byte) int {
	d.lease.mu.Lock()
	defer d.lease.mu.Unlock()
	return d.lease.charged[orgAt(host)]
}

// counted is how many organizations the door is keeping a count for.
func (d *door) counted() int {
	d.lease.mu.Lock()
	defer d.lease.mu.Unlock()
	return len(d.lease.charged)
}

func (d *door) taken() int { return d.lease.slotsTaken() }

// No organization can take every slot. The leases to one organization's
// services hold at most OrgSlots between them, and the next is answered 429
// with nothing else, while a service of another organization is still
// leased. A lease counts from when it is asked for, whether its caller has
// connected or not.
func TestNoOrganizationCanTakeEverySlot(t *testing.T) {
	d := newDoor(t)
	d.lease.OrgSlots = 3
	d.lease.TTL = time.Minute

	// One that is open, and two nobody has connected to, to two services.
	d.open(acmeDatabase)
	d.granted(acmeCache)
	d.granted(acmeDatabase)
	if held := d.charged("acme"); held != 3 {
		t.Fatalf("three leases to acme's services hold %d of its slots, want 3", held)
	}

	for _, id := range []string{acmeDatabase, acmeCache} {
		if status, _ := d.ask(http.DefaultClient, id); status != http.StatusTooManyRequests {
			t.Errorf("a fourth lease to a service of acme's was answered %d, want 429", status)
		}
	}
	if held, all := d.charged("acme"), d.taken(); held != 3 || all != 3 {
		t.Errorf("after two refusals acme holds %d slot(s) and %d are taken in all, want 3 and 3: a refused lease takes none", held, all)
	}
	if said := d.log.String(); !strings.Contains(said, "leases to the services of acme hold as many slots as one organization may") ||
		!strings.Contains(said, "lease refused 429: too many leases are outstanding to one organization") {
		t.Errorf("the gateway did not say whose leases it refused, and why:\n%s", said)
	}

	d.open(betaDatabase)
	if held := d.charged("beta"); held != 1 {
		t.Errorf("a lease to beta's service holds %d of beta's slots, want 1", held)
	}
}

// Unless it is told another number, an organization may hold half of the
// slots there are.
func TestAnOrganizationMayHoldHalfTheSlots(t *testing.T) {
	d := newDoor(t)
	if d.lease.OrgSlots != 32 || d.lease.slots != 64 {
		t.Fatalf("one organization may hold %d of %d slots, want 32 of 64", d.lease.OrgSlots, d.lease.slots)
	}

	// A door that was given no number holds to the same one.
	d.lease.OrgSlots = 0
	d.lease.TTL = time.Minute
	for i := range 32 {
		if status, _ := d.ask(http.DefaultClient, acmeDatabase); status != http.StatusOK {
			t.Fatalf("lease %d to acme was answered %d, want 200", i+1, status)
		}
	}
	if status, _ := d.ask(http.DefaultClient, acmeDatabase); status != http.StatusTooManyRequests {
		t.Errorf("the thirty-third lease to acme was answered %d, want 429", status)
	}
	if status, _ := d.ask(http.DefaultClient, betaDatabase); status != http.StatusOK {
		t.Errorf("with acme at its number, a lease to beta was answered %d, want 200", status)
	}
}

// Every slot being taken is still refused, to an organization that holds
// fewer than it may.
func TestEverySlotTakenIsRefusedWhoeverHoldsThem(t *testing.T) {
	d := newDoor(t)
	d.lease.OrgSlots = 2
	d.lease.slots = 3
	d.lease.TTL = time.Minute

	d.granted(acmeDatabase)
	d.granted(acmeCache)
	d.granted(betaDatabase)
	if status, _ := d.ask(http.DefaultClient, betaDatabase); status != http.StatusTooManyRequests {
		t.Errorf("with every slot taken, a second lease to beta was answered %d, want 429", status)
	}
	if held := d.charged("beta"); held != 1 {
		t.Errorf("beta holds %d slot(s) after a lease refused for want of any, want 1", held)
	}
	if said := d.log.String(); !strings.Contains(said, "lease refused 429: too many leases are outstanding") ||
		strings.Contains(said, "to one organization") {
		t.Errorf("the gateway did not say that every slot was taken, or said it of one organization:\n%s", said)
	}
}

// A lease is charged to the organization of the service it is made to. The
// lease API is not told on whose behalf a lease is asked, so the leases two
// customers' callers ask for to one service the platform owns are all the
// platform's: they count against that one organization, and against neither
// customer's.
func TestALeaseIsChargedToTheOrganizationOfItsService(t *testing.T) {
	d := newDoor(t)
	d.lease.OrgSlots = 4
	d.lease.TTL = time.Minute

	forAcme, forBeta := &http.Client{}, &http.Client{}
	for i, caller := range []*http.Client{forAcme, forBeta, forAcme, forBeta} {
		if status, _ := d.ask(caller, platformsDoor); status != http.StatusOK {
			t.Fatalf("lease %d to the platform's service was answered %d, want 200", i+1, status)
		}
	}
	if platform, acme, beta := d.charged("platform"), d.charged("acme"), d.charged("beta"); platform != 4 || acme != 0 || beta != 0 {
		t.Fatalf("four leases to the platform's service are charged %d to platform, %d to acme and %d to beta, want 4, 0 and 0",
			platform, acme, beta)
	}

	for name, caller := range map[string]*http.Client{"acme": forAcme, "beta": forBeta} {
		if status, _ := d.ask(caller, platformsDoor); status != http.StatusTooManyRequests {
			t.Errorf("a fifth lease to the platform's service, asked for %s, was answered %d, want 429", name, status)
		}
	}
	for _, id := range []string{acmeDatabase, betaDatabase} {
		if status, _ := d.ask(http.DefaultClient, id); status != http.StatusOK {
			t.Errorf("with the platform at its number, a lease to a customer's own service was answered %d, want 200", status)
		}
	}
}

// The slot comes back however a lease ends, the organization's and the
// gateway's both, and the organization can then be leased to again.
func TestTheSlotComesBackHoweverALeaseEnds(t *testing.T) {
	for name, end := range map[string]func(t *testing.T, d *door){
		"its time is up with nobody connected": func(_ *testing.T, d *door) {
			d.lease.TTL = 200 * time.Millisecond
			d.granted(acmeDatabase)
		},
		"its caller and its service hang up": func(_ *testing.T, d *door) {
			caller, service := d.open(acmeDatabase)
			caller.Close()
			service.Close()
		},
		"its service is withdrawn while it is open": func(_ *testing.T, d *door) {
			d.open(acmeDatabase)
			d.directory.withdraw(acmeDatabase)
		},
		"its service is withdrawn with nobody connected": func(_ *testing.T, d *door) {
			d.lease.TTL = time.Minute
			d.granted(acmeDatabase)
			d.directory.withdraw(acmeDatabase)
		},
		"its onward dial fails": func(t *testing.T, d *door) {
			d.mu.Lock()
			d.dialErr = errors.New("connection refused")
			d.mu.Unlock()
			caller := (&carrying{t: t}).connected(d.granted(acmeDatabase))
			if _, ended := ends(caller, 5*time.Second); !ended {
				t.Error("a lease whose onward dial failed was not closed towards its caller")
			}
		},
		"its service says nothing after its caller's side has ended": func(_ *testing.T, d *door) {
			d.lease.Silence = 200 * time.Millisecond
			caller, _ := d.open(acmeDatabase)
			caller.Close()
		},
		"the gateway stops with it open": func(_ *testing.T, d *door) {
			d.open(acmeDatabase)
			d.lease.Stop()
		},
		"the gateway stops with nobody connected": func(_ *testing.T, d *door) {
			d.lease.TTL = time.Minute
			d.granted(acmeDatabase)
			d.lease.Stop()
		},
	} {
		t.Run(name, func(t *testing.T) {
			d := newDoor(t)
			d.lease.OrgSlots = 1

			end(t, d)
			settled(t, "the slot of a lease that is over comes back", func() bool {
				return d.charged("acme") == 0 && d.taken() == 0
			})
			if kept := d.counted(); kept != 0 {
				t.Errorf("with no slot held, %d organization(s) are still counted", kept)
			}

			if strings.HasPrefix(name, "the gateway stops") {
				// A gateway that is stopping leases to nobody.
				return
			}
			d.directory.mu.Lock()
			d.directory.withdrawn = map[string]bool{}
			d.directory.mu.Unlock()
			d.mu.Lock()
			d.dialErr = nil
			d.mu.Unlock()
			if status, _ := d.ask(http.DefaultClient, acmeDatabase); status != http.StatusOK {
				t.Errorf("with its one slot back, a lease to acme was answered %d, want 200", status)
			}
		})
	}
}

// noAddress is a listener that says it is bound to nothing a lease can
// answer with.
type noAddress struct{ net.Listener }

func (noAddress) Addr() net.Addr { return &net.UnixAddr{Name: "nowhere", Net: "unix"} }

// A lease that is refused after its slot was taken, because its listener
// could not be bound or was bound to no address, gives the slot back, the
// organization's and the gateway's both. A slot that leaked there would be
// one fewer for everybody for as long as the gateway ran.
func TestALeaseWhoseListenerCannotBeBoundGivesItsSlotBack(t *testing.T) {
	for name, c := range map[string]struct {
		listen func(network, address string) (net.Listener, error)
		status int
		said   string
	}{
		"its listener cannot be bound": {
			listen: func(string, string) (net.Listener, error) {
				return nil, errors.New("too many open files")
			},
			status: http.StatusInternalServerError,
			said:   "the lease listener could not be bound",
		},
		"its listener is bound to no address": {
			listen: func(network, address string) (net.Listener, error) {
				listener, err := net.Listen(network, address)
				if err != nil {
					return nil, err
				}
				return noAddress{listener}, nil
			},
			status: http.StatusServiceUnavailable,
			said:   "the lease listener bound no address",
		},
	} {
		t.Run(name, func(t *testing.T) {
			d := newDoor(t)
			d.lease.OrgSlots = 1
			d.lease.listen = c.listen

			// More times than there are slots: one that leaked each time
			// would leave none.
			for i := range leaseSlots + 1 {
				if status, _ := d.ask(http.DefaultClient, acmeDatabase); status != c.status {
					t.Fatalf("lease %d was answered %d, want %d", i+1, status, c.status)
				}
				if d.charged("acme") != 0 || d.taken() != 0 {
					t.Fatalf("after lease %d was refused, acme holds %d slot(s) and %d are taken in all, want none",
						i+1, d.charged("acme"), d.taken())
				}
			}
			if said := d.log.String(); !strings.Contains(said, c.said) {
				t.Errorf("the gateway did not say why it refused the lease; it said:\n%s", said)
			}

			d.lease.listen = net.Listen
			if status, _ := d.ask(http.DefaultClient, acmeDatabase); status != http.StatusOK {
				t.Errorf("with a listener that can be bound again, a lease to acme was answered %d, want 200", status)
			}
		})
	}
}

// Which organization a lease is charged to is read from the address of its
// service, the /80 it is in, and not from the label the document gives that
// organization. The label is for a person to read: an organization that is
// given another name is still one organization, and two organizations a
// document gives one label, or none, are still two.
func TestALeaseIsChargedByTheAddressOfItsServiceAndNotByItsLabel(t *testing.T) {
	const (
		renamed = "0198f3c1-6f2a-7b3c-9d4e-5f6a7b8c9d05"
		first   = "0198f3c1-6f2a-7b3c-9d4e-5f6a7b8c9d06"
		second  = "0198f3c1-6f2a-7b3c-9d4e-5f6a7b8c9d07"
	)

	t.Run("two services of one organization under different labels count together", func(t *testing.T) {
		d := newDoor(t)
		d.lease.OrgSlots = 2
		d.lease.TTL = time.Minute
		d.directory.names(renamed, another(serviceAt("acme-as-it-is-called-now", acmeHost, 8080)))

		d.granted(acmeDatabase)
		d.granted(renamed)
		if held, kept := d.chargedAt(acmeHost), d.counted(); held != 2 || kept != 1 {
			t.Fatalf("two leases to one organization's services, under two labels, are charged %d to it, with %d organization(s) counted; want 2 and 1",
				held, kept)
		}
		for _, id := range []string{acmeDatabase, renamed} {
			if status, _ := d.ask(http.DefaultClient, id); status != http.StatusTooManyRequests {
				t.Errorf("a third lease to that organization, under either label, was answered %d, want 429", status)
			}
		}
		if said := d.log.String(); !strings.Contains(said, "leases to the services of acme hold as many slots") ||
			!strings.Contains(said, "leases to the services of acme-as-it-is-called-now hold as many slots") {
			t.Errorf("the gateway's line names the label of the service that was refused, for a person to read; it said:\n%s", said)
		}
	})

	for name, label := range map[string]string{
		"two organizations under one label count apart": "everybody",
		"two organizations under no label count apart":  "",
	} {
		t.Run(name, func(t *testing.T) {
			const firstHost, secondHost = 4, 5

			d := newDoor(t)
			d.lease.OrgSlots = 2
			d.lease.TTL = time.Minute
			d.directory.names(first, serviceAt(label, firstHost, 5432))
			d.directory.names(second, serviceAt(label, secondHost, 5432))

			for _, id := range []string{first, second, first, second} {
				d.granted(id)
			}
			if one, other, kept := d.chargedAt(firstHost), d.chargedAt(secondHost), d.counted(); one != 2 || other != 2 || kept != 2 {
				t.Fatalf("two leases to each of two organizations are charged %d and %d, with %d organization(s) counted; want 2, 2 and 2",
					one, other, kept)
			}
			for _, id := range []string{first, second} {
				if status, _ := d.ask(http.DefaultClient, id); status != http.StatusTooManyRequests {
					t.Errorf("a third lease to one of them was answered %d, want 429", status)
				}
			}
		})
	}
}

// A lease that ends gives back one slot, and one of its organization's
// count, not more: with three held and one over, two are held, the
// organization may be given one more, and the one after that is refused.
func TestALeaseThatEndsGivesBackOneSlotAndNoMore(t *testing.T) {
	d := newDoor(t)
	d.lease.OrgSlots = 3
	d.lease.TTL = time.Minute

	caller, service := d.open(acmeDatabase)
	d.open(acmeCache)
	d.open(acmeDatabase)
	d.open(betaDatabase)
	if held, all := d.charged("acme"), d.taken(); held != 3 || all != 4 {
		t.Fatalf("three leases to acme and one to beta hold %d of acme's slots and %d in all, want 3 and 4", held, all)
	}

	caller.Close()
	service.Close()
	settled(t, "the slot of the lease that is over comes back", func() bool { return d.taken() == 3 })
	// Long enough for a second one to have gone with it, were it going to.
	time.Sleep(50 * time.Millisecond)
	if acme, beta, all := d.charged("acme"), d.charged("beta"), d.taken(); acme != 2 || beta != 1 || all != 3 {
		t.Fatalf("with one of acme's three leases over, acme holds %d, beta %d and %d are taken in all; want 2, 1 and 3", acme, beta, all)
	}

	if status, _ := d.ask(http.DefaultClient, acmeCache); status != http.StatusOK {
		t.Errorf("with two of its three slots held, a lease to acme was answered %d, want 200", status)
	}
	if status, _ := d.ask(http.DefaultClient, acmeCache); status != http.StatusTooManyRequests {
		t.Errorf("with its three slots held again, a lease to acme was answered %d, want 429: the organization's number still holds", status)
	}
}

// A slot given back twice does not hold the door, and takes nothing from
// anybody: the numbers are counted under the door's lock and do not go
// below nothing.
func TestASlotGivenBackTwiceDoesNotHoldTheDoor(t *testing.T) {
	d := newDoor(t)
	d.lease.OrgSlots = 2

	acme := orgAt(acmeHost)
	if _, ok := d.lease.take(acme); !ok {
		t.Fatal("a door with every slot free gave none")
	}

	done := make(chan struct{})
	go func() {
		defer close(done)
		d.lease.give(acme)
		d.lease.give(acme)
		d.lease.give(orgAt(betaHost))
	}()
	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Fatal("a slot given back a second time is still waiting to be given back, with the door's lock held")
	}

	if held, kept, all := d.chargedAt(acmeHost), d.counted(), d.taken(); held != 0 || kept != 0 || all != 0 {
		t.Fatalf("after one slot was taken and given back twice, acme holds %d, %d organization(s) are counted and %d are taken in all; want none",
			held, kept, all)
	}
	// The door still leases, and still holds an organization to its number.
	d.lease.TTL = time.Minute
	d.granted(acmeDatabase)
	d.granted(acmeCache)
	if status, _ := d.ask(http.DefaultClient, acmeDatabase); status != http.StatusTooManyRequests {
		t.Errorf("a third lease to acme, which may hold two, was answered %d, want 429", status)
	}
}

// A lease whose request ends in a panic after its slot was taken gives the
// slot back. The server recovers from a panic in a request and goes on
// serving, so a slot that was not given back there would be gone for as
// long as the gateway ran.
func TestALeaseWhoseRequestPanicsGivesItsSlotBack(t *testing.T) {
	d := newDoor(t)
	d.lease.OrgSlots = 1
	d.lease.listen = func(string, string) (net.Listener, error) { panic("the lease's listener could not even be asked for") }

	// A server of its own, so that what the server says of the panic is
	// read here and not printed among the tests' results.
	var said leaseLog
	server := httptest.NewUnstartedServer(d.lease)
	server.Config.ErrorLog = log.New(writerOf(said.logf), "", 0)
	server.Start()
	t.Cleanup(server.Close)

	for i := range leaseSlots + 1 {
		request, err := http.NewRequest(http.MethodPost, server.URL+LeasePath,
			strings.NewReader(fmt.Sprintf(`{"node_service_id":%q}`, acmeDatabase)))
		if err != nil {
			t.Fatalf("building the lease request: %v", err)
		}
		request.Header.Set("Authorization", "Bearer "+mintLeaseBearer(t, testSecret, time.Now(), acmeDatabase))
		response, err := http.DefaultClient.Do(request)
		if err == nil {
			response.Body.Close()
			t.Fatalf("lease %d was answered %d by a request that panicked, want no answer", i+1, response.StatusCode)
		}

		settled(t, "the slot of a lease whose request panicked comes back", func() bool {
			return d.charged("acme") == 0 && d.taken() == 0
		})
	}
	if heard := said.String(); !strings.Contains(heard, "panic serving") {
		t.Errorf("the server did not say that a request panicked, so none did; it said:\n%s", heard)
	}

	d.lease.listen = net.Listen
	if status, _ := d.ask(http.DefaultClient, acmeDatabase); status != http.StatusOK {
		t.Errorf("after requests that panicked, a lease to acme was answered %d, want 200", status)
	}
}

// writerOf writes each thing written to it as one line to logf.
type writerOf func(format string, args ...any)

func (w writerOf) Write(b []byte) (int, error) {
	w("%s", b)
	return len(b), nil
}

// A directory that panics while the door asks it about its leases does not
// leave the door locked. The directory is asked with the door's lock held,
// and the server recovers from a panic in a request, so a lock still held
// then would have the request's own slot wait for it for ever, and every
// lease after it. The lease that was being asked for is not held, its slot
// comes back, and the next one is granted.
func TestADirectoryThatPanicsDoesNotLeaveTheDoorLocked(t *testing.T) {
	d := newDoor(t)
	d.lease.OrgSlots = 1

	// Every listener the door binds, to see that one bound for a request
	// that then panicked is not left bound.
	var (
		mu    sync.Mutex
		bound []net.Listener
	)
	d.lease.listen = func(network, address string) (net.Listener, error) {
		listener, err := net.Listen(network, address)
		if err == nil {
			mu.Lock()
			bound = append(bound, listener)
			mu.Unlock()
		}
		return listener, err
	}

	var said leaseLog
	server := httptest.NewUnstartedServer(d.lease)
	server.Config.ErrorLog = log.New(writerOf(said.logf), "", 0)
	server.Start()

	// No request here may wait for ever: one that waits for the lock is a
	// failure, and not a test that never ends. Closing the server waits for
	// every request it has, so a server with a request that will never end
	// is left as it is.
	waiting := false
	t.Cleanup(func() {
		if waiting {
			server.CloseClientConnections()
			return
		}
		server.Close()
	})
	impatient := &http.Client{Timeout: 5 * time.Second}
	ask := func() (*http.Response, error) {
		request, err := http.NewRequest(http.MethodPost, server.URL+LeasePath,
			strings.NewReader(fmt.Sprintf(`{"node_service_id":%q}`, acmeDatabase)))
		if err != nil {
			t.Fatalf("building the lease request: %v", err)
		}
		request.Header.Set("Authorization", "Bearer "+mintLeaseBearer(t, testSecret, time.Now(), acmeDatabase))
		return impatient.Do(request)
	}

	d.directory.panicking(true)
	for i := range 3 {
		response, err := ask()
		if err == nil {
			response.Body.Close()
			t.Fatalf("lease %d was answered %d by a request that panicked, want no answer", i+1, response.StatusCode)
		}
		var timeout interface{ Timeout() bool }
		if errors.As(err, &timeout) && timeout.Timeout() {
			waiting = true
			t.Fatalf("lease %d was not answered at all in %s: the request is waiting, and what it waits for is the door's lock", i+1, impatient.Timeout)
		}
	}
	if heard := said.String(); strings.Count(heard, "panic serving") != 3 {
		t.Errorf("the server did not say that three requests panicked; it said:\n%s", heard)
	}
	mu.Lock()
	listeners := slices.Clone(bound)
	mu.Unlock()
	if len(listeners) != 3 {
		t.Fatalf("%d listener(s) were bound for three requests that panicked after binding one each", len(listeners))
	}
	for _, listener := range listeners {
		if conn, err := net.DialTimeout("tcp", listener.Addr().String(), 2*time.Second); err == nil {
			conn.Close()
			t.Errorf("the listener at %s, bound for a request that panicked, is still bound", listener.Addr())
		}
	}

	d.directory.panicking(false)
	response, err := ask()
	if err != nil {
		waiting = true
		t.Fatalf("after a directory that panicked, the next lease was not answered: %v", err)
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		t.Fatalf("after a directory that panicked, the next lease to an organization that may hold one was answered %d, want 200: "+
			"the slots of the requests that panicked did not come back", response.StatusCode)
	}

	// The door can be looked at, and holds the one lease that was granted.
	looked := make(chan [3]int, 1)
	go func() {
		d.lease.mu.Lock()
		held := len(d.lease.leases)
		d.lease.mu.Unlock()
		looked <- [3]int{held, d.charged("acme"), d.taken()}
	}()
	select {
	case got := <-looked:
		if got != [3]int{1, 1, 1} {
			t.Errorf("the door holds %d lease(s), acme %d slot(s) and %d taken in all; want 1, 1 and 1: "+
				"a lease whose request panicked is not held", got[0], got[1], got[2])
		}
	case <-time.After(5 * time.Second):
		t.Fatal("the door's lock is still held")
	}
}
