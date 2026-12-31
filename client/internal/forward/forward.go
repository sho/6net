// Package forward carries one server-declared service from this node's own
// overlay address to a Unix socket. Only the gateway may connect. The bytes
// pass through untouched.
//
// `serve --forward` names the kind, which is any word the server takes for a
// kind of service: there is no list here. A Sites guest uses
// `proxy --site-runtime`, with a fixed port and socket. Neither chooses what
// the server marks forwardable. A runner host says in its heartbeat that it
// has a runner (RunnerPort), which declares the service and no more: a person
// approves it before the server marks it. A Sites guest declares nothing, and
// neither does a forward of any other kind: its service is put through the
// server's API.
//
// A forward is one organization's door. A node may have a place in several
// organizations, each with a gateway of its own, and whoever starts the
// program decides who may reach its socket:
//
//   - A forward that names no organization is the home organization's, the
//     one whose gateway the document names under `gateway`.
//   - A forward that names one (`<kind>@<org>=<socket>`, by the
//     organization's id or its slug) is that organization's. The name is
//     read as an id or as a slug by its form, never as both (idWord).
//
// Nothing that stands in another organization is read: not its entries, not
// its gateway. Only the door's own organization's gateway is let in.
//
// The rule: the forward is bound only while the current document carries, in
// the door's organization, exactly one approved, marked entry of the kind
// that names this node's address there, and names that organization's
// gateway inside its prefix; otherwise nothing is bound,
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
	"net"
	"net/netip"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/sho/6net/client/internal/carry"
	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/gateway"
	"github.com/sho/6net/client/internal/listening"
	"github.com/sho/6net/client/internal/parting"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/version"
)

// Kinds is what ForwardKinds answered when `serve --forward` took one kind
// and no other, kept for a program that reads it. Nothing here asks it: a
// forward's kind is any word of the form the server takes (Parse).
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
// connector compiled with ts_omit_peerapiserver, and names no organization:
// a Sites guest has one.
func CheckAllowed(spec Spec) error {
	if spec == (Spec{}) {
		return nil
	}
	if !kindWord(spec.Kind) || (spec.Org != "" && !orgWord(spec.Org)) || !socketPath(spec.Socket) {
		return usage("%s, not %q", wants, spec.String())
	}
	if spec.Kind == KindSiteRuntime {
		if spec.Org != "" {
			return usage("site_runtime names no organization")
		}
		if tsnode.HasPeerAPIServer {
			return usage("site_runtime requires a connector built with ts_omit_peerapiserver")
		}
	}
	return nil
}

// Spec is the kind to forward, the socket to carry it to and, where it names
// one, the organization whose door it is.
type Spec struct {
	Kind   string
	Socket string
	// Org is the one organization this forward is for: its id, or its slug.
	// Empty is the home organization, whichever that is in each document.
	Org string
}

func (s Spec) String() string {
	if s.Org != "" {
		return s.Kind + "@" + s.Org + "=" + s.Socket
	}
	return s.Kind + "=" + s.Socket
}

const wants = "--forward wants <kind>=<socket> or <kind>@<organization>=<socket>, with a kind as the server spells one, " +
	"an organization's id or slug, and an absolute socket path"

// Parse reads `<kind>=<absolute unix socket path>`, or
// `<kind>@<organization>=<absolute unix socket path>`. The kind is any word
// of the form the server takes for one. Every refusal is a usage error, made
// before the node joins anything.
//
// site_runtime is not read here: a Sites guest's forward has a constructor
// of its own (SiteRuntimeFor), which pins its socket.
func Parse(value string) (Spec, error) {
	name, socket, ok := strings.Cut(value, "=")
	kind, org, named := strings.Cut(name, "@")
	if !ok || !kindWord(kind) || (named && !orgWord(org)) || !socketPath(socket) {
		return Spec{}, usage("%s, not %q", wants, value)
	}
	if kind == KindSiteRuntime {
		return Spec{}, usage("--forward does not forward %s: a Sites guest's forward is not started with it", kind)
	}
	return Spec{Kind: kind, Socket: socket, Org: org}, nil
}

