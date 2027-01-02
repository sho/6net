package tsnode

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"slices"
	"sync"
	"time"

	"gvisor.dev/gvisor/pkg/tcpip/stack"
	"tailscale.com/client/tailscale/apitype"
	"tailscale.com/ipn"
	"tailscale.com/ipn/ipnstate"
	"tailscale.com/net/netcheck"
	"tailscale.com/tailcfg"
	"tailscale.com/tsnet"
	"tailscale.com/types/key"
	"tailscale.com/types/netmap"
)

// ErrCrossOrgPeer is what WhoIs returns when an attributed peer reached a
// listener in an org it holds no grant in. It is a named error because the
// caller's answer is to close the connection and say which two orgs met, not
// to retry.
var ErrCrossOrgPeer = errors.New("tsnode: peer is in another org")

// Peer is what this node knows about the other end of a connection, reduced to
// the fields the connector acts on.
//
// It is tsnode's own type on purpose: ipnstate.PeerStatus is the status page's
// struct, wide and free to move with the library, and a caller that reads it
// is a caller the pin has to carry.
type Peer struct {
	NodeKey   key.NodePublic
	Name      string
	Addresses []netip.Addr
	Login     string
}

// Node is one overlay identity: an engine plus the grants it holds.
//
// The engine is either a tsnet server (userspace mode, Up and New) or the
// engine interface mode assembles around a real TUN (upInterface). Callers
// never touch either directly — that is the whole point of this package. In
// particular nothing outside here may listen or dial with a wildcard address;
// see the package doc for why.
type Node struct {
	// The seams onto the engine. Each constructor sets them; tests replace
	// them. What is left underneath is bookkeeping — the listener set, the
	// grant set, the org boundary — and bookkeeping should not need a head, a
	// netstack and ninety seconds to be proved right.
	listen func(network, addr string) (net.Listener, error)
	// under is the gVisor stack that listen's connections are in, and nil where
	// they are the kernel's.
	under  func() (*stack.Stack, error)
	dial   func(ctx context.Context, src netip.Addr, dst netip.AddrPort) (net.Conn, error)
	whois  func(ctx context.Context, remoteAddr string) (*apitype.WhoIsResponse, error)
	status func(ctx context.Context) (*ipnstate.Status, error)
	// self is status with nothing of the peers in it, which an engine of many is slow
	// to say. Where it is nil status is asked.
	self    func(ctx context.Context) (*ipnstate.Status, error)
	probe   func(context.Context) *netcheck.Report
	peerMap func(context.Context) (*netmap.NetworkMap, error)
	// stamp is a value that is another one whenever the engine's rules may
	// have changed, and costs nothing to ask for: what lets a node whose map
	// is dear to read (peerMap, in userspace mode, is the whole map copied)
	// read it when there is something to read and not every second. It is
	// nil where the map is cheap, and that node reads it every second.
	stamp func() any

	// standing holds the node's open connections to its rules (standing.go).
	// It is nil for a node nothing asked that of: New, and Up with
	// Options.LeaveWithdrawnOpen.
	standing *standing

	// close shuts the engine down. It is set only where this Node built the
	// engine (Up, upInterface), and is nil for a Node wrapped around somebody
	// else's server (New): that server stays its owner's to close.
	close func()
	// closeWithin is how long Close waits for close. Zero is for as long as it
	// takes, which is interface mode's: its close puts the machine's routes and
	// resolver back, and has a limit of its own for what comes before that
	// (closeInterface).
	closeWithin time.Duration
	// down is closed once close has returned, and nil until it is called.
	down chan struct{}
	// say is where a close says that it did not wait any longer (SayClosed).
	say func(format string, args ...any)

	// iface is the kernel interface the overlay is on — utun4, tailscale0 —
	// and empty in userspace mode, where there is none.
	iface string
	// lacks is why iface has not every address of the node's, or nil (overlayonly.go).
	// It is nil itself in userspace mode.
	lacks func() error

	// revoked is closed when the head answers that it holds no such node. See
	// revoked.go.
	revoked <-chan struct{}

	// ingress is the overlay ingress filter interface mode starts with, and
	// nil in userspace mode and where there is none. See ingress.go.
	ingress *ingressGuard

	// closeErr, under mu, is what Close could not undo.
	closeErr error

	mu        sync.Mutex
	grants    []Grant
	listeners map[netip.Addr]net.Listener
	// dials is over once Close closes the engine, and endDials ends it. Both are
	// nil until one of the two is first wanted (dialsLocked).
	dials    context.Context
	endDials context.CancelFunc
	// asked is the question to the engine that DialGateway waits for, and nil while
	// there is none (askSelf).
	asked *selfAsk
}

