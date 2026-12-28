package forward

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"slices"
	"strconv"
	"sync"
	"sync/atomic"
	"time"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/gateway"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/version"
)

// MaxShareConnections is how many connections a node carries to this machine
// at once, over every port it shares. One more is closed as it arrives. There
// is no limit on how long one may be quiet: an ssh session that nobody types
// in is still a session.
const MaxShareConnections = 1024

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

	// Dial reaches the port on this machine. Loopback, bounded by DialTimeout,
	// when nil.
	Dial func(ctx context.Context, port uint16) (net.Conn, error)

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

	mu    sync.Mutex
	bound map[target]*binding
	// said is why a wanted port is not bound, as last logged.
	said map[target]string
}

// Apply takes one config document and leaves bound exactly the ports it
// shares. A bind that failed is tried again on the next call. Each reason a
// port is not bound is logged once, and again only when it changes.
func (s *Shares) Apply(ctx context.Context, document *config.Document) {
	s.mu.Lock()
	defer s.mu.Unlock()

	want := s.targets(document)
	for t, b := range s.bound {
		if !slices.Contains(want, t) {
			b.stop()
			delete(s.bound, t)
			s.logf("share: [%s]:%d is no longer shared, closed", t.address, t.port)
		}
	}
	for t := range s.said {
		if !slices.Contains(want, t) {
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
		s.bound[t] = serve(ctx, t, ln, s.carry)
		delete(s.said, t)
		s.logf("share: carrying [%s]:%d to port %d on this machine", t.address, t.port, t.port)
	}
}

// Stop unbinds every port and closes every open connection.
func (s *Shares) Stop() {
	s.mu.Lock()
	defer s.mu.Unlock()
	for t, b := range s.bound {
		b.stop()
		delete(s.bound, t)
	}
}

// targets is where the document says to listen: for each approved service of
// a kind in ShareKinds, this node's address in the service's organization and
// the service's port. In address and port order, so the log reads the same
// from one poll to the next.
func (s *Shares) targets(document *config.Document) []target {
	var targets []target
	for _, service := range document.Services {
		if service.State != "approved" || !slices.Contains(ShareKinds, service.Kind) ||
			service.Port < 1 || service.Port > 65535 {
			continue
		}
		for _, grant := range document.Grants {
			address, err := netip.ParseAddr(grant.Address)
			if grant.Org != service.Org || err != nil {
				continue
			}
			t := target{address: address, port: uint16(service.Port)}
			if !slices.Contains(targets, t) {
				targets = append(targets, t)
			}
			break
		}
	}
	slices.SortFunc(targets, func(a, b target) int {
		if c := a.address.Compare(b.address); c != 0 {
			return c
		}
		return int(a.port) - int(b.port)
	})
	return targets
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

// carry lets in a peer the head attributes, and then copies. The check passes
// before the port is dialled and before a byte is read from the peer.
func (s *Shares) carry(ctx context.Context, b *binding, peer net.Conn) {
	defer b.untrack(peer)
	defer peer.Close()

	most := s.max
	if most == 0 {
		most = MaxShareConnections
	}
	defer s.open.Add(-1)
	if s.open.Add(1) > most {
		s.connf("share: closed %s on port %d: %d connections are open already, which is the most at once",
			peer.RemoteAddr(), b.target.port, most)
		return
	}

	if err := s.admit(ctx, peer); err != nil {
		s.connf("share: closed %s on port %d: %v", peer.RemoteAddr(), b.target.port, err)
		return
	}
	local, err := s.dial(ctx, b.target.port)
	if err != nil {
		s.connf("share: closed %s: nothing on this machine answered on port %d: %v", peer.RemoteAddr(), b.target.port, err)
		return
	}
	if !b.track(local) {
		_ = local.Close()
		return
	}
	defer b.untrack(local)
	defer local.Close()

	both(local, peer)
}

// admit is the node's own check after the head's rules: the head knows the
// peer, the peer is in the organization the listener is in, and it holds the
// address it came from.
func (s *Shares) admit(ctx context.Context, peer net.Conn) error {
	remote, err := netip.ParseAddrPort(peer.RemoteAddr().String())
	if err != nil {
		return fmt.Errorf("the peer %q is not an overlay address and port", peer.RemoteAddr())
	}
	local, err := netip.ParseAddrPort(peer.LocalAddr().String())
	if err != nil {
		return fmt.Errorf("the listener %q is not an overlay address and port", peer.LocalAddr())
	}
	_, err = s.Attribute(ctx, remote, local.Addr())
	return err
}

func (s *Shares) dial(ctx context.Context, port uint16) (net.Conn, error) {
	if s.Dial != nil {
		return s.Dial(ctx, port)
	}
	return dialLoopback(ctx, port)
}

// dialLoopback reaches the port on this machine: 127.0.0.1, and ::1 for a
// program that listens only there. Never a name, which a hosts file could
// point somewhere else.
func dialLoopback(ctx context.Context, port uint16) (net.Conn, error) {
	dialer := &net.Dialer{Timeout: DialTimeout}
	var failed []error
	for _, host := range []string{"127.0.0.1", "::1"} {
		conn, err := dialer.DialContext(ctx, "tcp", net.JoinHostPort(host, strconv.Itoa(int(port))))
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
