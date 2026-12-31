package tsnode

import (
	"context"
	"crypto/sha256"
	"encoding/binary"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"slices"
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
// first time the node's rules admit it, and they are asked as the dial begins
// and as it returns. Its first packet was let in by the far end's rules, and
// the far end can have a new rule before this node has: a gateway is asked
// for a lease to a service the moment the service is approved, and its own
// map with the rule comes after. Until this node's rules have once admitted a
// connection it dialled, their not admitting it says that a map has not come
// yet, not that anything was withdrawn, and it is not closed for that however
// long it lasts; it is said once, after Unadmitted. What is given up is the
// connection dialled after this node learned of a withdrawal and accepted by
// a far end that had not yet learned, and the one whose rule was given and
// taken away again before this node's map ever carried it: the far end
// closes those when it learns, by its own rules, and that is where access is
// enforced.
//
// A connection from one of the node's own addresses to another is admitted
// for as long as both are the node's. The engine asks its rules nothing about
// such a connection, which never leaves the node, and no rule is written for
// it.
//
// And nothing is counted or closed while the record's rules are older than
// the engine's: where the engine says which filter it has in place
// (Node.stamp) and that is not the one the record's rules were read under, a
// connection that is opened is asked about when the map has been read, and
// no connection is closed until then. A map that cannot be read changes
// nothing.
//
// **It is closed with a reset**, so that the far end does not take what it has
// for the whole of what it was to be told, unless the program that holds it
// had ended its side already: then the far end is owed the whole, and it is
// closed the ordinary way (held.Cut). A reset keeps nothing that was queued.
// It reaches the far end for as long as the two nodes are peers; after that
// each node closes its own end, by its own rules.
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
// overlay is a kernel interface: the node resets the connections it holds
// there, and a connection another program holds through the interface is not
// the node's to close.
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

// Unadmitted is how long a connection the node dialled has to have gone
// without the node's own rules admitting it before that is said, once. It is
// not closed for it.
const Unadmitted = 10 * time.Second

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
	// stamp is the node's (Node.stamp): which filter the engine has in place
	// now. Nil where the engine does not say.
	stamp func() any

	mu   sync.Mutex
	open map[*held]struct{}
	// waiting is those of open that no rule admits: what a second's tick has
	// to look at, which on a node whose rules are not changing is nothing.
	waiting map[*held]struct{}
	// unasked is those of open that were put in the record while its rules
	// were older than the engine's. They are asked about at the next reading.
	unasked map[*held]struct{}
	// unadmitted is those the node dialled that its rules have not admitted
	// yet, until that has been said of them.
	unadmitted map[*held]struct{}
	// admits is the question, asked of the rules last given. It is nil until
	// the head has given a map, and nothing is closed until then.
	admits func(flow) bool
	// rules is what tells one set of rules from another, so that a map that
	// changes nothing the question depends on costs no question.
	rules [sha256.Size]byte
	// under is what stamp answered when the rules were read.
	under any
	say   func(format string, args ...any)
}

func newStanding() *standing {
	return &standing{
		now: time.Now, open: map[*held]struct{}{}, waiting: map[*held]struct{}{},
		unasked: map[*held]struct{}{}, unadmitted: map[*held]struct{}{},
	}
}

// behind says that the engine has a filter in place that is not the one the
// record's rules were read under. It is called with the record's lock held.
func (s *standing) behind() bool {
	if s.stamp == nil {
		return false
	}
	now := s.stamp()
	return now != nil && now != s.under
}

