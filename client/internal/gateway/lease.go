package gateway

import (
	"context"
	"crypto/hmac"
	"crypto/pbkdf2"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/listening"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/undelivered"
)

// The lease API is the app's ONE way onto the overlay.
//
// The app holds no overlay address of its own — this gateway is the node — so
// to reach a service on a customer's network it asks here for a lease: a
// listener on the deploy's docker network that accepts exactly ONE TCP
// connection, only from the address the asking came from, and is gone on that
// accept or at expiry, whichever is first. The gateway dials the service's
// overlay address with its own source address in THAT service's organization
// pinned, and copies bytes both ways.
//
// One connection per lease is tidiness; what authenticates the caller is the
// bearer, and what binds the lease to it is the source address. A caller
// wanting a second connection asks for a second lease, which is what "one
// lease per physical connection attempt" means operationally. **There is no
// renew and no release** — either would be a way for the app to hold a
// listener open, which is the property the design gave up on purpose.
//
// The lease API accepts a signed bearer and a service id:
//
//	POST /lease
//	authorization: Bearer <base64url(payload).base64url(mac)>
//	{"node_service_id": "<uuid>"}
//
//	200 {"host": "<docker-network host>", "port": <int>, "expires_in": <seconds>}
//	401  the bearer is not one this gateway accepts, for any reason at all
//	403  a service the config document carries that this gateway may not reach
//	404  a service id the config document does not carry
//	429  all 64 lease slots are in use, or the organization of the service
//	     holds as many of them as one organization may (capacity)
//	500  the ephemeral lease listener could not be bound (fd/port exhaustion)
//	503  no config document yet
//
// **The refusals carry a status and nothing else.** A body is something a
// caller could steer, and an error that echoed the request would be an error
// something could fill with the request's own Authorization header — which is
// how a secret reaches a log without anybody writing a line that logs one.
const (
	// LeasePath is the one route. It is a constant because the app's client
	// hard-codes the same string and two spellings of one path is one path.
	LeasePath = "/lease"

	// leaseTTL is how long a lease's listener lives, used or not.
	//
	// Ten seconds is the caller's whole budget to dial: the app and this
	// container are one hop apart on a docker network, so anything a caller
	// cannot do in ten seconds is a caller that has stopped, and a listener
	// left for a caller that has stopped is a listener nobody is coming back
	// for.
	leaseTTL = 10 * time.Second

	// leaseWindow is how far either side of now a bearer may have been minted,
	// matching the lease token format's own sixty seconds.
	// Symmetric, because the app and the gateway are two containers with two
	// clocks and one running a second fast is not an attacker.
	leaseWindow = 60 * time.Second

	// leaseBodyLimit caps the request. The body is one uuid in one field, so
	// four kilobytes is already three orders of magnitude of headroom, and a
	// limit is what stops an authenticated-looking caller streaming a body at
	// a decoder before its bearer has been read.
	leaseBodyLimit = 4 << 10

	// leaseSlots bounds how many leases may be outstanding at once.
	//
	// Each one is a bound socket and a goroutine, and a lease is held for as
	// long as its connection lives, so this is the ceiling on what one gateway
	// will carry for the app. Above it the answer is 429, which is the answer
	// that means "ask again": a caller that retries in a second finds a slot,
	// and the alternative — an unbounded map of listeners driven by an
	// authenticated caller — is a caller that can exhaust this process's file
	// descriptors.
	leaseSlots = 64

	// leaseOrgSlots is how many of leaseSlots the leases to one
	// organization's services may hold at once, unless the gateway is told
	// another number (VarLeaseOrgSlots).
	//
	// A lease is charged to the organization of the service it is made to,
	// which is the organization the gateway dials into, and not to whoever
	// asked for it: the lease API is not told on whose behalf a lease is
	// asked. Which organization that is is read from the service's address
	// (chargedTo), as everything else about where a lease goes is, and not
	// from the document's label. Half, so that no organization can hold
	// every slot, and so that one whose services are slow to end their
	// leases is refused before another is. Half is also the largest number
	// that stops one organization and the smallest that lets two hold every
	// slot between them. The answer is the same 429.
	leaseOrgSlots = 32

	// leaseSilence is how long a lease's service may say nothing once its
	// caller's direction has ended, and how long a write of either end may
	// make no progress, before the gateway closes the lease (pipe.go), unless
	// the gateway is told another time (VarLeaseSilence).
	//
	// Ten minutes is longer than a caller of a lease is known to wait for
	// the first byte of an answer or for the next one.
	leaseSilence = 10 * time.Minute

	// leaseDialTimeout bounds the onward dial onto the overlay, every attempt
	// of it together. The netstack answers or it does not; an org whose packet
	// filter drops the SYN is an eight-second timeout, and this is a little
	// above it so the refusal that arrives is the real one.
	leaseDialTimeout = 10 * time.Second

	// leaseDialAttempt is how long one attempt at the onward dial waits for an
	// answer before the next one starts from a new source port.
	//
	// The source address is pinned and the destination is one address and one
	// port, so the source port is all that tells two connections apart. The
	// netstack picks it at random, and avoids only the ports it still holds
	// itself. When the far end closed a connection first, the far end
	// remembers that port for a minute (TIME-WAIT) and this end does not. A
	// dial that picks it again inside the minute is a SYN the far end drops
	// without a word, every retransmission of it too: a far end that takes
	// inbound connections through a forwarder has no listening endpoint to
	// hand a reopened connection to. Under a few hundred connections a minute
	// to one service that is a dial in a hundred, each one the whole ten
	// seconds.
	//
	// An answer on a live path is back in well under a second. A second and a
	// half spans the first SYN and its one-second retransmission, so a lost
	// packet is still recovered inside an attempt, and leaves room for six
	// attempts in the budget.
	leaseDialAttempt = 1500 * time.Millisecond
)

