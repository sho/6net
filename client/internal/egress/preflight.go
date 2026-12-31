package egress

import (
	"bufio"
	"context"
	"io"
	"math"
	"net"
	"net/http"
	"net/netip"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/sho/6net/client/internal/carry"
	"github.com/sho/6net/client/internal/listening"
	"github.com/sho/6net/client/internal/undelivered"
)

// Preflight is the loopback CONNECT proxy a case node points HTTPS_PROXY at.
//
// It is UX and NOTHING ELSE: the node runs inside the sandbox the
// agent controls, so nothing it decides is a boundary — the value of this list
// is that a coding agent asking for a host its org never allowed gets a clear
// 403 in a second instead of a confusing failure a minute later. The relay
// makes the real decision, and a process inside the sandbox that skips this
// proxy and speaks CONNECT to the relay directly gets exactly the same answer
// and the same recorded fact.
//
// An empty Allow forwards everything: "we were told no hint" is not "deny".
//
// The relay is dialled once a program's request is whole, and the program has
// the time for it that the relay would give it. How many programs are still
// sending theirs has no limit of its own: each holds one connection of this
// process for that time at the most, and only this machine can reach the proxy.
//
// Closing its listener ends none of the connections it carries. Drain does.
type Preflight struct {
	Allow     []string
	DialRelay func(ctx context.Context) (net.Conn, error)
	// DialTimeout bounds reaching the relay. Kept as a field so the tests can
	// shorten it; production leaves it at the 2s below. A tsnet dial to a peer
	// that has left the overlay stalls rather than refusing, and an unbounded
	// dial makes the client wait out its own ceiling for a refusal that was
	// already certain.
	DialTimeout time.Duration

	// Log is told why no program can be accepted, while none can. Nil is silence.
	Log func(format string, args ...any)

	// Done, where it is set, has Serve end without finishing a pause between two
	// accepts that failed, once the listener is closed.
	Done <-chan struct{}

	// alive is how the relay is asked whether it is there; zero means
	// carry.Alive. A test's knob, as DialTimeout is.
	alive carry.Asking
	// silence is how long the relay has to take what a program said before it
	// went; zero means carry.Silence. A test's knob too.
	silence time.Duration

	// mu guards the connections there are to the relay. open has each that is
	// being dialled or carried, the oldest first. carried says there has been
	// one, and draining that there is to be no other.
	mu       sync.Mutex
	open     []*carriage
	carried  bool
	draining bool
}

// carriage is a connection to the relay, from before it is dialled until it is
// over. The proxy has the context each lives by, so that it can end a few at a
// time.
type carriage struct {
	life context.Context
	// cut ends its dial, and resets both ends of what it carries.
	cut context.CancelFunc
	// over is closed once whatever was still to be said to the relay of it is
	// queued on the node.
	over chan struct{}
}

// begin has a connection to the relay counted, before it is dialled. There is
// none to be had once draining has begun, and then it answers nil.
func (p *Preflight) begin() *carriage {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.draining {
		return nil
	}
	c := &carriage{over: make(chan struct{})}
	c.life, c.cut = context.WithCancel(context.Background())
	p.open = append(p.open, c)
	p.carried = true
	return c
}

// end says that a connection is over.
func (p *Preflight) end(c *carriage) {
	c.cut()
	p.mu.Lock()
	defer p.mu.Unlock()
	if at := slices.Index(p.open, c); at >= 0 {
		p.open = slices.Delete(p.open, at, at+1)
	}
	close(c.over)
}

// left is the oldest of the connections that are not over, most of them at the
// most.
func (p *Preflight) left(most int) []*carriage {
	p.mu.Lock()
	defer p.mu.Unlock()
	return slices.Clone(p.open[:min(most, len(p.open))])
}

// cut resets each of some, and says whether all of them were over before ctx
// ended.
func cut(ctx context.Context, some []*carriage) bool {
	for _, c := range some {
		c.cut()
	}
	for _, c := range some {
		select {
		case <-c.over:
		case <-ctx.Done():
			return false
		}
	}
	return true
}

