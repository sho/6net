// Package serve is a server's whole life on the overlay: come up, hold the
// config channel open, beat presence, and run whatever relay the organization
// has approved — for as long as somebody lets it.
//
// It is `join`'s loop grown a memory. A case node is handed its material by the
// Builder on every start and forgets everything when it goes; a server is
// enrolled once, by a person, and has to come back from a reboot on its own.
// That difference is the whole of this package: there are two ways in, and
// which one a start takes is decided by what is on disk.
//
//   - **Reconnect.** node.json is there, so this node has an identity. It
//     rejoins the head on the node key tsnet persisted beside it — with no
//     pre-auth key, which was single-use and expired ten minutes after it was
//     minted — and it does NOT exchange: that already happened, and the
//     material it happened with was purged an hour later.
//   - **First start.** node.json is absent and enrollment.json is there. The
//     enrollment is spent on an identity and then cleared, because what is left
//     is an hour-lived bearer of two secrets and node.json now holds everything
//     a rejoin needs.
//
// Anything else is a refusal, and each one names what a person has to type.
// A refusal is not a retry: `serve` runs under a supervisor that reads the exit
// code, and exit 2, 3, 4 and 5 all mean "do not start me again" (internal/
// exitcodes). Restarting into a refusal is a loop nobody watches.
package serve

import (
	"context"
	"errors"
	"fmt"
	"net/netip"
	"path/filepath"
	"strings"
	"time"

	"github.com/sho/6net/client/internal/product"

	"github.com/sho/6net/client/internal/attach"
	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/forward"
	"github.com/sho/6net/client/internal/socks"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/version"
)

// DefaultEgressPort is the port a server offers its egress relay on unless
// somebody says otherwise. It is a declaration and not a permission: what the
// relay binds is whatever port the APPROVED service in the config document
// names, which is this one until a person changes it.
const DefaultEgressPort = 8443

// Options are what the command line says, already defaulted. The defaults
// belong to the command, where an operator can see and override them, not here
// — see cmd/connector.
type Options struct {
	Product   product.ProductConfig
	Lifecycle Lifecycle
	// StateDir is where this node's identity lives, and where tsnet keeps the
	// node key that brings it back.
	StateDir string
	// Enrollments is why this daemon takes no enrolment that a command leaves in
	// the state directory (internal/attach), and nil where it takes them. With
	// one it looks for none, and its status says so.
	Enrollments *state.EnrollmentsStatus
	// Hostname is the name to join under on a FIRST start. A reconnect ignores
	// it and uses the name the head already knows this node by.
	Hostname string
	// EgressPort is the port this node advertises its egress relay on. It is a
	// declaration and not a permission: what the relay actually binds is the
	// port of the APPROVED service in the config document.
	EgressPort int
	// Interface puts the overlay on a real network interface rather than a
	// netstack inside this process, so the machine's own programs can reach
	// it. It needs root, which is why only `install --interface` sets it.
	Interface bool
	// LeaveWithdrawnOpen leaves a connection that is open when access to it
	// is withdrawn as it is (tsnode.Options). No flag of `6net serve` sets
	// it; it is for a program that runs the daemon as a library.
	LeaveWithdrawnOpen bool
	// Forward is `--forward`: the one declared service this node carries to a
	// local socket (internal/forward). The zero Spec forwards nothing. A node
	// that forwards offers nothing on its heartbeat and runs no relay.
	Forward forward.Spec
	// Socks5 is `--socks5`: where programs on this machine reach the overlay
	// through this node (internal/socks). The zero Spec is no proxy. Only a
	// node in userspace has one.
	Socks5 socks.Spec
	// ForwardShares is `--forward-shares`: carry each port this node shares to
	// the same port on this machine (forward.Shares). Only a node in userspace
	// does, and not one that forwards or runs a relay.
	ForwardShares bool
	// RequireIngressFilter makes a missing overlay ingress filter fatal in
	// every case: a start in interface mode is refused where it cannot be
	// installed, even for a node that last ran there, and a node whose filter
	// is found missing and cannot be put back stops. Off, a node that last
	// ran in interface mode starts without it and says so.
	RequireIngressFilter bool
	// AllowUnfilteredInterface starts a node that has joined in interface
	// mode where the filter cannot be installed, whatever is written down of
	// how it last ran (tsnode.Options). With RequireIngressFilter it is a
	// usage error.
	AllowUnfilteredInterface bool
}

