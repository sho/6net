// Package forward carries one server-declared service from this node's own
// overlay address to a Unix socket. Only the gateway may connect. The bytes
// pass through untouched.
//
// A runner host uses `serve --forward`, limited to Kinds. A Sites guest uses
// `proxy --site-runtime`, with a fixed port and socket. Neither chooses what
// the server marks forwardable. A runner host says in its heartbeat that it
// has a runner (RunnerPort), which declares the service and no more: a person
// approves it before the server marks it. A Sites guest declares nothing.
//
// The rule: the forward is bound only while the current document carries
// exactly one approved, marked entry of the kind; otherwise nothing is bound,
// the node beats offering nothing, and it waits. No document ends the process:
// a start is not special. A node may start, or restart, while the entry is
// absent, whatever makes the server declare it, and a supervisor does not
// restart an exit 2. The first heartbeat also waits for the first document to
// be applied, so a node that exited on it would never be heard at all.
//
// Below the server's capver floor the node takes on nothing new: a binding
// whose target is unchanged is kept, and nothing else is bound.
package forward

import (
	"context"
	"fmt"
	"io"
	"net"
	"net/netip"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/gateway"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/version"
)

// Kinds is every service kind accepted by `serve --forward`. It is a positive
// list: a kind the server marks but that is not here is still refused.
var Kinds = []string{KindRunner}

const (
	// KindRunner is the service kind of a machine that runs computers.
	KindRunner = "vmrunner"

	// RunnerPort is the overlay port a runner host advertises its runner on.
	// The server's own configured runners are declared on the same port.
	RunnerPort = 7470
)

// DialTimeout bounds the dial to the socket. A runner that is down answers at
// once; one that does not answer within this is treated as down too.
const DialTimeout = 5 * time.Second

const (
	// KindSiteRuntime is the service kind used by Sites guest forwarding.
	KindSiteRuntime = "site_runtime"

	// DefaultSiteRuntimeSocket is the default Unix socket path for site_runtime
	// when a consumer does not configure a product-specific watchdog socket.
	DefaultSiteRuntimeSocket = "/run/6net-sites/http.sock"

	// SiteRuntimePort is the fixed overlay port required for site_runtime.
	SiteRuntimePort = 7471
)

// SiteRuntime is the default forward for a Sites guest proxy.
func SiteRuntime() Spec {
	return Spec{Kind: KindSiteRuntime, Socket: DefaultSiteRuntimeSocket}
}

// SiteRuntimeFor constructs a site_runtime Spec pinned to socket (or
// DefaultSiteRuntimeSocket when socket is empty). The socket path must be
// absolute, clean, and free of control characters.
func SiteRuntimeFor(socket string) (Spec, error) {
	if socket == "" {
		socket = DefaultSiteRuntimeSocket
	}
	if !filepath.IsAbs(socket) || filepath.Clean(socket) != socket || strings.ContainsAny(socket, "\x00\r\n") {
		return Spec{}, usage("site_runtime socket must be an absolute clean path, not %q", socket)
	}
	return Spec{Kind: KindSiteRuntime, Socket: socket}, nil
}

// CheckAllowed verifies that spec is well-formed and permitted by this binary's
// build profile. A zero Spec is always allowed. KindSiteRuntime requires a
// connector compiled with ts_omit_peerapiserver.
func CheckAllowed(spec Spec) error {
	if spec == (Spec{}) {
		return nil
	}
	if spec.Kind == "" || !filepath.IsAbs(spec.Socket) || filepath.Clean(spec.Socket) != spec.Socket || strings.ContainsAny(spec.Socket, "\x00\r\n") {
		return usage("--forward wants <kind>=<socket>, with an absolute socket path, not %q", spec.String())
	}
	if spec.Kind == KindSiteRuntime {
		if tsnode.HasPeerAPIServer {
			return usage("site_runtime requires a connector built with ts_omit_peerapiserver")
		}
		return nil
	}
	if !slices.Contains(Kinds, spec.Kind) {
		return usage("--forward forwards only %s, not %q", strings.Join(Kinds, ", "), spec.Kind)
	}
	return nil
}

// Spec is the kind to forward and the socket to carry it to.
type Spec struct {
	Kind   string
	Socket string
}

func (s Spec) String() string { return s.Kind + "=" + s.Socket }

