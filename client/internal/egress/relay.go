package egress

import (
	"bufio"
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

	// mu guards the two connection sets, the in-flight counter, the shutdown
	// flag, the relay's context, and LiteralAllow once the relay serves.
	//
	// accepted holds every connection the accept loop has handed to handle,
	// from the moment it is accepted until handle returns. A connection blocked
	// in http.ReadRequest is already counted in active but is not yet a tunnel, so
	// without this set Shutdown would not close it and WaitIdle would never
	// return: a peer that connects and sends nothing would stall the drain, and
	// with it serve's whole reconcile.
	//
	// conns holds the client and upstream conns of every established tunnel so
	// Shutdown can force-close them: an idle-but-open tunnel has no other
	// interruption point, its copy loops block until one of these is closed.
	mu       sync.Mutex
	cond     *sync.Cond
	active   int
	accepted map[net.Conn]struct{}
	conns    map[net.Conn]struct{}
	shutdown bool

	// ctx is what the relay's onward work for a request runs on: who the
	// peer is, the question to 6net, the lookup and the dial. Shutdown ends
	// it, so a relay that is shut has nothing still under way for anybody.
	ctx    context.Context
	cancel context.CancelFunc
}

// defaultHeaderDeadline bounds header reading. Generous — an honest client
// writes its CONNECT the moment the overlay connection is up, even over a
// relayed path — but finite, so a peer that connects and then says nothing is
// dropped rather than holding a goroutine for as long as it likes.
const defaultHeaderDeadline = 10 * time.Second

// defaultDialTimeout bounds the dial of one resolved address.
//
// A host on the internet answers a connection in well under a second or
// refuses it at once; one that says nothing is a filtered port or an address
// that routes nowhere, and waiting longer does not change the answer. Ten
// seconds is what a gateway lease gives its own onward dial. Each address a
// name resolved to has its own ten seconds, so an address that says nothing
// does not spend the time of the next.
const defaultDialTimeout = 10 * time.Second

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

// Shutdown force-closes every connection the relay has accepted — established
// tunnels and connections still reading their request headers alike — so their
// blocking reads return, any close report fires, and WaitIdle can drain.
// Without it a single open tunnel (neither direction ever reaching EOF), or a
// single peer that connects and says nothing, would block WaitIdle forever:
// those reads have no other interruption point, and the connector owns no
// handle on the individual conns, only the relay does. After Shutdown no new
// tunnel is admitted. ctx bounds the wait for the outstanding close reports.
//
// The relay's onward work ends here too: a request that is still being
// attributed, asked about, looked up or dialled is given up, and answered as
// one whose step failed. A close report is not given up: it has its own time
// limit, and it is what the wait is for.
func (r *Relay) Shutdown(ctx context.Context) error {
	r.mu.Lock()
	r.shutdown = true
	r.lifeLocked()
	r.cancel()
	for c := range r.accepted {
		_ = c.Close()
	}
	for c := range r.conns {
		_ = c.Close()
	}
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
	}
	return r.ctx
}

// accept registers a freshly accepted connection and increments the in-flight
// counter under r.mu so WaitIdle and Shutdown cannot race against Serve.
// Returns false if Shutdown has already begun, closing c immediately.
func (r *Relay) accept(c net.Conn) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.shutdown {
		_ = c.Close()
		return false
	}
	if r.accepted == nil {
		r.accepted = make(map[net.Conn]struct{})
	}
	r.accepted[c] = struct{}{}
	r.active++
	return true
}

func (r *Relay) unaccept(c net.Conn) {
	r.mu.Lock()
	delete(r.accepted, c)
	r.active--
	if r.active == 0 && r.cond != nil {
		r.cond.Broadcast()
	}
	r.mu.Unlock()
}

// track registers a tunnel's conns so Shutdown can force-close them. It returns
// false if Shutdown has already begun, in which case the caller closes the
// conns itself rather than leaving them open past a Shutdown that has already
// swept the set.
func (r *Relay) track(conns ...net.Conn) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.conns == nil {
		r.conns = make(map[net.Conn]struct{})
	}
	for _, c := range conns {
		r.conns[c] = struct{}{}
	}
	return !r.shutdown
}