// ErrIngressFilterLost is a node stopped because its overlay ingress filter
// is out and not coming back by itself, where Options.RequireIngressFilter
// says it must not run without one.
var ErrIngressFilterLost = enroll.ErrIngressFilterLost

// watchIngress has fn told the state of node's overlay ingress filter, now and
// after each change in it. It is a variable so that a test can stand in a
// filter.
//
// Watched first and then read, so that a change between the two is told.
var watchIngress = func(node enroll.IngressWatched, fn func(tsnode.Ingress)) {
	node.WatchIngress(fn)
	fn(node.Ingress())
}

// ingressLost is why a node must stop for the filter's state, or nil.
func ingressLost(require bool, in tsnode.Ingress) error {
	return enroll.IngressLost(require, in)
}

// Session is a node that is up on the overlay: the tsnet node and the addresses
// the head just attributed to it.
type Session struct {
	Node      *tsnode.Node
	Addresses []netip.Addr
	// Close puts the node back down. Nil is nothing to put down, which is what
	// a test that never joined anything has.
	Close func()
}

func (s Session) close() {
	if s.Close != nil {
		s.Close()
	}
}

// Attendance is everything the long-lived half runs on: a node that is up on
// the overlay, the identity it holds, and where both are written down.
type Attendance struct {
	Env      enroll.Env
	Store    *state.Store
	Identity state.Node
	Session  Session
}

// Deps is the network, behind func fields.
//
// What Run decides — which door this start takes, whether the enrollment is
// spent, when it is forgotten, which refusals never reach the head at all — is
// worth testing, and none of it needs an overlay. What is behind these three is
// the part that does; Default fills them with the real thing.
type Deps struct {
	// Join brings this node up on the overlay. enroll.JoinOrWait, outside the
	// tests: noAddress is asked each time the head gives the node no address,
	// and the join goes on waiting for one while it answers true. It is nil on
	// a first start, which does not wait.
	Join func(ctx context.Context, env enroll.Env, noAddress func(context.Context) bool) (Session, error)

	// Exchange trades the enrollment's nonce for this node's identity and
	// writes it down. Only the first-start door reaches it.
	Exchange func(ctx context.Context, env enroll.Env, store *state.Store, session Session) (state.Node, error)

	// Attend is the long-lived half: presence, the config channel, and the
	// relay the documents reconcile. It returns when the context ends or a
	// refusal is fatal.
	Attend func(ctx context.Context, opts Options, a Attendance) error

	// Log is where serve says what it is doing. Nil is silence.
	Log func(format string, args ...any)

	// NoPlaceLook is how long a daemon the head gives no address waits before
	// it looks again. Zero is NoPlaceLook, the constant.
	NoPlaceLook time.Duration
}

