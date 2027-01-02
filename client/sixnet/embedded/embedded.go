// Package embedded runs a userspace 6net overlay node inside an application
// process (such as a mobile app bound with gomobile), without leaking any
// internal or Tailscale types across the boundary.
package embedded

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"slices"
	"sync"
	"time"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/product"
	"github.com/sho/6net/client/internal/report"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/version"
)

// DefaultReadyTimeout bounds how long Join or Rejoin waits for the first config
// document after joining the overlay.
const DefaultReadyTimeout = 60 * time.Second

type (
	ConfigGrant    = tsnode.ConfigGrant
	Report         = tsnode.Report
	PeerPath       = tsnode.PeerPath
	LocalAddress   = tsnode.LocalAddress
	UDPProbe       = tsnode.UDPProbe
	PeerDiagnostic = tsnode.PeerDiagnostic
)

var (
	ErrNoGrant       = tsnode.ErrNoGrant
	ErrNoIdentity    = tsnode.ErrNoIdentity
	ErrRejoinRefused = tsnode.ErrRejoinRefused
	// ErrNodeRevoked is what a node ends with once it has been revoked.
	ErrNodeRevoked = tsnode.ErrNodeRevoked
	// ErrWithdrawn is what reading from or writing to a connection DialInOrg
	// gave fails with once the node has closed it because access to it was
	// withdrawn (Options.LeaveWithdrawnOpen). Open a new one.
	ErrWithdrawn = tsnode.ErrWithdrawn
	// ErrOwnAddress is DialInOrg's refusal of one of this node's own
	// addresses.
	ErrOwnAddress = tsnode.ErrOwnAddress
)

// HintDefaultRoute tells the underlying networking stack which interface carries
// the system default route (used on Darwin/iOS from NWPathMonitor).
func HintDefaultRoute(ifName string) { tsnode.HintDefaultRoute(ifName) }

// OverlayRange returns 6net's IPv6 ULA prefix (fd06:6e7::/48).
func OverlayRange() netip.Prefix { return tsnode.OverlayRange() }

// DecodeEnrollment parses a bare enrollment JSON object or an API response
// envelope ({"enrollment":{...}}) without echoing secrets in errors. Any origin
// embedded in the untrusted JSON is cleared so callers must pin trusted origins
// out of band if needed.
func DecodeEnrollment(raw []byte) (state.Enrollment, error) {
	const limit = 64 << 10
	if len(raw) > limit {
		return state.Enrollment{}, errors.New("the join material exceeds 64 KiB")
	}
	var wrapped struct {
		Enrollment json.RawMessage `json:"enrollment"`
	}
	if json.Unmarshal(raw, &wrapped) != nil {
		return state.Enrollment{}, errors.New("the join material is not JSON")
	}
	if wrapped.Enrollment != nil {
		raw = wrapped.Enrollment
	}
	var e state.Enrollment
	if json.Unmarshal(raw, &e) != nil {
		return state.Enrollment{}, errors.New("the join material is not an enrollment")
	}
	e.Origin = ""
	if e.PreauthKey == "" {
		return state.Enrollment{}, errors.New("the join material names no preauth_key")
	}
	return e, nil
}

// Options configures an embedded userspace overlay node.
type Options struct {
	// StateDir holds node.json and the tsnet key directory. Required.
	StateDir string
	// Hostname is the tailnet hostname used on a first Join (ignored on Rejoin).
	Hostname string
	// Product supplies optional product configuration. Zero uses 6net defaults.
	Product product.ProductConfig
	// ReadyTimeout bounds waiting for the first config document, and before
	// that, on a node that has applied none yet, waiting for the network to
	// name its gateway: each by itself. Zero uses DefaultReadyTimeout.
	ReadyTimeout time.Duration
	// Log receives lifecycle and overlay log lines. Nil is silence.
	// Goroutines that this package and the overlay library start call it too, and a
	// panic of it there ends the process.
	Log func(format string, args ...any)
	// LeaveWithdrawnOpen leaves a connection that is open when access to it
	// is withdrawn as it is, which is what the library did before it closed
	// them. False, the default, closes it within a few seconds of the node
	// being told: reading from it or writing to it then fails with an error
	// that says so.
	LeaveWithdrawnOpen bool
	// OnEnded is invoked at most once if the node ends unexpectedly after it is
	// running: the config channel was refused, or the node was revoked
	// (ErrNodeRevoked), which the head can say as well as the config channel. It
	// is not called on Close. Calling Node.Close from inside OnEnded is safe.
	// A revoked node closes itself once OnEnded returns. A node that ended
	// for any other reason is not closed, and holds its state directory
	// until Close is called: a Rejoin before that finds the directory held
	// by this same program (state.ErrBusy, and state.ErrHeldHere). Close the
	// node, then Rejoin.
	OnEnded func(err error)
}