// New wraps a started tsnet.Server, asserting the netstack escape hatch is
// still there before the node is allowed to serve anything.
func New(srv *tsnet.Server) (*Node, error) {
	if err := AssertNetstack(srv); err != nil {
		return nil, err
	}

	if err := shortenTimeWait(srv); err != nil {
		return nil, err
	}

	return &Node{
		listen: srv.Listen,
		under: func() (*stack.Stack, error) {
			impl, err := netstackImpl(srv)
			if err != nil {
				return nil, err
			}
			return gvisorStack(impl)
		},
		dial: func(ctx context.Context, src netip.Addr, dst netip.AddrPort) (net.Conn, error) {
			impl, err := netstackImpl(srv)
			if err != nil {
				return nil, err
			}
			under, err := gvisorStack(impl)
			if err != nil {
				return nil, err
			}
			// Returned only on success: a nil *gonet.TCPConn in a net.Conn is
			// not a nil net.Conn.
			conn, err := impl.DialContextTCPWithBind(ctx, src, dst)
			if err != nil {
				return nil, err
			}
			return newDialled(conn, under, src, dst), nil
		},
		whois: func(ctx context.Context, remoteAddr string) (*apitype.WhoIsResponse, error) {
			client, err := srv.LocalClient()
			if err != nil {
				return nil, fmt.Errorf("local client: %w", err)
			}
			return client.WhoIs(ctx, remoteAddr)
		},
		status: func(ctx context.Context) (*ipnstate.Status, error) {
			client, err := srv.LocalClient()
			if err != nil {
				return nil, fmt.Errorf("local client: %w", err)
			}
			return client.Status(ctx)
		},
		self: func(ctx context.Context) (*ipnstate.Status, error) {
			client, err := srv.LocalClient()
			if err != nil {
				return nil, fmt.Errorf("local client: %w", err)
			}
			return client.StatusWithoutPeers(ctx)
		},
		peerMap: func(ctx context.Context) (*netmap.NetworkMap, error) {
			ctx, cancel := context.WithTimeout(ctx, 2*time.Second)
			defer cancel()
			client, err := srv.LocalClient()
			if err != nil {
				return nil, err
			}
			watcher, err := client.WatchIPNBus(ctx, ipn.NotifyInitialNetMap)
			if err != nil {
				return nil, err
			}
			defer watcher.Close()
			initial, err := watcher.Next()
			if err != nil {
				return nil, err
			}
			return initial.NetMap, nil
		},
		stamp: func() any {
			// The filter the engine has in place is replaced when the rules
			// of a map are other than the last one's, and when the engine
			// stops or starts carrying traffic; it is not replaced for a peer
			// that came, went or moved.
			engine, ok := srv.Sys().Engine.GetOK()
			if !ok {
				return nil
			}
			return engine.GetFilter()
		},
		listeners: map[netip.Addr]net.Listener{},
		probe: func(ctx context.Context) *netcheck.Report {
			conn, ok := srv.Sys().MagicSock.GetOK()
			if !ok {
				return nil
			}
			return conn.GetLastNetcheckReport(ctx)
		},
	}, nil
}

// Interface is the kernel interface this node's overlay addresses are on, or
// "" in userspace mode, where they are on no interface at all.
func (n *Node) Interface() string { return n.iface }

// Addresses returns every overlay address the control plane gave this node.
//
// ipnstate.Status.Self.TailscaleIPs carries all of them;
// tsnet.Server.TailscaleIPs() carries one (its loop overwrites ip6 on each v6
// address, so it returns the LAST). Reading the wrong one is how a node ends
// up serving a single org.
func (n *Node) Addresses(ctx context.Context) ([]netip.Addr, error) {
	status, err := n.selfStatus(ctx)
	if err != nil {
		return nil, err
	}

	return overlayAddresses(status.Self.TailscaleIPs), nil
}