// Run is `connector serve`: one node, held on the overlay until ctx ends.
//
// It returns nil on a clean stop — a supervisor's SIGTERM, cancelling ctx,
// whether the node attends, waits for a place or for the network to name its
// gateway, or is still joining — and otherwise the error the caller turns into
// an exit code with exitcodes.Of. A too-old capver comes back from Attend as a
// fatal error and is returned as one: there is no fail-static mode, because the
// config channel is what carries revocations and allowlists, and a node that
// kept serving while its lifeline was being refused would be a node nobody could
// revoke.
//
// A revoked device ends with tsnode.ErrNodeRevoked as exitcodes.EnrollRefused,
// whether the head or the config channel said so, and status.json says it too.
// The identity stays on disk.
func Run(ctx context.Context, opts Options, deps Deps) error {
	if err := forward.CheckAllowed(opts.Forward); err != nil {
		return err
	}
	logf := deps.Log
	if logf == nil {
		logf = func(string, ...any) {}
	}

	if opts.StateDir != "" {
		// One directory from here on, by its plain path (state.ErrUncleanDir).
		opts.StateDir = filepath.Clean(opts.StateDir)
	}
	store := &state.Store{Dir: opts.StateDir}

	env, identity, spend, err := door(store, opts)
	if err != nil {
		return err
	}
	env.Product = opts.Product
	env.Interface = opts.Interface
	env.LeaveWithdrawnOpen = opts.LeaveWithdrawnOpen
	// Whether this node last came up in interface mode, from what the daemon
	// wrote down then. Without an identity the answer is no.
	env = enroll.WithLastMode(env, store)
	env.RequireIngressFilter = opts.RequireIngressFilter
	env.AllowUnfilteredInterface = opts.AllowUnfilteredInterface

	waiting := &placeless{run: ctx, store: store, opts: opts, logf: logf, every: deps.NoPlaceLook}
	// Only a device that has its identity waits. A first start has an
	// enrollment to spend, whose key lasts ten minutes and whose nonce an
	// hour, and `status` has no word for a device with no place that has no
	// identity either: given no address it ends, as it always has, and is
	// started again while the enrollment lasts.
	noAddress := waiting.look
	if spend {
		noAddress = nil
	}
	session, err := deps.Join(ctx, env, noAddress)
	waiting.stop()
	if err != nil {
		if errors.Is(err, tsnode.ErrNodeRevoked) {
			enroll.MarkRevoked(store, logf)
		}
		if waiting.said && ctx.Err() != nil && !errors.Is(err, tsnode.ErrNodeRevoked) {
			// Stopped while it waited for a place: a clean stop, as it is of
			// a daemon that has one.
			return nil
		}
		if toldToStop(ctx, err) {
			// Stopped while it was still joining: the same.
			return nil
		}
		return err
	}
	// The overlay ingress filter's status, from now and at every change in
	// it, whether or not a config document ever arrives; and gone once the
	// node, and the filter with it, has closed. What the filter has to say
	// in words, the node says itself (tsnode.Options.Warnf).
	//
	// told is the context this daemon was started on, which only a stop ends.
	// What follows may also end for the filter, or for the head.
	told := ctx
	ctx, lost := context.WithCancelCause(ctx)
	defer lost(nil)
	// What is in the directory is another 6net's to write where this daemon ends for
	// one (state.PassedOver).
	anothers := func() bool { return errors.As(context.Cause(told), new(ForAnother)) }
	publish := func(in tsnode.Ingress) {
		if anothers() {
			return
		}
		if err := recordIngress(store, in, time.Now()); err != nil {
			logf("could not write the overlay ingress filter's status: %v", err)
		}
		if err := ingressLost(opts.RequireIngressFilter, in); err != nil {
			lost(err)
		}
	}
	defer func() {
		if anothers() {
			return
		}
		if err := store.ClearIngress(); err != nil {
			logf("%v", err)
		}
	}()
	defer session.close()
	if waiting.said {
		// The mark goes before anything else is done with the place: the next
		// snapshot is not written until a config has been applied.
		if err := store.ClearNoPlace(); err != nil {
			logf("could not take back that this device has no place: %v", err)
		}
		logf("this device has a place again")
	}
	logf("joined as %s with %d address(es)", env.Hostname, len(session.Addresses))
	watchIngress(session.Node, publish)

	// The head takes the overlay away before the config channel can say the
	// node was revoked, so the head's own answer has to end the session too.
	ctx, stop := session.Node.UntilRevoked(ctx)
	defer stop()
	// What follows may wait for the network to name the gateway before it sends
	// it anything (enroll.ConfirmGateway), and then the status says so.
	ctx = enroll.WithGatewayWait(ctx, enroll.GatewayWait{Say: logf, Enrollments: opts.Enrollments, Passed: anothers})

	if spend {
		if identity, err = deps.Exchange(ctx, env, store, session); err != nil {
			if lost := enroll.LostIngress(ctx, err); lost != nil {
				return lost
			}
			if revoked := enroll.Revoked(ctx, err); revoked != nil {
				return revoked
			}
			if toldToStop(told, err) {
				// Stopped during the exchange: a clean stop. The enrollment
				// is where it was, for the next start.
				return nil
			}
			return err
		}
		logf("exchanged: node %s", identity.NodeID)
		// The gateway that answered, which the network may have named at another
		// address than the enrollment did.
		if at, err := netip.ParseAddr(identity.GatewayAddr); err == nil {
			env.GatewayAddr = netip.AddrPortFrom(at, uint16(identity.GatewayPort))
		}

		// The moment there is an identity, and not before: node.json now holds
		// everything a rejoin needs, and what is left in enrollment.json is an
		// hour-lived bearer of two secrets that can buy nothing more. A clear
		// that failed is worth saying and not worth stopping for — the material
		// is spent either way, and a node that refused to serve over it would be
		// one a stale file could take down.
		if err := store.ClearEnrollment(); err != nil {
			logf("could not forget the spent enrollment: %v", err)
		}
	}

	// The node is up, and has its identity: how it came up is written down
	// for the next start to read (state.Store.RanOnInterface).
	if err := enroll.RecordMode(store, identity, session.Node, logf); err != nil {
		return err
	}

	err = deps.Attend(ctx, opts, Attendance{
		Env: env, Store: store, Identity: identity, Session: session,
	})
	if lost := enroll.LostIngress(ctx, err); lost != nil {
		return lost
	}
	// Attend has drained its heartbeats, so none can write over the mark. The
	// engine is still up: closing it can wait out a poll's backoff, and the
	// mark must not depend on that finishing.
	if revoked := enroll.Revoked(ctx, err); revoked != nil {
		enroll.MarkRevoked(store, logf)
		return revoked
	}
	if errors.Is(err, context.Canceled) {
		return nil
	}
	return err
}