// JoinMetrics records startup timings and initial network status for a Join or
// Rejoin call.
type JoinMetrics struct {
	Addresses []netip.Addr
	Name      string
	NodeID    string
	Netmap    time.Duration
	Exchange  time.Duration
	Ready     time.Duration
	Relayed   bool
	HomeDERP  string
}

// Node is one running embedded userspace overlay session.
type Node struct {
	nodeID   string
	statusFn func(context.Context) (Report, error)
	dialFn   func(context.Context, netip.AddrPort) (net.Conn, error)
	readyFn  func() bool
	revFn    func() int64
	closeFn  func()
	// downFn runs what it is given once the engine that closeFn closes is down
	// (tsnode.Node.AfterClose). With none it is down when closeFn returns.
	downFn func(func())
	// release lets the state directory go (state.Occupy). It is called
	// last, once the engine is down, and closed says that it was (holds).
	release   func()
	closed    bool
	releaseMu sync.Mutex
	attachFn  func(context.Context, state.Enrollment) (string, error)
	attachMu  sync.Mutex
	closeOnce sync.Once
	ended     chan error

	mu       sync.Mutex
	grants   []ConfigGrant
	started  bool
	endedErr error
}

// Join brings a new embedded node up from enrollment material, exchanges once
// for a node credential, starts presence reporting and the config channel, and
// blocks until the first config document is adopted (or ctx/ReadyTimeout ends).
// Cancelling ctx cancels startup; once Join returns a running *Node, call Close
// to shut it down.
func Join(ctx context.Context, enrollment state.Enrollment, opts Options) (*Node, JoinMetrics, error) {
	env, err := enroll.EnvFromEnrollment(enrollment, enroll.EnrollmentOptions{
		StateDir: opts.StateDir,
		Hostname: opts.Hostname,
	})
	if err != nil {
		return nil, JoinMetrics{}, err
	}
	env.Product = opts.Product
	env.LeaveWithdrawnOpen = opts.LeaveWithdrawnOpen
	return bring(ctx, env, state.Node{}, false, opts)
}

// Rejoin brings an already-enrolled embedded node back up from the identity in
// opts.StateDir without presenting a pre-auth key or exchanging again. Returns
// state.ErrNotEnrolled if opts.StateDir holds no node identity.
func Rejoin(ctx context.Context, opts Options) (*Node, JoinMetrics, error) {
	if opts.StateDir == "" {
		return nil, JoinMetrics{}, errors.New("embedded: StateDir is required")
	}
	stored, err := (&state.Store{Dir: opts.StateDir}).LoadNode()
	if err != nil {
		return nil, JoinMetrics{}, err
	}
	env, err := enroll.EnvFromNode(stored, enroll.EnrollmentOptions{
		StateDir: opts.StateDir,
		Hostname: opts.Hostname,
	})
	if err != nil {
		return nil, JoinMetrics{}, err
	}
	env.Product = opts.Product
	env.LeaveWithdrawnOpen = opts.LeaveWithdrawnOpen
	return bring(ctx, env, stored, true, opts)
}

// join is enroll.Join, where a test can see what a node is brought up with.
var join = enroll.Join

func bring(ctx context.Context, env enroll.Env, stored state.Node, enrolled bool, opts Options) (*Node, JoinMetrics, error) {
	logf := opts.Log
	if logf == nil {
		logf = func(string, ...any) {}
	}
	readyTimeout := opts.ReadyTimeout
	if readyTimeout <= 0 {
		readyTimeout = DefaultReadyTimeout
	}

	// The state directory is this node's from before it comes up until it
	// is closed (state.Occupy): a second node on it is a second engine on
	// one identity, and a command that changes the identity must find it in
	// use. One that is held ends this with ErrBusy. Whatever ends the
	// bringing up below lets it go, and so does Close, each once the node's
	// engine is down.
	release, err := state.Occupy(env.StateDir)
	if err != nil {
		return nil, JoinMetrics{}, err
	}
	return bringHeld(ctx, env, stored, enrolled, opts, logf, readyTimeout, release)
}

