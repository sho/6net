package tsnode

import (
	"context"
	"crypto/sha256"
	"encoding/binary"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"sync"
	"sync/atomic"
	"time"

	"go4.org/netipx"
	"tailscale.com/types/logger"
	"tailscale.com/types/netmap"
	"tailscale.com/wgengine/filter"
)

// What closes a connection that is open when access to it is withdrawn.
//
// A rule that is taken away stops new connections. This is what ends one
// that is open already: the node keeps a record of the connections it holds
// itself over the overlay, those its listeners accepted and those it dialled,
// and asks of each, when it is opened and whenever the node's rules change,
// the one question the engine asks of a new connection from the same source
// address to the same destination address and port. A connection that no
// rule admits, for Grace running, is closed.
//
// With one difference between the two ends. A connection the node accepted is
// held to that from the moment it is held: the engine let its first packet in
// by these same rules. A connection the node dialled is held to it from the
// first time the node's rules admit it. Its first packet was let in by the far
// end's rules, and the far end can have a new rule before this node has: a
// gateway is asked for a lease to a service the moment the service is
// approved, and its own map with the rule comes after. Until this node's
// rules have once admitted a connection it dialled, their not admitting it
// says that a map has not come yet, not that anything was withdrawn, and it
// is not closed for that however long it lasts. What is given up is the
// connection dialled after this node learned of a withdrawal and accepted by
// a far end that had not yet learned: the far end closes that one when it
// learns, by its own rules, and that is where access is enforced.
//
// The rules are the node's own: the packet filter of the map the head last
// gave it, which names every rule the node is either end of. They are asked
// with the engine's own matching (wgengine/filter), so a range, a prefix or
// an asterisk admits here exactly what it admits there.
//
// Nothing else is asked, and three things follow from that.
//
// The list of peers is not asked. A head that has lost what it knew of a peer
// gives a map without that peer and with the rules that name it: the
// connection goes quiet for as long as that lasts and is not closed, because
// a head that does not know has withdrawn nothing.
//
// No clock is asked. A connection is never closed because a time has passed
// with nothing heard: while the head or the control plane cannot be reached,
// the rules are the last ones given, and every connection they admit stays.
//
// And it reaches only connections this process holds. In interface mode the
// overlay is a kernel interface, and another program's socket on it is that
// program's: nothing here can close it.
//
// One kind of connection is not in the record at either end: a node's own
// channel to its gateway (DialGateway), and at the gateway the listener that
// is its far end (ListenAll). It is how a node learns that access was
// withdrawn and that it came back.

// ErrWithdrawn is what reading from or writing to a connection gives once it
// has been closed because nothing admits it any more.
var ErrWithdrawn = errors.New("tsnode: the connection was closed: access to it was withdrawn")

// Grace is how long no rule has to have admitted an open connection before it
// is closed. A map is replaced whole, so a rule that is rewritten is never
// absent between two maps; the grace is for the control plane taking a rule
// away and putting it back.
const Grace = 3 * time.Second

// flow is a connection as the rules see a new one: where it comes from, and
// the address and port it goes to. For an accepted connection the destination
// is this node's; for a dialled one the source is.
type flow struct {
	src, dst netip.Addr
	port     uint16
}

func (f flow) String() string {
	return fmt.Sprintf("from %s to %s port %d", f.src, f.dst, f.port)
}

// standing is the record of the connections a node holds, and the rules they
// are held to.
type standing struct {
	now func() time.Time

	mu   sync.Mutex
	open map[*held]struct{}
	// waiting is those of open that no rule admits: what a second's tick has
	// to look at, which on a node whose rules are not changing is nothing.
	waiting map[*held]struct{}
	// admits is the question, asked of the rules last given. It is nil until
	// the head has given a map, and nothing is closed until then.
	admits func(flow) bool
	// rules is what tells one set of rules from another, so that a map that
	// changes nothing the question depends on costs no question.
	rules [sha256.Size]byte
	say   func(format string, args ...any)
}

func newStanding() *standing {
	return &standing{now: time.Now, open: map[*held]struct{}{}, waiting: map[*held]struct{}{}}
}