// ForAnother is the cause of a context that ends this daemon because another 6net may run
// on its directory. It has a type of its own because a caller that stops a daemon may do
// so with any error as the cause, and with state.ErrBusy of another directory.
type ForAnother struct{ Err error }

func (e ForAnother) Error() string { return e.Err.Error() }

// toldToStop reports a start that ended because the daemon was told to stop
// before it had joined: the context it was started on is done, and the error
// is a cancelled context's. Run then returns nil, as it does for a daemon
// that is stopped once it attends: the supervisor asked, and nothing failed.
// An error that is anything else stays the failure it is, whenever the stop
// came: a join that was refused, or that could not reach the head, is not
// made a clean stop by a signal that arrives beside it. And a cancellation
// that is not the daemon's own, with its context still running, is a
// failure too.
func toldToStop(ctx context.Context, err error) bool {
	return ctx.Err() != nil && errors.Is(err, context.Canceled)
}

// NoPlaceLook is how long a daemon the head gives no address waits before it
// looks again, where Deps.NoPlaceLook is zero. A look reads what the engine
// already holds and sends the head nothing: the engine keeps the one poll of
// the head that a running node keeps, and the head's next netmap is what gives
// the address. So the wait costs the head and the control plane no more than
// a device that lost its place while it ran, and the device is on the overlay
// within this long of being given one.
const NoPlaceLook = 5 * time.Second

// noPlaceMark is how often a waiting daemon writes down that it still waits:
// the heartbeat's interval, which is how often one with a place writes.
const noPlaceMark = 30 * time.Second

// placeless is a daemon the head gives no overlay address: a device with no
// place in any organization. It does not stop. It says what it knows of why,
// in the log and in status.json, and looks again until it is given a place,
// it is stopped, or the head removes it.
type placeless struct {
	// run is the daemon's own context: what the wait starts beside itself
	// runs on it, and not on a look's, which is one part of the join's.
	run   context.Context
	store *state.Store
	opts  Options
	logf  func(string, ...any)
	every time.Duration
	// now is the clock, and nil the real one.
	now func() time.Time

	said   bool
	marked time.Time
	// lapsed is the organizations the log has said this device's sign-in has
	// lapsed in.
	lapsed string

	// stopHandoffs ends the taking of handoffs that the first look started,
	// and waits for it. Nil until then.
	stopHandoffs func()
}

