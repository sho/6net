// Package join runs headless foreground 6net sessions driven by OVERLAY_*
// environment variables (such as sandbox and container connectors).
package join

import (
	"context"
	"errors"
	"net/netip"
	"os"
	"sync"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/forward"
	"github.com/sho/6net/client/internal/gateway"
	"github.com/sho/6net/client/internal/product"
	"github.com/sho/6net/client/internal/report"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/traffic"
	"github.com/sho/6net/client/internal/tsnode"
)

type (
	// Env is the join environment parsed from OVERLAY_* variables or stored state.
	Env = enroll.Env
	// EnrollmentOptions carries the machine-local options needed to turn stored
	// enrollment or node state into an Env.
	EnrollmentOptions = enroll.EnrollmentOptions
)

const (
	VarHeadURL         = enroll.VarHeadURL
	VarPreauthKey      = enroll.VarPreauthKey
	VarEnrollmentID    = enroll.VarEnrollmentID
	VarNonce           = enroll.VarNonce
	VarGatewayAddr     = enroll.VarGatewayAddr
	VarEphemeral       = enroll.VarEphemeral
	VarStateDir        = enroll.VarStateDir
	VarHostname        = enroll.VarHostname
	VarGatewayInsecure = enroll.VarGatewayInsecure
	VarGatewayCA       = enroll.VarGatewayCA
	VarExpiresAt       = enroll.VarExpiresAt
	VarProxyPort       = enroll.VarProxyPort
	// VarLeaveWithdrawnOpen, set to 1, leaves a connection that is open when
	// access to it is withdrawn as it is. Every reader here reads it, and
	// Env.LeaveWithdrawnOpen is the same thing for an Env made another way.
	VarLeaveWithdrawnOpen = enroll.VarLeaveWithdrawnOpen
)

func Read() (Env, error)                                      { return enroll.Read() }
func ReadOrRejoin() (Env, error)                              { return enroll.ReadOrRejoin() }
func ReadEnv(lookup func(string) (string, bool)) (Env, error) { return enroll.ReadEnv(lookup) }
func ReadEnvOrRejoin(lookup func(string) (string, bool)) (Env, error) {
	return enroll.ReadEnvOrRejoin(lookup)
}
func ReadJoin(lookup func(string) (string, bool)) (Env, error) { return enroll.ReadJoin(lookup) }
func ReadJoinOrRejoin(lookup func(string) (string, bool)) (Env, error) {
	return enroll.ReadJoinOrRejoin(lookup)
}
func EnvFromEnrollment(e state.Enrollment, opts EnrollmentOptions) (Env, error) {
	return enroll.EnvFromEnrollment(e, opts)
}
func EnvFromNode(n state.Node, opts EnrollmentOptions) (Env, error) {
	return enroll.EnvFromNode(n, opts)
}

// The two things a mode has before it has a config loop: the overlay, and the
// way to 6net over it. They are variables so that a test can run the whole of
// a mode over an overlay and a gateway of its own; nothing else assigns them.
var (
	joinOverlay = func(ctx context.Context, env enroll.Env, logf, warnf func(string, ...any)) (*tsnode.Node, []netip.Addr, error) {
		return enroll.JoinWith(ctx, env, logf, warnf, nil)
	}
	reach = resolveIdentity
	// untilIngressLost ends a session whose node is set to run only behind
	// the overlay ingress filter when that filter is lost.
	untilIngressLost = func(ctx context.Context, node *tsnode.Node, require bool) (context.Context, func()) {
		return enroll.UntilIngressLost(ctx, node, require)
	}
)

// forwarding is the forwarder Options.Forward asks for. It is a variable for the
// same reason, and for no other.
var forwarding = func(spec forward.Spec, node *tsnode.Node, say func(string, ...any)) *forward.Forwarder {
	f := &forward.Forwarder{
		Spec:      spec,
		Listen:    node.Listen,
		Attribute: gateway.Attributor(node.WhoIs),
		Ask:       node.Ask,
		Log:       say,
	}
	if spec.Kind == forward.KindSiteRuntime {
		f.SiteRuntimeSocket = spec.Socket
	}
	return f
}

// Options configures a foreground headless join session.
type Options struct {
	// Env is the join environment. When zero, Run reads OVERLAY_* variables
	// through LookupEnv (or os.LookupEnv).
	Env Env
	// LookupEnv overrides os.LookupEnv when Env is zero.
	LookupEnv func(string) (string, bool)
	// Product supplies optional product configuration when Env.Product is zero.
	Product product.ProductConfig
	// Forward optionally carries a single server-declared forwardable service
	// to a local Unix socket. Mutually exclusive with Env.Interface.
	Forward forward.Spec
	// Log receives lifecycle lines. Nil is silence, except for what the
	// overlay ingress filter has to say in interface mode on Linux, which
	// then goes to the process's standard logger.
	Log func(format string, args ...any)
	// LibraryLog receives verbose overlay library logs. Nil is quiet. The library calls it
	// on goroutines of its own, where a panic of it ends the process, as one of Log does on
	// those that this package starts.
	LibraryLog func(format string, args ...any)
}

// Run brings a headless node onto the overlay, exchanges once if not yet
// enrolled, beats presence and traffic, and applies config revisions until ctx
// is cancelled or a fatal refusal occurs. Returns nil on clean cancellation.
//
// A revoked node ends with sixnet.ErrNodeRevoked as exitcodes.EnrollRefused,
// whether the head or the config channel said so, and status.json says it too.
// The identity is kept.
//
// With Env.Interface the node runs the system's commands as root, by the
// process's PATH and with its environment: a program calls
// sixnet.SettleEnvironment before it calls Run.
//
// With Env.Interface, an engine's state that holds no identity to start on ends
// it with sixnet.ErrEngineState, also as exitcodes.EnrollRefused. By root on
// Linux it then starts only on a state directory that is root's and that nobody
// else may write in (state.ErrOpenDir), in which all that the client keeps is
// root's alone too (sixnet.ErrStateNotRoots, as exitcodes.Usage).
func Run(ctx context.Context, opts Options) error {
	if err := forward.CheckAllowed(opts.Forward); err != nil {
		return err
	}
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
		env, err = enroll.ReadEnv(lookup)
		if err != nil {
			return err
		}
		leftOpenBy = enroll.VarLeaveWithdrawnOpen
	}
	if opts.Forward != (forward.Spec{}) && env.Interface {
		return exitcodes.Wrap(exitcodes.Usage, errors.New("--forward cannot be used with --interface: a forwarding node stays in userspace"))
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
	defer func() {
		cancel()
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

	var forwarder *forward.Forwarder
	if opts.Forward != (forward.Spec{}) {
		forwarder = forwarding(opts.Forward, node, say)
		defer forwarder.Stop()
	}

	err = configs.Run(runCtx, func(document *config.Document) error {
		if err := document.Adopt(node, store); err != nil {
			if forwarder != nil {
				// The node goes on, and asks for a document again.
				configs.OnUnchanged = nil
				forwarder.Drop()
			}
			return err
		}
		if forwarder != nil {
			configs.OnUnchanged = func() { forwarder.Apply(runCtx, document) }
			forwarder.Apply(runCtx, document)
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
