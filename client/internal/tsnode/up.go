package tsnode

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/sho/6net/client/internal/product"

	"tailscale.com/feature/buildfeatures"
	"tailscale.com/ipn"
	"tailscale.com/ipn/ipnlocal"
	"tailscale.com/ipn/ipnstate"
	"tailscale.com/tsnet"
)

// HasPeerAPIServer reports whether the overlay can open its own PeerAPI listener.
const HasPeerAPIServer = buildfeatures.HasPeerAPIServer

// ErrRejoinRefused is what a rejoin gets when the head no longer holds the
// identity this node came back on.
//
// It is a sentinel because the answer is neither "try again" nor "look at the
// log": the state directory is worthless and only a person can replace it. The
// message is the whole of what an operator gets — the process exits and the
// unit stops — so it says the remedy and not just the fault.
var ErrRejoinRefused = errors.New(
	"the head no longer holds this node's identity, so it answered the rejoin by asking for " +
		"an interactive login — and this node only ever registers with a pre-auth key, so " +
		"the saved identity is stale. Re-enrol with fresh material after revoking the device.",
)

// ErrNoIdentity is what Up says when a node has nothing to present: no auth
// key and no state a previous join persisted. A phone reads it as "pair this
// phone again", which is why it is a sentinel and not only
// a sentence. No packet has been sent when it is returned.
var ErrNoIdentity = errors.New("there is no identity to present")

// Options are what it takes to bring one node up on an org overlay.
//
// They are tsnet's own fields, named here so that nothing outside this package
// has to import tsnet to say them.
type Options struct {
	Product product.ProductConfig
	// ControlURL is the head. AuthKey is the single-use pre-auth key
	// 6net minted for this enrollment; it expires in ten minutes.
	//
	// AuthKey is empty on a REJOIN, and that is not a mistake: a node that has
	// been up for a week has nothing left to present, and needs nothing —
	// tsnet re-presents the node key it persisted in Dir. See Up.
	ControlURL string
	AuthKey    string

	// Hostname is what the head records for this node. 6net owns the
	// node's DNS name and composes it from the grant's label,
	// so this is an identity for an operator to read, not a name to resolve.
	Hostname string

	// Dir is where tsnet keeps its own state — the node key, the netmap. It
	// is not the connector's state directory and must not be shared with it:
	// one is ours to write and the other is the library's.
	Dir string

	// Ephemeral is true for a case node: the head forgets it when
	// it goes, so a finished case leaves nothing behind to revoke.
	Ephemeral bool

	// Interface puts the overlay on a real network interface: a TUN, the OS
	// router and the OS DNS configurator, so every program on the machine
	// reaches the overlay and resolves its names. It needs root, and Up
	// refuses without it (ErrNeedsRoot). False is userspace mode — tsnet over
	// a netstack, reachable only from inside this process. See upInterface.
	Interface bool

	// NoAddress, where it is set, makes a node the head gives no overlay
	// address wait for one instead of failing with ErrNoAddress. It is called
	// each time the engine is found running with no address, to say so and to
	// wait before the next look, and answers false to give up. The engine
	// stays up between looks, so the wait costs the head the one poll a
	// running node holds and nothing more: each look is local.
	//
	// It is asked in userspace mode only. Interface mode comes up without an
	// address, and whoever asks it for its addresses does the waiting.
	NoAddress func(ctx context.Context) bool

	// LeaveWithdrawnOpen leaves a connection that is open when access to it
	// is withdrawn as it is, which is what every release before this one did.
	// By default the node closes it (standing.go). It is the way back for
	// whoever embeds the node and cannot replace the binary quickly.
	LeaveWithdrawnOpen bool

	// Logf is where tsnet's own chatter goes. Nil is silence, which is what a
	// connector wants unless someone asked for the noise. The library calls it on
	// goroutines of its own too, where a panic of it ends the process.
	Logf func(format string, args ...any)

	// Warnf is where the node says what an operator has to read, and what
	// must not be dropped with the chatter: today, the overlay ingress
	// filter missing, found changed, or put back (ingress.go). Nil is the
	// process's standard logger, not silence.
	//
	// Up also says here that it no longer waits for the engine of a node it gave
	// up on. Where this is nil, that one sentence goes to Logf instead.
	Warnf func(format string, args ...any)

	// RanOnInterface says this node last came up in interface mode, so it
	// may be a machine that is reached only over the overlay. It is the one
	// case in which a node starts where the overlay ingress filter cannot be
	// installed (ingress.go). The caller knows it from what the daemon wrote
	// down (state.Store.RanOnInterface); one that does not know says false,
	// and such a start is then refused.
	RanOnInterface bool

	// LastMode is what RanOnInterface was decided on, in words: what was
	// looked for and what was found. A refusal for want of that evidence
	// repeats it.
	LastMode string

	// RequireIngressFilter refuses every start in interface mode where the
	// overlay ingress filter cannot be installed, RanOnInterface or not. For
	// a node that has joined the refusal is ErrIngressFilterAwaited too: it
	// is to be started again.
	RequireIngressFilter bool

	// AllowUnfilteredInterface starts a node that has joined in interface
	// mode where the overlay ingress filter cannot be installed, whatever
	// is known of how it last ran, with the warning RanOnInterface gets. It
	// is for an operator whose node did run in interface mode and left no
	// record of it. Nothing sets it but a person; with RequireIngressFilter
	// it is refused.
	AllowUnfilteredInterface bool
}