// asked says whether the relay's node answered a dial before ctx ended. What
// was queued for that node before the dial has gone out ahead of it.
//
// The connection is closed with nothing asked on it. Should the relay not hear
// that either, it gives up waiting for the request at its own limit, and such a
// connection has no place there.
func (p *Preflight) asked(ctx context.Context) bool {
	conn, err := p.DialRelay(ctx)
	if err != nil {
		return false
	}
	_ = conn.Close()
	return true
}

// batch is how many connections Drain resets before it asks the relay's node
// for an answer. A DERP server holds 32 packets for one client and drops the
// oldest to take another, and a node that has no session with a peer yet does
// the same with the 128 it holds for it. A reset is one packet, so this is half
// of the smaller, and leaves the rest of it to the packets of the dial.
const batch = 16

// Drain ends every connection the proxy is carrying, and every dial to the
// relay that is under way: both ends of each are reset, except one that has
// been told already that its stream has ended, which is closed the ordinary
// way. What the node still holds for the relay on such a one is lost when it is
// closed. It returns once the relay's node has heard of the resets, so that the
// node here can be closed, or when it has had all of within. From when it
// begins no program gets a tunnel. A proxy that never went to the relay has
// said nothing, and is not waited for. Neither is a program whose request is
// not whole: it is refused if it finishes it, and closed when its time is up.
//
// A reset is sent once, and is only queued on the node when a connection is
// over. The relay keeps the tunnel, and its place, where it is lost: a node
// that is closed drops what it has queued, and a queue on the way that is full
// drops what is oldest in it. So the resets go a batch at a time, which fills
// none, and the relay's node is asked between them. Packets to one peer leave
// in the order they were queued, so the answer to a dial says that the resets
// before it have arrived. The first dial is made before any reset: it makes the
// session, where the node has none with the relay's. The last begins when
// nothing is open any more.
//
// The connections still open go on carrying meanwhile, by the same queues.
// Where what they send fills one, a reset may be lost and the dial answered
// all the same.
//
// What is still open when a fifth of within is left, or when a dial has no
// answer, is reset at once, and has what remains to leave in. Those resets may
// not arrive, and for the relay it is then as if this machine had vanished.
//
// Where the relay's node no longer has this one as a peer, nothing sent from
// here arrives. The relay ends those tunnels once its rules no longer admit
// them.
func (p *Preflight) Drain(within time.Duration) {
	p.mu.Lock()
	p.draining = true
	carried := p.carried
	p.mu.Unlock()
	if !carried {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), within)
	defer cancel()
	batches, done := context.WithTimeout(ctx, within-within/5)
	defer done()

	for {
		// Looked for before the dial, whose answer says nothing of a connection
		// that ends while it is made.
		some := p.left(batch)
		if !p.asked(batches) {
			break
		}
		if len(some) == 0 {
			return
		}
		if !cut(batches, some) {
			break
		}
	}

	if !cut(ctx, p.left(math.MaxInt)) || !p.asked(ctx) {
		// Until then the node may still be sending.
		<-ctx.Done()
	}
}

func (p *Preflight) Serve(ln net.Listener) error {
	arrivals := listening.Loop{Listener: ln, Done: p.Done, Log: p.Log, Name: "proxy: "}
	for {
		conn, err := arrivals.Accept()
		if err != nil {
			return err
		}
		go p.handle(conn)
	}
}

