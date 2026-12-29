package serve

import (
	"context"
	"errors"
	"net/netip"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/sho/6net/client/internal/attach"
	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/egress"
	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/forward"
	"github.com/sho/6net/client/internal/gateway"
	"github.com/sho/6net/client/internal/refusal"
	"github.com/sho/6net/client/internal/report"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/traffic"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/version"
)

// Default is the real network: tsnet joins, a real exchange, and the two loops.
// log is where the whole of it narrates itself; nil is silence.
func Default(log func(format string, args ...any)) Deps {
	logf := log
	if logf == nil {
		logf = func(string, ...any) {}
	}

	return Deps{
		Join: func(ctx context.Context, env enroll.Env, noAddress func(context.Context) bool) (Session, error) {
			node, addresses, err := enroll.JoinOrWait(ctx, env, overlay(logf), noAddress)
			if err != nil {
				return Session{}, err
			}
			node.SayClosed(logf)
			return Session{Node: node, Addresses: addresses, Close: node.Close}, nil
		},

		Exchange: func(ctx context.Context, env enroll.Env, store *state.Store, session Session) (state.Node, error) {
			ctx = enroll.WithLog(ctx, logf)

			// state.Node{} rather than the identity: there is none yet, so the
			// CA this first exchange pins is the one the enrollment carried.
			base, client, err := enroll.Mothership(env, state.Node{}, session.Node, session.Addresses)
			if err != nil {
				return state.Node{}, err
			}
			defer client.CloseIdleConnections()
			return enroll.Exchange(ctx, client.Client(), base, env, store)
		},

		Attend: func(ctx context.Context, opts Options, a Attendance) error {
			return attend(ctx, opts, a, logf)
		},
		Log: log,
	}
}

// overlay is where the library speaks: every magicsock, control and netmap
// line, prefixed so it stays tellable from the connector's own narration, and
// limited per format string — a burst of five, then about one every ten
// seconds — so a chatty state cannot fill the disk. The library exempts its
// own disco lines from that limit (its rateFree list), and magicsock's "now
// using <addr>" path change is one, so every path change passes, unlimited,
// and lands here with its time (the connector stamps the line). tsnet's
// UserLogf is the same logf, so its startup narration and a login-needed
// join's auth URL arrive prefixed too; the URL carries no key. Some library
// formats end in a newline, and the connector adds its own, so the format's is
// dropped: no blank lines.
func overlay(logf func(string, ...any)) func(string, ...any) {
	prefixed := func(format string, args ...any) {
		logf("overlay: "+strings.TrimSuffix(format, "\n"), args...)
	}
	return tsnode.RateLimit(prefixed, 10*time.Second, 5, 100)
}

// attend is the long-lived half: presence saying what this node is and offers,
// the config channel saying what it may serve, and the relay that serves it.
//
// It returns when ctx is cancelled or the config channel is refused fatally.
func attend(ctx context.Context, opts Options, a Attendance, logf func(string, ...any)) error {
	return runDaemon(ctx, opts, a, logf, gatewayDial(a.Session.Node), reportTicks{})
}

// gatewayDial is the dial for a client made for the gateway at an address:
// that gateway is reached by the node's own channel to the platform, which is
// not held to the node's rules, and anything else by a connection that is
// (enroll.Dialer).
func gatewayDial(node *tsnode.Node) func(netip.AddrPort) dialFunc {
	return func(gateway netip.AddrPort) dialFunc { return enroll.Dialer(node, gateway) }
}

type reportTicks struct {
	presence, refusal, traffic <-chan time.Time
	attempts                   <-chan refusal.Attempt
	// attach is when to look for an enrolment left for this daemon.
	attach <-chan time.Time
}