// stateFile is what tsnet writes the node key into, under Options.Dir.
//
// tsnet.Server.Start builds it as filepath.Join(rootPath, "tailscaled.state")
// when no Store was given (tsnet/tsnet.go:917), and rootPath is Dir
// (tsnet/tsnet.go:800). Naming the library's file here is a coupling, but the
// alternative — a node that cannot tell a first join from a rejoin — is worse.
const stateFile = "tailscaled.state"

// hasState reports whether dir already holds the identity a previous join
// earned: the node key tsnet can re-present, which is what makes an empty auth
// key sound.
//
// An empty file is no state. tsnet creates it before it has anything to put in
// it, so a first join that died halfway leaves a file and no identity, and a
// node reading that as "already enrolled" would come up asking for a login
// nobody is going to give it.
func hasState(dir string) bool {
	if dir == "" {
		return false
	}
	info, err := os.Stat(filepath.Join(dir, stateFile))
	return err == nil && info.Mode().IsRegular() && info.Size() > 0
}

// forgetNetmap removes the netmap the library cached under dir on an earlier
// run, and nothing else: the node key is in stateFile, beside it.
//
// ipnlocal.LocalBackend.Start reads that cache before it has spoken to the head,
// and goes to Running on it. Up would then answer with the addresses this node
// used to hold, even if the head has since removed it. Up's promise is a netmap
// from the head, so there must be none to find.
//
// The cache is meant for a head that asks for it (tailcfg's
// NodeAttrCacheNetworkMaps), and ours does not. The library writes one anyway,
// without peers, when it picks a home DERP (LocalBackend.onHomeDERPUpdateLocked),
// and only the next full netmap removes it. TS_USE_CACHED_NETMAP would turn the
// cache off, but for the whole process, which may not be ours.
func forgetNetmap(dir string) error {
	if dir == "" {
		return nil
	}
	// Every step is taken inside dir and follows no symbolic link: interface
	// mode runs this as root, and a link here could point anywhere.
	root, err := os.OpenRoot(dir)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	} else if err != nil {
		return fmt.Errorf("tsnode: the cached netmap: %w", err)
	}
	defer root.Close()

	// A linked directory on the way to the cache is refused, not skipped: the
	// library would follow it, and start on what is at the other end.
	notLinked := func(name string) error {
		info, err := root.Lstat(name)
		if err != nil {
			return err
		}
		if info.Mode()&os.ModeSymlink != 0 {
			return fmt.Errorf("tsnode: %s is a symbolic link, and the cached netmap is looked for "+
				"through it; remove it", filepath.Join(dir, name))
		}
		return nil
	}
	const profiles = "profile-data"
	if err := notLinked(profiles); errors.Is(err, os.ErrNotExist) {
		return nil
	} else if err != nil {
		return err
	}
	f, err := root.Open(profiles)
	if err != nil {
		return fmt.Errorf("tsnode: the cached netmap: %w", err)
	}
	entries, err := f.ReadDir(-1)
	f.Close()
	if err != nil {
		return fmt.Errorf("tsnode: the cached netmap: %w", err)
	}
	for _, profile := range entries {
		name := filepath.Join(profiles, profile.Name())
		if profile.Type()&os.ModeSymlink != 0 {
			return notLinked(name)
		}
		if !profile.IsDir() {
			continue
		}
		cache := filepath.Join(name, "netmap-cache")
		info, err := root.Lstat(cache)
		switch {
		case errors.Is(err, os.ErrNotExist):
			continue
		case err != nil:
		case info.Mode()&os.ModeSymlink != 0:
			err = root.Remove(cache) // the link, and not what it points at
		default:
			err = root.RemoveAll(cache)
		}
		if err != nil {
			return fmt.Errorf("tsnode: the cached netmap: %w", err)
		}
	}
	return nil
}