// overlayAddresses keeps the addresses that are this node's to serve.
//
// The filter is OrgPrefix, not Is6: the head hands out a CGNAT v4 alongside
// every overlay address, and a v6 address outside 6net's range has no /80
// this overlay recognises — neither can be an org's address, and ListenAll
// binds exactly what this returns.
func overlayAddresses(ips []netip.Addr) []netip.Addr {
	var out []netip.Addr
	for _, ip := range ips {
		if _, err := OrgPrefix(ip); err != nil {
			continue
		}
		out = append(out, ip)
	}

	return out
}

// SetGrants records which org each of this node's addresses belongs to. The
// config document is where they come from, by way of
// ParseGrants.
func (n *Node) SetGrants(grants []Grant) {
	// Cloned: the caller keeps its slice, and a grant set that can be rewritten
	// from outside the lock is a source selection that races with whoever still
	// holds the config document.
	cloned := slices.Clone(grants)

	n.mu.Lock()
	defer n.mu.Unlock()
	n.grants = cloned
}

// ListenAll binds one explicit listener per address on port, closes listeners
// for addresses this node no longer holds, and returns the newly bound ones.
//
// Explicit per-address is not an optimisation: a wildcard listener on a
// multi-address node answers on exactly one address, and which one depends on
// netmap ordering — i.e. on grant order, not on anything the node chose.
//
// port is a uint16 because that is what a port is. It was an int, narrowed at
// the call to the netstack, which turned 70000 into a listener on 4464 without
// a word.
//
// A bind that fails leaves the binds before it in place and reports the error;
// the node is then serving a subset of its addresses, which is the truth, and
// the caller reconciles again.
func (n *Node) ListenAll(addresses []netip.Addr, port uint16) (map[netip.Addr]net.Listener, error) {
	// The whole reconcile is one critical section: a listener set read, then
	// acted on after the lock was dropped, is a set that can have moved.
	// Holding the mutex across n.listen is accepted — reconciles happen on an
	// address-set change, and the netstack's Listen does not call back in here.
	n.mu.Lock()
	defer n.mu.Unlock()

	bound := make([]netip.Addr, 0, len(n.listeners))
	for a := range n.listeners {
		bound = append(bound, a)
	}
	// Map iteration order is random, so unbind order would be too. Sorting
	// makes what the node closes, and the order it logs, the same every run.
	slices.SortFunc(bound, netip.Addr.Compare)

	bind, unbind := Reconcile(bound, addresses)

	for _, a := range unbind {
		n.listeners[a].Close()
		delete(n.listeners, a)
	}

	opened := make(map[netip.Addr]net.Listener, len(bind))
	for _, a := range bind {
		ln, err := n.bind(netip.AddrPortFrom(a, port))
		if err != nil {
			return opened, fmt.Errorf("tsnode: listen on [%s]:%d: %w", a, port, err)
		}
		// Not held to the node's rules (standing.go). The one caller is the
		// gateway, and this is its own listener: the far end of every node's
		// channel to the platform, which is not closed for want of a rule
		// at either end (DialGateway). What a node may ask here is decided
		// request by request, by what answers it.
		n.listeners[a] = ln
		opened[a] = ln
	}

	return opened, nil
}

// Listen binds one explicit listener on addr:port, through the netstack or the
// kernel as the mode has it.
//
// It is ListenAll for a caller that already knows the single address it wants
// and owns the listener's lifecycle itself — the egress relay, which binds on
// its own overlay address in one organization and closes the listener on its
// own shutdown. Unlike ListenAll it does not join the reconciled listener set,
// so Close does not touch it.
//
// A wildcard/zero address is refused for the reason the package exists: a
// wildcard tsnet listener on a multi-address node answers on exactly one of
// them, chosen by netmap order, and refuses every other org's peers in a
// millisecond.
func (n *Node) Listen(addr netip.Addr, port uint16) (net.Listener, error) {
	if !addr.IsValid() || addr.IsUnspecified() {
		return nil, fmt.Errorf(
			"tsnode: Listen needs an explicit address, not %q — a wildcard listener on a "+
				"multi-address node answers on only one of them", addr,
		)
	}
	ln, err := n.bind(netip.AddrPortFrom(addr, port))
	if err != nil {
		return nil, err
	}
	return n.heldListener(ln), nil
}