func runDaemon(ctx context.Context, opts Options, a Attendance, logf func(string, ...any), dialTo func(netip.AddrPort) dialFunc, ticks reportTicks) error {
	g := &liveGateway{dialTo: dialTo}
	initial, err := g.prepare(config.Gateway{Address: a.Env.GatewayAddr.Addr().String(), Port: int(a.Env.GatewayAddr.Port()), CAPEM: a.Identity.CAPEM})
	if err != nil {
		return exitcodes.Wrap(exitcodes.Usage, err)
	}
	g.publish(initial)
	defer func() { g.current.Load().client.CloseIdleConnections() }()
	base := initial.base.String()

	ctx, cancel := context.WithCancel(ctx)
	var reporters sync.WaitGroup
	defer func() {
		cancel()
		reporters.Wait()
		if opts.Lifecycle != nil {
			opts.Lifecycle.Close()
		}
	}()
	configs := config.New(base, a.Identity, a.Store, g)
	configs.Failover = func(ctx context.Context, cause error) (*config.Document, error) {
		return g.failover(ctx, a, configs.Ready(), configs.Revision(), cause)
	}
	configs.Log = func(format string, args ...any) { logf(format, args...) }
	g.dropped = configs.Abandon

	advertised := &advertisement{services: offers(opts)}

	// What `6net status` will read. The config loop fills in the document
	// half; the heartbeat is what keeps the whole of it fresh.
	documents := newLastDocument()

	presence := &report.Reporter{
		BaseURL:    base,
		Credential: a.Identity.NodeCredential,
		HTTP:       g,
		Status:     status(a, advertised, documents, logf),
		Ready:      configs.Ready,
		Log:        func(format string, args ...any) { logf(format, args...) },
		Beaten:     func(err error) { documents.beaten(err, time.Now()) },
	}
	presence.Ticks = ticks.presence
	reporters.Go(func() { presence.Run(ctx) })

	// What this node's filter refused, and what it had no path for, once a
	// minute (internal/refusal). Its own endpoint, not a heartbeat field.
	refused := &refusal.Reporter{BaseURL: base, Credential: a.Identity.NodeCredential, HTTP: g, Log: logf}
	refused.Ticks, refused.Attempts = ticks.refusal, ticks.attempts
	reporters.Go(func() { refused.Run(ctx) })

	// Per-peer bytes, sampled once a second and sent in batches
	// (internal/traffic). Its own endpoint; the answer says how often.
	counted := &traffic.Reporter{
		BaseURL:    base,
		Credential: a.Identity.NodeCredential,
		HTTP:       g,
		Read:       a.Session.Node.PeerCounters,
		Ready:      configs.Ready,
		Log:        logf,
	}
	if ticks.traffic != nil {
		counted.After = func(time.Duration) <-chan time.Time { return ticks.traffic }
	}
	reporters.Go(func() { counted.Run(ctx) })

	// An enrolment the owner of the state directory left for this daemon, to
	// give this device to a second tenant (internal/attach). The daemon
	// presents what a person agreed to hand it and attaches nothing of its own
	// accord. The new addresses arrive the way any others do: the head's next
	// netmap and the document that follows it.
	handoffs := attach.Watcher{Store: a.Store, HTTP: g, BaseURL: base, Log: logf, Ticks: ticks.attach}
	reporters.Go(func() { handoffs.Run(ctx) })

	admit := egress.NewAdmitClient(g, base, a.Identity.NodeCredential)

	relay := &relays{
		listen: egress.OverlayListeners{Node: a.Session.Node},
		wire: func(document *config.Document) egress.Config {
			return egress.NewConfig(document, a.Session.Node, admit)
		},
	}
	defer relay.stopAll()

	forwarder := forwarding(opts, a, logf)
	if forwarder != nil {
		defer forwarder.Stop()
	}

	local, err := serveMachine(opts, a.Session.Node, logf)
	if err != nil {
		return err
	}
	defer local.stop()

	refreshHook := func(document *config.Document) {
		if opts.Lifecycle != nil {
			if err := g.update(ctx, opts.Lifecycle, a, document); err != nil {
				logf("lifecycle update: %v", err)
			}
		}
		local.apply(ctx, document)
	}
	var floor floorNotice
	return follow(ctx, configs, forwarder, func(document *config.Document) error {
		next, err := g.prepare(document.Gateway)
		if err != nil {
			return err
		}
		if err := document.Adopt(a.Session.Node, a.Store); err != nil {
			return err
		}

		g.publish(next)
		if err := carryOut(ctx, forwarder, document, relay, advertised, logf); err != nil {
			return err
		}

		// After the document has been acted on, so what a person reads is what
		// this node is doing and not what it was about to try.
		// An extension failure cannot stop the connector's config or presence loops.
		refreshHook(document)
		documents.set(fromDocument(document))
		note(ctx, a, advertised, documents, logf)

		logf("config rev %d applied", document.Revision)
		floor.note(document.Update, version.Connector, logf)
		return nil
	}, refreshHook)
}