// Up brings a node up on the overlay and waits for its netmap.
//
// The tsnet.Server it builds belongs to the returned Node, so Close shuts down
// the whole thing — unlike a Node built by New around a server the caller
// already owns.
//
// An auth key is a FIRST JOIN's requirement and not a node's. tsnet ignores it
// once its state directory holds a node key ("If the node is already enrolled
// (state found in Server.Store), the auth key is ignored" — tsnet/tsnet.go:74),
// and the pre-auth key a server joined on expired ten minutes later, so a
// server that survives a reboot has to come back on Dir alone. What Up refuses
// is the one case that cannot work: nothing to present and nothing persisted.
//
// A rejoin the head REFUSES is the second thing Up refuses, and it has to do
// that itself: tsnet reads a backend asking for a login as a state to keep
// waiting in ("TODO: in the future, return an error on ipn.NeedsLogin" —
// tsnet/tsnet.go:589), so a node whose key the head has forgotten blocks in
// there forever, printing an auth URL every five seconds. See watchForLogin.
//
// opts.Interface takes the other way up, upInterface; everything above holds
// for it too.
//
// A node in userspace mode that Up gives up on is closed as Close closes one: Up
// returns after CloseLimit more whether the engine is down or not, and says so in
// the same words. What is left then is what Close leaves, and it is still at work in
// opts.Dir. AfterFailed, given the error, is for what must not be given to another
// node before it has gone. Interface mode returns once what it did to the machine is
// undone, however long that takes.
//
// A panic that passes through Up, as one of a function in opts, reaches the caller as
// it was. What there is of the engine is closed before that in the same way, and in
// interface mode what was done to the machine is undone, each waited for no longer
// than CloseLimit. A panic that comes while the engine is being made may leave
// goroutines of it that nothing closes. A panic does not say, as an error does
// (AfterFailed), that an engine is still closing: AfterClosing is for what must not be
// given to another node before that one has gone.
func Up(ctx context.Context, opts Options) (*Node, error) {
	quietLibrary()
	node, err := up(ctx, opts)
	if err != nil {
		return nil, err
	}
	// Either way up, and before anybody has the node.
	node.say = opts.Logf
	node.holdToRules(opts)
	return node, nil
}

// interfaceUp is upInterface, where a test can stand in for it: the real one
// needs root and a TUN.
var interfaceUp = upInterface