// stop ends what a wait started beside itself. The mark is not its to take
// back: Run does that once the device has a place.
func (p *placeless) stop() {
	if p.stopHandoffs != nil {
		p.stopHandoffs()
		p.stopHandoffs = nil
	}
}

// refuseHandoffs answers, for as long as the daemon waits, every enrolment a
// command leaves for it (internal/attach). The daemon holds the state
// directory and says it takes handoffs from the moment it has it, so a
// command leaves one; a daemon with no address has no hop to the gateway to
// present it by, and would otherwise leave the command to wait a minute for
// nothing. Each is taken and answered at once that the device has no place,
// which spends nothing.
func (p *placeless) refuseHandoffs() {
	if p.opts.Enrollments != nil {
		return
	}
	run := p.run
	if run == nil {
		run = context.Background()
	}
	ctx, cancel := context.WithCancel(run)
	done := make(chan struct{})
	// It looks once a second, as the attending daemon's does.
	watcher := attach.Watcher{Store: p.store, Log: p.logf}
	go func() {
		defer close(done)
		watcher.RunWithNoPlace(ctx)
	}()
	p.stopHandoffs = func() {
		cancel()
		<-done
	}
}

// look is tsnode.Options.NoAddress: called each time the engine is found with
// no address, it says so once, keeps status.json's word fresh, and waits. It
// answers false when the daemon is stopped.
func (p *placeless) look(ctx context.Context) bool {
	now := time.Now
	if p.now != nil {
		now = p.now
	}
	if !p.said {
		p.said = true
		p.lapsed = strings.Join(signInLapsed(p.store, now()), ", ")
		p.logf("%s", noPlace(p.store, p.opts, now()))
		p.refuseHandoffs()
	}
	if at := now(); p.marked.IsZero() || at.Sub(p.marked) >= noPlaceMark {
		p.marked = at
		if err := p.store.MarkWaiting(at, version.Connector, p.opts.Enrollments); err != nil {
			p.logf("could not write down that this device has no place: %v", err)
		}
		// A sign-in whose time passes while the daemon waits is said when it
		// does: by this machine's clock it had not lapsed when the wait began,
		// and the mark that was just written lists it now.
		if lapsed := strings.Join(signInLapsed(p.store, at), ", "); lapsed != "" && lapsed != p.lapsed {
			p.lapsed = lapsed
			p.logf("this device's sign-in to %s has expired: run `%s login` on it to sign in again", lapsed, p.opts.Product.Resolve().Name)
		}
	}

	every := p.every
	if every <= 0 {
		every = NoPlaceLook
	}
	wait := time.NewTimer(every)
	defer wait.Stop()
	select {
	case <-ctx.Done():
		return false
	case <-wait.C:
		return true
	}
}

// noPlace says what a daemon knows of a head that gives it no address. The
// head only gives it none, so all it knows for certain is that it has no place
// in any organization. Where the last status it wrote has a sign-in that has
// lapsed, it says that too and what to do about it: that is what `login` puts
// right, whatever else ended.
func noPlace(store *state.Store, opts Options, now time.Time) string {
	said := "this device has no place in any organization. "
	if lapsed := signInLapsed(store, now); len(lapsed) > 0 {
		said += fmt.Sprintf(
			"Its sign-in to %s has expired: run `%s login` on it to sign in again. ",
			strings.Join(lapsed, ", "), opts.Product.Resolve().Name,
		)
	}
	return said + "Nothing was removed from it. It is waiting, and connects by itself once it has a place"
}