// bind is the one place the node's listeners come from. In userspace mode the
// connections of each are resettable, which is also what gives them addresses
// that they keep.
func (n *Node) bind(at netip.AddrPort) (net.Listener, error) {
	ln, err := n.listen("tcp", at.String())
	if err != nil {
		return nil, err
	}
	if n.under == nil {
		return ln, nil
	}
	under, err := n.under()
	if err != nil {
		_ = ln.Close()
		return nil, err
	}
	return resettables{Listener: ln, stack: under}, nil
}

// heldListener is ln with every connection it accepts held to the node's
// rules, where the node holds its connections to them at all.
func (n *Node) heldListener(ln net.Listener) net.Listener {
	if n.standing == nil {
		return ln
	}
	return accepted{Listener: ln, set: n.standing}
}

// DialBound opens a TCP connection to dst FROM src: through the netstack in
// userspace mode, and as a kernel socket bound to src in interface mode.
//
// src must be one of this node's own granted addresses; SourceFor picks it.
// Callers that have a destination and no source use DialInOrg.
//
// Both refusals below are the grant model, not defensive tidying. The zero Addr
// makes netstack skip its local-address check and bind the wildcard, which is
// primary-source dialling under another name; an address no grant gave this
// node is a claim to speak into an org from outside it.
//
// The connection is held to the node's rules (standing.go), and they are
// asked as the dial begins as well as when it returns: a dial that begins
// under a rule and returns after the map that took the rule away was
// admitted, and is closed like any other.
func (n *Node) DialBound(ctx context.Context, src netip.Addr, dst netip.AddrPort) (net.Conn, error) {
	if n.standing == nil {
		return n.dialBound(ctx, src, dst)
	}
	f := flow{src: src.Unmap().WithZone(""), dst: dst.Addr().Unmap().WithZone(""), port: dst.Port()}
	before := n.standing.asks(f)
	conn, err := n.dialBound(ctx, src, dst)
	if err != nil {
		return conn, err
	}
	return n.standing.holdDialled(conn, f, before), nil
}

// dialBound is DialBound, with the connection not held to the node's rules.
func (n *Node) dialBound(ctx context.Context, src netip.Addr, dst netip.AddrPort) (net.Conn, error) {
	if !src.IsValid() {
		return nil, fmt.Errorf(
			"tsnode: dial %s: no source address. An empty bind is a WILDCARD bind — "+
				"netstack skips its local-address check and the connection leaves from "+
				"this node's primary address, which is the primary-source dialling this "+
				"package exists to prevent. Use DialInOrg, or pass the address SourceFor "+
				"returns",
			dst,
		)
	}

	if err := n.granted(src); err != nil {
		return nil, err
	}

	n.mu.Lock()
	dials := n.dialsLocked()
	n.mu.Unlock()
	if dials.Err() != nil {
		return nil, fmt.Errorf("tsnode: dial %s from %s: %w", dst, src, errNodeClosed)
	}
	dialing, cancel := context.WithCancel(ctx)
	defer cancel()
	defer context.AfterFunc(dials, cancel)()

	conn, err := n.dial(dialing, src, dst)
	if err != nil {
		return nil, fmt.Errorf("tsnode: dial %s from %s: %w", dst, src, n.whyNoDial(ctx, err))
	}

	return conn, nil
}

// errNodeClosed is what a dial of a closed node reads.
var errNodeClosed = fmt.Errorf("the node is closed: %w", net.ErrClosed)

// dialsLocked is what every dial of the node is under besides its caller's
// context. n.mu is held.
func (n *Node) dialsLocked() context.Context {
	if n.dials == nil {
		n.dials, n.endDials = context.WithCancel(context.Background())
	}
	return n.dials
}

// whyNoDial is what the caller of a dial that failed with err reads: err, or
// that the node is closed where it is and the caller's own context is not over.
// A dial that Close ended does not read context.Canceled, which a session takes
// for having been told to stop.
func (n *Node) whyNoDial(ctx context.Context, err error) error {
	n.mu.Lock()
	closed := n.dialsLocked().Err() != nil
	n.mu.Unlock()
	if closed && ctx.Err() == nil {
		return errNodeClosed
	}
	return err
}