// up is Up, with the node not yet holding its connections to its rules.
func up(ctx context.Context, opts Options) (made *Node, reterr error) {
	if opts.Interface {
		return interfaceUp(ctx, opts)
	}
	if err := checkJoin(opts); err != nil {
		return nil, err
	}
	if err := forgetNetmap(opts.Dir); err != nil {
		return nil, err
	}

	revoked := newRevocation()
	srv := &tsnet.Server{
		ControlURL: opts.ControlURL,
		AuthKey:    opts.AuthKey,
		Hostname:   opts.Hostname,
		Dir:        opts.Dir,
		Ephemeral:  opts.Ephemeral,
		Logf:       revoked.watch(opts.Logf),
		UserLogf:   opts.Logf,
	}

	// Said where an operator reads it, as a node that came up has it said
	// (SayClosed), where the caller gave such a place, and otherwise where the
	// node would have said it of its own close.
	say := opts.Warnf
	if say == nil {
		say = opts.Logf
	}
	closes := closeServer
	var down <-chan struct{}
	closeNow := func() { down = giveUpIn(opts.Dir, func() { closes(srv) }, CloseLimit, say) }
	defer func() {
		if made == nil && reterr == nil {
			// A panic is passing, as of the caller's own NoAddress. Nobody else has
			// the server.
			closeNow()
		}
		reterr = whileClosing(reterr, down)
	}()

	if err := startOwn(srv); err != nil {
		closeNow()
		return nil, fmt.Errorf("tsnode: joining %s: %w", opts.ControlURL, err)
	}

	// The watcher's context, and the one Up itself waits on, so that seeing a
	// login request is enough to end the wait. So is a head that takes the
	// registration and then holds no such node.
	ctx, stop := untilClosed(ctx, revoked.ch)
	cancel := func() { stop(nil) }
	defer cancel()
	// The watcher below is a request the node makes of itself, and a close waits
	// for those: it is ended first.
	giveUp := func() {
		cancel()
		closeNow()
	}

	// Armed on a REJOIN only. On a first join the backend passes through
	// NeedsLogin briefly while the auth key is presented (tsnet says so itself
	// at tsnet/tsnet.go:592), so a watcher armed there would refuse every good
	// join. A rejoin presents no key and has no such moment: a backend asking
	// for a login is the head saying it does not know this node.
	var refused <-chan struct{}
	if opts.AuthKey == "" {
		watched, err := watchForLogin(ctx, srv, cancel)
		if err != nil {
			giveUp()
			return nil, fmt.Errorf("tsnode: joining %s: %w", opts.ControlURL, err)
		}
		refused = watched
	}

	// Up blocks until the node is Running and the netmap has arrived, which is
	// exactly the point at which its addresses are known.
	_, err := srv.Up(ctx)
	// A node that waits for an address asks again. The library's Up has
	// started the engine and left it running, so asking again reads what the
	// engine holds now and sends the head nothing.
	for opts.NoAddress != nil && err != nil && err.Error() == upWithNoAddress {
		if !opts.NoAddress(ctx) {
			break
		}
		_, err = srv.Up(ctx)
	}
	if err != nil {
		giveUp()

		// The channel is closed before the context is cancelled, so an Up that
		// ended because of the watcher always finds it closed here.
		select {
		case <-refused:
			return nil, fmt.Errorf(
				"tsnode: rejoining %s from %q: %w", opts.ControlURL, opts.Dir, ErrRejoinRefused,
			)
		default:
		}
		if revoked.raised() {
			return nil, fmt.Errorf("tsnode: joining %s: %w", opts.ControlURL, ErrNodeRevoked)
		}
		// The library ends Up itself when the netmap it came up on gives the
		// node no address, before AdoptAddresses could say so.
		if err.Error() == upWithNoAddress {
			return nil, fmt.Errorf("tsnode: joining %s: %w", opts.ControlURL, ErrNoAddress)
		}

		return nil, fmt.Errorf("tsnode: joining %s: %w", opts.ControlURL, err)
	}

	if netDebugWanted(os.LookupEnv, opts.Product.Resolve().NetDebugEnv) {
		if conn, ok := srv.Sys().MagicSock.GetOK(); ok {
			conn.SetDebugLoggingEnabled(true)
		} else if opts.Logf != nil {
			opts.Logf("tsnode: magicsock debug logging: no magicsock yet")
		}
	}

	node, err := New(srv)
	if err != nil {
		giveUp()
		return nil, err
	}
	node.close = func() { closeServer(srv) }
	node.closeWithin = CloseLimit
	node.revoked = revoked.ch

	return node, nil
}