// held is one connection in the record.
type held struct {
	net.Conn
	set  *standing
	flow flow

	// dialled says the node dialled it; it accepted the others.
	dialled bool
	// admitted says the node's rules have admitted it at least once since it
	// was held. It is the record's, under its lock.
	admitted bool
	// since is when no rule first admitted it, and zero while one does, and
	// zero for a dialled connection that none has admitted yet. It is the
	// record's, under its lock.
	since time.Time
	// withdrawn is set before the connection is closed for that reason, so
	// that what its holder is then told says why.
	withdrawn atomic.Bool
}

// halfHeld is held over a connection that can end one direction and keep the
// other. The two are separate types so that a holder who asks whether it can,
// as a copy in each direction does, is told the truth.
type halfHeld struct {
	*held
	half interface {
		CloseWrite() error
		CloseRead() error
	}
}

func (c halfHeld) CloseWrite() error { return c.half.CloseWrite() }
func (c halfHeld) CloseRead() error  { return c.half.CloseRead() }

func (c *held) Read(p []byte) (int, error) {
	n, err := c.Conn.Read(p)
	return n, c.why(err)
}

func (c *held) Write(p []byte) (int, error) {
	n, err := c.Conn.Write(p)
	return n, c.why(err)
}

// why turns the error of a connection that was closed here into the reason.
func (c *held) why(err error) error {
	if err != nil && c.withdrawn.Load() {
		return fmt.Errorf("%w (%s)", ErrWithdrawn, c.flow)
	}
	return err
}

func (c *held) Close() error {
	c.set.forget(c)
	return c.Conn.Close()
}

// hold puts a connection in the record and answers what its holder is to use
// in its place. A connection whose flow cannot be told is not held: nothing
// could be asked about it.
//
// The question is asked here too. A connection can be let in by a rule and
// reach its holder after the map that took the rule away, and that map's
// asking would have missed it.
//
// hold is for a connection a listener accepted, and holdDialled for one the
// node dialled.
func (s *standing) hold(conn net.Conn, f flow) net.Conn {
	return s.put(conn, f, false)
}

func (s *standing) holdDialled(conn net.Conn, f flow) net.Conn {
	return s.put(conn, f, true)
}

func (s *standing) put(conn net.Conn, f flow, dialled bool) net.Conn {
	if !f.src.IsValid() || !f.dst.IsValid() {
		return conn
	}
	c := &held{Conn: conn, set: s, flow: f, dialled: dialled}
	s.mu.Lock()
	s.open[c] = struct{}{}
	if s.admits != nil {
		s.answered(c, s.admits(f), s.now())
	}
	s.mu.Unlock()
	if half, ok := conn.(interface {
		CloseWrite() error
		CloseRead() error
	}); ok {
		return halfHeld{held: c, half: half}
	}
	return c
}

// holdToRules starts holding the node's open connections to its rules, until
// the node is closed. It is called before anybody has the node, so before
// anything listens or dials.
func (n *Node) holdToRules(opts Options) {
	if opts.LeaveWithdrawnOpen {
		return
	}
	n.standing = newStanding()
	n.standing.say = opts.Logf

	current := n.peerMap
	if current == nil {
		current = func(context.Context) (*netmap.NetworkMap, error) { return nil, nil }
	}
	ctx, stop := context.WithCancel(context.Background())
	go n.standing.follow(ctx, polled(time.Second, current, n.stamp))

	closeEngine := n.close
	n.close = func() {
		stop()
		if closeEngine != nil {
			closeEngine()
		}
	}
}

// SayClosed gives the node somewhere to say that it closed a connection
// because access to it was withdrawn: one line for each, naming the flow.
// Until it is called that goes where the engine's own chatter goes
// (Options.Logf), which most callers do not show.
func (n *Node) SayClosed(say func(format string, args ...any)) {
	if n == nil || n.standing == nil {
		return
	}
	n.standing.mu.Lock()
	n.standing.say = say
	n.standing.mu.Unlock()
}

func (s *standing) forget(c *held) {
	s.mu.Lock()
	delete(s.open, c)
	delete(s.waiting, c)
	s.mu.Unlock()
}

// count is how many connections are held.
func (s *standing) count() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return len(s.open)
}

// accepted is a listener whose connections are held: each is a flow from
// whoever connected to the address and port it reached.
type accepted struct {
	net.Listener
	set *standing
}