// follow runs the config channel: apply on every new document, and refresh on
// an unchanged poll, with the document this node already holds. A forward
// whose bind failed is tried again then too, because documents arrive only
// when something changes.
func follow(
	ctx context.Context,
	configs *config.Client,
	forwarder *forward.Forwarder,
	apply func(*config.Document) error,
	refresh func(*config.Document),
) error {
	var current *config.Document
	configs.OnUnchanged = func() {
		if current == nil {
			return
		}
		refresh(current)
		if forwarder != nil {
			forwarder.Apply(ctx, current)
		}
	}
	return configs.Run(ctx, func(document *config.Document) error {
		if err := apply(document); err != nil {
			return err
		}
		current = document
		return nil
	})
}

// carryOut makes this node serve what a document says: the forward alone on a
// node that forwards, and the relay on every other. A forwarding node runs no
// relay at all, so it is never an egress by what runs here, not only by what
// the server approved.
func carryOut(
	ctx context.Context,
	forwarder *forward.Forwarder,
	document *config.Document,
	relay *relays,
	advertised *advertisement,
	logf func(string, ...any),
) error {
	if forwarder != nil {
		forwarder.Apply(ctx, document)
		// The door is advertised for the organization the forward is for,
		// as this document places it, and not at all where the forward names
		// one the node has no place in. Read off every document, since a
		// place can come and go, and so can the home that a forward that
		// names none follows.
		orgID, withheld := forwarder.Announced(document)
		if advertised.doorIn(orgID, withheld) {
			logf("forward %s: no door announced, %s", forwarder.Spec, withheld)
		}
		return nil
	}
	return act(reconcile(document, relay.serving()), document, relay, advertised, logf)
}

// forwarding is the forwarder `--forward` asks for, or nil when it asks for
// none. Its gateway check is the egress relay's attribution: the head knows the
// peer, the peer is in this org, and it holds the address it came from.
func forwarding(opts Options, a Attendance, logf func(string, ...any)) *forward.Forwarder {
	if opts.Forward == (forward.Spec{}) {
		return nil
	}
	f := &forward.Forwarder{
		Spec:      opts.Forward,
		Listen:    a.Session.Node.Listen,
		Attribute: gateway.Attributor(a.Session.Node.WhoIs),
		Log:       logf,
	}
	if opts.Forward.Kind == forward.KindSiteRuntime {
		f.SiteRuntimeSocket = opts.Forward.Socket
	}
	return f
}

// offers is what this node advertises on every heartbeat: the egress relay, on
// a server; the runner, on a host that forwards one; and nothing at all on a
// person's machine.
//
// A runner host advertises that it has a runner, and a person approves it.
// Until it is approved the server marks nothing forwardable and the forward
// binds nothing, so the advertisement alone opens no path. Without it a new
// host, or one that enrolled again, had no service for anyone to approve.
// A node that forwards runs no relay and offers none.
//
// The mothership's presence parser is all-or-nothing — one kind it will not
// accept and every heartbeat is refused — so nothing else goes in here, and
// stopAdvertising empties it. A person's machine (interface mode) runs no
// relay, and a user node may not declare one, so offering it got every one of
// its heartbeats answered 422.
func offers(opts Options) []report.Service {
	switch {
	case opts.Forward.Kind == forward.KindRunner:
		return []report.Service{{Kind: forward.KindRunner, Port: forward.RunnerPort}}
	case opts.Interface || opts.EgressPort == 0 || opts.Forward != (forward.Spec{}):
		return nil
	}
	return []report.Service{{Kind: "egress", Port: opts.EgressPort}}
}

