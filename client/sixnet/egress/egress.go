// Package egress runs the 6net egress CONNECT relay and the loopback preflight
// proxy (optionally carrying the Sites guest runtime forward).
package egress

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"os"
	"strconv"
	"sync"
	"time"

	"github.com/sho/6net/client/internal/config"
	internal "github.com/sho/6net/client/internal/egress"
	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/forward"
	"github.com/sho/6net/client/internal/gateway"
	"github.com/sho/6net/client/internal/product"
	"github.com/sho/6net/client/internal/report"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/traffic"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/undelivered"
)

type (
	Env       = enroll.Env
	Preflight = internal.Preflight
	Decision  = internal.Decision
)

// CheckTarget checks whether host is eligible for egress relay forwarding.
func CheckTarget(host string, literalAllow []string) error {
	return internal.CheckTarget(host, literalAllow)
}

// CheckResolved verifies that every resolved IP is a public internet address.
func CheckResolved(addrs []netip.Addr) error { return internal.CheckResolved(addrs) }

// ProxyListenAddr resolves the loopback address the preflight proxy binds from
// OVERLAY_PROXY_PORT (defaulting to 127.0.0.1:0 when unset).
func ProxyListenAddr(lookup func(string) (string, bool)) (string, error) {
	if lookup == nil {
		lookup = os.LookupEnv
	}
	raw, ok := lookup(enroll.VarProxyPort)
	if !ok || raw == "" {
		return "127.0.0.1:0", nil
	}
	port, err := strconv.Atoi(raw)
	if err != nil || port < 1 || port > 65535 {
		return "", exitcodes.Wrap(exitcodes.Usage, fmt.Errorf(
			"%s is %q, which is not a TCP port in 1..65535", enroll.VarProxyPort, raw,
		))
	}
	return net.JoinHostPort("127.0.0.1", strconv.Itoa(port)), nil
}

func validateLoopbackListenAddr(addr string) (string, error) {
	host, portStr, err := net.SplitHostPort(addr)
	if err != nil {
		return "", exitcodes.Wrap(exitcodes.Usage, fmt.Errorf("invalid proxy listen address %q: %w", addr, err))
	}
	ip, err := netip.ParseAddr(host)
	if err != nil || !ip.IsLoopback() {
		return "", exitcodes.Wrap(exitcodes.Usage, fmt.Errorf("proxy listen address %q must use a loopback IP", addr))
	}
	port, err := strconv.Atoi(portStr)
	if err != nil || port < 0 || port > 65535 {
		return "", exitcodes.Wrap(exitcodes.Usage, fmt.Errorf("proxy listen address %q has invalid port", addr))
	}
	return net.JoinHostPort(ip.String(), strconv.Itoa(port)), nil
}

// The two things a mode has before it has a config loop: the overlay, and the
// way to 6net over it. And what a relay's documents are carried out on: the
// node's exits. They are variables so that a test can run the whole of a mode
// over an overlay, a gateway and listeners of its own; nothing else assigns
// them.
var (
	joinOverlay = func(ctx context.Context, env enroll.Env, logf, warnf func(string, ...any)) (*tsnode.Node, []netip.Addr, error) {
		return enroll.JoinWith(ctx, env, logf, warnf, nil)
	}
	reach   = resolveIdentity
	exitsOn = internal.NewRelays
	// untilIngressLost ends a session whose node is set to run only behind
	// the overlay ingress filter when that filter is lost.
	untilIngressLost = func(ctx context.Context, node *tsnode.Node, require bool) (context.Context, func()) {
		return enroll.UntilIngressLost(ctx, node, require)
	}
)

// siteForwarding is the forwarder ProxyOptions.SiteRuntime asks for. It is a
// variable for the same reason, and for no other.
var siteForwarding = func(spec forward.Spec, node *tsnode.Node, say func(string, ...any)) *forward.Forwarder {
	return &forward.Forwarder{
		Spec:              spec,
		SiteRuntimeSocket: spec.Socket,
		Listen:            node.Listen,
		Attribute:         gateway.Attributor(node.WhoIs),
		Ask:               node.Ask,
		StopWithin:        drainWait,
		Log:               say,
	}
}