func (l accepted) Accept() (net.Conn, error) {
	conn, err := l.Listener.Accept()
	if err != nil {
		return nil, err
	}
	from, to := addrPort(conn.RemoteAddr()), addrPort(conn.LocalAddr())
	return l.set.hold(conn, flow{src: from.Addr(), dst: to.Addr(), port: to.Port()}), nil
}

// addrPort is a connection's address as an address and port, or the zero
// value for one that is neither.
func addrPort(addr net.Addr) netip.AddrPort {
	if addr == nil {
		return netip.AddrPort{}
	}
	if tcp, ok := addr.(*net.TCPAddr); ok {
		ap := tcp.AddrPort()
		return netip.AddrPortFrom(ap.Addr().Unmap().WithZone(""), ap.Port())
	}
	ap, err := netip.ParseAddrPort(addr.String())
	if err != nil {
		return netip.AddrPort{}
	}
	return netip.AddrPortFrom(ap.Addr().Unmap().WithZone(""), ap.Port())
}

// everywhere is every address there is. The engine's filter asks first
// whether a packet's destination is one of the node's own, which a dialled
// connection's is not; the question here is about the rules and nothing else,
// so the filter the rules are put in takes every destination for its own.
var everywhere = func() *netipx.IPSet {
	var b netipx.IPSetBuilder
	b.AddPrefix(netip.MustParsePrefix("0.0.0.0/0"))
	b.AddPrefix(netip.MustParsePrefix("::/0"))
	set, err := b.IPSet()
	if err != nil {
		panic(err)
	}
	return set
}()

// admitter is the question for one set of rules: would the engine let in the
// first packet of a TCP connection of this flow? The rules are the ones the
// engine parsed for its own filter, and the matching is the engine's.
func admitter(rules []filter.Match) func(flow) bool {
	f := filter.New(rules, nil, everywhere, &netipx.IPSet{}, nil, logger.Discard)
	return func(c flow) bool {
		return f.CheckTCP(c.src, c.dst, c.port) == filter.Accept
	}
}

// told is what tells one set of rules from another: everything in them the
// question depends on, in the order they came. Two sets that are told apart
// and mean the same cost one asking more, and nothing else.
func told(rules []filter.Match) [sha256.Size]byte {
	h := sha256.New()
	var n [8]byte
	number := func(v int) {
		binary.LittleEndian.PutUint64(n[:], uint64(v))
		h.Write(n[:])
	}
	prefix := func(p netip.Prefix) {
		b, _ := p.MarshalBinary()
		number(len(b))
		h.Write(b)
	}
	number(len(rules))
	for _, m := range rules {
		number(m.IPProto.Len())
		for _, proto := range m.IPProto.All() {
			number(int(proto))
		}
		number(len(m.Srcs))
		for _, src := range m.Srcs {
			prefix(src)
		}
		number(len(m.SrcCaps))
		for _, c := range m.SrcCaps {
			number(len(c))
			h.Write([]byte(c))
		}
		number(len(m.Dsts))
		for _, dst := range m.Dsts {
			prefix(dst.Net)
			number(int(dst.Ports.First))
			number(int(dst.Ports.Last))
		}
	}
	var sum [sha256.Size]byte
	h.Sum(sum[:0])
	return sum
}

// learn takes the rules of a map the head gave, and holds every connection
// to them from here on. It is for one caller at a time (follow).
//
// A map whose rules are the ones already had asks nothing: most maps are a
// peer coming, going or moving, and change no rule. One whose rules are
// others asks the question once for each different flow among the open
// connections, with the record free meanwhile for connections to come and go.
func (s *standing) learn(rules []filter.Match) {
	sum := told(rules)

	s.mu.Lock()
	if s.admits != nil && sum == s.rules {
		s.mu.Unlock()
		s.sweep()
		return
	}
	admits := admitter(rules)
	s.admits, s.rules = admits, sum
	// Whatever is opened from here on is asked about as it is opened, under
	// these rules; this is the rest.
	asking := make([]*held, 0, len(s.open))
	for c := range s.open {
		asking = append(asking, c)
	}
	s.mu.Unlock()

	answers := make(map[flow]bool)
	for _, c := range asking {
		if _, asked := answers[c.flow]; !asked {
			answers[c.flow] = admits(c.flow)
		}
	}

	now := s.now()
	s.mu.Lock()
	for _, c := range asking {
		if _, still := s.open[c]; !still {
			continue
		}
		s.answered(c, answers[c.flow], now)
	}
	s.mu.Unlock()

	s.sweep()
}