func (p *Preflight) handle(client net.Conn) {
	defer client.Close()

	// Only the request is read within the limits, as at the relay. A program
	// that has not finished it in time is closed, and answered nothing.
	_ = client.SetReadDeadline(time.Now().Add(defaultHeaderDeadline))
	br := bufio.NewReader(io.LimitReader(client, maxRequest))
	req, err := http.ReadRequest(br)
	if err != nil {
		return
	}
	_ = client.SetReadDeadline(time.Time{})
	// A CONNECT is whole at the end of its header, whatever that says of a
	// body: what follows is the tunnel's. To send a body on would be to wait for
	// the program with a connection to the relay open.
	req.Body, req.ContentLength, req.TransferEncoding, req.Trailer = http.NoBody, 0, nil, nil
	if req.Method != http.MethodConnect {
		writeStatus(client, http.StatusMethodNotAllowed, "only CONNECT")
		return
	}

	host, _, err := net.SplitHostPort(req.Host)
	if err != nil {
		writeStatus(client, http.StatusBadRequest, "bad target")
		return
	}

	// An IP-literal target carries no hostname to match against the hint list,
	// and the preflight holds no literal allowlist — literals live in the relay's
	// LiteralAllow, which is the only place with the basis to admit or refuse
	// one. So a literal is forwarded UNCONDITIONALLY: turning an org-allowlisted
	// literal into a confusing fast 403 here, while the relay would have allowed
	// it, is exactly the sandbox-refuses-what-the-relay-allows drift this proxy
	// must never introduce. permits gates hostnames only.
	_, literalErr := netip.ParseAddr(host)
	isLiteral := literalErr == nil
	if !isLiteral && len(p.Allow) > 0 && !permits(p.Allow, host) {
		writeStatus(client, http.StatusForbidden,
			"host is not in this organization's egress allowlist (preflight)")
		return
	}

	// The budget is the relay's own admit budget (admit.go), deliberately the
	// same number: a relay that cannot be reached within the time it would
	// itself have given the mothership is a relay that is down, and saying so
	// now is better than the client waiting out its own ceiling for it. Cancel
	// as soon as the dial answers — the budget covers reaching the relay, not
	// the connection it hands back.
	timeout := p.DialTimeout
	if timeout == 0 {
		timeout = 2 * time.Second
	}
	carried := p.begin()
	if carried == nil {
		writeStatus(client, http.StatusBadGateway, "this node is stopping")
		return
	}
	defer p.end(carried)
	ctx, cancel := context.WithTimeout(carried.life, timeout)
	upstream, err := p.DialRelay(ctx)
	cancel()
	if err != nil {
		writeStatus(client, http.StatusBadGateway, "relay unreachable")
		return
	}
	defer upstream.Close()
	p.alive.Ask(upstream)

	// The request line is forwarded as it came: the relay parses it itself, and
	// rewriting it here would put a second opinion in the path.
	if err := req.Write(upstream); err != nil {
		// The relay is gone, and nobody has answered: the program reads that,
		// as it does where the relay goes a moment later.
		carry.Reset(client)
		return
	}

	// The program is the relay's client through this proxy, and each is told
	// how the other ended: a relay that was not told that its client has gone
	// would keep the tunnel, and its place. The relay is the side that is
	// given Silence, and the program the one that is given Linger, as the
	// relay itself gives them to the host and to its client.
	//
	// What the program said before the relay was reached is read already.
	early, _ := br.Peek(br.Buffered())
	carry.Noting(carried.life, upstream, client, early, carry.Linger, func() { go carried.watch(client, upstream, p.silence) })
}

// watch asks after a program that has finished sending, and once it is found to
// be gone, and the relay's node has what it said, resets the relay's side:
// nobody waits for the answer, and the relay can give the tunnel's place back. A
// program that is there keeps its tunnel.
//
// The relay has been told that the stream ended, so to stop the carrying would
// close its side the ordinary way, and tell it nothing. A tunnel that ends by
// itself meanwhile, or is stopped, has been closed so, and is left at that: a
// reset would drop what the node is still delivering.
func (c *carriage) watch(program, relay net.Conn, silence time.Duration) {
	undelivered.Ask(program)
	if !undelivered.UntilGone(program, c.life.Done()) {
		return
	}
	hasAll(relay, silence, c.life.Done())
	if c.life.Err() != nil {
		return
	}
	carry.Reset(relay)
	c.cut()
}