// Parse reads `<kind>=<absolute unix socket path>`. Every refusal is a usage
// error, made before the node joins anything.
func Parse(value string) (Spec, error) {
	kind, socket, ok := strings.Cut(value, "=")
	if !ok || kind == "" || !filepath.IsAbs(socket) || filepath.Clean(socket) != socket {
		return Spec{}, usage("--forward wants <kind>=<socket>, with an absolute socket path, not %q", value)
	}
	if !slices.Contains(Kinds, kind) {
		return Spec{}, usage("--forward forwards only %s, not %q", strings.Join(Kinds, ", "), kind)
	}
	return Spec{Kind: kind, Socket: socket}, nil
}

// Forwarder carries one Spec. Apply every config document to it, and the
// current one again on an unchanged poll; it binds, rebinds and unbinds as the
// documents say.
type Forwarder struct {
	Spec Spec

	// SiteRuntimeSocket is the single trusted Unix socket path permitted when
	// Spec.Kind is KindSiteRuntime. Empty defaults to DefaultSiteRuntimeSocket.
	// Config documents can never select or redirect this socket.
	SiteRuntimeSocket string

	// Listen binds one explicit listener on this node's overlay address.
	// tsnode.Node.Listen, outside the tests.
	Listen func(addr netip.Addr, port uint16) (net.Listener, error)

	// Attribute is who a connection came from: gateway.Attributor over
	// tsnode.Node.WhoIs, outside the tests.
	Attribute gateway.Attribute

	// Dial reaches the socket. A unix dial bounded by DialTimeout when nil.
	Dial func(ctx context.Context, socket string) (net.Conn, error)

	// Log is where the forwarder says what it is doing. Nil is silence.
	Log func(format string, args ...any)

	// linger is how long the gateway has once the socket has finished: Linger,
	// when zero.
	linger time.Duration

	// mu orders Apply and Stop. The gateway has its own atomic, because a
	// connection reads it while Apply, holding mu, waits for connections.
	mu      sync.Mutex
	current *binding
	// reason is why nothing is bound, as last logged. Empty while bound.
	reason  string
	gateway atomic.Pointer[netip.Addr]
}

// target is where the forward listens: this node's own address in the
// service's organization, and the service's port. No other address: a node
// with a place in a second organization holds an address there too, and the
// door is not bound on it, whatever that organization's policy opens.
type target struct {
	address netip.Addr
	port    uint16
}

// Apply takes one config document and leaves the forward bound where it says,
// or unbound. It says why nothing is bound once, and again only when the
// reason changes, so a node that waits does not log once a poll.
func (f *Forwarder) Apply(ctx context.Context, document *config.Document) {
	f.mu.Lock()
	defer f.mu.Unlock()

	gateway, _ := netip.ParseAddr(document.Gateway.Address)
	want, reason := f.target(document, gateway)
	// A Sites gateway change also withdraws its open connections. Never
	// publish a new org's gateway to the old org's listener.
	changedGateway := f.Spec.Kind == KindSiteRuntime && f.currentGateway() != gateway
	if f.current != nil && (f.current.target != want || changedGateway) {
		f.current.stop()
		f.current = nil
	}
	f.gateway.Store(&gateway)
	if f.current != nil {
		return
	}
	if want == (target{}) {
		f.wait(reason)
		return
	}

	if document.CapverFloor > version.NodeCapver {
		f.wait("this connector is below the server's capver floor and takes on nothing new")
		return
	}

	ln, err := f.Listen(want.address, want.port)
	if err != nil {
		// The next poll tries again, on the same document if it is unchanged.
		f.wait(fmt.Sprintf("could not bind [%s]:%d: %v", want.address, want.port, err))
		return
	}
	f.current = serve(ctx, want, ln, f.carry)
	f.reason = ""
	f.logf("forward %s: serving [%s]:%d", f.Spec, want.address, want.port)
}

// wait records why nothing is bound, and says so if that is news.
func (f *Forwarder) wait(reason string) {
	if reason == f.reason {
		return
	}
	f.reason = reason
	f.logf("forward %s: nothing bound, %s", f.Spec, reason)
}

// Stop unbinds and closes every open connection.
func (f *Forwarder) Stop() {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.current != nil {
		f.current.stop()
		f.current = nil
	}
}

// marked is every entry of this node's own services that is of the kind and
// marked forwardable. Leasable is never read: it is other nodes' services.
func (f *Forwarder) marked(document *config.Document) []config.Service {
	var marked []config.Service
	for _, service := range document.Services {
		if service.Kind == f.Spec.Kind && service.Forwardable {
			marked = append(marked, service)
		}
	}
	return marked
}