// RelayOptions configures a standalone egress relay session.
type RelayOptions struct {
	// Env is the join environment. When zero, RunRelay reads OVERLAY_*
	// variables with rejoin support through LookupEnv (or os.LookupEnv).
	Env Env
	// LookupEnv overrides os.LookupEnv when Env is zero.
	LookupEnv func(string) (string, bool)
	// Product supplies optional product configuration when Env.Product is zero.
	Product product.ProductConfig
	// Log receives lifecycle lines. Nil is silence, except for what the
	// overlay ingress filter has to say in interface mode on Linux, which
	// then goes to the process's standard logger.
	Log func(format string, args ...any)
	// LibraryLog receives verbose overlay library logs. Nil is quiet. The library calls it
	// on goroutines of its own, where a panic of it ends the process, as one of Log does on
	// those that this package starts.
	LibraryLog func(format string, args ...any)
}

// RunRelay brings the node up on the overlay and serves the approved egress
// CONNECT relays its config document names, until ctx is cancelled or a fatal
// refusal occurs. It follows every document, as the daemon does: one listener
// for each approved service, closed with its tunnels when the document no
// longer names it, and left alone by a change to another. One that cannot be
// bound is said in Log and tried again on each poll that finds nothing new.
//
// Every listener and tunnel is closed before it returns: the listeners first,
// and the tunnels a few at a time, so that the clients hear of it before the node
// is closed. That takes three seconds at most, and the tunnels' close reports two
// more, however many listeners there are. The node is closed then, which is waited
// for for five seconds.
//
// A revoked node ends with sixnet.ErrNodeRevoked as exitcodes.EnrollRefused,
// whether the head or the config channel said so, and status.json says it too.
// The identity is kept.
//
// With Env.Interface the node runs the system's commands as root, by the
// process's PATH and with its environment: a program calls
// sixnet.SettleEnvironment before it calls RunRelay or RunProxy.
func RunRelay(ctx context.Context, opts RelayOptions) error {
	env := opts.Env
	// What is named if the node is to leave withdrawn connections open: the
	// option of an Env that was handed in, the variable of one read here.
	leftOpenBy := enroll.EnvLeaveWithdrawnOpen
	if env == (Env{}) {
		lookup := opts.LookupEnv
		if lookup == nil {
			lookup = os.LookupEnv
		}
		var err error
		env, err = enroll.ReadEnvOrRejoin(lookup)
		if err != nil {
			return err
		}
		leftOpenBy = enroll.VarLeaveWithdrawnOpen
	}
	if env.Product == (product.ProductConfig{}) && opts.Product != (product.ProductConfig{}) {
		env.Product = opts.Product
	}

	say := opts.Log
	if say == nil {
		say = func(string, ...any) {}
	}

	// The state directory is this node's for as long as the node is up, and
	// is taken before it comes up: a second program on the same directory is
	// a second engine on one identity, and a command that changes the
	// identity must find it in use (state.Occupy). One that is held ends
	// this with state.ErrBusy and the exit code Temporary.
	release, err := enroll.Occupy(env)
	if err != nil {
		return err
	}
	defer func() { release() }()

	// Said before the node comes up, and once: a program that inherited the
	// variable would otherwise run with closing off and no trace of it.
	if env.LeaveWithdrawnOpen {
		say(enroll.WithdrawnLeftOpen, leftOpenBy)
	}

	store := &state.Store{Dir: env.StateDir}
	env = enroll.WithLastMode(env, store)
	// A panic in the join gives neither a node nor an error, and may leave an engine
	// that is closing.
	free := release
	release = func() { enroll.AfterClosing(env.StateDir, free) }
	node, addresses, err := joinOverlay(ctx, env, opts.LibraryLog, opts.Log)
	if err != nil {
		if errors.Is(err, tsnode.ErrNodeRevoked) {
			enroll.MarkRevoked(store, say)
		}
		// The engine of a join that failed may still be closing too.
		release = func() { tsnode.AfterFailed(err, free) }
		return err
	}
	node.SayClosed(say)
	// The engine may still be closing when Close returns, and the directory is
	// its own until it is down.
	release = func() { node.AfterClose(free) }
	defer node.Close()
	say("joined as %s with %d address(es)", env.Hostname, len(addresses))

	// The head takes the overlay away before the config channel can say the
	// node was revoked, so the head's own answer has to end the session too.
	runCtx, cancel := node.UntilRevoked(ctx)
	defer cancel()
	// And a node that is set to run only behind the overlay ingress filter
	// ends when the filter is lost, as the daemon's does.
	runCtx, unwatch := untilIngressLost(runCtx, node, env.RequireIngressFilter)
	defer unwatch()

	waiting := enroll.WithGatewayWait(runCtx, enroll.GatewayWait{Say: say})
	stored, base, client, err := reach(waiting, env, store, node, addresses)
	if err != nil {
		if lost := enroll.LostIngress(runCtx, err); lost != nil {
			return lost
		}
		if revoked := enroll.Revoked(runCtx, err); revoked != nil {
			return revoked
		}
		return err
	}
	defer client.CloseIdleConnections()
	say("exchanged: node %s", stored.NodeID)
	if err := enroll.RecordMode(store, stored, node, say); err != nil {
		return err
	}

	exits := exitsOn(node, internal.NewAdmitClient(client, base, stored.NodeCredential), say)

	var wg sync.WaitGroup
	defer func() {
		cancel()
		exits.StopAll()
		wg.Wait()
	}()

	configs := config.New(base, stored, store, client)
	configs.Log = say
	configs.OnUnchanged = exits.Retry

	presence := &report.Reporter{
		BaseURL:    base,
		Credential: stored.NodeCredential,
		HTTP:       client,
		Status:     heartbeat(node, say),
		Ready:      configs.Ready,
		Refused:    configs.Refused,
		Log:        say,
	}
	wg.Go(func() { presence.Run(runCtx) })

	counted := &traffic.Reporter{
		BaseURL:    base,
		Credential: stored.NodeCredential,
		HTTP:       client,
		Read:       node.PeerCounters,
		Ready:      configs.Ready,
		Refused:    configs.Refused,
		Log:        say,
	}
	wg.Go(func() { counted.Run(runCtx) })

	err = configs.Run(runCtx, func(document *config.Document) error {
		if err := document.Adopt(node, store); err != nil {
			return err
		}
		if below := exits.Apply(document); below {
			say("this connector is below the mothership's capver floor: it binds no exit and closes none")
		}
		// A served node is not a revoked one, and nothing else here writes
		// status.json to replace the mark.
		if err := store.ClearRevoked(); err != nil {
			say("%v", err)
		}
		// Nor is it one whose daemon stopped: a `6net serve` that once ran
		// this device may have left its last word (state.Stopped).
		if err := store.ClearStopped(); err != nil {
			say("%v", err)
		}
		say("config rev %d applied", document.Revision)
		return nil
	})
	if lost := enroll.LostIngress(runCtx, err); lost != nil {
		return lost
	}
	if revoked := enroll.Revoked(runCtx, err); revoked != nil {
		enroll.MarkRevoked(store, say)
		return revoked
	}
	if errors.Is(err, context.Canceled) {
		return nil
	}
	return err
}