// The lease bearer's key derivation: `Plug.Crypto.KeyGenerator.generate/2`'s
// defaults again — PBKDF2-HMAC-SHA256, 1000 iterations, 32 octets — under this
// protocol's own salt.
//
// The salt is the domain separation, and it is the whole difference between
// this and the cert bearer above. That one authenticates the gateway to the
// app; this authenticates the app to the gateway. Same secret, same
// derivation, opposite directions — so a bearer captured on one hop is not a
// message on the other, and `TestLeaseRefusesTheCertBearer` is the pin.
const (
	leaseSalt    = "overlay gateway lease v1"
	leaseSubject = "lease"
)

// The three refusals a Directory may answer with, and the three statuses they
// become. They are different operator problems: a 404 is a stale id on the
// app's side, a 403 is a grant missing on the head's, and a 503 is this
// gateway not yet knowing enough to say which.
var (
	// ErrNoDocument is a gateway that is serving but holds no config document
	// yet. It has no authority to answer either of the other two questions,
	// and a retry is the right response to it — which is not true of the
	// others.
	ErrNoDocument = errors.New("gateway: this node holds no config document yet")

	// ErrUnknownService is an id the config document does not carry.
	ErrUnknownService = errors.New("gateway: no such node service in this node's config document")

	// ErrNotReachable is an id the config document carries that this gateway
	// may not reach — not approved, no address, no grant in its organization,
	// or an address that is this gateway's own.
	ErrNotReachable = errors.New("gateway: this gateway may not reach that node service")
)

// Target is where one lease's connection goes, and the address it must leave
// from.
//
// Source is not a convenience. A tsnet dial with no source pinned leaves from
// this node's primary address, and this gateway holds a grant in EVERY
// organization — so an unpinned dial reaches at most one of them and is
// silently dropped by every other organization's packet filter.
type Target struct {
	Org    string
	Source netip.Addr
	Dest   netip.AddrPort
}

// Directory answers where a node service is, for this gateway.
//
// An interface because the answer comes from the config document in
// production and from a table in the tests, and because the lease API's job —
// authenticate, resolve, bind, pipe — should be provable without a head, a
// netstack and a rendered document.
type Directory interface {
	Lookup(nodeServiceID string) (Target, error)
}

// Dialer opens one connection to dst from src. `(*tsnode.Node).DialBound` is
// it, and taking a func rather than the node is what lets every test below run
// without linking a tailnet.
type Dialer func(ctx context.Context, src netip.Addr, dst netip.AddrPort) (net.Conn, error)

// Services is the Directory backed by the leasable services from the config
// document this gateway last applied, and the grants that came with it.
//
// The renderer emits two separate lists: `services` (this node's own listeners)
// and `leasable` (every approved service on the far end of a live path the
// gateway holds as grantee). This directory resolves against `leasable` and
// only `leasable`. A service present only in `services` (e.g. the gateway's own
// listener) is not leasable.
type Services struct {
	mu       sync.RWMutex
	held     bool
	leasable []config.Service
	grants   []tsnode.Grant

	// read is the directory of the last document that carried one, with the
	// grants that came with it, and carried says there has been one. Open
	// leases are held to this (Keeps), and new ones are made from the last
	// document whatever it carried (Lookup).
	carried    bool
	read       []config.Service
	readGrants []tsnode.Grant

	// changed is who is told after every Apply.
	changed []func()
}