// target is where the document says to listen, or the zero target and why
// nothing is to be bound.
func (f *Forwarder) target(document *config.Document, gateway netip.Addr) (target, string) {
	marked := f.marked(document)
	switch {
	case len(marked) == 0:
		return target{}, "the server declares no forwardable " + f.Spec.Kind + " service on this node"
	case len(marked) > 1:
		return target{}, fmt.Sprintf("the server marks %d forwardable %s services on this node, and none is picked",
			len(marked), f.Spec.Kind)
	}

	service := marked[0]
	if service.State != "approved" {
		return target{}, fmt.Sprintf("the %s service is %s, not approved", f.Spec.Kind, service.State)
	}
	if service.Port < 1 || service.Port > 65535 {
		return target{}, fmt.Sprintf("the %s service's port %d is not a TCP port", f.Spec.Kind, service.Port)
	}

	for _, grant := range document.Grants {
		if grant.Org != service.Org {
			continue
		}
		address, err := netip.ParseAddr(grant.Address)
		if err != nil {
			continue
		}
		// One address, and one of 6net's. The wildcard would answer at every
		// address the node holds, so in each organization it has a place in,
		// and only the service's own organization closes the port to its
		// other devices.
		if _, err := tsnode.OrgPrefix(address); err != nil {
			return target{}, fmt.Sprintf("the address this node is given in %s, %q, is not one of 6net's, and a door is bound on no other",
				service.Org, grant.Address)
		}
		if service.Kind == KindSiteRuntime {
			trustedSocket := f.SiteRuntimeSocket
			if trustedSocket == "" {
				trustedSocket = DefaultSiteRuntimeSocket
			}
			if !filepath.IsAbs(trustedSocket) || filepath.Clean(trustedSocket) != trustedSocket ||
				strings.ContainsAny(trustedSocket, "\x00\r\n") ||
				f.Spec != (Spec{Kind: KindSiteRuntime, Socket: trustedSocket}) || service.Port != SiteRuntimePort {
				return target{}, "site_runtime requires the watchdog socket and port 7471"
			}
			own, err := netip.ParseAddr(service.Address)
			if err != nil || own != address {
				return target{}, "site_runtime does not name this node's address in its organization"
			}
			prefix, err := tsnode.OrgPrefix(address)
			if err != nil || !prefix.Contains(gateway) {
				return target{}, "site_runtime has no gateway in its organization"
			}
		}
		return target{address: address, port: uint16(service.Port)}, ""
	}
	return target{}, "this node holds no address in the service's organization " + service.Org
}

func (f *Forwarder) logf(format string, args ...any) {
	if f.Log != nil {
		f.Log(format, args...)
	}
}

func (f *Forwarder) currentGateway() netip.Addr {
	if gateway := f.gateway.Load(); gateway != nil {
		return *gateway
	}
	return netip.Addr{}
}

func (f *Forwarder) dial(ctx context.Context) (net.Conn, error) {
	if f.Dial != nil {
		return f.Dial(ctx, f.Spec.Socket)
	}
	return dialUnix(ctx, f.Spec.Socket)
}

// dialUnix is the real dial: the socket, bounded by DialTimeout.
func dialUnix(ctx context.Context, socket string) (net.Conn, error) {
	return (&net.Dialer{Timeout: DialTimeout}).DialContext(ctx, "unix", socket)
}

// binding is one bound listener and every connection open through it.
type binding struct {
	target target
	cancel context.CancelFunc
	ln     net.Listener

	mu     sync.Mutex
	closed bool
	conns  map[net.Conn]struct{}
	wg     sync.WaitGroup
}

// serve accepts on ln until ctx ends or the binding is stopped, and hands each
// connection to carry.
func serve(ctx context.Context, t target, ln net.Listener, carry func(context.Context, *binding, net.Conn)) *binding {
	ctx, cancel := context.WithCancel(ctx)
	b := &binding{target: t, cancel: cancel, ln: ln, conns: map[net.Conn]struct{}{}}

	b.wg.Add(1)
	go func() {
		defer b.wg.Done()
		<-ctx.Done()
		b.closeAll()
	}()

	b.wg.Add(1)
	go func() {
		defer b.wg.Done()
		for {
			peer, err := ln.Accept()
			if err != nil {
				return
			}
			if !b.track(peer) {
				_ = peer.Close()
				return
			}
			b.wg.Add(1)
			go func() {
				defer b.wg.Done()
				carry(ctx, b, peer)
			}()
		}
	}()
	return b
}