// bringHeld is bring with the state directory held. A node it answers lets
// the directory go when it is closed, after its engine is down (release). On
// an error it is let go here, once the engine is down, whether or not the node
// came up, and so it is where a panic passes, as one of logf, in the join or after it,
// with the node closed first.
func bringHeld(ctx context.Context, env enroll.Env, stored state.Node, enrolled bool, opts Options, logf func(string, ...any), readyTimeout time.Duration, release func()) (made *Node, _ JoinMetrics, reterr error) {
	letGo := func() { enroll.AfterClosing(env.StateDir, release) }
	var tsNode *tsnode.Node
	defer func() {
		if made != nil {
			return
		}
		defer letGo() // Also where the close panics, as it says something to logf.
		if reterr == nil && tsNode != nil {
			tsNode.Close() // A panic is passing, and nobody else has the node.
		}
	}()
	t0 := time.Now()
	tsNode, addresses, err := join(ctx, env, logf)
	store := &state.Store{Dir: env.StateDir}
	if err != nil {
		letGo = func() { tsnode.AfterFailed(err, release) }
		if errors.Is(err, tsnode.ErrNodeRevoked) {
			markRevoked(store, logf)
		}
		return nil, JoinMetrics{}, fmt.Errorf("join: %w", err)
	}
	// Every way out below that is an error closes the node first.
	letGo = func() { tsNode.AfterClose(release) }
	netmap := time.Since(t0)
	logf("embedded: netmap in %s, %d address(es)", netmap.Round(time.Millisecond), len(addresses))

	confirming, stop := context.WithTimeout(enroll.WithGatewayWait(ctx, enroll.GatewayWait{Say: logf}), readyTimeout)
	base, client, err := enroll.Mothership(confirming, &env, stored, tsNode, addresses)
	stop()
	if err != nil {
		if errors.Is(err, tsnode.ErrNodeRevoked) {
			markRevoked(store, logf)
		}
		tsNode.Close()
		return nil, JoinMetrics{}, fmt.Errorf("mothership hop: %w", err)
	}

	var exchange time.Duration
	if !enrolled {
		t1 := time.Now()
		exchangeCtx, stop := tsNode.UntilRevoked(ctx)
		defer stop()
		stored, err = enroll.Exchange(enroll.WithLog(exchangeCtx, logf), client.Client(), base, env, store)
		if err != nil {
			if revoked := enroll.Revoked(exchangeCtx, err); revoked != nil {
				err = revoked
			}
			client.CloseIdleConnections()
			tsNode.Close()
			return nil, JoinMetrics{}, fmt.Errorf("exchange: %w", err)
		}
		exchange = time.Since(t1)
		logf("embedded: exchanged in %s, node %s", exchange.Round(time.Millisecond), stored.NodeID)
	}

	node, metrics, err := startNode(ctx, tsNode, addresses, stored, store, base, client, t0, netmap, exchange, readyTimeout, logf, opts.OnEnded)
	if err != nil {
		return nil, JoinMetrics{}, err
	}
	node.holds(release)
	return node, metrics, nil
}

// holds gives a node the state directory's lock to let go of when it is
// closed, and it is let go at no other time: a node that ended and was not
// closed still holds it. A node that is revoked the moment it is started
// closes itself as it ends, and one that has closed already lets the
// directory go here.
func (n *Node) holds(release func()) {
	n.releaseMu.Lock()
	defer n.releaseMu.Unlock()
	if n.closed {
		n.letGo(release)
		return
	}
	n.release = release
}

// letGo lets the directory go once nothing is running in it. An engine that
// Close did not wait for keeps it, so that no other is started on the same
// directory beside it.
func (n *Node) letGo(release func()) {
	if n.downFn == nil {
		release()
		return
	}
	n.downFn(release)
}