// act carries out one decision. Everything here is what reconcile decided, and
// nothing here decides anything.
//
// Whatever the decision, the relays that go on serving are given the literals
// this document allows: that list is a permission, it changes while a relay
// runs, and a change to it alone is nothing to rebind for.
func act(
	d decision,
	document *config.Document,
	relay *relays,
	advertised *advertisement,
	logf func(string, ...any),
) error {
	if d.do == stopAdvertising {
		advertised.clear()
		logf("this connector is below the mothership's capver floor: advertising nothing, serving on")
	} else {
		// Whatever this node offers, it goes on offering: a floor that rose and
		// fell again leaves a node that can advertise once more.
		advertised.restore()
	}

	// Closed before anything is bound: an address and port that one listener
	// gives up may be the one another is about to take.
	for _, l := range d.stop {
		relay.stop(l)
		logf("egress: closed %s and the tunnels open through it: this node's document no longer names it", l)
	}

	if len(d.start) == 0 && !relay.up() {
		return nil
	}
	cfg := relay.wire(document)

	if relay.allow(cfg.LiteralAllow) {
		logf("egress: the literals this node's exits may be asked for changed: %d now", len(cfg.LiteralAllow))
	}

	// One listener that cannot be bound is that listener's failure. The rest
	// are bound and serve, and the error sends the document back to be tried
	// again, when only what is still missing is bound.
	var failed error
	for _, l := range d.start {
		if err := relay.start(cfg, l); err != nil {
			failed = errors.Join(failed, err)
			continue
		}
		logf("egress: serving %s", l)
	}
	return failed
}

// advertisement is what presence says this node offers. The heartbeat loop
// reads it while the config loop writes it, so it is guarded.
//
// door is the id of the organization a forward's door is for, once a document
// has said which. Until one has, and where the document carries no id for
// that place, the door is advertised without it, and the mothership declares
// it in every organization the node is in, as it always did.
//
// withheld is why the door is not advertised at all, and empty while it is:
// the forward names an organization the node has no place in.
type advertisement struct {
	mu       sync.Mutex
	services []report.Service
	cleared  bool
	door     string
	withheld string
}

// doorIn takes what a document says of the door (forward.Forwarder.Announced).
// It answers whether a door this node would offer is now withheld for a reason
// it was not withheld for before, so that is said once and not once a
// document.
func (s *advertisement) doorIn(orgID, withheld string) (news bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	news = withheld != "" && withheld != s.withheld && slices.ContainsFunc(s.services, isDoor)
	s.door, s.withheld = orgID, withheld
	return news
}

// isDoor is whether a service offered is a forward's door.
func isDoor(service report.Service) bool { return service.Kind == forward.KindRunner }

func (s *advertisement) clear() {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.cleared = true
}

func (s *advertisement) restore() {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.cleared = false
}

func (s *advertisement) offered() []report.Service {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.cleared {
		return nil
	}
	if s.door == "" && s.withheld == "" {
		return s.services
	}
	// A copy: the entries are read by the heartbeat while this is written.
	offered := slices.Clone(s.services)
	if s.withheld != "" {
		return slices.DeleteFunc(offered, isDoor)
	}
	for i := range offered {
		if isDoor(offered[i]) {
			offered[i].OrgID = s.door
		}
	}
	return offered
}