// answered takes the answer the rules gave for one connection. It is called
// with the record's lock held.
func (s *standing) answered(c *held, admitted bool, now time.Time) {
	switch {
	case admitted:
		c.admitted = true
		c.since = time.Time{}
		delete(s.waiting, c)
	case c.dialled && !c.admitted:
		// Dialled, and this node's rules have not admitted it yet: the far
		// end let it in, and this node's map may not have come. Nothing is
		// counted.
	case c.since.IsZero():
		c.since = now
		s.waiting[c] = struct{}{}
	}
}

// sweep closes the connections that nothing has admitted for Grace. It is
// run on every map and every second: the map is what notices, and the second
// is what counts the grace out. It asks no question: the answers are the ones
// the last change of rules gave, and stand until the next.
func (s *standing) sweep() {
	now := s.now()
	var closing []*held

	s.mu.Lock()
	for c := range s.waiting {
		if now.Sub(c.since) >= Grace {
			closing = append(closing, c)
			delete(s.waiting, c)
			delete(s.open, c)
		}
	}
	say := s.say
	s.mu.Unlock()

	for _, c := range closing {
		c.withdrawn.Store(true)
		_ = c.Conn.Close()
		if say != nil {
			say("closed the connection %s: access to it was withdrawn", c.flow)
		}
	}
}

// follow keeps the record to the node's rules until ctx ends: every map the
// head gives is learnt, and the record is swept every second.
//
// A map that cannot be had changes nothing: the rules stay the last ones
// given, and what they admit stays open.
func (s *standing) follow(ctx context.Context, maps func(context.Context, func(*netmap.NetworkMap)) error) {
	latest := make(chan []filter.Match, 1)
	go func() {
		for ctx.Err() == nil {
			_ = maps(ctx, func(nm *netmap.NetworkMap) {
				if nm == nil {
					return
				}
				// The newest map is the only one that matters.
				select {
				case <-latest:
				default:
				}
				latest <- nm.PacketFilter
			})
			select {
			case <-ctx.Done():
			case <-time.After(time.Second):
			}
		}
	}()

	tick := time.NewTicker(time.Second)
	defer tick.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case rules := <-latest:
			s.learn(rules)
		case <-tick.C:
			s.sweep()
		}
	}
}

// polled is the maps of an engine that can only be asked for the one it has
// now. It looks once every so often (a second, outside tests), and passes a
// map on when its rules are not the slice it passed on last.
//
// Where reading the map is dear, stamp says when to: a value that is another
// one whenever the rules may have changed. The map is then read when the
// stamp is not the one the last map was read under, and a read that fails is
// tried again the next time, under whatever the stamp is by then. The
// engine puts a map in place before it changes what stamp answers, so the map
// read under a stamp is that one or a later one. Where stamp is nil the map
// is read every time.
func polled(every time.Duration, current func(context.Context) (*netmap.NetworkMap, error), stamp func() any) func(context.Context, func(*netmap.NetworkMap)) error {
	return func(ctx context.Context, each func(*netmap.NetworkMap)) error {
		var (
			last  []filter.Match
			under any
			first = true
		)
		tick := time.NewTicker(every)
		defer tick.Stop()
		for {
			var now any
			if stamp != nil {
				now = stamp()
			}
			if first || now == nil || now != under {
				if nm, err := current(ctx); err == nil && nm != nil {
					under = now
					if first || !sameRules(last, nm.PacketFilter) {
						first, last = false, nm.PacketFilter
						each(nm)
					}
				}
			}
			select {
			case <-ctx.Done():
				return ctx.Err()
			case <-tick.C:
			}
		}
	}
}

// sameRules reports that two sets of rules are one slice.
func sameRules(a, b []filter.Match) bool {
	if len(a) != len(b) {
		return false
	}
	return len(a) == 0 || &a[0] == &b[0]
}