func startNode(
	startCtx context.Context,
	tsNode *tsnode.Node,
	addresses []netip.Addr,
	stored state.Node,
	store *state.Store,
	base string,
	client *enroll.Hop,
	t0 time.Time,
	netmap, exchange, readyTimeout time.Duration,
	logf func(string, ...any),
	onEnded func(error),
) (started *Node, _ JoinMetrics, reterr error) {
	runCtx, cancel := tsNode.UntilRevoked(context.Background())
	configs := config.New(base, stored, store, client)
	configs.Log = logf

	n := &Node{
		nodeID:   stored.NodeID,
		statusFn: tsNode.Status,
		dialFn:   tsNode.DialPeer,
		readyFn:  configs.Ready,
		revFn:    configs.Revision,
		ended:    make(chan error, 1),
		closeFn: func() {
			cancel()
			client.CloseIdleConnections()
			tsNode.Close()
		},
		downFn: tsNode.AfterClose,
		attachFn: func(ctx context.Context, e state.Enrollment) (string, error) {
			// The credential on disk, and the trust root the last document
			// left there.
			identity, err := store.LoadNode()
			if err != nil {
				return "", err
			}
			// The node that is running is the one the caller means. An
			// identity that has changed on disk under it is not.
			attached, err := enroll.Spend(ctx, client, base, store, identity, stored.NodeID, e, state.ViaEnrollment, time.Now())
			return attached.NetworkID, err
		},
	}

	defer func() {
		if started == nil && reterr == nil {
			n.Close() // A panic is passing: the loops below end as well.
		}
	}()

	presence := &report.Reporter{
		BaseURL:    base,
		Credential: stored.NodeCredential,
		HTTP:       client,
		Status:     heartbeat(tsNode, logf),
		Ready:      configs.Ready,
		Refused:    configs.Refused,
		Log:        logf,
	}
	go presence.Run(runCtx)
	go n.follow(runCtx, configs, tsNode, store, logf, onEnded)

	if err := n.awaitReady(startCtx, readyTimeout); err != nil {
		n.Close()
		return nil, JoinMetrics{}, err
	}
	n.mu.Lock()
	if n.endedErr != nil {
		endedErr := n.endedErr
		n.mu.Unlock()
		n.Close()
		return nil, JoinMetrics{}, fmt.Errorf("the config channel ended as the node came up: %w", endedErr)
	}
	n.started = true
	n.mu.Unlock()

	ready := time.Since(t0)
	logf("embedded: up in %s", ready.Round(time.Millisecond))

	seen, _ := tsNode.Status(startCtx)
	metrics := JoinMetrics{
		Addresses: slices.Clone(addresses),
		Name:      seen.Name,
		NodeID:    stored.NodeID,
		Netmap:    netmap,
		Exchange:  exchange,
		Ready:     ready,
		Relayed:   seen.Relayed,
		HomeDERP:  seen.HomeDERP,
	}
	return n, metrics, nil
}

func (n *Node) follow(
	ctx context.Context,
	configs *config.Client,
	tsNode *tsnode.Node,
	store *state.Store,
	logf func(string, ...any),
	onEnded func(error),
) {
	err := configs.Run(ctx, func(document *config.Document) error {
		if err := document.Adopt(tsNode, store); err != nil {
			return err
		}
		if err := store.ClearRevoked(); err != nil {
			logf("embedded: %v", err)
		}
		// Nor is it one whose daemon stopped: a `6net serve` that once ran
		// this device may have left its last word, and this writes no
		// status to replace it.
		if err := store.ClearStopped(); err != nil {
			logf("embedded: %v", err)
		}
		n.mu.Lock()
		n.grants = slices.Clone(document.Grants)
		n.mu.Unlock()
		logf("embedded: config rev %d applied, %d grant(s)", document.Revision, len(document.Grants))
		return nil
	})
	revoked := enroll.Revoked(ctx, err)
	if revoked != nil {
		err = revoked
		markRevoked(store, logf)
		// Last, so the callback still has a node. An engine left running would
		// go on polling a head that has already refused it.
		defer n.Close()
	} else if ctx.Err() != nil {
		return
	}
	logf("embedded: the node ended: %v", err)
	n.mu.Lock()
	n.endedErr = err
	callOnEnded := n.started && onEnded != nil
	n.mu.Unlock()
	select {
	case n.ended <- err:
	default:
	}
	if callOnEnded {
		onEnded(err)
	}
}

