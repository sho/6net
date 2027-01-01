package egress

import (
	"bufio"
	"cmp"
	"container/list"
	"context"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"slices"
	"strconv"
	"sync"
	"time"

	"github.com/sho/6net/client/internal/carry"
	"github.com/sho/6net/client/internal/listening"
	"github.com/sho/6net/client/internal/parting"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/undelivered"
)

// PeerResolver attributes an inbound overlay connection to the address that
// opened it. In production this is tsnet's WhoIs, behind internal/tsnode; in
// tests it is a struct literal. It is the ONLY thing the relay trusts about
// who is calling — never a header, never the CONNECT body.
//
// WhoIs MUST return the overlay address the connection actually came from,
// having verified the head attributes that address to the peer — NOT a
// canonical or primary address. A node can hold addresses in more than one
// organization; returning a different address the peer also holds would
// misattribute the connection to the wrong organization's egress policy, since
// the returned address is what feeds Admit and Admit judges it against that
// org's allowlist. A node holding [addrA(orgA), addrB(orgB)] and connecting
// from addrA must be attributed as addrA: a loose WhoIs answering addrB would
// have the connection judged against orgB's policy.
//
// The implementation mirrors internal/gateway's Attributor
// (internal/gateway/peer.go): verify remote.Addr() is in the peer's attributed
// addresses, and return that same remote.Addr() — never a substitute. A
// zero/invalid Addr is treated as an unattributable peer and refused.
type PeerResolver interface {
	WhoIs(ctx context.Context, remote net.Addr) (netip.Addr, error)
}

// Relay is the `egress` service: a CONNECT proxy on the node's overlay address.
//
// Everything tsnet-shaped is behind a field so the relay tests with httptest
// and ordinary sockets (tsnet is imported only by internal/tsnode):
// Peers is the attribution, Admit is the synchronous question to 6net,
// Lookup resolves the destination hostname, Hygiene refuses a resolved address
// out of bounds, and Dial opens the pinned outbound connection. wiring.go
// supplies the tsnet implementations of Peers, Lookup and Dial.
type Relay struct {
	Peers   PeerResolver
	Admit   *AdmitClient
	Dial    func(ctx context.Context, network, addr string) (net.Conn, error)
	Lookup  func(ctx context.Context, host string) ([]netip.Addr, error)
	Hygiene func(addrs []netip.Addr) error
	// LiteralAllow are the org's allowlist entries that are IP literals; an
	// IP-literal CONNECT target is refused unless it is one of these. It is
	// sourced from the config document's egress.literal_allow by the service
	// wiring — the relay itself caches no allowlist. Set it here before the
	// relay serves; once it serves, a document that changes the list is given
	// to it with SetLiteralAllow.
	LiteralAllow []string

	// HeaderDeadline bounds how long an accepted connection may take to send its
	// CONNECT request; zero means defaultHeaderDeadline. Like Hygiene it exists
	// so the test can drive the path in milliseconds — nothing configures it.
	HeaderDeadline time.Duration

	// DialTimeout bounds the dial of one resolved address; zero means
	// defaultDialTimeout. A test's knob, as HeaderDeadline is.
	DialTimeout time.Duration

	// Linger bounds how long a client may go on sending once the host has
	// finished; zero means carry.Linger. A test's knob, as HeaderDeadline is.
	Linger time.Duration

	// Log is where the relay says that it turned a client away for having no
	// place for it. Nil is silence. It is said as often as clients ask, so it
	// is limited: five lines of a kind, then one every ten seconds.
	Log     func(format string, args ...any)
	limit   sync.Once
	limited func(format string, args ...any)

	// max is how many places there are, and each how many of them one client
	// address may have: MaxTunnels and MaxClientTunnels, when zero. Tests'
	// knobs, as HeaderDeadline is.
	max, each int

	// maxWaiting and eachWaiting are how many connections may wait at once, in
	// all and from one client address: MaxWaiting and MaxClientWaiting, when
	// zero. Tests' knobs, as HeaderDeadline is.
	maxWaiting, eachWaiting int

	// alive is how clients are asked whether they are there; zero means
	// carry.Alive. A test's knob, as HeaderDeadline is.
	alive carry.Asking
	// silence is how long a host has to take what a client said before it went;
	// zero means carry.Silence. A test's knob too.
	silence time.Duration

	// mu guards the connection set, the in-flight counter, the shutdown flag,
	// the relay's context, the places, and LiteralAllow once the relay serves.
	//
	// accepted holds every connection the accept loop has handed to handle,
	// from the moment it is accepted until it is a tunnel, which ctx ends, or
	// its request is refused, or handle returns. A connection blocked in
	// http.ReadRequest is already counted in active but is not yet a tunnel, so
	// without this set Shutdown would not close it and WaitIdle would never
	// return: a peer that connects and sends nothing would stall the drain, and
	// with it serve's whole reconcile.
	mu       sync.Mutex
	cond     *sync.Cond
	active   int
	accepted map[net.Conn]struct{}

	// leaving is that nothing new is taken: no connection, and no request that
	// has no answer yet.
	leaving bool
	// lives has every accepted connection until it is over.
	lives map[net.Conn]*life
	// turns is whose turn it is to report, where the relay is leaving, and told
	// is closed once every report may go (report).
	turns chan struct{}
	told  <-chan struct{}

	// waiting has each accepted connection whose request has neither a place
	// nor a refusal yet, and waitingFrom has them by the address they came from,
	// the oldest first. came is how many there have been.
	waiting     map[net.Conn]*list.Element
	waitingFrom map[netip.Addr]*list.List
	came        uint64

	// places is how many are taken, and from how many of them each client
	// address has.
	places int
	from   map[netip.Addr]int

	// ctx is what a tunnel runs on, and asking what the relay's onward work for
	// a request that has no answer yet does: who the peer is, the question to
	// 6net, the lookup and the dial. Shutdown ends both, so a relay that is shut
	// has nothing still under way for anybody, and leave ends asking alone.
	ctx, asking  context.Context
	cancel, stop context.CancelFunc
}