// kindWord is the form of a kind's name, as the server holds it: a lower-case
// letter, then at most 31 lower-case letters, digits and underscores.
func kindWord(word string) bool {
	if len(word) < 1 || len(word) > 32 || word[0] < 'a' || word[0] > 'z' {
		return false
	}
	for _, c := range []byte(word) {
		if !(c >= 'a' && c <= 'z') && !(c >= '0' && c <= '9') && c != '_' {
			return false
		}
	}
	return true
}

// orgWord is the form of an organization's slug, which an organization's id
// has too: lower-case letters, digits and hyphens, at most 63, with a letter
// or a digit at each end.
func orgWord(word string) bool {
	if len(word) < 1 || len(word) > 63 || word[0] == '-' || word[len(word)-1] == '-' {
		return false
	}
	for _, c := range []byte(word) {
		if !(c >= 'a' && c <= 'z') && !(c >= '0' && c <= '9') && c != '-' {
			return false
		}
	}
	return true
}

// Announced is what the node's heartbeat says of this forward's door, so that
// the door is declared where the forward is and nowhere else.
//
// orgID is the id of the organization the door is for, as the node's place
// there carries it in the document: the organization named, or the home for a
// forward that names none. It is "" where the place carries no id (a control
// service from before a place did), where what it carries has not the form of
// one, and where the home cannot be told: the door is then announced without
// it.
//
// withheld is why no door is announced at all, or "". The door of a forward
// that names an organization is announced only while the document gives the
// node one place there, at an address of 6net's.
func (f *Forwarder) Announced(document *config.Document) (orgID, withheld string) {
	if document == nil {
		return "", ""
	}
	grant, _, why := f.place(document)
	switch {
	case why != "" && f.Spec.Org != "":
		return "", why
	case why != "" || !idWord(grant.OrgID):
		return "", ""
	}
	return grant.OrgID, ""
}

// idWord is whether a name has the form of an organization's id: thirty-two
// lower-case hexadecimal digits in groups of eight, four, four, four and
// twelve, with a hyphen between.
//
// A forward's name is read one way and never both. A name of this form is an
// id, and is looked for among the ids of the organizations the node has a
// place in and nowhere else; any other name is a slug, and is looked for among
// their slugs and nowhere else. An organization chooses its slug, and a slug
// may have this form, so a name read both ways could be answered by an
// organization that chose another's id as its slug. Such an organization is
// named by its own id and no other way.
func idWord(word string) bool {
	if len(word) != 36 {
		return false
	}
	for i, c := range []byte(word) {
		switch i {
		case 8, 13, 18, 23:
			if c != '-' {
				return false
			}
		default:
			if !(c >= '0' && c <= '9') && !(c >= 'a' && c <= 'f') {
				return false
			}
		}
	}
	return true
}

// socketPath is an absolute, clean path with nothing in it that ends a line.
func socketPath(socket string) bool {
	return filepath.IsAbs(socket) && filepath.Clean(socket) == socket && !strings.ContainsAny(socket, "\x00\r\n")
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

	// Ask is whether a peer's node answers: tsnode.Node.Ask, outside the tests.
	// Without it nobody is waited for when the forwarder is stopped.
	Ask parting.Ask

	// StopWithin is the longest that Stop takes over having the peers hear of it:
	// parting.Limit, when zero.
	StopWithin time.Duration

	// Log is where the forwarder says what it is doing. Nil is silence.
	Log func(format string, args ...any)

	// linger is how long the gateway has once the socket has finished: Linger,
	// when zero.
	linger time.Duration

	// mu orders Apply and Stop.
	mu      sync.Mutex
	current *binding
	// reason is why nothing is bound, as last logged. Empty while bound.
	reason string
}

// target is where the forward listens and who it lets in: this node's own
// address in the door's organization, the service's port, and that
// organization's gateway. No other address: a node with a place in a second
// organization holds an address there too, and the door is not bound on it,
// whatever that organization's policy opens. No other gateway: each
// organization has its own, and another's is a stranger at this door.
//
// A binding has one target for as long as it stands. A document that names
// another, in any part, ends the binding and what is open through it: a
// connection let in as one gateway's is not kept once the gateway is another.
type target struct {
	address netip.Addr
	port    uint16
	gateway netip.Addr
}