// Apply records the leasable services from the document this gateway is now
// serving under.
//
// It takes the document rather than a list so it is the one place that picks
// `leasable` out of it: handed `services`, the gateway once leased only its
// own listeners and refused every service it was there to reach.
//
// It takes the grants already parsed, because the caller has to parse them
// anyway to hand them to the node — and a second parse would be a second
// chance for the directory and the dialler to disagree about which
// organizations this gateway is in.
func (s *Services) Apply(document *config.Document, grants []tsnode.Grant) {
	// Cloned, both of them: the caller keeps its slices, and a directory that
	// can be rewritten from outside the lock is a lease resolution that races
	// with whoever still holds the document.
	cloned := slices.Clone(document.Leasable)
	granted := slices.Clone(grants)

	s.mu.Lock()
	s.held = true
	s.leasable = cloned
	s.grants = granted
	// A document with no `leasable`, or a null one, decodes to no slice at
	// all, and one with an empty directory to an empty slice. Only the
	// second says that every service has left.
	if document.Leasable != nil {
		s.carried = true
		s.read = cloned
		s.readGrants = granted
	}
	changed := slices.Clone(s.changed)
	s.mu.Unlock()

	for _, tell := range changed {
		tell()
	}
}

// Changed has f called after every Apply.
func (s *Services) Changed(f func()) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.changed = append(s.changed, f)
}

// Keeps reports whether the last directory this gateway read still makes a
// lease to that node service the connection it made when target was the
// answer: the entry is there, it is approved, and it resolves to the same
// destination from the same source.
//
// It answers true where it cannot say: before any document has carried a
// directory, and for an entry that is there and approved whose address or
// port cannot be read. An entry in an organization this gateway holds no
// grant in is a no, and so is one at an address of this gateway's own: both
// were read. Only a directory that was read and says
// no closes a lease.
func (s *Services) Keeps(nodeServiceID string, target Target) bool {
	s.mu.RLock()
	defer s.mu.RUnlock()

	if !s.carried {
		return true
	}

	for _, service := range s.read {
		if service.ID != nodeServiceID {
			continue
		}
		if service.State != "approved" {
			return false
		}
		now, err := resolve(service, s.readGrants)
		if errors.Is(err, tsnode.ErrNoGrant) || errors.Is(err, tsnode.ErrOwnAddress) {
			// The entry was read and so were the grants, and this gateway
			// holds none in the entry's organization, or holds the entry's
			// own address.
			return false
		}
		if err != nil {
			return true
		}
		return now.Source == target.Source && now.Dest == target.Dest
	}

	return false
}

// Lookup resolves a node service id to the one connection a lease would make.
func (s *Services) Lookup(nodeServiceID string) (Target, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()

	if !s.held {
		return Target{}, ErrNoDocument
	}

	for _, service := range s.leasable {
		if service.ID != nodeServiceID {
			continue
		}

		// Declared, or withdrawn, or anything else the mothership's vocabulary
		// grows: a service is leasable while it is approved and never
		// otherwise. The state is the mothership's word and this does not
		// second-guess it.
		if service.State != "approved" {
			return Target{}, fmt.Errorf("%w: it is %s, not approved", ErrNotReachable, service.State)
		}

		return resolve(service, s.grants)
	}

	return Target{}, ErrUnknownService
}

// resolve is the address half: where the service listens, and which of this
// gateway's own addresses, of the grants given, may dial it.
//
// The organization is decided by the destination's /80 and not by the
// document's `org` label — `tsnode.SourceFor` is the authority on that, and it
// is the same function every other outbound connection in this binary goes
// through. The label is carried onto the Target for diagnostics only.
//
// A lease goes to another node. An address this gateway holds itself is
// refused.
func resolve(service config.Service, grants []tsnode.Grant) (Target, error) {
	address, err := netip.ParseAddr(service.Address)
	if err != nil {
		return Target{}, fmt.Errorf("%w: it carries no overlay address", ErrNotReachable)
	}

	if service.Port <= 0 || service.Port > 65535 {
		return Target{}, fmt.Errorf("%w: %d is not a port", ErrNotReachable, service.Port)
	}

	for _, grant := range grants {
		if grant.Address == address.WithZone("") {
			return Target{}, fmt.Errorf("%w: %w", ErrNotReachable, tsnode.ErrOwnAddress)
		}
	}

	source, err := tsnode.SourceFor(grants, address)
	if err != nil {
		return Target{}, fmt.Errorf("%w: %w", ErrNotReachable, err)
	}

	return Target{
		Org:    service.Org,
		Source: source.Address,
		Dest:   netip.AddrPortFrom(address, uint16(service.Port)),
	}, nil
}

