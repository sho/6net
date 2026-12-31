package forward

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"slices"
	"sync"
	"sync/atomic"
	"time"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/gateway"
	"github.com/sho/6net/client/internal/parting"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/version"
)

// MaxShareConnections is how many connections a node carries to this machine
// at once, over every port it shares. One more is reset as it arrives. There
// is no limit on how long one may be quiet while the program on this machine
// keeps it: an ssh session that nobody types in is still a session. Once the
// program has finished, the peer has Linger.
const MaxShareConnections = 1024

// MaxSharePeerConnections is how many of those one peer address may have. One
// more from that address is reset as it arrives.
//
// A quarter of the whole, so that no peer alone, and no three together, can
// take every place. It is not smaller because one peer is not always one
// program: 6net's gateway is a peer of an `api` share, and stands for
// everybody who reaches the service through it, so this is also how many
// connections such a service has at once from outside. A peer has one address
// in each organization it shares with this node.
const MaxSharePeerConnections = 256

// MaxSharedPorts is how many ports a node carries. A document that shares
// more has the first of them carried, in address and port order, and the rest
// are not: each port is a listener, and looking through a document's services
// is done on every poll.
const MaxSharedPorts = 256

// ShareKinds is every service kind `serve --forward-shares` carries: the ones
// that are the node's own listener. It is a positive list, as Kinds is. An
// egress relay, a runner and a Sites computer each have their own carrier, and
// a kind this client has not heard of is not carried.
var ShareKinds = []string{"api", "ssh", "desk"}

// Shares is `serve --userspace --forward-shares`: every port this node
// shares, carried from its overlay address to the same port on this machine.
//
// A node with an interface needs none of it, because the program that listens
// on the port hears the overlay itself. A node in userspace has no interface
// for that program to listen on, so without this a share reaches nothing.
//
// What may connect is what the head's rules let through to the port, as on a
// node with an interface, and the peer must be one the head attributes. The
// program on this machine sees the connection come from this machine, not
// from the peer.
//
// Apply every config document to it, and the current one again on an unchanged
// poll. A port is bound only while the current document carries an approved
// service on it, and a share that ends closes its open connections.
type Shares struct {
	// Listen binds one explicit listener on this node's overlay address.
	// tsnode.Node.Listen, outside the tests.
	Listen func(addr netip.Addr, port uint16) (net.Listener, error)

	// Attribute is who a connection came from: gateway.Attributor over
	// tsnode.Node.WhoIs, outside the tests.
	Attribute gateway.Attribute

	// Self reports that an address is one of this node's own:
	// tsnode.Node.Holds, outside the tests. A connection from one of them is
	// the node reaching its own share, which never crossed the head's rules,
	// and is closed. With no Self nothing is carried.
	Self func(ctx context.Context, addr netip.Addr) (bool, error)

	// Dial reaches the port on this machine. Loopback, bounded by DialTimeout,
	// when nil.
	Dial func(ctx context.Context, port uint16) (net.Conn, error)

	// Ask is whether a peer's node answers: tsnode.Node.Ask, outside the tests.
	// Without it nobody is waited for when the shares are stopped.
	Ask parting.Ask

	// Except is a port that is never carried, and Why says what holds it. It
	// is this node's own SOCKS5 port: a share carried to that would hand the
	// peer this node's place on the overlay.
	Except uint16
	Why    string

	// Log is where it says what it is doing. Nil is silence. What it says of
	// a port is as often as the documents change. What it says of a
	// connection is as often as a peer connects, so those lines are limited:
	// five of a kind, then one every ten seconds.
	Log func(format string, args ...any)

	limit   sync.Once
	limited func(format string, args ...any)

	// open is how many connections are being carried, and max the most there
	// may be: MaxShareConnections, when zero.
	open atomic.Int64
	max  int64

	// from is how many of them each peer address has, and each the most one
	// may have: MaxSharePeerConnections, when zero.
	peers sync.Mutex
	from  map[netip.Addr]int
	each  int

	// linger is how long a peer has once the program on this machine has
	// finished: Linger, when zero.
	linger time.Duration

	mu    sync.Mutex
	bound map[target]*binding
	// said is why a wanted port is not bound, as last logged.
	said map[target]string
	// left is how many shared ports were last said to be past MaxSharedPorts.
	left int
}