// hasAll waits until far's system has everything that was written to it, and the
// end of the stream where the connection can tell (undelivered.WaitEnd), for a
// tunnel whose client has finished sending and is gone. Until then the tunnel is
// not over: far may be slow, or the way to it out.
//
// far has silence for it, and zero is carry.Silence. The carrying counts the
// same limit from when the client finished, which is earlier, so a tunnel whose
// far side has not got it all is ended there first: far is closed the ordinary
// way, and what this end's system still holds goes on being delivered. The limit
// here is the last there is. One whose connection is over gets no more, and is
// not waited for.
func hasAll(far net.Conn, silence time.Duration, over <-chan struct{}) {
	if silence == 0 {
		silence = carry.Silence
	}
	undelivered.WaitEnd(far, silence, time.Now().Add(silence), over)
}

// The name matched is the name dialled, so the preflight's fast refusal must be
// the SAME rule the relay's read-path allowlist applies — anything laxer here
// refuses in the sandbox what the relay would allow, or (worse) waves through a
// spelling the relay reads as a different, unallowed host.
const (
	maxName  = 253
	maxLabel = 63
)

// permits mirrors the server's allowlist matching EXACTLY: an
// exact host, or `*.` plus one extra label, but only once both the host and the
// pattern's non-wildcard portion pass a strict ASCII LDH gate, with a single
// trailing root dot stripped and ASCII-only case folding. Two implementations
// of one rule is a smell; they are pinned in step by the shared test vectors in
// contract/connector/allowlist_cases.json, which the server test
// reads too.
//
// Every liberty is the narrowest the server takes, and for the reasons it
// takes them: ASCII-only case folding because Unicode folding is not spelling
// (KELVIN SIGN U+212A folds to `k`, and strings.ToLower would admit
// "Kubernetes.io" against "kubernetes.io" while the resolver dialled the
// raw bytes), and at most one trailing dot because the second is an empty label.
func permits(patterns []string, host string) bool {
	host = normaliseHost(host)
	if !isHostname(host) {
		return false
	}
	for _, pattern := range patterns {
		if matches(normaliseHost(pattern), host) {
			return true
		}
	}
	return false
}

// matches assumes host has already passed isHostname. A wildcard admits exactly
// one extra label (Cut splits at the FIRST dot, so there is no depth to count),
// and its suffix is gated in its own right — an exact pattern can only equal a
// host that already passed the gate, but a wildcard's suffix is never compared
// against a validated whole, so `*.bad_suffix.com` must refuse itself.
func matches(pattern, host string) bool {
	if suffix, ok := strings.CutPrefix(pattern, "*."); ok {
		_, rest, found := strings.Cut(host, ".")
		return found && rest == suffix && isHostname(suffix)
	}
	return pattern == host
}

// normaliseHost strips at most ONE trailing dot (the root dot a resolver-shaped
// name legitimately carries) and case-folds ASCII byte-wise. Byte-wise, not
// rune-wise, so invalid UTF-8 and every non-ASCII byte is left untouched to be
// refused by the LDH gate rather than folded into something that matches.
func normaliseHost(s string) string {
	s = strings.TrimSuffix(s, ".")
	b := []byte(s)
	for i, c := range b {
		if c >= 'A' && c <= 'Z' {
			b[i] = c + 32
		}
	}
	return string(b)
}

// isHostname is the strict ASCII LDH gate: at most 253 bytes, labels of 1..63
// bytes, each label [a-z0-9-] with no leading or trailing hyphen. Byte length,
// not rune count — the resolver counts bytes.
func isHostname(name string) bool {
	if len(name) < 1 || len(name) > maxName {
		return false
	}
	for _, label := range strings.Split(name, ".") {
		if !isLabel(label) {
			return false
		}
	}
	return true
}

func isLabel(label string) bool {
	if len(label) < 1 || len(label) > maxLabel {
		return false
	}
	if label[0] == '-' || label[len(label)-1] == '-' {
		return false
	}
	for i := 0; i < len(label); i++ {
		c := label[i]
		if !((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-') {
			return false
		}
	}
	return true
}