// startOwn starts srv, and has the client that everything here asks the node
// with (WhoIs, its status, its notifications) send no credentials and keep no
// connection.
//
// That client reaches the node inside this process, where nobody asks for any.
// On macOS it would look for those of the Tailscale app before every request:
// it runs lsof for them, one request at a time.
//
// Each request has a connection of its own, which ends with it. The server's close
// waits for a connection that has not been used yet, and a client that keeps
// connections can have one of those at any time.
//
// It is one client for the whole server, so this comes before its first request.
func startOwn(srv *tsnet.Server) error {
	client, err := srv.LocalClient() // which starts srv
	if err != nil {
		return fmt.Errorf("starting the node: %w", err)
	}
	client.OmitAuth = true
	client.Transport = &http.Transport{DialContext: client.Dial, DisableKeepAlives: true}
	return nil
}

// closeServer is closeOwn, where a test can look at what it leaves.
var closeServer = closeOwn

// closeOwn closes srv, which a node was brought up on or was to be. The engine
// leaves its head first, and begins on nothing more that the head said. A netmap
// it is part-way through is not waited for, and it takes on no more of that one.
//
// An engine that is closed keeps to this itself ("Closing a node" in genscale's
// GENSCALE.md). Leaving the head first is a second guard of the state directory,
// which may be another node's as soon as this has returned: this same program can
// start one there (AfterClose).
//
// Leaving the head is waited for no longer than leaveLimit, and then the server is
// closed all the same.
//
// An ephemeral node is the exception. It tells its head that it goes as it is
// closed, for which it needs the head, and nobody comes back on its directory.
func closeOwn(srv *tsnet.Server) {
	// A server that a panic came through as it started says no error and has no client.
	if client, err := srv.LocalClient(); err == nil && client != nil && !srv.Ephemeral {
		ctx, cancel := context.WithTimeout(context.Background(), leaveLimit)
		_ = client.DisconnectControl(ctx)
		cancel()
	}
	srv.Close()
}

// leaveLimit is how long closeOwn waits for an engine to have left its head. The
// engine begins on nothing more from its head as soon as it begins to leave: what
// may take longer is the end of what it was asking the head.
const leaveLimit = time.Second

// shutDown is closeOwn for the engine of interface mode, which has no server
// around it.
func shutDown(lb *ipnlocal.LocalBackend, ephemeral bool) {
	if !ephemeral {
		lb.DisconnectControl()
	}
	lb.Shutdown()
}

// checkJoin refuses the two joins that cannot work in either mode: no head to
// join, and nothing to present — no auth key and no state a previous join
// persisted.
func checkJoin(opts Options) error {
	if opts.ControlURL == "" {
		return fmt.Errorf("tsnode: a node needs a control URL to come up")
	}
	if opts.AuthKey == "" && !hasState(opts.Dir) {
		return fmt.Errorf(
			"tsnode: a first join needs an auth key, and a rejoin needs the state directory "+
				"the last one was persisted in — %q holds none: %w",
			opts.Dir, ErrNoIdentity,
		)
	}
	return nil
}

// loginBus is the half of the IPN notification bus this package reads. It is
// an interface so the decision below can be proved against a stream of
// notifications rather than against a head, a netstack and ninety seconds —
// the same seam Node keeps for listen and whois.
type loginBus interface {
	Next() (ipn.Notify, error)
}

