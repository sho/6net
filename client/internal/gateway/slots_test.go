package gateway

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"strings"
	"sync"
	"testing"
	"time"
)

// Whose slots a lease takes, how many one organization may hold, and that
// each comes back when its lease is over, however it ends.

// The services these tests lease to: two of one organization, one of
// another, and one the platform owns, which callers of any organization are
// given leases to.
const (
	acmeDatabase  = "0198f3c1-6f2a-7b3c-9d4e-5f6a7b8c9d01"
	acmeCache     = "0198f3c1-6f2a-7b3c-9d4e-5f6a7b8c9d02"
	betaDatabase  = "0198f3c1-6f2a-7b3c-9d4e-5f6a7b8c9d03"
	platformsDoor = "0198f3c1-6f2a-7b3c-9d4e-5f6a7b8c9d04"
)

// several is a directory of services in several organizations. It keeps
// every lease until the test says a service was withdrawn.
type several struct {
	mu        sync.Mutex
	targets   map[string]Target
	withdrawn map[string]bool
	changed   func()
}

func services() *several {
	target := func(org string, host byte, port uint16) Target {
		return Target{
			Org:    org,
			Source: netip.AddrFrom16([16]byte{0xfd, 0x06, 0x06, 0xe7, 0, 0, 0, host, 15: 1}),
			Dest:   netip.AddrPortFrom(netip.AddrFrom16([16]byte{0xfd, 0x06, 0x06, 0xe7, 0, 0, 0, host, 15: 9}), port),
		}
	}
	return &several{
		targets: map[string]Target{
			acmeDatabase:  target("acme", 1, 5432),
			acmeCache:     target("acme", 1, 6379),
			betaDatabase:  target("beta", 2, 5432),
			platformsDoor: target("platform", 3, 7470),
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
	return !s.withdrawn[id]
}

func (s *several) Changed(f func()) { s.changed = f }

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
		d.mu.Unlock()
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
	d.lease.mu.Lock()
	defer d.lease.mu.Unlock()
	return d.lease.charged[org]
}

func (d *door) taken() int { return len(d.lease.slots) }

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
	if d.lease.OrgSlots != 32 || cap(d.lease.slots) != 64 {
		t.Fatalf("one organization may hold %d of %d slots, want 32 of 64", d.lease.OrgSlots, cap(d.lease.slots))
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
	d.lease.slots = make(chan struct{}, 3)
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
			d.lease.mu.Lock()
			_, kept := d.lease.charged["acme"]
			d.lease.mu.Unlock()
			if kept {
				t.Error("an organization that holds no slot is still counted")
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