// Lease is the gateway's outbound door.
//
// One instance serves the whole app: what differs per request is the service
// asked for and the address the asking came from, both of which arrive on the
// request.
type Lease struct {
	// Now is the clock the bearer's window is judged against. Exported for the
	// tests, which would otherwise have to wait out a minute to prove the
	// window closes.
	//
	// A lease listener's own life is real time and is deliberately not read
	// from here: a socket deadline is a fact about a socket, and a test that
	// moved this clock backwards would otherwise be asking the kernel for a
	// deadline in the past.
	Now func() time.Time

	// TTL is how long a lease's listener lives. Exported so a test need not
	// spend ten seconds proving that it expires.
	TTL time.Duration

	// DialTimeout is the whole budget for the onward dial and DialAttempt the
	// wait for one attempt at it. Exported for the same reason as TTL.
	DialTimeout time.Duration
	DialAttempt time.Duration

	// Grace is how long a lease's service has to have been out of the
	// directory before the lease is closed (open.go). Exported so a test need
	// not spend three seconds on each case.
	Grace time.Duration

	// OrgSlots is how many leases to one organization's services may be
	// outstanding at once, and Silence how long a lease may go nowhere before
	// it is closed. They are set before the door serves.
	OrgSlots int
	Silence  time.Duration

	// LeaveWithdrawnOpen leaves a lease open whose service has left the
	// directory, as the node of a gateway told the same leaves open a
	// connection its rules stop admitting. It is set before the door serves.
	LeaveWithdrawnOpen bool

	// mu guards what the gateway holds of leases under way (open.go): every
	// lease from when it is asked for until it is over, whether the gateway
	// is stopping, and the timer that looks again at a lease whose service
	// is out of the directory. And the slots: how many are taken of how
	// many there are, and how many of them each organization's leases hold.
	//
	// The slots are numbers under this lock and not a channel, so that a
	// slot given back twice blocks nothing and no count goes below nothing.
	mu      sync.Mutex
	leases  map[*carried]struct{}
	stopped bool
	again   *time.Timer
	taken   int
	slots   int
	// releasing is how many callers the gateway is releasing (release).
	releasing int
	charged   map[netip.Prefix]int

	secrets   [][]byte
	directory Directory
	dial      Dialer
	logf      func(string, ...any)
	mux       *http.ServeMux

	// listen binds a lease's listener. It is undelivered.Listen, because the
	// lease asks what of an answer its caller does not have yet, and a field so
	// that a test can have a bind fail: a slot taken for a lease whose listener
	// cannot be bound has to come back.
	listen func(network, address string) (net.Listener, error)
}

// NewLease builds the door.
//
// secrets is `[current, previous]` — one entry today, because the gateway
// holds a single OVERLAY_INGRESS_SECRET, and a slice because the app's side is
// already a list and a rotation is a window in which the two containers hold
// different current secrets. Every entry is tried and the walk does not stop
// early; see leaseMACIsOurs.
//
// logf is where a refusal is said out loud. Nil is silence, which is what a
// test wants. It is never given a secret, a bearer or a body to print.
func NewLease(secrets [][]byte, directory Directory, dial Dialer, logf func(string, ...any)) *Lease {
	if logf == nil {
		logf = func(string, ...any) {}
	}

	lease := &Lease{
		Now:         time.Now,
		TTL:         leaseTTL,
		DialTimeout: leaseDialTimeout,
		DialAttempt: leaseDialAttempt,
		Grace:       DirectoryGrace,
		OrgSlots:    leaseOrgSlots,
		Silence:     leaseSilence,

		secrets:   secrets,
		directory: directory,
		dial:      dial,
		logf:      logf,
		slots:     leaseSlots,
		listen:    undelivered.Listen,
	}

	// A mux rather than a hand-rolled check, so a wrong method is a 405 and a
	// wrong path is a 404 without this handler having an opinion about either.
	lease.mux = http.NewServeMux()
	lease.mux.HandleFunc(http.MethodPost+" "+LeasePath, lease.handle)

	// A directory that can say whether it still makes a lease is asked every
	// time it changes (open.go).
	if keeper, ok := directory.(Keeper); ok {
		keeper.Changed(lease.settle)
	}

	return lease
}

// ServeHTTP makes a Lease the handler `Serve` runs.
func (l *Lease) ServeHTTP(writer http.ResponseWriter, request *http.Request) {
	l.mux.ServeHTTP(writer, request)
}

// leaseAsk is the request body: one field, and nothing else.
//
// Nothing else on purpose. The gateway resolves the organization, the address
// and the source address to pin from its own config document, so a field
// naming any of them would be a field a bearer-holder could steer.
type leaseAsk struct {
	NodeServiceID string `json:"node_service_id"`
}

// leaseGranted is the answer: where to dial on the docker network, and how
// long it will be there.
type leaseGranted struct {
	Host      string `json:"host"`
	Port      int    `json:"port"`
	ExpiresIn int    `json:"expires_in"`
}