// life is one client's connection, from when it is accepted until it is over.
type life struct {
	conn net.Conn
	// ctx ends when it is this connection's turn to be ended.
	ctx    context.Context
	cancel context.CancelFunc
	// tunnel is that it has become one. It is then the tunnel's to reset.
	tunnel bool
	// came is how many had been accepted before it.
	came uint64
	// over is closed by done, once the client has been told how it ended.
	over chan struct{}
	done func()
}

// defaultHeaderDeadline bounds header reading, at a relay and at the loopback
// proxy. Generous — an honest client writes its CONNECT the moment the overlay
// connection is up, even over a relayed path — but finite, so a peer that
// connects and then says nothing is dropped rather than holding a goroutine for
// as long as it likes.
const defaultHeaderDeadline = 10 * time.Second

// maxRequest is how long a request may be, at a relay and at the loopback
// proxy: many times what a CONNECT with credentials in its header takes.
const maxRequest = 64 << 10

// defaultDialTimeout bounds the dial of one resolved address.
//
// A host on the internet answers a connection in well under a second or
// refuses it at once; one that says nothing is a filtered port or an address
// that routes nowhere, and waiting longer does not change the answer. Ten
// seconds is what a gateway lease gives its own onward dial. Each address a
// name resolved to has its own ten seconds, so an address that says nothing
// does not spend the time of the next.
const defaultDialTimeout = 10 * time.Second

// MaxTunnels is how many tunnels a relay carries at once. A relay is one
// organization's exit on this node, so each organization has its own.
//
// There is no limit on how long a tunnel may be quiet while neither end has
// finished, so nothing but this bounds how many there are.
const MaxTunnels = 1024

// MaxClientTunnels is how many of those one client address may have.
//
// A quarter of the whole, as a share gives one peer, so that no client alone,
// and no three together, can take every place. It is not smaller because one
// client is not always one program: 6net's gateway is a client of an exit, and
// stands for everything 6net itself sends through it.
const MaxClientTunnels = 256