// granted checks src against this node's grants. DialBound is not a way around
// the grant model: the /80 is what an org is, so a source outside every grant
// is either a mistake or a node reaching for an address it was never given.
func (n *Node) granted(src netip.Addr) error {
	prefix, err := OrgPrefix(src)
	if err != nil {
		return fmt.Errorf("tsnode: source %s: %w", src, err)
	}

	n.mu.Lock()
	grants := n.grants
	n.mu.Unlock()

	for _, grant := range grants {
		// The /80 says the grant is for src's org; the equality says src is the
		// address that grant handed over, not merely a neighbour of it.
		got, err := OrgPrefix(grant.Address)
		if err != nil {
			continue
		}
		if got == prefix && grant.Address == src {
			return nil
		}
	}

	return fmt.Errorf(
		"tsnode: %s is not one of this node's granted addresses, so DialBound will not "+
			"dial from it; %s is granted to whoever holds it, not to this node",
		src, prefix,
	)
}

// DialInOrg is the door every outbound connection in the connector uses: it
// resolves the destination's org, picks this node's own address in that org,
// and dials with the source pinned.
//
// The gateway is the sharpest case — it holds a grant in EVERY org, so a
// primary-source dial would silently fail for all but one of them.
func (n *Node) DialInOrg(ctx context.Context, dst netip.AddrPort) (net.Conn, error) {
	n.mu.Lock()
	grants := n.grants
	n.mu.Unlock()

	src, err := SourceFor(grants, dst.Addr())
	if err != nil {
		return nil, err
	}

	return n.DialBound(ctx, src.Address, dst)
}

// DialGateway is DialInOrg for the one connection that is the node's own
// channel to the platform: to the gateway it was enrolled through, where it
// asks for its configuration and reports. That connection is not held to the
// node's rules, and is never closed for want of one.
//
// It is how the node learns that access was withdrawn and that it came back.
// A node whose rules are all gone, because its claim lapsed or it has no
// place yet, has no rule for its gateway either; closing the channel then
// would leave it to find out by a timeout. Nothing is given away by keeping
// it: what the node may ask of the gateway is decided at the gateway.
//
// A node's gateway is another machine, so one of this node's own addresses is
// refused (ErrOwnAddress). That is asked of the grants, and then of the engine,
// which is given ownWait to answer. One that does not is no reason to refuse: this
// is the connection that a node whose grants are wrong learns the right ones by.
func (n *Node) DialGateway(ctx context.Context, dst netip.AddrPort) (net.Conn, error) {
	if n.surelyHolds(ctx, dst.Addr()) {
		return nil, fmt.Errorf("tsnode: dial the gateway at %s: %w, and a node's gateway is another machine. "+
			"If this goes on, correct the gateway's address that this node was given, or "+
			"enroll this node again", dst, ErrOwnAddress)
	}

	n.mu.Lock()
	grants := n.grants
	n.mu.Unlock()

	src, err := SourceFor(grants, dst.Addr())
	if err != nil {
		return nil, err
	}

	return n.dialBound(ctx, src.Address, dst)
}

// ownWait is how long DialGateway waits for the engine to say whether an address is
// the node's own.
const ownWait = 2 * time.Second

// surelyHolds is Holds with a yes alone for a yes, and no more than ownWait for the
// engine's answer. The engine is asked beside the caller, because in interface mode
// its status waits for a lock that it holds while it sets routes and firewall rules,
// whatever becomes of the context. Close ends the wait as it ends a dial, and the
// engine of a closed node is not asked.
func (n *Node) surelyHolds(ctx context.Context, addr netip.Addr) bool {
	addr = addr.WithZone("").Unmap()
	if n.granted(addr) == nil {
		return true
	}
	n.mu.Lock()
	dials := n.dialsLocked()
	n.mu.Unlock()
	if dials.Err() != nil {
		return false
	}
	ctx, cancel := context.WithTimeout(ctx, ownWait)
	defer cancel()
	for {
		asked, mine := n.askSelf()
		select {
		case <-asked.done:
		case <-ctx.Done():
			return false
		case <-dials.Done():
			return false
		}
		if asked.err == nil {
			return holds(asked.status, addr)
		}
		// One that another caller began had less time than this one has: it is asked
		// again.
		if mine {
			return false
		}
	}
}