// handle is one lease, from the bearer to the bound socket.
func (l *Lease) handle(writer http.ResponseWriter, request *http.Request) {
	asked, ok := leaseAsked(request)
	if !ok {
		// A 401 and not a 400. Without an id there is nothing to check the
		// bearer's own id against, so this is a bearer that has not been shown
		// to authorize anything — which is the same refusal, and telling an
		// unauthenticated caller which of the two it got wrong tells it
		// something about what this gateway holds.
		l.refuse(writer, http.StatusUnauthorized, "the request did not name one node service")
		return
	}

	if err := VerifyLeaseBearer(l.secrets, bearerOf(request), asked, l.Now()); err != nil {
		l.refuse(writer, http.StatusUnauthorized, "the bearer is not one this gateway accepts")
		return
	}

	target, err := l.directory.Lookup(asked)
	switch {
	case errors.Is(err, ErrNoDocument):
		l.refuse(writer, http.StatusServiceUnavailable, "no config document yet")
		return
	case errors.Is(err, ErrUnknownService):
		l.refuse(writer, http.StatusNotFound, "no such node service here")
		return
	case errors.Is(err, ErrNotReachable):
		l.refuse(writer, http.StatusForbidden, "that node service is not reachable from here")
		return
	case err != nil:
		// A directory that failed some other way has not said this lease is
		// allowed, and an unrecognised refusal is not a reason to grant one.
		l.refuse(writer, http.StatusServiceUnavailable, "the directory could not answer")
		return
	}

	requester, err := netip.ParseAddrPort(request.RemoteAddr)
	if err != nil {
		l.refuse(writer, http.StatusServiceUnavailable, "this request has no source address to bind the lease to")
		return
	}

	// The lease is bound on the address this request actually reached, which
	// is by construction an address the caller can dial: its own packet
	// arrived there. That is why the accessory may bind the API on 0.0.0.0 —
	// a container learns its docker address at runtime and cannot name it in
	// an env file — without the answer ever being a wildcard.
	local, err := localAddr(request)
	if err != nil {
		l.refuse(writer, http.StatusServiceUnavailable, "this request carries no local address to bind the lease on")
		return
	}

	org := chargedTo(target)
	if why, ok := l.take(org); !ok {
		if why == leasesFullForOrg {
			// Which organization, said beside the refusal and not in it:
			// the name is the gateway's own document's, and an operator
			// has to be able to see whose leases are refused.
			l.logf("gateway: leases to the services of %s hold as many slots as one organization may", target.Org)
		}
		l.refuse(writer, http.StatusTooManyRequests, why)
		return
	}

	// The slot is this request's until a lease of its own holds it, and
	// whatever ends the request first gives it back, with the listener if
	// one was bound: a refusal below, or a panic, which net/http recovers
	// from with the gateway still running.
	var (
		handed   bool
		listener net.Listener
	)
	defer func() {
		if handed {
			return
		}
		if listener != nil {
			_ = listener.Close()
		}
		l.give(org)
	}()

	listener, err = l.listen("tcp", netip.AddrPortFrom(local, 0).String())
	if err != nil {
		l.logf("gateway: binding a lease listener on %s: %v", local, err)
		l.refuse(writer, http.StatusInternalServerError, "the lease listener could not be bound")
		return
	}

	bound, err := netip.ParseAddrPort(listener.Addr().String())
	if err != nil {
		_ = listener.Close()
		l.refuse(writer, http.StatusServiceUnavailable, "the lease listener bound no address")
		return
	}

	// WithoutCancel because the request's context is cancelled the moment this
	// response is written, and the listener has to outlive the answer that
	// names it. What bounds it instead is its expiry, which is the whole of a
	// lease's life anyway.
	//
	// The slot is taken here and given back here, so the pair is one thing
	// read in one place — and it is given back only when the lease is really
	// over, the piped connection included: what leaseSlots bounds is what this
	// gateway is carrying, and a connection still open is still being carried.
	// However a lease ends, it ends by hold returning, so that is the one
	// place a lease that was granted gives its slot back; one that was not
	// granted gives it back as this request ends (handed).
	held, ok := l.awaits(asked, target, listener)
	if !ok {
		_ = listener.Close()
		l.refuse(writer, http.StatusServiceUnavailable, "this gateway is stopping")
		return
	}

	handed = true
	go func() {
		defer l.give(org)
		defer l.drop(held)
		l.hold(context.WithoutCancel(request.Context()), held, requester.Addr(), time.Now().Add(l.TTL))
	}()

	writer.Header().Set("Content-Type", "application/json")
	if err := json.NewEncoder(writer).Encode(leaseGranted{
		Host:      bound.Addr().String(),
		Port:      int(bound.Port()),
		ExpiresIn: int(l.TTL / time.Second),
	}); err != nil {
		// The lease is already running and will expire on its own. There is
		// nothing to take back and nobody left to tell.
		l.logf("gateway: answering a lease on %s: %v", bound, err)
	}
}