// ProxyOptions configures a loopback preflight proxy session.
type ProxyOptions struct {
	// Env is the join environment. When zero, RunProxy reads OVERLAY_*
	// variables with rejoin support through LookupEnv (or os.LookupEnv).
	Env Env
	// LookupEnv overrides os.LookupEnv when Env is zero or ListenAddr is empty.
	LookupEnv func(string) (string, bool)
	// Product supplies optional product configuration when Env.Product is zero.
	Product product.ProductConfig
	// ListenAddr optionally sets a loopback host:port (for example "127.0.0.1:0").
	// When empty, ProxyListenAddr(LookupEnv) is used. Non-loopback addresses are
	// refused with exitcodes.Usage.
	ListenAddr string
	// SiteRuntime forwards the approved site_runtime service to the guest
	// watchdog socket. Requires a binary compiled with ts_omit_peerapiserver.
	SiteRuntime bool
	// SiteRuntimeSocket optionally overrides the trusted Unix socket path for
	// site_runtime when SiteRuntime is true (for example
	// "/run/gentility-sites/http.sock"). Empty defaults to
	// "/run/6net-sites/http.sock".
	SiteRuntimeSocket string
	// OnListen is called once the loopback preflight listener is bound.
	OnListen func(addr string)
	// Log receives lifecycle lines (including "HTTPS_PROXY=http://..."). Nil is silence.
	Log func(format string, args ...any)
	// LibraryLog receives verbose overlay library logs. Nil is quiet. The library calls it
	// on goroutines of its own, where a panic of it ends the process, as one of Log does on
	// those that this package starts.
	LibraryLog func(format string, args ...any)
}

// drainWait is the longest that a proxy which is stopped keeps its node up to
// end the tunnels through it and for the relay to hear that they are over
// (Preflight.Drain). It takes a round trip to the relay for every few tunnels
// and one more, and all of this only where those do not fit, or the relay does
// not answer. A site_runtime forward that is stopped with it has as long again,
// before it, for the gateway's connections (forward.Forwarder.StopWithin).
const drainWait = time.Second