// relays is every relay this node runs: one for each listener, each ended by
// itself.
//
// One for each listener, and not one generation for the whole set, because a
// listener is one organization's exit. Ending them all to change one closed
// the tunnels of every organization this node is an exit for whenever one of
// them approved, withdrew or moved its service. A rebind of one listener is
// still a stop and a start, because a listener is bound to one port on one
// address and there is nothing to move.
type relays struct {
	// listen binds a listener, and wire turns a document into what a relay
	// is built from. Both are the node's own outside a test.
	listen egress.ListenerFactory
	wire   func(*config.Document) egress.Config

	running map[listener]*egress.Serving
	// literals is the list of the last document acted on, which is the one
	// every running relay has.
	literals []string
}

// serving is the listeners that are bound, in the order reconcile compares
// them in.
func (r *relays) serving() []listener {
	listeners := make([]listener, 0, len(r.running))
	for l := range r.running {
		listeners = append(listeners, l)
	}
	slices.SortFunc(listeners, inOrder)
	return listeners
}

func (r *relays) up() bool { return len(r.running) > 0 }

// start binds one listener and serves on it. cfg is the document's, so the
// service is bound only if that document approves it, on the address that
// document grants.
func (r *relays) start(cfg egress.Config, l listener) error {
	serving, err := egress.StartService(cfg, r.listen, l.org, l.port)
	if err != nil {
		return err
	}

	if r.running == nil {
		r.running = map[listener]*egress.Serving{}
	}
	r.running[l] = serving
	return nil
}

// stop closes one listener and the tunnels open through it, and waits for
// their close reports, so a byte count is not lost to a rebind. The others
// are not touched.
func (r *relays) stop(l listener) {
	serving, ok := r.running[l]
	if !ok {
		return
	}
	serving.Stop()
	delete(r.running, l)
}

// stopAll closes every listener, as the node does when it stops.
func (r *relays) stopAll() {
	for _, l := range r.serving() {
		r.stop(l)
	}
}

// allow gives every running relay the literals a document allows, and says
// whether that gave any of them another list than it had. A relay started
// afterwards is started with the same document's list.
//
// It is one list for every relay, because a document carries one: the list
// of the organization this node itself exits through (its `egress` block),
// whichever organizations its relays serve. A document that carried a list
// for each organization a relay serves would have to be given out here by
// organization, each relay its own, and r.literals kept by organization.
func (r *relays) allow(literals []string) bool {
	changed := !slices.Equal(r.literals, literals)
	r.literals = literals
	if !changed || !r.up() {
		return false
	}

	for _, serving := range r.running {
		serving.Relay.SetLiteralAllow(literals)
	}
	return true
}

// status is what the heartbeat says: this node's own path to the overlay, and
// what it offers.
//
// It is also where the status snapshot gets its freshness. The beat is the one
// thing here that happens on a clock — a config document arrives only when
// something in the organization changes — so a snapshot written by applies
// alone would read as stale on a node that is perfectly well. A snapshot that
// could not be written is a line in the log and never a skipped beat: presence
// is what makes this node visible, and it does not depend on a local file.
func status(
	a Attendance,
	advertised *advertisement,
	documents *lastDocument,
	logf func(string, ...any),
) func(context.Context) (report.Status, error) {
	return func(ctx context.Context) (report.Status, error) {
		seen, err := a.Session.Node.DiagnosticStatus(ctx)
		if err != nil {
			return report.Status{}, err
		}
		if seen.ObservationsErr != nil {
			logf("network observations incomplete: %v", seen.ObservationsErr)
		}

		offered := advertised.offered()

		if err := record(a.Store, documents.get(), seen, offered, time.Now()); err != nil {
			logf("could not write the status snapshot: %v", err)
		}

		addresses := make([]string, 0, len(seen.Addresses))
		for _, address := range seen.Addresses {
			addresses = append(addresses, address.String())
		}

		return report.Status{
			NetworkReportVersion: 1,
			PeerPaths:            seen.PeerPaths,
			LocalAddresses:       seen.LocalAddresses,
			HomeDERP:             seen.HomeDERP,
			Endpoint:             seen.Endpoint,
			Relayed:              seen.Relayed,
			Addresses:            addresses,
			Services:             offered,
		}, nil
	}
}