// carry lets the gateway in, and nobody else, and then copies. Both checks
// pass before the socket is dialled and before a byte is read from the peer.
func (f *Forwarder) carry(ctx context.Context, b *binding, peer net.Conn) {
	defer b.untrack(peer)
	defer peer.Close()

	if err := f.admit(ctx, peer); err != nil {
		f.logf("forward %s: closed %s: %v", f.Spec, peer.RemoteAddr(), err)
		return
	}

	local, err := f.dial(ctx)
	if err != nil {
		// No retry: the gateway's caller asks again, and a runner that is
		// down should be seen to be down.
		f.logf("forward %s: closed %s: the socket did not answer: %v", f.Spec, peer.RemoteAddr(), err)
		return
	}
	if !b.track(local) {
		_ = local.Close()
		return
	}
	defer b.untrack(local)
	defer local.Close()

	both(local, peer, lingerOr(f.linger))
}

// Linger is how long the peer may go on sending once the program on this
// machine has finished sending. Then the connection is closed, whatever the
// peer is doing.
//
// What is owed after the program's last byte is what the peer had still to
// send when it heard that: the end of a reply, its own goodbye. Thirty seconds
// carries that over a relayed path that loses packets (four retransmissions
// take fifteen). It is not minutes, because a peer that says nothing and
// never closes would otherwise keep its connection for as long as it liked
// after the program had hung up on it, and a program's own time limits, sshd's
// two minutes to log in for one, would end nothing.
const Linger = 30 * time.Second

// lingerOr is d, and Linger when d is not set.
func lingerOr(d time.Duration) time.Duration {
	if d == 0 {
		return Linger
	}
	return d
}

// both copies each way until both sides have finished, and then closes both.
//
// A side that has sent all it has to send, and says so by closing its sending
// half, is still owed the reply: `ssh host command < file` and a request sent
// with `nc -N` both work that way. So when one direction ends cleanly only
// that direction is ended on the other connection, and the other direction
// goes on until it ends too. A direction that ends with an error, or on a
// connection that cannot end one direction alone, ends both at once.
//
// The two sides are not held to the same thing. The program on this machine
// may take as long as it likes over its reply once the peer has finished: it
// is this machine's own, and it has its own limits. The peer has linger, and
// no longer, once the program has finished: a program that has hung up looks
// the same from here as one that has only finished sending, and a peer that
// then says nothing would keep the connection for ever.
func both(local, peer net.Conn, linger time.Duration) {
	peerDone := make(chan struct{})
	var wg sync.WaitGroup
	wg.Add(2)
	go func() {
		defer wg.Done()
		defer close(peerDone)
		one(local, peer)
	}()
	go func() {
		defer wg.Done()
		one(peer, local)
		timer := time.NewTimer(linger)
		defer timer.Stop()
		select {
		case <-peerDone:
		case <-timer.C:
			_ = local.Close()
			_ = peer.Close()
		}
	}()
	wg.Wait()
	_ = local.Close()
	_ = peer.Close()
}

// one copies from src to dst until src has no more, and passes that on to
// dst.
func one(dst, src net.Conn) {
	_, err := io.Copy(dst, src)
	if half, ok := dst.(interface{ CloseWrite() error }); ok && err == nil && half.CloseWrite() == nil {
		return
	}
	_ = dst.Close()
	_ = src.Close()
}

// admit is the second check after the reach rules: the head attributes the
// connection to the address it came from, and that address is the organization's
// gateway's, as the current document names it.
func (f *Forwarder) admit(ctx context.Context, peer net.Conn) error {
	remote, err := netip.ParseAddrPort(peer.RemoteAddr().String())
	if err != nil {
		return fmt.Errorf("the peer %q is not an overlay address and port", peer.RemoteAddr())
	}
	local, err := netip.ParseAddrPort(peer.LocalAddr().String())
	if err != nil {
		return fmt.Errorf("the listener %q is not an overlay address and port", peer.LocalAddr())
	}

	attributed, err := f.Attribute(ctx, remote, local.Addr())
	if err != nil {
		return err
	}
	gateway := f.currentGateway()
	if !gateway.IsValid() || attributed != gateway {
		return fmt.Errorf("%s is not the gateway (%s)", attributed, gateway)
	}
	return nil
}

func (b *binding) track(conn net.Conn) bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.closed {
		return false
	}
	b.conns[conn] = struct{}{}
	return true
}

func (b *binding) untrack(conn net.Conn) {
	b.mu.Lock()
	defer b.mu.Unlock()
	delete(b.conns, conn)
}

func (b *binding) closeAll() {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.closed = true
	_ = b.ln.Close()
	for conn := range b.conns {
		_ = conn.Close()
	}
}

// stop closes the listener and every connection, and waits for them.
func (b *binding) stop() {
	b.cancel()
	b.wg.Wait()
}

func usage(format string, args ...any) error {
	return exitcodes.Wrap(exitcodes.Usage, fmt.Errorf(format, args...))
}