// selfAsk is a question to the engine for its status. The other two are set once
// done is closed.
type selfAsk struct {
	done   chan struct{}
	status *ipnstate.Status
	err    error
}

// askSelf asks the engine for its status without its peers, or gives the question that is not answered
// yet: however many wait, a node has one. It is no caller's own, so that none that
// gives up takes it from the others. mine is whether this call began it.
//
// In interface mode that is one for as long as the engine is stuck. In userspace
// mode the question ends after ownWait and the next dial asks another, while the
// engine's side of the first (the LocalAPI's handler) stays until it is stuck no more.
func (n *Node) askSelf() (asked *selfAsk, mine bool) {
	n.mu.Lock()
	defer n.mu.Unlock()
	if n.asked != nil {
		return n.asked, false
	}
	asked = &selfAsk{done: make(chan struct{})}
	n.asked = asked
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), ownWait)
		defer cancel()
		ask := n.self
		if ask == nil {
			ask = n.status
		}
		asked.status, asked.err = withSelf(ask(ctx))
		n.mu.Lock()
		n.asked = nil
		n.mu.Unlock()
		close(asked.done)
	}()
	return asked, true
}

// ErrOwnAddress is the refusal of one of this node's own addresses, by DialPeer and
// by DialGateway.
var ErrOwnAddress = errors.New("it is one of this node's own addresses")

// DialPeer is DialInOrg for a destination somebody else chose: a program on
// this machine, through the SOCKS5 proxy, or one that embeds a node. It
// refuses this node's own addresses (Holds), and dials nothing when it cannot
// tell.
//
// A connection from a node to itself never leaves the process. The engine
// hands it straight to the node's own listeners, so the head's rules, which
// are applied to what arrives from the network, are not asked; and WhoIs
// attributes it to this node, which every listener's own check then admits.
// Whatever the node listens on for its peers (a shared port carried to this
// machine, an egress relay) would answer whoever can reach the proxy.
func (n *Node) DialPeer(ctx context.Context, dst netip.AddrPort) (net.Conn, error) {
	own, err := n.Holds(ctx, dst.Addr())
	if err != nil {
		return nil, fmt.Errorf("tsnode: dial %s: whether it is one of this node's own addresses is not known: %w", dst, n.whyNoDial(ctx, err))
	}
	if own {
		return nil, fmt.Errorf("tsnode: dial %s: %w", dst, ErrOwnAddress)
	}
	return n.DialInOrg(ctx, dst)
}

// Holds reports that addr is one of this node's own addresses: one the last
// config document grants it, or one the engine says it holds.
//
// The two are asked because they are two records of one thing and are not
// written together. The grants are what this client was told. The engine's are
// what it delivers to itself, whatever this client was told: an address the
// head has given the node and no document has named yet is the node's own all
// the same. An engine that cannot say is an error, and not a no.
func (n *Node) Holds(ctx context.Context, addr netip.Addr) (bool, error) {
	addr = addr.WithZone("").Unmap()
	if n.granted(addr) == nil {
		return true, nil
	}
	status, err := n.selfStatus(ctx)
	if err != nil {
		return false, err
	}
	return holds(status, addr), nil
}

// holds is whether the engine whose status this is has addr, which has no zone and
// is not mapped.
func holds(status *ipnstate.Status, addr netip.Addr) bool {
	return slices.ContainsFunc(status.Self.TailscaleIPs, func(held netip.Addr) bool {
		return held.WithZone("").Unmap() == addr
	})
}