// RunProxy brings the node up on the overlay and serves the loopback CONNECT
// preflight proxy once the organization selects an egress relay. When
// opts.SiteRuntime is true it also reconciles the trusted site_runtime forward.
// It ends on a revocation as RunRelay does.
func RunProxy(ctx context.Context, opts ProxyOptions) error {
	var siteSpec forward.Spec
	if opts.SiteRuntime {
		var err error
		siteSpec, err = forward.SiteRuntimeFor(opts.SiteRuntimeSocket)
		if err != nil {
			return err
		}
		if err := forward.CheckAllowed(siteSpec); err != nil {
			return err
		}
	}

	lookup := opts.LookupEnv
	if lookup == nil {
		lookup = os.LookupEnv
	}

	// Validate the loopback listen address BEFORE joining so a malformed recipe
	// fails with exitcodes.Usage without spending a join.
	var listenAddr string
	var err error
	if opts.ListenAddr != "" {
		listenAddr, err = validateLoopbackListenAddr(opts.ListenAddr)
	} else {
		listenAddr, err = ProxyListenAddr(lookup)
	}
	if err != nil {
		return err
	}

	env := opts.Env
	// As in RunRelay: what is named if the node is to leave withdrawn
	// connections open.
	leftOpenBy := enroll.EnvLeaveWithdrawnOpen
	if env == (Env{}) {
		env, err = enroll.ReadEnvOrRejoin(lookup)
		if err != nil {
			return err
		}
		leftOpenBy = enroll.VarLeaveWithdrawnOpen
	}
	if env.Product == (product.ProductConfig{}) && opts.Product != (product.ProductConfig{}) {
		env.Product = opts.Product
	}

	say := opts.Log
	if say == nil {
		say = func(string, ...any) {}
	}

	// The state directory is this node's for as long as the node is up, and
	// is taken before it comes up: a second program on the same directory is
	// a second engine on one identity, and a command that changes the
	// identity must find it in use (state.Occupy). One that is held ends
	// this with state.ErrBusy and the exit code Temporary.
	release, err := enroll.Occupy(env)
	if err != nil {
		return err
	}
	defer func() { release() }()

	// Said before the node comes up, and once: a program that inherited the
	// variable would otherwise run with closing off and no trace of it.
	if env.LeaveWithdrawnOpen {
		say(enroll.WithdrawnLeftOpen, leftOpenBy)
	}

	store := &state.Store{Dir: env.StateDir}
	env = enroll.WithLastMode(env, store)
	// A panic in the join gives neither a node nor an error, and may leave an engine
	// that is closing.
	free := release
	release = func() { enroll.AfterClosing(env.StateDir, free) }
	node, addresses, err := joinOverlay(ctx, env, opts.LibraryLog, opts.Log)
	if err != nil {
		if errors.Is(err, tsnode.ErrNodeRevoked) {
			enroll.MarkRevoked(store, say)
		}
		// The engine of a join that failed may still be closing too.
		release = func() { tsnode.AfterFailed(err, free) }
		return err
	}
	node.SayClosed(say)
	// The engine may still be closing when Close returns, and the directory is
	// its own until it is down.
	release = func() { node.AfterClose(free) }
	defer node.Close()
	say("joined as %s with %d address(es)", env.Hostname, len(addresses))

	// The head takes the overlay away before the config channel can say the
	// node was revoked, so the head's own answer has to end the session too.
	runCtx, cancel := node.UntilRevoked(ctx)
	defer cancel()
	// And a node that is set to run only behind the overlay ingress filter
	// ends when the filter is lost, as the daemon's does.
	runCtx, unwatch := untilIngressLost(runCtx, node, env.RequireIngressFilter)
	defer unwatch()

	waiting := enroll.WithGatewayWait(runCtx, enroll.GatewayWait{Say: say})
	stored, base, client, err := reach(waiting, env, store, node, addresses)
	if err != nil {
		if lost := enroll.LostIngress(runCtx, err); lost != nil {
			return lost
		}
		if revoked := enroll.Revoked(runCtx, err); revoked != nil {
			return revoked
		}
		return err
	}
	defer client.CloseIdleConnections()
	say("exchanged: node %s", stored.NodeID)
	if err := enroll.RecordMode(store, stored, node, say); err != nil {
		return err
	}

	var wg sync.WaitGroup
	var proxyLn net.Listener
	var proxy *internal.Preflight
	defer func() {
		cancel()
		if proxyLn != nil {
			_ = proxyLn.Close()
		}
		if proxy != nil {
			proxy.Drain(drainWait)
		}
		wg.Wait()
	}()

	configs := config.New(base, stored, store, client)
	configs.Log = say

	presence := &report.Reporter{
		BaseURL:    base,
		Credential: stored.NodeCredential,
		HTTP:       client,
		Status:     heartbeat(node, say),
		Ready:      configs.Ready,
		Refused:    configs.Refused,
		Log:        say,
	}
	wg.Go(func() { presence.Run(runCtx) })

	counted := &traffic.Reporter{
		BaseURL:    base,
		Credential: stored.NodeCredential,
		HTTP:       client,
		Read:       node.PeerCounters,
		Ready:      configs.Ready,
		Refused:    configs.Refused,
		Log:        say,
	}
	wg.Go(func() { counted.Run(runCtx) })

	var sites *forward.Forwarder
	if opts.SiteRuntime {
		sites = siteForwarding(siteSpec, node, say)
		defer sites.Stop()
	}

	started := false
	err = configs.Run(runCtx, func(document *config.Document) error {
		if err := document.Adopt(node, store); err != nil {
			if sites != nil {
				// The node goes on, and asks for a document again.
				configs.OnUnchanged = nil
				sites.Drop()
			}
			return err
		}
		if sites != nil {
			configs.OnUnchanged = func() { sites.Apply(runCtx, document) }
			sites.Apply(runCtx, document)
		}
		// A served node is not a revoked one, and nothing else here writes
		// status.json to replace the mark.
		if err := store.ClearRevoked(); err != nil {
			say("%v", err)
		}
		// Nor is it one whose daemon stopped: a `6net serve` that once ran
		// this device may have left its last word (state.Stopped).
		if err := store.ClearStopped(); err != nil {
			say("%v", err)
		}
		say("config rev %d applied", document.Revision)

		if started || document.Egress == nil {
			return nil
		}

		via, err := netip.ParseAddrPort(net.JoinHostPort(document.Egress.Via, strconv.Itoa(document.Egress.Port)))
		if err != nil {
			return fmt.Errorf("egress.via %q:%d is not an overlay address and port: %w",
				document.Egress.Via, document.Egress.Port, err)
		}

		serving := &internal.Preflight{
			Allow: document.Egress.PreflightAllow,
			DialRelay: func(ctx context.Context) (net.Conn, error) {
				return node.DialInOrg(ctx, via)
			},
			Log:  say,
			Done: runCtx.Done(),
		}

		ln, err := undelivered.Listen("tcp", listenAddr)
		if err != nil {
			return fmt.Errorf("binding the preflight proxy on loopback: %w", err)
		}
		proxyLn, proxy = ln, serving
		if opts.OnListen != nil {
			opts.OnListen(ln.Addr().String())
		}
		say("HTTPS_PROXY=http://%s", ln.Addr())

		wg.Go(func() {
			<-runCtx.Done()
			_ = ln.Close()
		})
		wg.Go(func() {
			if err := serving.Serve(ln); err != nil && runCtx.Err() == nil {
				say("proxy: stopped: %v", err)
			}
		})

		started = true
		return nil
	})
	if lost := enroll.LostIngress(runCtx, err); lost != nil {
		return lost
	}
	if revoked := enroll.Revoked(runCtx, err); revoked != nil {
		enroll.MarkRevoked(store, say)
		return revoked
	}
	if errors.Is(err, context.Canceled) {
		return nil
	}
	return err
}

func resolveIdentity(ctx context.Context, env enroll.Env, store *state.Store, node *tsnode.Node, addresses []netip.Addr) (state.Node, string, *enroll.Hop, error) {
	stored, err := store.LoadNode()
	enrolled := err == nil
	if err != nil && !state.IsNotEnrolled(err) {
		return state.Node{}, "", nil, err
	}

	base, client, err := enroll.Mothership(ctx, &env, stored, node, addresses)
	if err != nil {
		return state.Node{}, "", nil, err
	}
	if enrolled {
		return stored, base, client, nil
	}

	stored, err = enroll.Exchange(ctx, client.Client(), base, env, store)
	if err != nil {
		client.CloseIdleConnections()
		return state.Node{}, "", nil, err
	}
	return stored, base, client, nil
}

func heartbeat(node *tsnode.Node, say func(string, ...any)) func(context.Context) (report.Status, error) {
	return func(ctx context.Context) (report.Status, error) {
		seen, err := node.Status(ctx)
		if err != nil {
			return report.Status{}, err
		}
		if seen.ObservationsErr != nil {
			say("network observations incomplete: %v", seen.ObservationsErr)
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
		}, nil
	}
}