func (r *Relay) untrack(conns ...net.Conn) {
	r.mu.Lock()
	defer r.mu.Unlock()
	for _, c := range conns {
		delete(r.conns, c)
	}
}

func (r *Relay) Serve(ln net.Listener) error {
	for {
		conn, err := ln.Accept()
		if err != nil {
			return err
		}
		if !r.accept(conn) {
			continue
		}
		go func() {
			defer r.unaccept(conn)
			r.handle(conn)
		}()
	}
}

func (r *Relay) handle(client net.Conn) {
	defer client.Close()

	// Everything asked or dialled for this request ends when the relay is
	// shut. What is reported once the request is over is not: reported has
	// the close reports, each inside the admit client's own time limit.
	ctx := r.life()
	reported := context.WithoutCancel(ctx)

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

	br := bufio.NewReader(client)
	req, err := http.ReadRequest(br)
	if err != nil {
		return
	}
	_ = client.SetReadDeadline(time.Time{})
	if req.Method != http.MethodConnect {
		writeStatus(client, http.StatusMethodNotAllowed, "only CONNECT")
		return
	}

	host, portStr, err := net.SplitHostPort(req.Host)
	if err != nil {
		writeStatus(client, http.StatusBadRequest, "bad target")
		return
	}
	port, err := strconv.Atoi(portStr)
	if err != nil {
		writeStatus(client, http.StatusBadRequest, "bad port")
		return
	}

	// An IP literal is refused before anything else is asked, unless the org
	// allowlisted that exact literal, so a bare literal never even reaches the
	// mothership as a question.
	if err := CheckTarget(host, r.literalAllow()); err != nil {
		writeStatus(client, http.StatusForbidden, err.Error())
		return
	}

	src, err := r.Peers.WhoIs(ctx, client.RemoteAddr())
	// Defence in depth: even a buggy WhoIs that answers no error must not feed a
	// zero/invalid address to Admit, where it would be judged against — and
	// misattributed to — an organization's egress policy. An invalid src is an
	// unattributable peer, refused before any question is asked.
	if err != nil || !src.IsValid() {
		writeStatus(client, http.StatusForbidden, "unattributable peer")
		return
	}

	// Authoritative, every time, with no cached answer to fall back on.
	decision, err := r.Admit.Admit(ctx, src, host, port)
	if err != nil {
		writeStatus(client, http.StatusBadGateway, "admit unavailable")
		return
	}
	if !decision.Admitted {
		writeStatus(client, http.StatusForbidden, "refused: "+decision.Reason)
		return
	}

	// Resolved ONCE, and the addresses we checked are the addresses we dial —
	// there is no second lookup for the transport to disagree with.
	addrs, err := r.Lookup(ctx, host)
	if err != nil {
		writeStatus(client, http.StatusBadGateway, "resolution failed")
		return
	}
	hygiene := r.Hygiene
	if hygiene == nil {
		hygiene = CheckResolved
	}
	if err := hygiene(addrs); err != nil {
		writeStatus(client, http.StatusForbidden, err.Error())
		_ = r.Admit.Close(reported, decision.FactID, 0, 0, "hygiene_refused")
		return
	}

	upstream, err := r.dialPinned(ctx, addrs, port)
	if err != nil {
		writeStatus(client, http.StatusBadGateway, "upstream unreachable")
		_ = r.Admit.Close(reported, decision.FactID, 0, 0, "upstream_unreachable")
		return
	}
	defer upstream.Close()

	writeStatus(client, http.StatusOK, "")

	// From here the tunnel is established and its copy loops block until a conn
	// closes. Register both conns so Shutdown can force-close them; if Shutdown
	// already began, close them now so the loops return at once.
	if !r.track(client, upstream) {
		_ = client.Close()
		_ = upstream.Close()
	}
	defer r.untrack(client, upstream)

	// What the client said before it was answered is read already.
	early, _ := br.Peek(br.Buffered())
	linger := r.Linger
	if linger == 0 {
		linger = carry.Linger
	}
	toHost, fromHost := carry.Both(upstream, client, early, linger)

	_ = r.Admit.Close(reported, decision.FactID, toHost, fromHost, "eof")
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