// Apply takes one config document and leaves the forward bound where it says,
// or unbound. It says why nothing is bound once, and again only when the
// reason changes, so a node that waits does not log once a poll.
func (f *Forwarder) Apply(ctx context.Context, document *config.Document) {
	f.mu.Lock()
	defer f.mu.Unlock()

	want, reason := f.target(document)
	if f.current != nil && f.current.target != want {
		f.current.stop()
		f.current = nil
	}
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
	f.current = serve(ctx, want, fmt.Sprintf("forward %s: ", f.Spec), ln, f.logf, f.carry)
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

// Stop unbinds and resets every open connection, a few at a time, so that the
// peers hear of it before the node is closed (parting.End). It is what ends a
// binding of a node that stops: the end of Apply's context does not. A node that
// goes on running drops it instead (Drop).
func (f *Forwarder) Stop() {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.current != nil {
		within := f.StopWithin
		if within == 0 {
			within = parting.Limit
		}
		parting.End(f.current.leave(), f.Ask, within)
		f.current.stop()
		f.current = nil
	}
}

// Drop unbinds and resets every open connection at once, and asks nobody. It is
// for a node that goes on running without a document it can use: what the last
// one let in is not held open, and the resets have a node to leave by. Apply
// binds again.
func (f *Forwarder) Drop() {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.current != nil {
		f.current.stop()
		f.current = nil
	}
}

// marked is every entry of this node's own services that is of the kind, in
// the organization, and marked forwardable. Leasable is never read: it is
// other nodes' services. An entry in another organization is not counted,
// whatever it says.
//
// An entry is the organization's by where it is and not by what it is called
// alone: it bears the organization's label and names an address inside the
// organization's prefix. The label is a word the server wrote beside the
// entry; the address is what the organization's own policy governs. elsewhere
// counts the entries that bear the label and name no address inside.
func (f *Forwarder) marked(document *config.Document, grant tsnode.ConfigGrant, prefix netip.Prefix) (marked []config.Service, elsewhere int) {
	for _, service := range document.Services {
		if service.Kind != f.Spec.Kind || !service.Forwardable || service.Org != grant.Org {
			continue
		}
		if address, err := netip.ParseAddr(service.Address); err != nil || !prefix.Contains(address) {
			elsewhere++
			continue
		}
		marked = append(marked, service)
	}
	return marked, elsewhere
}

// place is this node's place in the organization whose door this is, with
// the organization's prefix: the one the forward names, or the home
// organization's. Without one it says why.
//
// The home organization is the one the document's gateway is in. That is
// read off the addresses, so it is the same question of a document from any
// control service: the gateway answers in each organization at an address
// inside that organization's prefix, and `gateway` is the home's.
func (f *Forwarder) place(document *config.Document) (tsnode.ConfigGrant, netip.Prefix, string) {
	if f.Spec.Org != "" {
		// One name, one reading, decided by its form before any document is
		// looked at: see idWord.
		named := func(grant tsnode.ConfigGrant) string { return grant.Org }
		if idWord(f.Spec.Org) {
			named = func(grant tsnode.ConfigGrant) string { return grant.OrgID }
		}
		var found []tsnode.ConfigGrant
		for _, grant := range document.Grants {
			if named(grant) == f.Spec.Org {
				found = append(found, grant)
			}
		}
		switch len(found) {
		case 0:
			return tsnode.ConfigGrant{}, netip.Prefix{}, "this node has no place in " + f.Spec.Org
		case 1:
			prefix, err := prefixOf(found[0].Address)
			if err != nil {
				return found[0], prefix, notOurs(found[0])
			}
			return found[0], prefix, ""
		default:
			// Which of them is meant cannot be told, and a door is bound
			// for one organization.
			return tsnode.ConfigGrant{}, netip.Prefix{}, fmt.Sprintf(
				"this node has %d places that answer to %s, and none is picked: name the organization by its id",
				len(found), f.Spec.Org)
		}
	}

	gateway, err := netip.ParseAddr(document.Gateway.Address)
	var unread *tsnode.ConfigGrant
	for i, grant := range document.Grants {
		prefix, bad := prefixOf(grant.Address)
		if bad != nil {
			if unread == nil {
				unread = &document.Grants[i]
			}
			continue
		}
		if err == nil && prefix.Contains(gateway) {
			return grant, prefix, ""
		}
	}
	if unread != nil {
		// Which organization is home cannot be told while a place's address
		// cannot be read, and a door is bound on no address but one of 6net's.
		return tsnode.ConfigGrant{}, netip.Prefix{}, notOurs(*unread)
	}
	return tsnode.ConfigGrant{}, netip.Prefix{}, fmt.Sprintf("the document's gateway, %q, is in none of the organizations this node has a place in",
		document.Gateway.Address)
}

// prefixOf is the organization's prefix an address of 6net's lies in. One
// address, and one of 6net's: the wildcard would answer at every address the
// node holds, so in each organization it has a place in, and only the
// service's own organization closes the port to its other devices.
func prefixOf(address string) (netip.Prefix, error) {
	parsed, err := netip.ParseAddr(address)
	if err != nil {
		return netip.Prefix{}, err
	}
	return tsnode.OrgPrefix(parsed)
}

func notOurs(grant tsnode.ConfigGrant) string {
	return fmt.Sprintf("the address this node is given in %s, %q, is not one of 6net's, and a door is bound on no other",
		grant.Org, grant.Address)
}

// gatewayOf is where the organization's gateway answers in it: what the
// node's place there says, or, in a document that does not say, the
// document's one gateway where that is this organization's. Otherwise it is
// not known, and a door whose gateway is not known is not bound: there would
// be nobody it could let in, or nobody it could tell from a stranger.
func gatewayOf(document *config.Document, grant tsnode.ConfigGrant, prefix netip.Prefix) (netip.Addr, string) {
	named := grant.GatewayAddress
	if named == "" {
		named = document.Gateway.Address
	}
	gateway, err := netip.ParseAddr(named)
	if err != nil || !prefix.Contains(gateway) {
		if grant.GatewayAddress == "" {
			return netip.Addr{}, "the server names no gateway for " + grant.Org
		}
		return netip.Addr{}, fmt.Sprintf("the gateway the server names for %s, %q, is not inside that organization", grant.Org, named)
	}
	return gateway, ""
}

// target is where the document says to listen and who to let in, or the zero
// target and why nothing is to be bound.
func (f *Forwarder) target(document *config.Document) (target, string) {
	grant, prefix, reason := f.place(document)
	if reason != "" {
		return target{}, reason
	}

	marked, elsewhere := f.marked(document, grant, prefix)
	switch {
	case len(marked) == 0 && elsewhere > 0:
		return target{}, fmt.Sprintf("the %s service does not name this node's address in %s", f.Spec.Kind, grant.Org)
	case len(marked) == 0:
		return target{}, fmt.Sprintf("the server declares no forwardable %s service on this node in %s", f.Spec.Kind, grant.Org)
	case len(marked) > 1:
		return target{}, fmt.Sprintf("the server marks %d forwardable %s services on this node in %s, and none is picked",
			len(marked), f.Spec.Kind, grant.Org)
	}

	service := marked[0]
	if service.State != "approved" {
		return target{}, fmt.Sprintf("the %s service is %s, not approved", f.Spec.Kind, service.State)
	}
	if service.Port < 1 || service.Port > 65535 {
		return target{}, fmt.Sprintf("the %s service's port %d is not a TCP port", f.Spec.Kind, service.Port)
	}

	address := netip.MustParseAddr(grant.Address)
	// marked took only an entry that names an address inside the organization.
	if own, _ := netip.ParseAddr(service.Address); own != address {
		return target{}, fmt.Sprintf("the %s service does not name this node's address in %s", f.Spec.Kind, grant.Org)
	}
	gateway, reason := gatewayOf(document, grant, prefix)
	if reason != "" {
		return target{}, reason
	}

	if service.Kind == KindSiteRuntime {
		trustedSocket := f.SiteRuntimeSocket
		if trustedSocket == "" {
			trustedSocket = DefaultSiteRuntimeSocket
		}
		if !socketPath(trustedSocket) ||
			f.Spec != (Spec{Kind: KindSiteRuntime, Socket: trustedSocket}) || service.Port != SiteRuntimePort {
			return target{}, "site_runtime requires the watchdog socket and port 7471"
		}
	}
	return target{address: address, port: uint16(service.Port), gateway: gateway}, ""
}

func (f *Forwarder) logf(format string, args ...any) {
	if f.Log != nil {
		f.Log(format, args...)
	}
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
	// accepting ends when no more are to be accepted, and unlisten ends it and
	// closes the listener.
	accepting context.Context
	unlisten  func()

	mu sync.Mutex
	// leaving is that no more are taken, and closed that none are carried.
	leaving, closed bool
	// lives is every peer that is open, the oldest first.
	lives []*life
	// conns is every connection that is open, and whether it is carried: what
	// carries it ends it when the binding does.
	conns map[net.Conn]bool
	wg    sync.WaitGroup
}

// life is one peer's connection, from when it is accepted until it is over. ctx
// is what it is carried by, and ends before the binding's where the connection
// is ended alone: that resets both of its sides, or the peer where it has no
// other yet (both, done).
type life struct {
	peer   net.Conn
	ctx    context.Context
	cancel context.CancelFunc
	over   chan struct{}
}

// serve accepts on ln until the binding is stopped, and hands each connection to
// carries. name is what a line about its accepting begins with.
//
// The end of ctx closes the listener and ends no connection, so whoever serves
// has to stop the binding: ctx is the daemon's, and ends as the daemon is told to
// stop, when the peers are still to be told of it a few at a time (Stop).
func serve(ctx context.Context, t target, name string, ln net.Listener, logf func(string, ...any), carries func(context.Context, *binding, net.Conn)) *binding {
	accepting, accepted := context.WithCancel(ctx)
	ctx, cancel := context.WithCancel(context.WithoutCancel(ctx))
	b := &binding{target: t, cancel: cancel, ln: ln, accepting: accepting, conns: map[net.Conn]bool{}}
	b.unlisten = sync.OnceFunc(func() {
		accepted()
		_ = ln.Close()
	})
	context.AfterFunc(accepting, b.unlisten)

	b.wg.Add(1)
	go func() {
		defer b.wg.Done()
		<-ctx.Done()
		b.closeAll()
	}()

	b.wg.Add(1)
	go func() {
		defer b.wg.Done()
		arrivals := listening.Loop{Listener: ln, Done: accepting.Done(), Log: logf, Name: name}
		for {
			peer, err := arrivals.Accept()
			if err != nil {
				return
			}
			l := b.begin(ctx, peer)
			if l == nil {
				carry.Reset(peer)
				return
			}
			b.wg.Add(1)
			go func() {
				defer b.wg.Done()
				defer b.end(l)
				carries(l.ctx, b, peer)
			}()
		}
	}()
	return b
}

// carry lets the gateway in, and nobody else, and then copies. Both checks
// pass before the socket is dialled and before a byte is read from the peer.
func (f *Forwarder) carry(ctx context.Context, b *binding, peer net.Conn) {
	defer b.done(peer)

	if err := f.admit(ctx, b.target.gateway, peer); err != nil {
		f.logf("forward %s: closed %v: %v", f.Spec, peer.RemoteAddr(), err)
		return
	}

	local, err := f.dial(ctx)
	if err != nil {
		// No retry: the gateway's caller asks again, and a runner that is
		// down should be seen to be down.
		f.logf("forward %s: closed %v: the socket did not answer: %v", f.Spec, peer.RemoteAddr(), err)
		return
	}
	b.both(ctx, local, peer, lingerOr(f.linger))
}

// Linger is how long the peer may go on sending once the program on this
// machine has finished sending (carry.Linger).
const Linger = carry.Linger

// lingerOr is d, and Linger when d is not set.
func lingerOr(d time.Duration) time.Duration {
	if d == 0 {
		return Linger
	}
	return d
}

// both carries between a program on this machine and its peer until it is over,
// or ctx, which is the peer's own (life), ends (carry.Both), which closes both.
// Where it has ended by now nothing is carried: the program is reset here, and
// the peer as one that was never carried is (done).
func (b *binding) both(ctx context.Context, local, peer net.Conn, linger time.Duration) {
	b.mu.Lock()
	if b.closed || ctx.Err() != nil {
		b.mu.Unlock()
		carry.Reset(local)
		return
	}
	b.conns[local], b.conns[peer] = true, true
	b.mu.Unlock()
	defer b.untrack(local)

	carry.Both(ctx, local, peer, nil, linger)
}

// admit is the second check after the reach rules: the head attributes the
// connection to the address it came from, and that address is the gateway of
// the door's organization, as the document the door was bound on names it.
// The gateway of another organization this node has a place in is not it.
func (f *Forwarder) admit(ctx context.Context, gateway netip.Addr, peer net.Conn) error {
	remote, err := tsnode.AddrPort(peer.RemoteAddr())
	if err != nil {
		return fmt.Errorf("the peer %q is not an overlay address and port", fmt.Sprint(peer.RemoteAddr()))
	}
	local, err := tsnode.AddrPort(peer.LocalAddr())
	if err != nil {
		return fmt.Errorf("the listener %q is not an overlay address and port", fmt.Sprint(peer.LocalAddr()))
	}

	attributed, err := f.Attribute(ctx, remote, local.Addr())
	if err != nil {
		return err
	}
	if !gateway.IsValid() || attributed != gateway {
		return fmt.Errorf("%s is not the gateway (%s)", attributed, gateway)
	}
	return nil
}

// begin has a peer that was accepted counted, or answers nil where no more are
// taken.
func (b *binding) begin(ctx context.Context, peer net.Conn) *life {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.closed || b.leaving {
		return nil
	}
	l := &life{peer: peer, over: make(chan struct{})}
	l.ctx, l.cancel = context.WithCancel(ctx)
	b.conns[peer] = false
	b.lives = append(b.lives, l)
	return l
}

// end says that a peer's connection is over, and has been closed.
func (b *binding) end(l *life) {
	l.cancel()
	b.mu.Lock()
	defer b.mu.Unlock()
	if at := slices.Index(b.lives, l); at >= 0 {
		b.lives = slices.Delete(b.lives, at, at+1)
	}
	close(l.over)
}

// leave closes the listener and takes no more, and is every connection there is,
// for whoever ends them (parting.End). They are carried until then.
func (b *binding) leave() []parting.Conn {
	b.unlisten()
	b.mu.Lock()
	defer b.mu.Unlock()
	b.leaving = true
	open := make([]parting.Conn, 0, len(b.lives))
	for _, l := range b.lives {
		// One with no address of 6net's is with nobody who can be asked.
		local, _ := tsnode.AddrPort(l.peer.LocalAddr())
		far, _ := tsnode.AddrPort(l.peer.RemoteAddr())
		open = append(open, parting.Conn{
			Local: local.Addr(), Far: far.Addr(),
			Cut: l.cancel, Over: l.over,
		})
	}
	return open
}

func (b *binding) untrack(conn net.Conn) {
	b.mu.Lock()
	defer b.mu.Unlock()
	delete(b.conns, conn)
}

// done is the end of a peer's connection. One that was carried is closed
// already, by what carried it. One that was not is reset, whether it was turned
// away or the binding is over: nobody said anything to it, and the end of a
// stream would read as an answer that is empty and whole.
func (b *binding) done(peer net.Conn) {
	b.mu.Lock()
	carried := b.conns[peer]
	delete(b.conns, peer)
	b.mu.Unlock()
	if !carried {
		carry.Reset(peer)
	}
}

// closeAll closes the listener and resets every connection that is not carried
// yet.
func (b *binding) closeAll() {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.closed = true
	b.unlisten()
	for conn, carried := range b.conns {
		if !carried {
			carry.Reset(conn)
		}
	}
}

// stop closes the listener, ends every connection at once, and waits for them.
func (b *binding) stop() {
	b.cancel()
	b.wg.Wait()
}

func usage(format string, args ...any) error {
	return exitcodes.Wrap(exitcodes.Usage, fmt.Errorf(format, args...))
}