// hold runs one lease: the requester's single connection, or nothing.
//
// The listener is closed on the first connection from the requester's own
// address, and at expiry whether one arrived or not. A connection from any
// other address is closed and the listener goes on waiting — the source
// binding is a boundary, not a race that a stranger dialling first should be
// able to win.
//
// The deadline is the only thing that ends an unused lease, and it is enough:
// ctx cannot be cancelled — it is the request's, detached, because the request
// is over before the lease begins — so what bounds this is the expiry the
// caller was told about and, at the outside, the process exiting. Ten seconds
// is short enough that "at the outside" never matters.
func (l *Lease) hold(ctx context.Context, held *carried, requester netip.Addr, expiry time.Time) {
	listener := held.listener
	defer listener.Close()

	if deadlined, ok := listener.(interface{ SetDeadline(time.Time) error }); ok {
		_ = deadlined.SetDeadline(expiry)
	} else {
		// The deadline is load-bearing: it is the only thing that ends an unused
		// lease. If the type assertion fails, the slot would leak forever.
		l.logf("gateway: lease listener does not support SetDeadline, closing immediately")
		return
	}

	var refusedCount int

	arrivals := listening.Loop{Listener: listener, Log: l.logf, Name: fmt.Sprintf("gateway: a lease bound to %s ", requester)}
	for {
		conn, err := arrivals.Accept()
		if err != nil {
			// The deadline, or the process on its way out. Either way this
			// lease was never used, which is ordinary: a caller may give up.
			if refusedCount > 0 {
				l.logf("gateway: a lease bound to %s refused %d connection(s) from other sources", requester, refusedCount)
			}
			return
		}

		from, err := tsnode.AddrPort(conn.RemoteAddr())
		if err != nil || from.Addr().Unmap() != requester.Unmap() {
			refusedCount++
			_ = conn.Close()
			continue
		}

		_ = listener.Close()
		if refusedCount > 0 {
			l.logf("gateway: a lease bound to %s refused %d connection(s) from other sources", requester, refusedCount)
		}
		keptAlive(conn)
		l.forward(ctx, held, conn)

		return
	}
}

// leaseKeepAlive is how the gateway asks a lease's caller whether it is
// still there, when nothing has passed between them: after fifteen seconds
// of nothing, every fifteen seconds, and a caller that has not answered nine
// times is gone.
//
// It is what ends a lease whose caller went without a word: its host
// stopped, or its close or its reset never reached the gateway. Such a
// caller is found two and a half minutes after the last thing heard from
// it, and its connection is then one that broke (pipe.go). One
// whose reset was lost answers the first question with a reset, fifteen
// seconds after. Without it nothing would end such a lease while
// nothing is being sent to its caller: a caller that says nothing is, to
// every other rule here, a connection held open and idle, which is left
// alone.
//
// It asks only where nothing is waiting to be acknowledged. Something sent
// to a caller that has gone is sent again by the system, which gives up by
// its own count and not by this one.
//
// These are the figures a listener gives a connection it accepts where it
// is told nothing else. They are set here so that the bound does not rest
// on what a listener happens to do, and a listener that was told to leave
// keep-alive off does not take it away.
var leaseKeepAlive = net.KeepAliveConfig{
	Enable:   true,
	Idle:     15 * time.Second,
	Interval: 15 * time.Second,
	Count:    9,
}

// keptAlive sets leaseKeepAlive on a caller's connection, where it is one
// that has it: the caller's connection is a TCP connection the gateway
// accepted.
func keptAlive(conn net.Conn) {
	if tcp, ok := conn.(*net.TCPConn); ok {
		_ = tcp.SetKeepAliveConfig(leaseKeepAlive)
	}
}