// WhoIs attributes a peer by its overlay address and holds the node's own
// second boundary, applied before it trusts anything a connection says about
// itself.
//
// remote is the peer as net.Conn.RemoteAddr gives it; local is the address of
// the listener it reached — that is what names the org the connection is in.
// Attribution comes first, the boundary second: a peer the head does not know
// is refused by tsnet, and a peer it does know but that reached an org it holds
// no grant in is refused with ErrCrossOrgPeer.
//
// An unknown peer wraps tailscale.com/client/local's ErrPeerNotFound, so
// errors.Is(err, local.ErrPeerNotFound) finds it through the wrapping. Callers
// must not read "not found" as the LocalAPI being down — one closes a
// connection, the other closes the node.
func (n *Node) WhoIs(ctx context.Context, remote netip.AddrPort, local netip.Addr) (Peer, error) {
	who, err := n.whois(ctx, remote.String())
	if err != nil {
		return Peer{}, fmt.Errorf("tsnode: whois %s: %w", remote, err)
	}
	if who == nil || who.Node == nil {
		return Peer{}, fmt.Errorf("tsnode: whois %s attributed no node", remote)
	}

	remotePrefix, err := OrgPrefix(remote.Addr())
	if err != nil {
		return Peer{}, err
	}
	localPrefix, err := OrgPrefix(local)
	if err != nil {
		return Peer{}, err
	}
	if remotePrefix != localPrefix {
		return Peer{}, fmt.Errorf(
			"tsnode: peer %s is in %s but reached this node's listener in %s: %w",
			remote.Addr(), remotePrefix, localPrefix, ErrCrossOrgPeer,
		)
	}

	peer := Peer{NodeKey: who.Node.Key, Name: who.Node.Name}
	for _, p := range who.Node.Addresses {
		peer.Addresses = append(peer.Addresses, p.Addr())
	}
	if who.UserProfile != nil {
		peer.Login = who.UserProfile.LoginName
	}

	return peer, nil
}

// selfStatus is the status seam's answer, refused when it has no self — a node
// that is not up has no addresses to report.
func (n *Node) selfStatus(ctx context.Context) (*ipnstate.Status, error) {
	return withSelf(n.status(ctx))
}

func withSelf(status *ipnstate.Status, err error) (*ipnstate.Status, error) {
	if err != nil {
		return nil, fmt.Errorf("tsnode: status: %w", err)
	}
	if status == nil || status.Self == nil {
		return nil, fmt.Errorf("tsnode: status has no self; the node is not up")
	}

	return status, nil
}

// CloseLimit is how long Close waits for the engine of a node in userspace mode,
// and Up for that of one it gives up on, and how long interface mode waits for the
// netstack that answers names. None of them sets a limit itself to how long it takes
// to close.
const CloseLimit = 5 * time.Second

// Close releases every explicit listener, and the engine too where this Node
// built it. It is safe to call twice: the second call finds nothing left to
// close. A server the caller passed to New stays the caller's.
//
// Where it closes the engine it ends the node's dials first, those under way and
// those still to come, and each says net.ErrClosed: the engine's close waits for
// a connection that is being opened.
//
// In userspace mode it returns after CloseLimit whether the engine is down or
// not, and says so. What is left then is the engine as far as it came, with its
// goroutines, its sockets and its session with the head. It goes with the
// process, and in a process that goes on it may stay: AfterClose is for what
// must not be given to another node before it has gone.
//
// In interface mode it returns once the machine's routes and resolver are back,
// however long that takes (closeInterface), and the overlay ingress filter is
// removed after them; a second call waits for the first. The filter is there for
// as long as the interface may have the node's addresses, so an engine that does
// not finish closing keeps it, and so does a process that is stopped while it
// waits. `cleanup --interface` removes what is then left.
func (n *Node) Close() {
	n.mu.Lock()
	for a, ln := range n.listeners {
		ln.Close()
		delete(n.listeners, a)
	}
	closeEngine := n.close
	n.close = nil
	if closeEngine == nil {
		down, within := n.down, n.closeWithin
		n.mu.Unlock()
		if down != nil && within == 0 {
			<-down
		}
		return
	}
	n.dialsLocked()
	n.endDials()
	down := make(chan struct{})
	n.down = down
	ingress := n.ingress
	n.mu.Unlock()

	go func() {
		defer close(down)
		closeEngine()
		// Once the engine has taken the node's addresses off, and not
		// before. The interface goes first in here, where the filter holds
		// it (ingressGuard.hold). down is closed after it: what waits for
		// the engine (AfterClose) is another node, which needs the filter's
		// lock as well.
		err := ingress.close()
		n.mu.Lock()
		n.closeErr = err
		n.mu.Unlock()
	}()
	awaitDown(down, n.closeWithin, n.tell)
}

// CloseErr is what Close could not undo: the overlay ingress filter left in
// place, which is also said to Options.Warnf. Nil until Close has returned, and
// after one that removed everything.
func (n *Node) CloseErr() error {
	n.mu.Lock()
	defer n.mu.Unlock()
	return n.closeErr
}