// held is one connection in the record.
type held struct {
	net.Conn
	set  *standing
	flow flow

	// dialled says the node dialled it; it accepted the others.
	dialled bool
	// admitted says the node's rules have admitted it at least once: as its
	// dial began, or since it was held. It is the record's, under its lock.
	admitted bool
	// at is when it was put in the record.
	at time.Time
	// since is when no rule first admitted it, and zero while one does, and
	// zero for a dialled connection that none has admitted yet. It is the
	// record's, under its lock.
	since time.Time
	// withdrawn is set before the connection is closed for that reason, so
	// that what its holder is then told says why.
	withdrawn atomic.Bool

	// ending is held through whatever ends this end's side, and ended says
	// that its holder has: it closed the connection, or its sending half.
	ending sync.Mutex
	ended  bool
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

func (c halfHeld) CloseWrite() error {
	c.ending.Lock()
	defer c.ending.Unlock()
	c.ended = true
	return c.half.CloseWrite()
}

func (c halfHeld) CloseRead() error { return c.half.CloseRead() }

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
	c.ending.Lock()
	defer c.ending.Unlock()
	c.ended = true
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
// node dialled, with what asks answered as the dial began.
func (s *standing) hold(conn net.Conn, f flow) net.Conn {
	return s.put(conn, f, false, false)
}

func (s *standing) holdDialled(conn net.Conn, f flow, admittedBefore bool) net.Conn {
	return s.put(conn, f, true, admittedBefore)
}

// asks is the question now, of the rules the record has: for a dial that is
// about to begin. A dial that begins under a rule and returns after the map
// that took it away was admitted, and is closed like any other.
func (s *standing) asks(f flow) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.admits != nil && s.admits(f)
}

