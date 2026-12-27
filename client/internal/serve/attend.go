package serve

import (
	"context"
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
	"github.com/sho/6net/client/internal/socks"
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
		Join: func(ctx context.Context, env enroll.Env) (Session, error) {
			node, addresses, err := enroll.Join(ctx, env, overlay(logf))
			if err != nil {
				return Session{}, err
			}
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
	return runDaemon(ctx, opts, a, logf, enroll.Dialer(a.Session.Node), reportTicks{})
}

type reportTicks struct {
	presence, refusal, traffic <-chan time.Time
	attempts                   <-chan refusal.Attempt
	// attach is when to look for an enrolment left for this daemon.
	attach <-chan time.Time
}

func runDaemon(ctx context.Context, opts Options, a Attendance, logf func(string, ...any), dial dialFunc, ticks reportTicks) error {
	g := &liveGateway{dial: dial}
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

	relay := &relayGeneration{}
	defer relay.stop()

	admit := egress.NewAdmitClient(g, base, a.Identity.NodeCredential)

	forwarder := forwarding(opts, a, logf)
	if forwarder != nil {
		defer forwarder.Stop()
	}

	// Both are what a node in userspace does for the machine it runs on, and
	// neither is said to the server: no heartbeat names them.
	shares := &forward.Shares{}
	if opts.Socks5 != (socks.Spec{}) {
		proxy, err := socks.Start(opts.Socks5, a.Session.Node.DialInOrg, logf)
		if err != nil {
			return err
		}
		defer proxy.Close()
		shares.Except, shares.Why = proxy.Port(), "it is this node's own SOCKS5 port"
	}
	if opts.ForwardShares {
		shares.Listen = a.Session.Node.Listen
		shares.Attribute = gateway.Attributor(a.Session.Node.WhoIs)
		shares.Log = logf
		defer shares.Stop()
	}

	refreshHook := func(document *config.Document) {
		if opts.Lifecycle != nil {
			if err := g.update(ctx, opts.Lifecycle, a, document); err != nil {
				logf("lifecycle update: %v", err)
			}
		}
		// On every document and on every unchanged poll, so a bind that failed
		// is tried again, as a forward's is.
		if opts.ForwardShares {
			shares.Apply(ctx, document)
		}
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
		if err := carryOut(ctx, forwarder, document, relay, advertised, a, admit, logf); err != nil {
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
	relay *relayGeneration,
	advertised *advertisement,
	a Attendance,
	admit *egress.AdmitClient,
	logf func(string, ...any),
) error {
	if forwarder != nil {
		forwarder.Apply(ctx, document)
		return nil
	}
	return act(ctx, reconcile(document, relay.serving()), document, relay, advertised, a, admit, logf)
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
func act(
	ctx context.Context,
	d decision,
	document *config.Document,
	relay *relayGeneration,
	advertised *advertisement,
	a Attendance,
	admit *egress.AdmitClient,
	logf func(string, ...any),
) error {
	if d.do != stopAdvertising {
		// Whatever this node offers, it goes on offering: a floor that rose and
		// fell again leaves a node that can advertise once more.
		advertised.restore()
	}

	switch d.do {
	case noop:
		return nil

	case stopAdvertising:
		advertised.clear()
		logf("this connector is below the mothership's capver floor: advertising nothing, serving on")
		return nil

	case stopRelay:
		relay.stop()
		logf("egress: no longer approved, relay stopped")
		return nil

	case restartRelay:
		// Drained before the new generation binds: a rebind that raced its own
		// teardown would find the address still held by the listener it is
		// replacing.
		relay.stop()
		fallthrough

	case startRelay:
		cfg := egress.NewConfig(document, a.Session.Node, admit)
		if err := relay.start(ctx, cfg, a.Session.Node, d.listeners); err != nil {
			return err
		}
		logf("egress: serving %s", bound(d.listeners))
		return nil

	default:
		return nil
	}
}

// advertisement is what presence says this node offers. The heartbeat loop
// reads it while the config loop writes it, so it is guarded.
type advertisement struct {
	mu       sync.Mutex
	services []report.Service
	cleared  bool
}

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
	return s.services
}

// relayGeneration is the relay this node currently runs, and the context that
// ends it.
//
// A generation rather than a relay: a rebind is a stop and a start, because
// each listener is bound to one port on one address and there is nothing to
// move — and the generation is the whole set at once, because that is what
// egress.StartServices binds and what reconcile compares. Its own context,
// derived from the process's, is what lets a service be withdrawn without
// taking the node down with it.
type relayGeneration struct {
	cancel    context.CancelFunc
	relays    []*egress.Relay
	listeners []listener
}

func (g *relayGeneration) serving() serving {
	return serving{up: g.cancel != nil, listeners: g.listeners}
}

// start binds the generation and records the set it was bound with — the set
// the decision compared, which is the same set StartServices reads back out of
// the same document, so the next document is compared against what is actually
// listening.
func (g *relayGeneration) start(ctx context.Context, cfg egress.Config, node *tsnode.Node, listeners []listener) error {
	ctx, cancel := context.WithCancel(ctx)

	relays, err := egress.StartServices(ctx, cfg, egress.OverlayListeners{Node: node})
	if err != nil {
		cancel()
		return err
	}

	g.cancel, g.relays, g.listeners = cancel, relays, listeners
	return nil
}

// stop closes the generation's listeners and drains the close reports of any
// tunnel still open, so a byte count is not lost to a rebind or to exit.
func (g *relayGeneration) stop() {
	if g.cancel == nil {
		return
	}

	g.cancel()
	for _, relay := range g.relays {
		relay.WaitIdle()
	}
	g.cancel, g.relays, g.listeners = nil, nil, nil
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