// MaxWaiting is how many connections a relay has at once whose request it has
// not read and given a place or refused, and MaxClientWaiting how many of them
// one client address may have.
//
// They are counted beside the places and are as many, so a client's own
// connections do not keep it from opening every tunnel it may have at once. One
// that has more waiting than that asks for more than it could be given. Where
// every one is taken, roomLocked says who gives way.
const (
	MaxWaiting       = MaxTunnels
	MaxClientWaiting = MaxClientTunnels
)

// WaitIdle blocks until every in-flight tunnel has reported its close. It drains
// reports; it does not interrupt them. An open-but-idle tunnel never ends on its
// own — neither io.Copy returns — so on its own WaitIdle would block forever on
// such a tunnel. It completes only once something has force-closed the in-flight
// tunnels: call Shutdown first (or close the listener and then Shutdown), then
// WaitIdle to drain the close reports. `connector` uses it on shutdown so a
// report is not lost to exit.
func (r *Relay) WaitIdle() {
	r.mu.Lock()
	for r.active > 0 {
		if r.cond == nil {
			r.cond = sync.NewCond(&r.mu)
		}
		r.cond.Wait()
	}
	r.mu.Unlock()
}

// Shutdown ends every connection the relay has accepted — established tunnels
// and connections still reading their request headers alike — so their blocking
// reads return, any close report fires, and WaitIdle can drain. An end of a
// tunnel whose stream had not ended is reset (carry.Both), and so is a client
// whose request has no answer yet. A refusal that was given is an answer, and
// is delivered.
//
// Without it a single open tunnel (neither direction ever reaching EOF), or a
// single peer that connects and says nothing, would block WaitIdle forever:
// those reads have no other interruption point, and the connector owns no
// handle on the individual conns, only the relay does. After Shutdown no new
// tunnel is admitted. ctx bounds the wait for the outstanding close reports.
//
// The relay's onward work ends here too: a request that is still being
// attributed, asked about, looked up or dialled is given up, and is not
// answered: no step of it failed. A close report is not given up: it has its
// own time limit, and it is what the wait is for.
func (r *Relay) Shutdown(ctx context.Context) error {
	r.mu.Lock()
	r.leaving = true
	for c := range r.accepted {
		carry.Reset(c)
	}
	r.lifeLocked()
	r.cancel()
	r.mu.Unlock()

	done := make(chan struct{})
	go func() {
		r.WaitIdle()
		close(done)
	}()
	select {
	case <-done:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

// leave takes nothing new from now on, and is every connection there is that is
// owed no answer, the oldest first, for whoever ends them (parting.End). Tunnels
// are carried until then. A request that has no answer yet gets none: the onward
// work for it ends here, and its client is reset when it is its turn. A refusal
// that was given is an answer, and its client is not among them.
//
// What is over meanwhile is reported as turns has room, and once told is closed
// without that. Shutdown is to follow: it ends what is still there, and waits for
// the reports.
func (r *Relay) leave(turns chan struct{}, told <-chan struct{}) []parting.Conn {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.leaving, r.turns, r.told = true, turns, told
	r.lifeLocked()
	r.stop()

	var lives []*life
	for c, l := range r.lives {
		if _, unanswered := r.accepted[c]; unanswered || l.tunnel {
			lives = append(lives, l)
		}
	}
	slices.SortFunc(lives, func(a, b *life) int { return cmp.Compare(a.came, b.came) })
	open := make([]parting.Conn, 0, len(lives))
	for _, l := range lives {
		// One with no address of 6net's is with nobody who can be asked.
		local, _ := tsnode.AddrPort(l.conn.LocalAddr())
		far, _ := tsnode.AddrPort(l.conn.RemoteAddr())
		open = append(open, parting.Conn{
			Local: local.Addr(), Far: far.Addr(),
			Cut: func() { r.cut(l) }, Over: l.over,
		})
	}
	return open
}

// cut ends one connection of a relay that is leaving. A tunnel resets its own
// two ends. A client whose request has no answer is reset here, and only then
// does its ctx end: whoever waits for that closes the connection (ends).
func (r *Relay) cut(l *life) {
	r.mu.Lock()
	_, unanswered := r.accepted[l.conn]
	r.mu.Unlock()
	if unanswered {
		carry.Reset(l.conn)
		l.done()
	}
	l.cancel()
}

// ends closes a client's connection once its request is dealt with. One that got
// no answer because the relay is leaving waits for its turn, and is reset then:
// closed here, it would read the end of a stream.
func (r *Relay) ends(l *life) {
	r.mu.Lock()
	_, unanswered := r.accepted[l.conn]
	waits := r.leaving && unanswered
	r.mu.Unlock()
	if waits {
		<-l.ctx.Done()
	}
	_ = l.conn.Close()
	l.done()
}

// report says how an admitted request came out. It goes by the queues that the
// resets go by, so while a relay is leaving the reports take turns, and fill none.
// Once told is closed, or the relay is shut, there are no more resets to come, and
// they all go.
//
// A request that was admitted and got no answer, because the relay is leaving, may
// be reported before its client is reset. It carried nothing and will carry
// nothing, so the report is true by then, and its client's turn does not wait for
// it (cut).
func (r *Relay) report(fact string, toHost, fromHost int64, reason string) {
	r.mu.Lock()
	turns, told, shut := r.turns, r.told, r.lifeLocked().Done()
	r.mu.Unlock()
	if turns != nil {
		select {
		case turns <- struct{}{}:
			defer func() { <-turns }()
		case <-told:
		case <-shut:
		}
	}
	// It has the admit client's own time limit, and does not end with the relay.
	_ = r.Admit.Close(context.Background(), fact, toHost, fromHost, reason)
}

// SetLiteralAllow replaces the literals this relay may be asked for, while it
// serves. The next request is judged by the new list. A tunnel that is open
// is left as it is: the list is asked when a tunnel is asked for, and not
// again.
func (r *Relay) SetLiteralAllow(literals []string) {
	r.mu.Lock()
	r.LiteralAllow = slices.Clone(literals)
	r.mu.Unlock()
}

func (r *Relay) literalAllow() []string {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.LiteralAllow
}

// life is the context the relay's onward work runs on. Shutdown ends it.
func (r *Relay) life() context.Context {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.lifeLocked()
}

func (r *Relay) lifeLocked() context.Context {
	if r.ctx == nil {
		r.ctx, r.cancel = context.WithCancel(context.Background())
		r.asking, r.stop = context.WithCancel(r.ctx)
	}
	return r.ctx
}

// accept registers a freshly accepted connection and increments the in-flight
// counter under r.mu so WaitIdle and Shutdown cannot race against Serve.
// Returns false if Shutdown has already begun, or there is no room for c to
// wait, and resets c then: nothing on it has been read, so there is no answer.
func (r *Relay) accept(c net.Conn) bool {
	// One with no address is counted with the others that have none.
	at, _ := tsnode.AddrPort(c.RemoteAddr())
	client := at.Addr()

	r.mu.Lock()
	if r.leaving {
		r.mu.Unlock()
		carry.Reset(c)
		return false
	}
	out, whose, why := r.roomLocked(c, client)
	if out != c {
		if r.accepted == nil {
			r.accepted = make(map[net.Conn]struct{})
		}
		r.accepted[c] = struct{}{}
		r.liveLocked(c)
		r.waitLocked(c, client)
		r.active++
	}
	r.mu.Unlock()
	if out != nil {
		// A format of its own has a limit of its own, so these lines do not
		// use up those of the tunnels that are refused.
		r.logf("refused %s before its request: %s", whose, why)
		carry.Reset(out)
	}
	return out != c
}

func (r *Relay) liveLocked(c net.Conn) {
	if r.lives == nil {
		r.lives = make(map[net.Conn]*life)
	}
	l := &life{conn: c, came: r.came, over: make(chan struct{})}
	l.ctx, l.cancel = context.WithCancel(r.lifeLocked())
	l.done = sync.OnceFunc(func() {
		l.cancel()
		r.mu.Lock()
		delete(r.lives, c)
		r.mu.Unlock()
		close(l.over)
	})
	r.lives[c] = l
}

// roomLocked makes room for c, which is client's, to wait. out is the
// connection that is not to wait, whose it is and why: nil where there is room
// as it is, one that waited until now and gives way to c, or c.
//
// Where as many wait as may, the address that has the most of them gives way,
// with its oldest, to one that has at least two fewer. So an address that has
// many waiting does not keep out one that has few, and two that have as many as
// each other do not take turns.
func (r *Relay) roomLocked(c net.Conn, client netip.Addr) (out net.Conn, whose netip.Addr, why string) {
	limit, each := r.maxWaiting, r.eachWaiting
	if limit == 0 {
		limit = MaxWaiting
	}
	if each == 0 {
		each = MaxClientWaiting
	}
	has := 0
	if from := r.waitingFrom[client]; from != nil {
		has = from.Len()
	}
	if has >= each {
		return c, client, fmt.Sprintf("this address has %d connections waiting already, which is the most one has at once", each)
	}
	if len(r.waiting) < limit {
		return nil, client, ""
	}
	full := fmt.Sprintf("this exit has %d connections waiting already, which is the most at once", limit)

	// Of two addresses that have as many, the one whose oldest is older.
	most, oldest := 0, waiting{}
	for _, from := range r.waitingFrom {
		first := from.Front().Value.(waiting)
		if n := from.Len(); n > most || n == most && first.came < oldest.came {
			most, oldest = n, first
		}
	}
	if most < has+2 {
		return c, client, full
	}
	r.waitedLocked(oldest.conn)
	return oldest.conn, oldest.client, fmt.Sprintf("%s, and this address has the most of them, %d: its oldest gave way to one from %s",
		full, most, client)
}

// waiting is a connection that waits, and came is how many had come before it.
type waiting struct {
	conn   net.Conn
	client netip.Addr
	came   uint64
}

func (r *Relay) waitLocked(c net.Conn, client netip.Addr) {
	if r.waiting == nil {
		r.waiting = make(map[net.Conn]*list.Element)
		r.waitingFrom = make(map[netip.Addr]*list.List)
	}
	from := r.waitingFrom[client]
	if from == nil {
		from = list.New()
		r.waitingFrom[client] = from
	}
	r.waiting[c] = from.PushBack(waiting{c, client, r.came})
	r.came++
}

// waitedLocked says that c waits no more. It can be said again.
func (r *Relay) waitedLocked(c net.Conn) {
	at, ok := r.waiting[c]
	if !ok {
		return
	}
	delete(r.waiting, c)
	client := at.Value.(waiting).client
	from := r.waitingFrom[client]
	from.Remove(at)
	if from.Len() == 0 {
		delete(r.waitingFrom, client)
	}
}

// refuse answers a request that is not let through. The answer is whole, and
// handle closes the connection after it, so it is no longer the relay's to
// reset. A relay that is leaving, or is shut, answers nothing.
func (r *Relay) refuse(c net.Conn, code int, reason string) {
	r.mu.Lock()
	leaving := r.leaving
	if !leaving {
		delete(r.accepted, c)
	}
	r.waitedLocked(c)
	r.mu.Unlock()
	if !leaving {
		writeStatus(c, code, reason)
	}
}

// take gives client a place for c, which then waits no more, or says why there
// is none for it. It looks and takes under one lock, so requests that arrive
// together cannot pass the limit between them, and c is counted as one or the
// other throughout. waits is false for a connection that has given way to
// another: it is to be reset, and is to have nothing.
func (r *Relay) take(c net.Conn, client netip.Addr) (full string, waits bool) {
	most, each := r.max, r.each
	if most == 0 {
		most = MaxTunnels
	}
	if each == 0 {
		each = MaxClientTunnels
	}

	r.mu.Lock()
	defer r.mu.Unlock()
	if _, waits := r.waiting[c]; !waits {
		return "", false
	}
	if r.from[client] >= each {
		return fmt.Sprintf("this address has %d tunnels already, which is the most one has at once", each), true
	}
	if r.places >= most {
		return fmt.Sprintf("this exit has %d tunnels already, which is the most at once", most), true
	}
	if r.from == nil {
		r.from = make(map[netip.Addr]int)
	}
	r.from[client]++
	r.places++
	r.waitedLocked(c)
	return "", true
}

func (r *Relay) give(client netip.Addr) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.places--
	if r.from[client]--; r.from[client] == 0 {
		delete(r.from, client)
	}
}

// logf says something about one request, within the limit.
func (r *Relay) logf(format string, args ...any) {
	if r.Log == nil {
		return
	}
	r.limit.Do(func() { r.limited = tsnode.RateLimit(r.Log, 10*time.Second, 5, 4) })
	r.limited(format, args...)
}

func (r *Relay) unaccept(c net.Conn) {
	r.mu.Lock()
	delete(r.accepted, c)
	r.waitedLocked(c)
	r.active--
	if r.active == 0 && r.cond != nil {
		r.cond.Broadcast()
	}
	r.mu.Unlock()
}

func (r *Relay) Serve(ln net.Listener) error {
	arrivals := listening.Loop{Listener: ln, Done: r.life().Done(), Log: r.logf}
	for {
		conn, err := arrivals.Accept()
		if err != nil {
			return err
		}
		if !r.accept(conn) {
			continue
		}
		go func() {
			defer r.unaccept(conn)
			r.alive.Ask(conn)
			r.handle(conn)
		}()
	}
}

func (r *Relay) handle(client net.Conn) {
	r.mu.Lock()
	l, ctx := r.lives[client], r.asking
	r.mu.Unlock()
	defer r.ends(l)

	// Everything asked or dialled for this request ends when the relay takes
	// nothing new. What is reported once the request is over is not (report).

	// The request must arrive within the header deadline; a peer that connects
	// and says nothing is dropped instead of held. The deadline is lifted the
	// moment the request is in hand — a tunnel's own reads are unbounded by
	// design, and everything past this point is on the relay's clock, not the
	// peer's.
	deadline := r.HeaderDeadline
	if deadline == 0 {
		deadline = defaultHeaderDeadline
	}
	_ = client.SetReadDeadline(time.Now().Add(deadline))

	// Only the request is read within the limit. A tunnel has what br holds by
	// then, and reads the client itself after it.
	br := bufio.NewReader(io.LimitReader(client, maxRequest))
	req, err := http.ReadRequest(br)
	if err != nil {
		return
	}
	_ = client.SetReadDeadline(time.Time{})
	if req.Method != http.MethodConnect {
		r.refuse(client, http.StatusMethodNotAllowed, "only CONNECT")
		return
	}

	host, portStr, err := net.SplitHostPort(req.Host)
	if err != nil {
		r.refuse(client, http.StatusBadRequest, "bad target")
		return
	}
	port, err := strconv.Atoi(portStr)
	if err != nil {
		r.refuse(client, http.StatusBadRequest, "bad port")
		return
	}

	// An IP literal is refused before anything else is asked, unless the org
	// allowlisted that exact literal, so a bare literal never even reaches the
	// mothership as a question.
	if err := CheckTarget(host, r.literalAllow()); err != nil {
		r.refuse(client, http.StatusForbidden, err.Error())
		return
	}

	src, err := r.Peers.WhoIs(ctx, client.RemoteAddr())
	// Defence in depth: even a buggy WhoIs that answers no error must not feed a
	// zero/invalid address to Admit, where it would be judged against — and
	// misattributed to — an organization's egress policy. An invalid src is an
	// unattributable peer, refused before any question is asked.
	if err != nil || !src.IsValid() {
		r.refuse(client, http.StatusForbidden, "unattributable peer")
		return
	}

	// The place is taken before 6net is asked, so a request there is no room
	// for costs no question and leaves no record of an admission that carried
	// nothing. It is given back before a refusal is written: a client that has
	// read its refusal can ask again at once.
	full, waits := r.take(client, src)
	if !waits {
		// Whoever had it give way resets it too, and may not have come to that.
		carry.Reset(client)
		return
	}
	if full != "" {
		r.logf("refused %s: %s", src, full)
		r.refuse(client, http.StatusTooManyRequests, full)
		return
	}
	give := sync.OnceFunc(func() { r.give(src) })
	defer give()
	refuse := func(code int, reason string) {
		give()
		r.refuse(client, code, reason)
	}

	// Authoritative, every time, with no cached answer to fall back on.
	decision, err := r.Admit.Admit(ctx, src, host, port)
	if err != nil {
		refuse(http.StatusBadGateway, "admit unavailable")
		return
	}
	if !decision.Admitted {
		refuse(http.StatusForbidden, "refused: "+decision.Reason)
		return
	}

	// Resolved ONCE, and the addresses we checked are the addresses we dial —
	// there is no second lookup for the transport to disagree with.
	addrs, err := r.Lookup(ctx, host)
	if err != nil {
		refuse(http.StatusBadGateway, "resolution failed")
		return
	}
	hygiene := r.Hygiene
	if hygiene == nil {
		hygiene = CheckResolved
	}
	if err := hygiene(addrs); err != nil {
		refuse(http.StatusForbidden, err.Error())
		r.report(decision.FactID, 0, 0, "hygiene_refused")
		return
	}

	upstream, err := r.dialPinned(ctx, addrs, port)
	if err != nil {
		refuse(http.StatusBadGateway, "upstream unreachable")
		r.report(decision.FactID, 0, 0, "upstream_unreachable")
		return
	}
	defer upstream.Close()

	if ctx.Err() != nil {
		// The relay is leaving, and opens no more.
		r.report(decision.FactID, 0, 0, "eof")
		return
	}
	writeStatus(client, http.StatusOK, "")

	// From here it is a tunnel, and is ended through its ctx: an end whose
	// stream had not ended is reset, where closing it would say that it had.
	r.mu.Lock()
	delete(r.accepted, client)
	l.tunnel = true
	r.mu.Unlock()

	// What the client said before it was answered is read already.
	early, _ := br.Peek(br.Buffered())
	linger := r.Linger
	if linger == 0 {
		linger = carry.Linger
	}
	// A client that has finished sending is read no more, so that it has gone
	// has to be looked for: its proxy resets the connection once its program is
	// gone, and its system, asked (alive), once nobody there knows of it. Nobody
	// waits for the answer then, and the tunnel is over once the host's system
	// has what the client said. Until then the client keeps its place: the
	// connection to the host is open for it.
	carrying, over := context.WithCancel(l.ctx)
	defer over()
	toHost, fromHost := carry.Noting(carrying, upstream, client, early, linger, func() {
		go func() {
			if undelivered.UntilGone(client, carrying.Done()) {
				hasAll(upstream, r.silence, carrying.Done())
				over()
			}
		}()
	})

	// The tunnel is over. Its report has its own time limit, and holds nobody
	// else's place, nor the turn of the connections that end after it.
	l.done()
	give()

	r.report(decision.FactID, toHost, fromHost, "eof")
}

// dialPinned dials exactly the addresses CheckResolved just cleared, in order,
// and never re-resolves the hostname. That is the security invariant: a second
// lookup for the transport is a DNS-rebinding window in which the name that
// passed hygiene resolves to 127.0.0.1 for the dial.
//
// Each address is given DialTimeout and no more, and none is tried once ctx
// has ended.
func (r *Relay) dialPinned(ctx context.Context, addrs []netip.Addr, port int) (net.Conn, error) {
	timeout := r.DialTimeout
	if timeout == 0 {
		timeout = defaultDialTimeout
	}

	var lastErr error
	for _, addr := range addrs {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		dialCtx, cancel := context.WithTimeout(ctx, timeout)
		conn, err := r.Dial(dialCtx, "tcp", net.JoinHostPort(addr.String(), strconv.Itoa(port)))
		cancel()
		if err == nil {
			return conn, nil
		}
		lastErr = err
	}
	if lastErr == nil {
		lastErr = fmt.Errorf("egress: no addresses to dial")
	}
	return nil, lastErr
}

func writeStatus(w io.Writer, code int, reason string) {
	body := ""
	if reason != "" {
		body = "X-Egress-Reason: " + reason + "\r\n"
	}
	fmt.Fprintf(w, "HTTP/1.1 %d %s\r\n%s\r\n", code, http.StatusText(code), body)
}