// forward is the lease's one connection: dial the service on the overlay from
// this gateway's address in that service's organization, and copy.
//
// The gateway has held the lease since it was asked for (open.go): it is
// closed when its service leaves the directory, and when the gateway stops,
// and a lease closed before its caller connected is not dialled.
//
// **A caller whose lease reaches no service is reset.** The end of a stream is
// what a service says when it has said everything, and here none said it: the
// dial failed, or the gateway closed the lease before there was a connection.
func (l *Lease) forward(ctx context.Context, held *carried, conn net.Conn) {
	client := callers(conn)
	// Every way out before the copy. After it the caller's connection is
	// closed already, and this does nothing.
	defer reset(client)
	target := held.target

	// Its own deadline, and not the process's: a dial either answers or is
	// dropped by a packet filter, and inheriting a context that lives as long
	// as the gateway would make the second case a goroutine that never ends.
	dialCtx, cancel := context.WithTimeout(ctx, l.DialTimeout)
	defer cancel()

	if !l.carry(held, client, cancel) {
		// The gateway is stopping, or closed this lease before its caller
		// came.
		return
	}

	upstream, attempts, err := l.dialOnward(dialCtx, target)
	if err != nil {
		if !l.closedByGateway(held) {
			l.logf("gateway: a lease to %s in %s could not be dialled in %d attempt(s): %v", target.Dest, target.Org, attempts, err)
		}
		return
	}
	defer upstream.Close()

	if !l.onward(held, upstream) {
		// Closed while it was being dialled.
		return
	}

	if attempts > 1 {
		// Said out loud because it is the only trace of a source port the far
		// end was still holding: the caller sees a slow connection and nothing
		// else.
		l.logf("gateway: a lease to %s in %s was dialled on attempt %d", target.Dest, target.Org, attempts)
	}

	pipe(client, upstream, l.Silence, func(why stall) { l.abandon(held, why) })

	// The caller is done with. Its service may still be owed what the caller
	// sent, and the lease is not over until it has it: what is queued for it
	// is this gateway's memory, and the slot is what bounds how much of that
	// there is.
	_ = client.Close()
	if finish(upstream, l.Silence) {
		l.abandon(held, serviceTookNothing)
	}
}

// What a lease refused for want of a slot is refused with.
const (
	leasesFull       = "too many leases are outstanding"
	leasesFullForOrg = "too many leases are outstanding to one organization"
)

// chargedTo is the organization a lease to the target is charged to: the
// /80 its destination is in.
//
// The address and not the document's `org` label, for the reason resolve
// gives: the label is for a person to read. An organization given another
// name is the same organization, and a document that carried no label would
// make one organization of every service it names.
//
// A destination that is in no organization's range is charged to itself.
// The gateway's own directory answers none: it resolves a service through
// the grant that covers its address.
func chargedTo(target Target) netip.Prefix {
	address := target.Dest.Addr()
	if org, err := tsnode.OrgPrefix(address); err == nil {
		return org
	}
	return netip.PrefixFrom(address, address.BitLen())
}

// take takes a slot for a lease to a service of org. It answers false, and
// why, when every slot is taken or org holds as many as one organization
// may. why is one of the two strings above, and names no organization.
func (l *Lease) take(org netip.Prefix) (string, bool) {
	l.mu.Lock()
	defer l.mu.Unlock()

	limit := l.OrgSlots
	if limit <= 0 {
		limit = leaseOrgSlots
	}
	if l.charged[org] >= limit {
		return leasesFullForOrg, false
	}
	if l.taken >= l.slots {
		return leasesFull, false
	}

	l.taken++
	if l.charged == nil {
		l.charged = map[netip.Prefix]int{}
	}
	l.charged[org]++
	return "", true
}

// give gives back the slot of a lease to a service of org: one slot, and
// one from the organization's count. A count that reaches nothing is not
// kept, and neither number goes below nothing.
func (l *Lease) give(org netip.Prefix) {
	l.mu.Lock()
	defer l.mu.Unlock()

	if l.taken > 0 {
		l.taken--
	}
	if held := l.charged[org]; held > 1 {
		l.charged[org] = held - 1
	} else {
		delete(l.charged, org)
	}
}

// slotsTaken is how many slots are taken.
func (l *Lease) slotsTaken() int {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.taken
}

// dialOnward dials the target, and dials again when an attempt gets no answer.
//
// Each attempt is a new connection, so the netstack picks it a new source
// port; leaseDialAttempt says why that matters. Nothing has been written to
// the service when an attempt is given up — the client's bytes are copied only
// once a connection is open — so a second attempt cannot repeat a request,
// which is what makes this safe here and unsafe for the caller to do itself.
//
// **Only silence is tried again.** A refusal is an answer: the service is not
// listening, or the organization's filter said no, and asking five more times
// would turn a prompt no into a slow one. An attempt has gone unanswered when
// its own deadline is what ended it and the whole budget is not yet spent.
//
// It answers how many attempts were made alongside the connection or the
// error, for the log.
func (l *Lease) dialOnward(ctx context.Context, target Target) (net.Conn, int, error) {
	for attempt := 1; ; attempt++ {
		attemptCtx, cancel := context.WithTimeout(ctx, l.DialAttempt)
		conn, err := l.dial(attemptCtx, target.Source, target.Dest)
		unanswered := errors.Is(err, context.DeadlineExceeded) && attemptCtx.Err() != nil
		cancel()

		if err == nil {
			return conn, attempt, nil
		}

		if !unanswered || ctx.Err() != nil {
			return nil, attempt, err
		}
	}
}

// refuse answers with a status and nothing else.
//
// why is a fixed string chosen at the call site and reaches the log alone. It
// is never the request, never the bearer, and never anything an upstream could
// have filled.
func (l *Lease) refuse(writer http.ResponseWriter, status int, why string) {
	l.logf("gateway: lease refused %d: %s", status, why)
	writer.WriteHeader(status)
}