// Apply takes one config document and leaves bound exactly the ports it
// shares. A bind that failed is tried again on the next call. Each reason a
// port is not bound is logged once, and again only when it changes.
func (s *Shares) Apply(ctx context.Context, document *config.Document) {
	s.mu.Lock()
	defer s.mu.Unlock()

	want, left := s.targets(document)
	if left != s.left {
		if left > 0 {
			s.logf("share: %d ports are shared, and the %d first in address and port order are carried; the other %d are not",
				len(want)+left, len(want), left)
		}
		s.left = left
	}
	wanted := make(map[target]struct{}, len(want))
	for _, t := range want {
		wanted[t] = struct{}{}
	}
	for t, b := range s.bound {
		if _, ok := wanted[t]; !ok {
			b.stop()
			delete(s.bound, t)
			s.logf("share: [%s]:%d is no longer shared, closed", t.address, t.port)
		}
	}
	for t := range s.said {
		if _, ok := wanted[t]; !ok {
			delete(s.said, t)
		}
	}

	for _, t := range want {
		if s.bound[t] != nil {
			continue
		}
		if t.port == s.Except && s.Except != 0 {
			s.wait(t, s.Why)
			continue
		}
		// Below the floor the node takes on nothing new, as a Forwarder does.
		if document.CapverFloor > version.NodeCapver {
			s.wait(t, "this client is below the server's capver floor and takes on nothing new")
			continue
		}
		ln, err := s.Listen(t.address, t.port)
		if err != nil {
			s.wait(t, fmt.Sprintf("could not bind: %v", err))
			continue
		}
		if s.bound == nil {
			s.bound = map[target]*binding{}
		}
		s.bound[t] = serve(ctx, t, fmt.Sprintf("share: [%s]:%d ", t.address, t.port), ln, s.logf, s.carry)
		delete(s.said, t)
		s.logf("share: carrying [%s]:%d to port %d on this machine", t.address, t.port, t.port)
	}
}

// Stop unbinds every port and resets every open connection, a few at a time, so
// that the peers hear of it before the node is closed (parting.End). It is what
// ends the shares of a node that stops: the end of Apply's context does not.
func (s *Shares) Stop() {
	s.mu.Lock()
	defer s.mu.Unlock()
	var open []parting.Conn
	for _, b := range s.bound {
		open = append(open, b.leave()...)
	}
	parting.End(open, s.Ask, parting.Limit)
	for t, b := range s.bound {
		b.stop()
		delete(s.bound, t)
	}
}

// targets is where the document says to listen: for each approved service of
// a kind in ShareKinds, this node's address in the service's organization and
// the service's port. In address and port order, so the log reads the same
// from one poll to the next, and no more than MaxSharedPorts of them: left is
// how many more the document shares.
func (s *Shares) targets(document *config.Document) (targets []target, left int) {
	// The node's address in each organization: the first grant there that
	// carries one.
	at := make(map[string]netip.Addr, len(document.Grants))
	for _, grant := range document.Grants {
		if _, ok := at[grant.Org]; ok {
			continue
		}
		if address, err := netip.ParseAddr(grant.Address); err == nil {
			at[grant.Org] = address
		}
	}
	seen := map[target]struct{}{}
	for _, service := range document.Services {
		if service.State != "approved" || !slices.Contains(ShareKinds, service.Kind) ||
			service.Port < 1 || service.Port > 65535 {
			continue
		}
		address, ok := at[service.Org]
		if !ok {
			continue
		}
		t := target{address: address, port: uint16(service.Port)}
		if _, ok := seen[t]; !ok {
			seen[t] = struct{}{}
			targets = append(targets, t)
		}
	}
	slices.SortFunc(targets, func(a, b target) int {
		if c := a.address.Compare(b.address); c != 0 {
			return c
		}
		return int(a.port) - int(b.port)
	})
	if len(targets) > MaxSharedPorts {
		targets, left = targets[:MaxSharedPorts], len(targets)-MaxSharedPorts
	}
	return targets, left
}

// wait records why a port is not bound, and says so if that is news.
func (s *Shares) wait(t target, reason string) {
	if s.said[t] == reason {
		return
	}
	if s.said == nil {
		s.said = map[target]string{}
	}
	s.said[t] = reason
	s.logf("share: [%s]:%d is not carried, %s", t.address, t.port, reason)
}