// signInLapsed is the organizations the last status says this device's
// sign-in has lapsed in, at now.
func signInLapsed(store *state.Store, now time.Time) []string {
	last, err := store.LoadStatus()
	if err != nil {
		return nil
	}
	var names []string
	for _, lapsed := range last.ExpiredSignIns(now) {
		names = append(names, lapsed.Org)
	}
	return names
}

// door decides how this start gets onto the overlay: on the identity it already
// holds, or on the enrollment a person earned for it. It answers the join
// environment, the identity (zero when there is none yet), and whether the
// enrollment still has to be spent.
//
// Everything it refuses, it refuses BEFORE the join — an expired pre-auth key
// presented to the head comes back as an auth failure nobody can read, and a
// missing gateway comes back as a thirty-second timeout with no reason at all.
func door(store *state.Store, opts Options) (enroll.Env, state.Node, bool, error) {
	stored, err := store.LoadNode()
	switch {
	case err == nil:
		// The reconnect. EnvFromNode leaves the pre-auth key, the enrollment id
		// and the nonce empty on purpose: tsnet re-presents the node key it
		// persisted in the state directory, and this node has nothing left to
		// exchange.
		env, err := enroll.EnvFromNode(stored, enroll.EnrollmentOptions{StateDir: opts.StateDir})
		return env, stored, false, err

	case !state.IsNotEnrolled(err):
		return enroll.Env{}, state.Node{}, false, err
	}

	name := opts.Product.Resolve().Name
	enrollment, err := store.LoadEnrollment()
	switch {
	case state.IsNoEnrollment(err):
		return enroll.Env{}, state.Node{}, false, exitcodes.Wrap(exitcodes.Usage, fmt.Errorf(
			"not enrolled — run `%s join` first", name,
		))
	case err != nil:
		return enroll.Env{}, state.Node{}, false, err
	}

	if err := unexpired(enrollment, name); err != nil {
		return enroll.Env{}, state.Node{}, false, err
	}
	if err := gatewayPlaced(enrollment, name); err != nil {
		return enroll.Env{}, state.Node{}, false, err
	}

	env, err := enroll.EnvFromEnrollment(enrollment, enroll.EnrollmentOptions{
		Hostname: opts.Hostname, StateDir: opts.StateDir,
	})
	return env, state.Node{LastRevision: state.NoRevision}, true, err
}

// unexpired checks the pre-auth key's ten-minute fuse.
//
// An expires_at this connector cannot read is refused rather than assumed
// live: the mothership writes an ISO 8601 instant on every enrollment, so a
// value that is not one is material this binary does not understand, and
// joining on it would spend a nonce to reach the same refusal without the
// sentence that says what to do.
func unexpired(e state.Enrollment, name string) error {
	expires, err := time.Parse(time.RFC3339, e.ExpiresAt)
	if err != nil {
		return exitcodes.Wrap(exitcodes.MaterialExpired, fmt.Errorf(
			"the stored enrollment expires at %q, which is not a time this connector can read — "+
				"run `%s join` again", e.ExpiresAt, name,
		))
	}

	if time.Now().After(expires) {
		return exitcodes.Wrap(exitcodes.MaterialExpired, fmt.Errorf(
			"this enrollment expired at %s — run `%s join` again",
			expires.Format(time.RFC3339), name,
		))
	}
	return nil
}

// gatewayPlaced checks that there is somewhere to exchange.
//
// The exchange reaches 6net over the organization's gateway and pins its
// CA, so all three of address, port and CA are needed and any one of them alone
// is nothing. The mothership now refuses to mint an enrollment for an
// organization that has no placed gateway, so this is defensive — but it is the
// difference between a sentence naming what an admin has to do and a node that
// joins, finds nowhere to go, and times out without a reason.
func gatewayPlaced(e state.Enrollment, name string) error {
	if e.GatewayAddr != "" && e.GatewayPort != 0 && e.GatewayCA != "" {
		return nil
	}
	return exitcodes.Wrap(exitcodes.Usage, fmt.Errorf(
		"no gateway is placed in this organization — an admin must place one, then run "+
			"`%s join` again", name,
	))
}