func markRevoked(store *state.Store, logf func(string, ...any)) {
	if err := store.MarkRevoked(time.Now(), version.Connector); err != nil {
		logf("embedded: could not write down that this device was revoked: %v", err)
	}
}

func (n *Node) awaitReady(ctx context.Context, timeout time.Duration) error {
	deadline := time.NewTimer(timeout)
	defer deadline.Stop()
	tick := time.NewTicker(100 * time.Millisecond)
	defer tick.Stop()
	for !n.Ready() {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case err := <-n.ended:
			return fmt.Errorf("the config channel ended before its first document: %w", err)
		case <-deadline.C:
			return fmt.Errorf("no config document within %s", timeout)
		case <-tick.C:
		}
	}
	return nil
}

// NodeID returns this node's control-plane identifier.
func (n *Node) NodeID() string { return n.nodeID }

// Ready reports whether at least one config document has been adopted.
func (n *Node) Ready() bool { return n.readyFn() }

// Revision returns the latest adopted config revision (state.NoRevision before
// the first document).
func (n *Node) Revision() int64 { return n.revFn() }

// Grants returns a copy of the latest adopted organization grants.
func (n *Node) Grants() []ConfigGrant {
	n.mu.Lock()
	defer n.mu.Unlock()
	return slices.Clone(n.grants)
}

// Status queries the live overlay node for its addresses, peer paths, and relay state.
func (n *Node) Status(ctx context.Context) (Report, error) { return n.statusFn(ctx) }

// DialInOrg opens a TCP connection to dst pinned to this node's own overlay
// address in dst's organization. dst is another device's: one of this node's
// own addresses is refused with ErrOwnAddress, and nothing is dialled where the
// node cannot tell whether it is one.
func (n *Node) DialInOrg(ctx context.Context, dst netip.AddrPort) (net.Conn, error) {
	return n.dialFn(ctx, dst)
}

// Attach gives this running node to the tenant an enrollment was minted by,
// and answers the id of the network it joined. The node keeps its key, its
// credential and every address it has; the new network's addresses arrive
// with the next config document (Grants).
//
// Calling it is the consent, for the node that is running: Join and Rejoin
// never attach, and an identity that has changed on disk under this node is
// not added. An enrollment for a different 6net installation, one that does
// not name its gateway's certificate and port, or one past its expiry, is
// refused without being presented. Asking again with the same enrollment
// answers the same.
func (n *Node) Attach(ctx context.Context, enrollment state.Enrollment) (string, error) {
	n.attachMu.Lock()
	defer n.attachMu.Unlock()
	return n.attachFn(ctx, enrollment)
}

// Ended receives an error if the node ends unexpectedly while it is running:
// ErrNodeRevoked once it has been revoked, or a refusal by the config channel.
func (n *Node) Ended() <-chan error { return n.ended }

// Close stops background loops and shuts down the embedded overlay engine.
// Calling Close multiple times is safe. The engine is waited for for five
// seconds; one that takes longer keeps the state directory until it is down, so
// that Join and Rejoin on it answer state.ErrBusy, and state.ErrHeldHere.
func (n *Node) Close() {
	n.closeOnce.Do(func() {
		if n.closeFn != nil {
			n.closeFn()
		}
		// After the engine is down, and not before: the directory is free
		// once nothing is running in it.
		n.releaseMu.Lock()
		n.closed = true
		release := n.release
		n.releaseMu.Unlock()
		if release != nil {
			n.letGo(release)
		}
	})
}

func heartbeat(node *tsnode.Node, logf func(string, ...any)) func(context.Context) (report.Status, error) {
	return func(ctx context.Context) (report.Status, error) {
		seen, err := node.Status(ctx)
		if err != nil {
			return report.Status{}, err
		}
		if seen.ObservationsErr != nil {
			logf("embedded: network observations incomplete: %v", seen.ObservationsErr)
		}
		addresses := make([]string, 0, len(seen.Addresses))
		for _, a := range seen.Addresses {
			addresses = append(addresses, a.String())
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