// tell says something of a close, where SayClosed has it said.
func (n *Node) tell(format string, args ...any) {
	n.mu.Lock()
	say := n.say
	n.mu.Unlock()
	if say != nil {
		say(format, args...)
	}
}

// AfterClose runs f once the engine that Close closes is down: before it returns
// where the engine is down already or was never closed, and otherwise when it
// is, which may be never. In interface mode the overlay ingress filter is
// removed by then too.
func (n *Node) AfterClose(f func()) {
	n.mu.Lock()
	down := n.down
	n.mu.Unlock()
	if down == nil {
		f()
		return
	}
	afterDown(down, f)
}

// HasNames reports whether this node's network map has an address, under any name,
// in an organization this node is in. NamedGateways may be empty where it has.
func (n *Node) HasNames(ctx context.Context) (bool, error) {
	found, _, err := n.recorded(ctx, func(nm *netmap.NetworkMap) []tailcfg.DNSRecord { return nm.DNS.ExtraRecords })
	if errors.Is(err, ErrNoAddress) {
		return false, nil
	}
	return len(found) > 0, err
}

// NamedGateways is the addresses at which this node's network map names 6net's
// own gateway (platformRecords), in the organizations this node is in, lowest
// first. It is empty where the map names none, and ErrNoAddress where the map
// gives this node no overlay address, and so no organization. DNS supplies
// addresses only, never trust material.
//
// Which organizations those are is told by this node's own addresses in the same
// map: the prefix of each is one organization's (OrgPrefix). So it is known
// before any config document is, and an address to dial each from, where there is
// none yet, is taken from there too.
func (n *Node) NamedGateways(ctx context.Context) ([]netip.Addr, error) {
	gateways, sources, err := n.recorded(ctx, func(nm *netmap.NetworkMap) []tailcfg.DNSRecord {
		return platformRecords(nm.DNS.Domains, nm.DNS.ExtraRecords)
	})
	if err != nil {
		return nil, err
	}

	// A newly granted org can reach the head before the config channel.
	// Bootstrap from the map just as AdoptAddresses does during first join.
	n.mu.Lock()
	defer n.mu.Unlock()
	for _, dst := range gateways {
		org, _ := OrgPrefix(dst)
		if grant, err := SourceFor(n.grants, dst); err != nil || grant.Address != sources[org] {
			grants := make([]Grant, 0, len(sources))
			for _, src := range sources {
				grants = append(grants, Grant{Address: src})
			}
			n.grants = grants
			break
		}
	}
	return gateways, nil
}

// recorded is the addresses in the records that from takes out of this node's
// network map, in the organizations this node is in, lowest first, with this
// node's own address in each of those.
func (n *Node) recorded(ctx context.Context, from func(*netmap.NetworkMap) []tailcfg.DNSRecord) ([]netip.Addr, map[netip.Prefix]netip.Addr, error) {
	if n == nil || n.peerMap == nil {
		return nil, nil, errors.New("tsnode: a node with no network map")
	}
	nm, err := n.peerMap(ctx)
	if err != nil {
		return nil, nil, err
	}
	if nm == nil || !nm.SelfNode.Valid() {
		return nil, nil, errors.New("tsnode: no current network map")
	}
	sources := map[netip.Prefix]netip.Addr{}
	seen := map[netip.Addr]bool{}
	for _, p := range nm.SelfNode.Addresses().All() {
		addr := p.Addr()
		if org, err := OrgPrefix(addr); err == nil && p.IsSingleIP() {
			sources[org] = addr
			seen[addr] = true
		}
	}
	if len(sources) == 0 {
		return nil, nil, ErrNoAddress
	}
	var candidates []netip.Addr
	for _, record := range from(nm) {
		// Head emits untyped DNS records (name + IPv6 address, no type).
		if record.Type != "" && record.Type != "AAAA" {
			continue
		}
		addr, err := netip.ParseAddr(record.Value)
		if err != nil || seen[addr] {
			continue
		}
		org, err := OrgPrefix(addr)
		if err != nil || !sources[org].IsValid() {
			continue
		}
		seen[addr] = true
		candidates = append(candidates, addr)
	}
	slices.SortFunc(candidates, netip.Addr.Compare)
	return candidates, sources, nil
}