func (s *standing) put(conn net.Conn, f flow, dialled, admittedBefore bool) net.Conn {
	if !f.src.IsValid() || !f.dst.IsValid() {
		return conn
	}
	c := &held{Conn: conn, set: s, flow: f, dialled: dialled, admitted: admittedBefore}
	s.mu.Lock()
	c.at = s.now()
	s.open[c] = struct{}{}
	switch {
	case s.admits == nil:
	case s.behind():
		// The engine has rules the record has not read. What the record has
		// would be asked about a connection the newer ones may have let in.
		s.unasked[c] = struct{}{}
	default:
		s.answered(c, s.admits(f), c.at)
	}
	if c.dialled && !c.admitted {
		s.unadmitted[c] = struct{}{}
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
	n.standing.stamp = n.stamp

	current := n.peerMap
	if current == nil {
		current = func(context.Context) (*netmap.NetworkMap, error) { return nil, nil }
	}
	ctx, stop := context.WithCancel(context.Background())
	// What is said of the map is said where the closes are, wherever that
	// has been moved to by then (SayClosed).
	said := func(format string, args ...any) {
		n.standing.mu.Lock()
		say := n.standing.say
		n.standing.mu.Unlock()
		if say != nil {
			say(format, args...)
		}
	}
	go n.standing.follow(ctx, polled(time.Second, current, n.stamp, said))

	closeEngine := n.close
	n.close = func() {
		stop()
		if closeEngine != nil {
			closeEngine()
		}
	}
}

// SayClosed gives the node somewhere to say that it closed a connection
// because access to it was withdrawn: one line for each, naming the flow. That
// Close did not wait for its engine is said there too. Until it is called that
// goes where the engine's own chatter goes (Options.Logf), which most callers do
// not show.
func (n *Node) SayClosed(say func(format string, args ...any)) {
	if n == nil {
		return
	}
	n.mu.Lock()
	n.say = say
	n.mu.Unlock()
	if n.standing == nil {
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
	delete(s.unasked, c)
	delete(s.unadmitted, c)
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
//
// own is the node's own addresses. A flow between two of them is admitted
// with no rule: the engine delivers such a connection inside the node and
// asks its filter nothing (in userspace mode the netstack hands the packet
// straight back to itself, and in interface mode the kernel carries it over
// loopback), and the control plane writes no rule for it.
//
// One kind of rule is answered differently here and in the engine: a rule
// whose source is a capability and not an address admits in the engine a
// peer that has the capability, and admits nothing here, where no peer's
// capabilities are known. The control plane renders no such rule.
func admitter(rules []filter.Match, own []netip.Addr) func(flow) bool {
	f := filter.New(rules, nil, everywhere, &netipx.IPSet{}, nil, logger.Discard)
	return func(c flow) bool {
		if slices.Contains(own, c.src) && slices.Contains(own, c.dst) {
			return true
		}
		return f.CheckTCP(c.src, c.dst, c.port) == filter.Accept
	}
}

// told is what tells one set of rules from another: everything in them the
// question depends on, in the order they came, and the node's own addresses.
// Two sets that are told apart and mean the same cost one asking more, and
// nothing else.
func told(rules []filter.Match, own []netip.Addr) [sha256.Size]byte {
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
	number(len(own))
	for _, a := range own {
		prefix(netip.PrefixFrom(a, a.BitLen()))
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

// reading is one look at the map the engine has.
type reading struct {
	rules []filter.Match
	// own is the node's own addresses in that map.
	own []netip.Addr
	// under is what the node's stamp answered before the map was read: the
	// map is the one the engine had then, or a later one.
	under any
	// same says the rules and the addresses are those of the reading before
	// this one, so that only under is news.
	same bool
}

// take takes one reading of the map, and holds every connection to its rules
// from here on. It is for one caller at a time (follow).
func (s *standing) take(r reading) {
	var sum [sha256.Size]byte
	if !r.same {
		sum = told(r.rules, r.own)
	}

	s.mu.Lock()
	s.under = r.under
	if s.admits != nil && (r.same || sum == s.rules) {
		// The rules the record has, read again. What was put in the record
		// while they were older than the engine's is asked about now.
		now := s.now()
		for c := range s.unasked {
			s.answered(c, s.admits(c.flow), now)
		}
		clear(s.unasked)
		s.mu.Unlock()
		s.swept(true)
		return
	}
	if r.same {
		sum = told(r.rules, r.own)
	}
	admits := admitter(r.rules, r.own)
	s.admits, s.rules = admits, sum
	// Whatever is opened from here on is asked about as it is opened, under
	// these rules; this is the rest.
	asking := make([]*held, 0, len(s.open))
	for c := range s.open {
		asking = append(asking, c)
	}
	clear(s.unasked)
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
		// One its holder closed meanwhile has left the record, and is not
		// put back in it.
		if _, still := s.open[c]; !still {
			continue
		}
		s.answered(c, answers[c.flow], now)
	}
	s.mu.Unlock()

	s.swept(true)
}

// answered takes the answer the rules gave for one connection. It is called
// with the record's lock held.
func (s *standing) answered(c *held, admitted bool, now time.Time) {
	switch {
	case admitted:
		c.admitted = true
		c.since = time.Time{}
		delete(s.waiting, c)
		delete(s.unadmitted, c)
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
// run on every second: the map is what notices, and the second is what counts
// the grace out. It asks no question: the answers are the ones the last
// change of rules gave, and stand until the next.
//
// It closes nothing while the engine's rules are newer than the record's:
// the newer ones may admit what these do not, and a tick has read nothing.
//
// And it says, once for each, which connections the node dialled have gone
// Unadmitted without the node's rules admitting them.
func (s *standing) sweep() { s.swept(false) }

// swept is sweep, and with read it is the sweep that follows a reading of the
// map (take). That one closes whether or not the engine's rules have moved on
// since the map was read, because the reading is the evidence: it was read
// this moment, it admits the connection no more than any reading of the last
// Grace did, and a connection that a reading admits has its count put back
// to nothing by that reading before this is run.
//
// Were it to wait for the engine's rules to stand still, a node whose rules
// change oftener than a map can be read would close nothing: every reading
// would be behind the engine by the time it was taken, and so would every
// tick. Such a node is an ordinary one: its rules change whenever a device
// that policy gives a path to it is added or removed.
//
// What this gives up is narrow. A rule that is put back in the engine after
// the map was read and before this runs, in the reading at which the count
// runs out, does not save its connection: the record has not read it. That
// is the time one reading takes, at the end of the grace, and the connection
// can be opened again at once.
func (s *standing) swept(read bool) {
	now := s.now()
	var closing, late []*held

	s.mu.Lock()
	if read || !s.behind() {
		for c := range s.waiting {
			if now.Sub(c.since) >= Grace {
				closing = append(closing, c)
				delete(s.waiting, c)
				delete(s.open, c)
			}
		}
	}
	for c := range s.unadmitted {
		if now.Sub(c.at) >= Unadmitted {
			late = append(late, c)
			delete(s.unadmitted, c)
		}
	}
	say := s.say
	s.mu.Unlock()

	for _, c := range closing {
		// The reason first: whoever the close wakes is told why.
		c.withdrawn.Store(true)
		_ = c.Cut()
		if say != nil {
			say("closed the connection %s: access to it was withdrawn", c.flow)
		}
	}
	if say != nil {
		for _, c := range late {
			say("the connection %s was dialled %s ago and this node's own rules have not admitted it yet: "+
				"it is left open, and is the far end's to close", c.flow, now.Sub(c.at).Round(time.Second))
		}
	}
}

// follow keeps the record to the node's rules until ctx ends: every reading
// of the map is taken, and the record is swept every second.
//
// A map that cannot be had changes nothing: the rules stay the last ones
// given, and what they admit stays open.
func (s *standing) follow(ctx context.Context, maps func(context.Context, func(reading)) error) {
	latest := make(chan reading, 1)
	go func() {
		for ctx.Err() == nil {
			_ = maps(ctx, func(r reading) { offer(latest, r) })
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
		case r := <-latest:
			s.take(r)
		case <-tick.C:
			s.sweep()
		}
	}
}

// offer leaves r as the reading to take next, in place of one that has not
// been taken: the newest is the only one that matters. A reading that was not
// taken may have had other rules than the one before it, so the one that
// replaces it is not the same as what the record has, whatever it is the same
// as. latest holds one reading, and offer is for one caller at a time.
func offer(latest chan reading, r reading) {
	select {
	case old := <-latest:
		r.same = r.same && old.same
	default:
	}
	latest <- r
}

// Unread is how many readings of the map have to have failed running before
// that is said, and UnreadAgain how many more before it is said again.
const (
	Unread      = 5
	UnreadAgain = 60
)

// polled is the readings of an engine that can only be asked for the map it
// has now. It looks once every so often (a second, outside tests), and
// passes on every map it reads, saying whether its rules and addresses are
// the ones it passed on last.
//
// Where reading the map is dear, stamp says when to: a value that is another
// one whenever the rules may have changed. The map is then read when the
// stamp is not the one the last map was read under, and a read that fails is
// tried again the next time, under whatever the stamp is by then. The
// engine puts a map in place before it changes what stamp answers, so the map
// read under a stamp is that one or a later one. Where stamp is nil the map
// is read every time.
//
// A read that fails passes nothing on, and the record keeps what it has.
// After Unread of them running that is said, since until the map can be read
// no withdrawal closes anything; and it is said again when one succeeds.
func polled(every time.Duration, current func(context.Context) (*netmap.NetworkMap, error), stamp func() any, say func(string, ...any)) func(context.Context, func(reading)) error {
	return func(ctx context.Context, each func(reading)) error {
		var (
			last    []filter.Match
			lastOwn []netip.Addr
			under   any
			first   = true
			failed  int
		)
		tick := time.NewTicker(every)
		defer tick.Stop()
		for {
			var now any
			if stamp != nil {
				now = stamp()
			}
			if first || now == nil || now != under {
				nm, err := current(ctx)
				switch {
				case err != nil:
					failed++
					if say != nil && (failed == Unread || (failed > Unread && (failed-Unread)%UnreadAgain == 0)) {
						say("the node's rules could not be read %d times running (%v): connections are held to the rules "+
							"last read, and none is closed for a withdrawal until they can be read", failed, err)
					}
				case nm != nil:
					if say != nil && failed >= Unread {
						say("the node's rules were read again, after %d readings that failed", failed)
					}
					failed = 0
					under = now
					own := ownAddresses(nm)
					same := !first && sameRules(last, nm.PacketFilter) && slices.Equal(lastOwn, own)
					first, last, lastOwn = false, nm.PacketFilter, own
					each(reading{rules: nm.PacketFilter, own: own, under: now, same: same})
				default:
					failed = 0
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

// ownAddresses is the node's own addresses in a map.
func ownAddresses(nm *netmap.NetworkMap) []netip.Addr {
	prefixes := nm.GetAddresses()
	own := make([]netip.Addr, 0, prefixes.Len())
	for _, p := range prefixes.All() {
		own = append(own, p.Addr().Unmap().WithZone(""))
	}
	return own
}

// sameRules reports that two sets of rules are one slice.
func sameRules(a, b []filter.Match) bool {
	if len(a) != len(b) {
		return false
	}
	return len(a) == 0 || &a[0] == &b[0]
}