// leaseAsked reads the one field the body carries.
//
// Unknown fields are refused rather than ignored: the contract is that this
// body names a service and nothing else, and a decoder that skipped what it
// did not recognise would be a decoder that could not tell a future field from
// a caller trying one.
func leaseAsked(request *http.Request) (string, bool) {
	decoder := json.NewDecoder(io.LimitReader(request.Body, leaseBodyLimit))
	decoder.DisallowUnknownFields()

	var asked leaseAsk
	if err := decoder.Decode(&asked); err != nil {
		return "", false
	}
	if asked.NodeServiceID == "" {
		return "", false
	}

	return asked.NodeServiceID, true
}

// bearerOf is the token, or the empty string. An absent header and a malformed
// one are the same thing here: neither is a bearer, and VerifyLeaseBearer has
// one refusal anyway.
func bearerOf(request *http.Request) string {
	const prefix = "Bearer "

	header := request.Header.Get("Authorization")
	if len(header) < len(prefix) || !strings.EqualFold(header[:len(prefix)], prefix) {
		return ""
	}

	return header[len(prefix):]
}

// ErrInvalidLeaseBearer is the one refusal VerifyLeaseBearer has.
//
// One, for the reason the lease token verifier has one:
// a caller that cannot produce the MAC learns nothing from being told which
// way it failed, and telling it would say which of a rotation's two secrets
// was tried, or which of two service ids this deployment happens to hold.
var ErrInvalidLeaseBearer = errors.New("gateway: the lease bearer is not one this gateway accepts")

// VerifyLeaseBearer is the gateway's half of
// the lease token format, byte for byte:
//
//	payload = "lease:" ++ <unix seconds> ++ ":" ++ <node_service_id>
//	key     = PBKDF2-HMAC-SHA256(secret, "overlay gateway lease v1", 1000, 32)
//	bearer  = base64url(payload) ++ "." ++ base64url(HMAC-SHA256(key, payload))
//
// Both halves unpadded and url-safe, joined by one dot.
//
// **The payload names the service, and it must be the service the body asked
// for.** A bearer is spendable on exactly the request it was minted for, so a
// bearer lifted from anywhere — a log line, a proxy, a future hop less private
// than one plaintext docker hop — is a lease to that one service rather than
// to every service this gateway would have leased to the app.
//
// now is the clock the ±60 s window is judged against.
func VerifyLeaseBearer(secrets [][]byte, token, nodeServiceID string, now time.Time) error {
	encodedPayload, encodedMAC, split := strings.Cut(token, ".")
	if !split {
		return ErrInvalidLeaseBearer
	}

	payload, err := base64.RawURLEncoding.DecodeString(encodedPayload)
	if err != nil {
		return ErrInvalidLeaseBearer
	}

	presented, err := base64.RawURLEncoding.DecodeString(encodedMAC)
	if err != nil {
		return ErrInvalidLeaseBearer
	}

	// Verify the MAC first: what the payload says is
	// only worth reading once this deployment is known to have written it.
	if !leaseMACIsOurs(secrets, payload, presented) {
		return ErrInvalidLeaseBearer
	}

	subject, rest, split := strings.Cut(string(payload), ":")
	if !split || subject != leaseSubject {
		return ErrInvalidLeaseBearer
	}

	mintedAt, id, split := strings.Cut(rest, ":")
	if !split {
		return ErrInvalidLeaseBearer
	}

	if subtle.ConstantTimeCompare([]byte(id), []byte(nodeServiceID)) != 1 {
		return ErrInvalidLeaseBearer
	}

	seconds, err := strconv.ParseInt(mintedAt, 10, 64)
	if err != nil {
		return ErrInvalidLeaseBearer
	}

	drift := now.Sub(time.Unix(seconds, 0))
	if drift < 0 {
		drift = -drift
	}
	if drift > leaseWindow {
		return ErrInvalidLeaseBearer
	}

	return nil
}

// leaseMACIsOurs asks every configured secret, and asks all of them.
//
// Reduced rather than returned early, for the reason
// the peer-signature verifier walks its own list to the end: a
// short-circuit would answer sooner for the current secret than for the
// previous one, which during a rotation is a timing signal about which of the
// two a bearer was minted with.
func leaseMACIsOurs(secrets [][]byte, payload, presented []byte) bool {
	ours := false

	for _, secret := range secrets {
		key, err := pbkdf2.Key(sha256.New, string(secret), []byte(leaseSalt), bearerIterations, bearerKeyLength)
		if err != nil {
			continue
		}

		mac := hmac.New(sha256.New, key)
		mac.Write(payload)
		ours = hmac.Equal(presented, mac.Sum(nil)) || ours
	}

	return ours
}