// carry lets in a peer the head attributes, and then copies. Every check
// passes before the port is dialled and before a byte is read from the peer.
func (s *Shares) carry(ctx context.Context, b *binding, peer net.Conn) {
	defer b.done(peer)

	most := s.max
	if most == 0 {
		most = MaxShareConnections
	}
	defer s.open.Add(-1)
	if s.open.Add(1) > most {
		s.connf("share: closed %v on port %d: %d connections are open already, which is the most at once",
			peer.RemoteAddr(), b.target.port, most)
		return
	}

	remote, err := tsnode.AddrPort(peer.RemoteAddr())
	if err != nil {
		s.connf("share: closed %v on port %d: the peer %q is not an overlay address and port", peer.RemoteAddr(), b.target.port, fmt.Sprint(peer.RemoteAddr()))
		return
	}
	local, err := tsnode.AddrPort(peer.LocalAddr())
	if err != nil {
		s.connf("share: closed %v on port %d: the listener %q is not an overlay address and port", peer.RemoteAddr(), b.target.port, fmt.Sprint(peer.LocalAddr()))
		return
	}
	if !s.take(remote.Addr()) {
		s.connf("share: closed %v on port %d: that address has %d connections open already, which is the most one peer has at once",
			peer.RemoteAddr(), b.target.port, s.most())
		return
	}
	defer s.give(remote.Addr())

	if err := s.admit(ctx, remote, local.Addr()); err != nil {
		s.connf("share: closed %v on port %d: %v", peer.RemoteAddr(), b.target.port, err)
		return
	}
	program, err := s.dial(ctx, b.target.port)
	if err != nil {
		s.connf("share: closed %v: nothing on this machine answered on port %d: %v", peer.RemoteAddr(), b.target.port, err)
		return
	}
	b.both(ctx, program, peer, lingerOr(s.linger))
}

// most is how many connections one peer address may have.
func (s *Shares) most() int {
	if s.each != 0 {
		return s.each
	}
	return MaxSharePeerConnections
}

// take counts one more connection from a peer address, unless it has the most
// it may.
func (s *Shares) take(peer netip.Addr) bool {
	s.peers.Lock()
	defer s.peers.Unlock()
	if s.from[peer] >= s.most() {
		return false
	}
	if s.from == nil {
		s.from = map[netip.Addr]int{}
	}
	s.from[peer]++
	return true
}

func (s *Shares) give(peer netip.Addr) {
	s.peers.Lock()
	defer s.peers.Unlock()
	if s.from[peer]--; s.from[peer] <= 0 {
		delete(s.from, peer)
	}
}

// admit is the node's own check after the head's rules: the peer is not this
// node, the head knows it, it is in the organization the listener is in, and
// it holds the address it came from.
//
// A connection the node makes to one of its own addresses never leaves the
// process, so the head's rules were not asked about it, and the head
// attributes it to this node, which the rest of the check would admit.
func (s *Shares) admit(ctx context.Context, remote netip.AddrPort, listener netip.Addr) error {
	if s.Self == nil {
		return errors.New("nothing says which addresses are this node's own")
	}
	own, err := s.Self(ctx, remote.Addr())
	if err != nil {
		return fmt.Errorf("could not tell whether %s is this node's own address: %w", remote.Addr(), err)
	}
	if own {
		return fmt.Errorf("%s is this node's own address, and a share is for its peers", remote.Addr())
	}
	_, err = s.Attribute(ctx, remote, listener)
	return err
}

func (s *Shares) dial(ctx context.Context, port uint16) (net.Conn, error) {
	if s.Dial != nil {
		return s.Dial(ctx, port)
	}
	return dialLoopback(ctx, port)
}

// loopbacks is where a port on this machine is: 127.0.0.1, and ::1 for a
// program that listens only there. Addresses, and never a name, which a
// hosts file could point somewhere else.
var loopbacks = []netip.Addr{netip.AddrFrom4([4]byte{127, 0, 0, 1}), netip.IPv6Loopback()}

// dialLoopback reaches the port on this machine, at each of loopbacks in turn.
func dialLoopback(ctx context.Context, port uint16) (net.Conn, error) {
	dialer := &net.Dialer{Timeout: DialTimeout}
	var failed []error
	for _, host := range loopbacks {
		conn, err := dialer.DialContext(ctx, "tcp", netip.AddrPortFrom(host, port).String())
		if err == nil {
			return conn, nil
		}
		failed = append(failed, err)
	}
	return nil, errors.Join(failed...)
}

func (s *Shares) logf(format string, args ...any) {
	if s.Log != nil {
		s.Log(format, args...)
	}
}

// connf says something about one connection, within the limit.
func (s *Shares) connf(format string, args ...any) {
	s.limit.Do(func() { s.limited = tsnode.RateLimit(s.logf, 10*time.Second, 5, 4) })
	s.limited(format, args...)
}