// watchForLogin watches the IPN bus beside srv.Up and closes the returned
// channel if the backend asks for an interactive login. It calls stop when it
// does, which is what ends the Up that would otherwise wait for a person.
//
// The watch is attached with NotifyInitialState because the state it is looking
// for can already have been reached: Start runs StartLoginInteractive itself
// when the backend comes up in NeedsLogin (tsnet/tsnet.go:959), and that is
// before any watcher of ours could exist. NotifyInitialState makes the current
// state the first notification, so the race has no side to lose on.
func watchForLogin(ctx context.Context, srv *tsnet.Server, stop context.CancelFunc) (<-chan struct{}, error) {
	// The server is started already (startOwn), so there is a bus to watch.
	client, err := srv.LocalClient()
	if err != nil {
		return nil, fmt.Errorf("local client: %w", err)
	}

	watcher, err := client.WatchIPNBus(ctx, ipn.NotifyInitialState)
	if err != nil {
		return nil, fmt.Errorf("watching this node's own state: %w", err)
	}

	refused := make(chan struct{})
	go func() {
		defer watcher.Close()
		if awaitLogin(watcher) {
			close(refused)
			stop()
		}
	}()

	return refused, nil
}

// awaitLogin reads bus until the backend asks for a login, and reports whether
// that is what ended the read.
//
// An error ends it too and is not a refusal: it is the context being cancelled
// — by the caller stopping the node, or by Up having finished — and the node's
// fate is then whatever Up returned.
func awaitLogin(bus loginBus) bool {
	for {
		notify, err := bus.Next()
		if err != nil {
			return false
		}
		if needsLogin(notify) {
			return true
		}
	}
}

// needsLogin reports whether notify is the backend waiting on a person.
//
// Two tells, because the bus can deliver either first. NeedsLogin is the state
// the backend settles in when the netmap is nil and the auth cannot continue
// without a URL visit (ipnlocal/local.go:6616); BrowseToURL is the URL itself,
// and NotifyInitialState delivers both in its first message.
func needsLogin(notify ipn.Notify) bool {
	if notify.State != nil && *notify.State == ipn.NeedsLogin {
		return true
	}
	return notify.BrowseToURL != nil && *notify.BrowseToURL != ""
}

// ErrNoAddress is a netmap that gives this node no overlay address: it is in
// no organization. The head says nothing of why. A caller that knows, from the
// last document, says it.
//
// Up returns it in userspace mode, where the library refuses to come up on
// such a netmap, and AdoptAddresses wherever the node came up all the same.
var ErrNoAddress = errors.New("the netmap gave this node no overlay address")

// upWithNoAddress is the whole of what tsnet.Up returns then. The library has
// no error value for it, so it is known by its words (tsnet/tsnet.go), and a
// pin that rewords them fails the join in serve's tests against a real head.
const upWithNoAddress = "tsnet.Up: running, but no ip"

// AdoptAddresses records this node's netmap addresses as its grants, and
// returns them.
//
// It is what a node does between joining and holding a config document. The
// document is where grants come from (SetGrants, ParseGrants) and the exchange
// is what earns one — but the exchange itself has to be dialled, and DialBound
// refuses a source no grant names. Until the document arrives the netmap IS
// the grant list: every address on it was put there by a node_grant the head
// was told about.
//
// Org is left empty because only the config document names organizations, and
// nothing matches on it — SourceFor picks a source by the destination's /80,
// which is the only thing an org is on the wire.
//
// In interface mode an address is the node's once the interface has it. One that the
// interface did not take is ErrNoOverlayAddress: a node that came up with no address
// and waited for one is asked here what upInterface asks of the others.
func (n *Node) AdoptAddresses(ctx context.Context) ([]netip.Addr, error) {
	addresses, err := n.Addresses(ctx)
	if err != nil {
		return nil, err
	}
	if len(addresses) == 0 {
		return nil, fmt.Errorf(
			"tsnode: %w, so it holds no grant anywhere and has nothing to dial from",
			ErrNoAddress,
		)
	}
	if n.lacks != nil {
		if err := n.lacks(); err != nil {
			return nil, fmt.Errorf("tsnode: %s: %w", n.iface, err)
		}
	}

	grants := make([]Grant, 0, len(addresses))
	for _, address := range addresses {
		grants = append(grants, Grant{Address: address})
	}
	n.SetGrants(grants)

	return addresses, nil
}

// Report is what the node can say about its own path to the overlay: the
// version and capver are the caller's to add, because they are the binary's
// and not the netmap's.
type Report struct {
	UDPProbe        *UDPProbe
	PeerDiagnostics []PeerDiagnostic
	PeerPaths       []PeerPath
	LocalAddresses  []LocalAddress
	// ObservationsErr says why PeerPaths or LocalAddresses may be incomplete.
	// It is the caller's to log, never a reason to skip a heartbeat: presence
	// is what makes the node visible, and these are only context.
	ObservationsErr     error
	PeerPathsIncomplete bool
	HomeDERP            string
	// Name is this node's 6net name as the head gave it, with no trailing dot:
	// cedar.morgan.northwind.6net.io. The head takes 6net's name verbatim, so
	// it is the name the overlay's resolver answers for. Empty until the
	// netmap names the node.
	Name string
	// Endpoint and Relayed are the legacy self-summary, retained for older
	// consumers. Self.Relay is a home DERP region and is not proof that any
	// particular peer is using a relay. PeerPaths is the per-peer observation.
	Endpoint  string
	Relayed   bool
	Addresses []netip.Addr
	// Interface is the kernel device the overlay is on, or "" in userspace
	// mode. See Node.Interface.
	Interface string
	// Ingress is the overlay ingress filter's state. See Node.Ingress.
	Ingress Ingress
}

// Status reports what this node currently knows about its own connectivity.
func (n *Node) Status(ctx context.Context) (Report, error) {
	status, err := n.selfStatus(ctx)
	if err != nil {
		return Report{}, err
	}

	r := report(status)
	if n.probe != nil {
		r.UDPProbe = udpProbe(n.probe(ctx))
	}
	locals, err := localAddresses(n.iface)
	r.LocalAddresses, r.ObservationsErr = locals, errors.Join(r.ObservationsErr, err)
	r.Interface = n.iface
	r.Ingress = n.Ingress()
	return r, nil
}

// DiagnosticStatus includes private peer endpoints for the daemon's local snapshot.
// Ordinary heartbeat and enrollment readers use Status without loading the peer map.
func (n *Node) DiagnosticStatus(ctx context.Context) (Report, error) {
	r, err := n.Status(ctx)
	if err != nil {
		return Report{}, err
	}
	r.PeerDiagnostics = peerDiagnostics(nil, r.PeerPaths)
	if n.peerMap != nil {
		peers, err := n.peerMap(ctx)
		if err == nil && peers == nil {
			err = errors.New("peer network map unavailable")
		}
		if err != nil {
			r.ObservationsErr = errors.Join(r.ObservationsErr, fmt.Errorf("peer candidates: %w", err))
		} else {
			r.PeerDiagnostics = peerDiagnostics(peers, r.PeerPaths)
		}
	}
	return r, nil
}

// report preserves the legacy self-summary and reports each peer separately.
// The netmap's DNS name is fully qualified, so it ends in a dot no person types.
func report(status *ipnstate.Status) Report {
	self := status.Self
	paths, err := peerPaths(status)
	r := Report{
		PeerPaths:           paths,
		ObservationsErr:     err,
		PeerPathsIncomplete: err != nil,
		HomeDERP:            self.Relay,
		Name:                strings.TrimSuffix(self.DNSName, "."),
		Addresses:           overlayAddresses(self.TailscaleIPs),
	}

	switch {
	case self.CurAddr != "":
		r.Endpoint = self.CurAddr
	case self.Relay != "":
		r.Endpoint, r.Relayed = self.Relay, true
	}
	return r
}
