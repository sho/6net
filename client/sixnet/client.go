// Package sixnet runs one persistent overlay identity across all its organizations.
package sixnet

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/sho/6net/client/internal/attach"
	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/forward"
	"github.com/sho/6net/client/internal/origin"
	"github.com/sho/6net/client/internal/overlayingress"
	"github.com/sho/6net/client/internal/product"
	"github.com/sho/6net/client/internal/serve"
	"github.com/sho/6net/client/internal/socks"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/status"
	"github.com/sho/6net/client/internal/supervise"
	"github.com/sho/6net/client/internal/tsnode"
	"github.com/sho/6net/client/internal/version"
)

type ProductConfig = product.ProductConfig
type Lifecycle = serve.Lifecycle
type Binding = serve.Binding
type Gateway = config.Gateway
type Status = status.Snapshot

// EnrollmentsStatus is whether a daemon takes the enrollments that a command here
// leaves for it (Status.Enrollments).
type EnrollmentsStatus = state.EnrollmentsStatus

// The reasons in an EnrollmentsStatus.
const (
	EnrollmentsLeftOver     = state.EnrollmentsLeftOver
	EnrollmentsNotAnnounced = state.EnrollmentsNotAnnounced
)

type StatusState = status.State
type Enrollment = state.Enrollment
type ForwardSpec = forward.Spec

const (
	// DefaultEgressPort is the default TCP port a server advertises its egress
	// relay on unless overridden.
	DefaultEgressPort = serve.DefaultEgressPort

	// StaleAfter is how old a status or diagnostic snapshot must be before it
	// is considered stale.
	StaleAfter = status.StaleAfter

	StateNotEnrolled StatusState = status.NotEnrolled
	StateEnrolled    StatusState = status.Enrolled
	StateJoined      StatusState = status.Joined
	StateLive        StatusState = status.Live
	StateUnreadable  StatusState = status.Unreadable

	// StateNoPlace is the state of a device that has its identity, whose
	// daemon is running and has no place in any organization. The daemon
	// waits for one. A first start, which has no identity yet, does not wait,
	// and its state stays StateEnrolled.
	StateNoPlace StatusState = status.NoPlace

	// StateGatewayUnconfirmed is the state of a machine on which a program has
	// joined the network, is running, and has sent nothing to 6net yet: it waits
	// for the network to name the gateway, or, with Status.GatewayReason, the
	// gateway cannot be used. A machine that has no identity yet can have it.
	StateGatewayUnconfirmed StatusState = status.GatewayUnconfirmed

	// StateRevoked is the state of a device whose daemon learned that it was
	// revoked and stopped. Its state directory is left as it was.
	StateRevoked StatusState = status.Revoked

	// StateStopped is the state of a device whose daemon ended and wrote down
	// that it did: Status.Stopped is why, and the exit code. A daemon that
	// ended without a word leaves StateLive or StateNoPlace, which goes stale.
	StateStopped StatusState = status.Stopped

	// StatusRevoked is StateRevoked.
	StatusRevoked = StateRevoked

	// GatewayUntrustedCertificate is the Status.GatewayReason of a gateway whose
	// certificate the roots this machine was given do not vouch for. It does not
	// end by itself, and this machine has to be enrolled again.
	GatewayUntrustedCertificate = state.GatewayUntrustedCertificate
)

func DefaultProduct() ProductConfig { return product.Default() }

// ParseForward parses a `<kind>=<absolute-unix-socket>` forward specification,
// or `<kind>@<organization>=<absolute-unix-socket>` for one organization's
// service, named by its id or its slug. The kind is any word the control
// plane takes for a kind of service; site_runtime has SiteRuntimeForwardFor.
//
// The organization's name is read as an id or as a slug by its form, never as
// both. A name of the form of an id (thirty-two lower-case hexadecimal digits
// in groups of 8, 4, 4, 4 and 12, a hyphen between) is looked for among the
// ids of the node's organizations and nowhere else; any other name among
// their slugs and nowhere else. An organization whose slug has the form of an
// id is named by its id only.
//
// A forward that names no organization is the home organization's: the one
// whose gateway the node's config names. On a machine that is in more than
// one organization the home can change, and such a forward then follows it.
// A program that means one organization names it.
func ParseForward(value string) (ForwardSpec, error) { return forward.Parse(value) }

// SiteRuntimeForward returns the default forward specification used by Sites guests.
func SiteRuntimeForward() ForwardSpec { return forward.SiteRuntime() }

// SiteRuntimeForwardFor returns a site_runtime forward specification pinned to
// socket (or the default "/run/6net-sites/http.sock" when socket is empty).
func SiteRuntimeForwardFor(socket string) (ForwardSpec, error) {
	return forward.SiteRuntimeFor(socket)
}

// ForwardKinds returns the kinds ParseForward took when it took a list:
// `vmrunner`. ParseForward now takes any word the control plane takes for a
// kind, so this is no longer what it accepts. It is kept for a program that
// reads it.
func ForwardKinds() []string { return append([]string(nil), forward.Kinds...) }

// DecodeEnrollment accepts the inner object or a control API response. The
// caller supplies the trusted self-revocation origin separately. Neither the
// head nor an origin embedded in the untrusted document can select it.
func DecodeEnrollment(r io.Reader, trustedOrigin string) (Enrollment, error) {
	const limit = 64 << 10
	raw, err := io.ReadAll(io.LimitReader(r, limit+1))
	if err != nil || len(raw) > limit {
		return Enrollment{}, errors.New("cannot read enrollment (maximum 64 KiB)")
	}
	var envelope struct {
		Enrollment json.RawMessage `json:"enrollment"`
	}
	invalid := errors.New("invalid enrollment JSON")
	if json.Unmarshal(raw, &envelope) != nil {
		return Enrollment{}, invalid
	}
	if envelope.Enrollment != nil {
		raw = envelope.Enrollment
	}
	var e Enrollment
	if json.Unmarshal(raw, &e) != nil {
		return Enrollment{}, invalid
	}
	e.Origin, err = origin.Normalize(trustedOrigin)
	if err != nil {
		return Enrollment{}, err
	}
	if err = validate(e); err != nil {
		return Enrollment{}, err
	}
	return e, nil
}

func validate(e Enrollment) error { return validateEnrollment(e, true) }

func validateEnrollment(e Enrollment, requireOrigin bool) error {
	if e.EnrollmentID == "" || e.Nonce == "" || e.PreauthKey == "" {
		return errors.New("incomplete enrollment")
	}
	if requireOrigin || e.Origin != "" {
		if o, err := origin.Normalize(e.Origin); err != nil || o != e.Origin {
			return errors.New("invalid revocation origin")
		}
	}
	if _, err := origin.Normalize(e.HeadURL); err != nil {
		return errors.New("invalid head URL")
	}
	expiry, err := time.Parse(time.RFC3339, e.ExpiresAt)
	if err != nil || !expiry.After(time.Now()) {
		return exitcodes.Wrap(exitcodes.MaterialExpired, errors.New("expired or invalid enrollment expiry"))
	}
	if err := state.ValidateGateway(e.GatewayAddr, e.GatewayPort); err != nil {
		return err
	}
	_, _, err = enroll.Gateway(netip.AddrPortFrom(netip.MustParseAddr(e.GatewayAddr), uint16(e.GatewayPort)), e.GatewayCA, false)
	return err
}

// Client uses the product daemon directory unless Dir is set. The zero value
// uses 6net's standalone defaults. Interface mode requires root.
//
// The engine's own directory is <state directory>/tailscale, and nothing else
// may be kept there: a start in interface mode keeps the node's identity in it
// and removes the rest.
type Client struct {
	Product       ProductConfig
	Dir, Hostname string
	// Interface puts the node on a network interface of the machine's. It runs
	// the system's commands as root, by the process's PATH and with its
	// environment: a program that sets it calls SettleEnvironment first.
	Interface bool
	Lifecycle Lifecycle
	// LeaveWithdrawnOpen leaves a connection that is open when access to it
	// is withdrawn as it is, which is what the client did before it closed
	// them. False, the default, closes it within a few seconds of the node
	// being told. It reaches the connections this process holds over the
	// overlay; with Interface, another program's connection on the
	// interface is that program's, and is not closed either way.
	LeaveWithdrawnOpen bool
	// RequireIngressFilter makes a missing overlay ingress filter fatal for
	// an interface-mode node in every case. Off, a node that last ran in
	// interface mode starts without it where it cannot be installed, and
	// says so; every other start there is refused either way.
	RequireIngressFilter bool
	// AllowUnfilteredInterface starts an interface-mode node that has joined
	// where the overlay ingress filter cannot be installed, whatever is
	// written down of how it last ran, with a warning at every start. Until
	// the filter is in, traffic for the overlay's addresses is accepted from
	// every interface. Nothing sets it but a person, and with
	// RequireIngressFilter Run refuses.
	AllowUnfilteredInterface bool
	// EgressPort explicitly opts a userspace server into offering a relay.
	EgressPort int
	// Forward carries a single server-declared forwardable service to a local
	// Unix socket, for the gateway of the service's organization and nobody
	// else. Mutually exclusive with Interface; a forwarding node stays
	// in userspace and advertises no egress relay. See ParseForward for which
	// organization's service it is.
	Forward ForwardSpec
	// Socks5 is where programs on this machine reach the overlay through a
	// userspace node: a loopback address and port, or `unix:` and an absolute
	// socket path. Empty is no proxy. Socks5PasswordFile, if set, holds the
	// password a client must present: one line of at least 16 bytes, in a
	// file only its owner can read. Mutually exclusive with Interface.
	//
	// The proxy reaches other devices and never this node's own addresses,
	// whatever else the node does (a relay on EgressPort included).
	//
	// On a loopback port with no password, every user and process on the
	// machine can act as this device through the proxy. The proxy says so
	// when it starts, and it says it through Log and nowhere else: with a nil
	// Log nothing says it, and it is for the embedder to know.
	Socks5, Socks5PasswordFile string
	// ForwardShares carries each port a userspace node shares to the same
	// port on this machine. Mutually exclusive with Interface, Forward and
	// EgressPort.
	ForwardShares bool
	// Log receives lifecycle lines, and may be nil. Goroutines that this package and the
	// overlay library start call it too, and a panic of it there ends the process.
	Log func(string, ...any)
	// taken is told when Leave holds the state directory and has not yet
	// asked anything of it by name. Tests only.
	taken func()
}

func (c Client) store() *state.Store {
	dir := c.Dir
	if dir == "" {
		dir = c.Product.Resolve().StateDir
	}
	// A plain path, as Resolve gives one: the lock and the files are then in
	// one directory (state.ErrUncleanDir).
	return &state.Store{Dir: filepath.Clean(dir)}
}

// Exclusive ownership covers staging, the entire session and leave
// (state.Exclusive). The daemon's lasts until its engine is down (daemon).
func (c Client) exclusive(fn func(*state.Store) error) error {
	return state.Exclusive(c.store().Dir, fn)
}

// CheckIngress says whether a node could start behind the overlay ingress
// filter on p's interface, without installing it or leaving anything behind:
// nil where it could, and on a system that has no such filter. Only root can
// ask. A first join in interface mode is refused where it could not (the
// node says why); this is how a caller finds out before it has written an
// enrollment for that join.
func CheckIngress(p ProductConfig) error {
	return overlayingress.Check(p.Resolve().TunName)
}

// CheckIPv6 says whether the overlay's addresses can be on an interface of this
// system: nil where they can, and on a system that is not asked, which is any but
// Linux. A first join in interface mode is refused where they cannot (ErrNoIPv6);
// this is how a caller finds out before it has written an enrollment for that join.
// It reads what the system says. Only where the system has no IPv6 routing rule at all
// does it add one, which takes root, and take it out again: a caller that is not root is
// told there that IPv6 cannot be used.
func CheckIPv6() error { return tsnode.CheckIPv6() }

// Stage saves enrollment for a later Run. A fresh join must never replace a
// live identity or reuse a key left by an interrupted first exchange.
func (c Client) Stage(e Enrollment) error {
	if err := validate(e); err != nil {
		return err
	}
	return c.exclusive(func(store *state.Store) error {
		if store.HoldsMachine() {
			if prior, err := store.LoadEnrollment(); err == nil && sameEnrollment(prior, e) {
				return nil
			}
			return errors.New("device already joined or staged, use serve to resume or leave to revoke the entire device")
		}
		return store.SaveEnrollment(e)
	})
}

// sameEnrollment says whether two enrollments are one, however each is written: an
// install to root writes what it keeps in its own form (enroll.KeptEnrollment), the
// control server's address among it. That form has no origin, and the daemon acts on
// it, so it is compared as it is: one that is kept without its origin is not the one
// that is offered with it.
func sameEnrollment(a, b Enrollment) bool {
	if a == b {
		return true
	}
	keptA, errA := enroll.KeptEnrollment(a)
	keptB, errB := enroll.KeptEnrollment(b)
	return errA == nil && errB == nil && keptA == keptB && a.Origin == b.Origin
}

// AttachResult is a device given to a second tenant.
type AttachResult struct {
	NodeID    string
	NetworkID string
	// Daemon reports that the running daemon presented the enrollment, and not
	// this call.
	Daemon bool
}

// Attach gives this device, which is on 6net already, to the tenant an
// enrollment was minted by. The device keeps its key, its credential and every
// address it has, and gains one in each network the enrollment grants.
//
// Calling it is the consent, and nodeID is what is consented to: the node the
// caller means to add, as Status reports it. The enrollment is used only while
// the state directory still holds that node. Nothing else in this package
// attaches. Stage refuses a device that is joined, and Run only ever presents
// an enrollment to a device that has no identity yet. An enrollment for a
// different 6net installation, one that does not name its gateway's
// certificate and port, or one past its expiry, is refused without being
// presented.
//
// When a daemon holds the state directory the enrollment is left for it in a
// private file and its answer is waited for, for about a minute. When none
// does, the node is brought up in userspace for the length of the call. One
// call at a time works on a state directory. A second is refused while the
// first is waiting.
func (c Client) Attach(ctx context.Context, nodeID string, e Enrollment) (AttachResult, error) {
	return c.attach(ctx, nodeID, e, attach.Default(c.Log))
}

func (c Client) attach(ctx context.Context, nodeID string, e Enrollment, deps attach.Deps) (AttachResult, error) {
	// A product that embeds the client may hand over an enrollment with no
	// origin, as an unattended install does: the node keeps its own.
	if err := validateEnrollment(e, false); err != nil {
		return AttachResult{}, err
	}
	result, err := attach.Run(ctx, attach.Options{
		Product:    c.Product,
		Dir:        c.store().Dir,
		NodeID:     nodeID,
		Enrollment: e,
		Via:        state.ViaEnrollment,
		Log:        c.Log,
	}, deps)
	return AttachResult(result), err
}

// Run joins or reconnects and blocks until cancellation or fatal refusal.
// Cancel the context to stop without revoking the identity: Run then
// returns nil, whether the node was serving, waiting for a place, or still
// joining. A revoked device ends with ErrNodeRevoked and exit code
// EnrollRefused, its status becomes StateRevoked, and its state directory
// is kept.
//
// Two errors say that the state directory is held (errors.Is), and no error of Run's is
// both. The exit code of each is Temporary.
//
//   - state.ErrBusy: another program has the directory, or may have it. So it was at
//     the start, or while the daemon ran, where that had passed over another's lock on
//     the directory (state.HeldDirError). Leave the device to that program, or start
//     again once it has ended.
//   - state.ErrHeldHere: this same program has it. An earlier Run has
//     returned and its engine is still closing, or a Run, an embedded node or another
//     call on the directory has not ended. Call Run again after a while, in this same
//     program, and for longer each time. An engine lets the directory go as soon as it
//     is down. Nothing tells one that will be down late from one that never will, and a
//     new process is the only way past that one.
//
// With an interface the lock on that is taken first. Where a daemon has it, this
// program's or another's, the error is ErrInterfaceBusy, with the same exit code, and
// neither of these.
//
// So a program may call Run again and again. `6net serve` calls it once.
//
// As it ends, Run writes the daemon's last word into the status
// (state.Stopped), which `6net status` then reads. The exit code in it is
// the one `6net serve` ends with for the error Run returns
// (exitcodes.Of), and not what the calling program goes on to exit with. It writes
// none where the directory is held, by another program or by this one: it is the holder's
// to write.
func (c Client) Run(ctx context.Context) error {
	return c.run(ctx, serve.Default(c.Log))
}

// run is the daemon, and the last thing it does is say that it stopped
// (state.Stopped), which is what `status` then reads in place of a snapshot
// that only goes stale.
//
// The word is written by whoever holds the state directory, and by nobody
// else. A daemon that ran writes it before it lets the directory go. One
// that ended before it had the directory (its flags do not go together, the
// interface is another daemon's) is the last start all the same: it takes
// the directory to say so, and says nothing where it cannot. A daemon that
// was refused the directory because it is held, by another program or by this
// one, never says anything, then or after: the file is the holder's.
//
// A daemon that is killed, or that crashes, writes nothing. Its last
// snapshot stays as it was and is stale once it is StaleAfter old.
func (c Client) run(ctx context.Context, deps serve.Deps) error {
	said := false
	err := c.daemon(ctx, deps, &said)
	if err != nil && !said {
		c.failedStart(err)
	}
	return err
}

// lastWord writes down that the daemon stopped, and why: asked to, where it
// ended without an error, and otherwise the code its error calls for, which
// is the one `6net serve` ends with. store holds the directory.
func (c Client) lastWord(store *state.Store, ended error) {
	// To the second and in UTC, as it is read, and so never ahead of the
	// write that carries it.
	word := state.Stopped{At: time.Now().UTC().Truncate(time.Second), Reason: state.StoppedAsked}
	if ended != nil {
		word.Reason, word.ExitCode = state.StoppedFailed, exitcodes.Failure
		if code, fatal := exitcodes.Of(ended); fatal {
			word.ExitCode = code
		}
		switch {
		case errors.Is(ended, ErrIngressFilterLost):
			word.Reason = state.StoppedFilterLost
		case errors.Is(ended, ErrNoOverlayAddress):
			word.Reason = state.StoppedNoOverlayAddress
		}
	}
	if err := store.MarkStopped(version.Connector, word); err != nil && c.Log != nil {
		c.Log("could not write down that the daemon stopped, so its status will say it runs until that is %s old: %v", status.StaleAfter, err)
	}
}

// failedStart is the last word of a start that ended before it held the
// state directory. It is written only where a device is: taking the
// directory makes one that is not there, and a start that failed is no
// reason to make it.
func (c Client) failedStart(ended error) {
	if errors.Is(ended, state.ErrBusy) || errors.Is(ended, state.ErrHeldHere) {
		return
	}
	// A directory that a start in interface mode is refused is left as it is.
	if c.Interface && state.CheckRootsStart(c.store().Dir, "") != nil {
		return
	}
	if _, err := c.store().LoadNode(); err != nil {
		return
	}
	// Not being able to take it is the answer: nothing is written.
	_ = c.exclusive(func(store *state.Store) error {
		c.lastWord(store, ended)
		return nil
	})
}

// daemon is run without the last word of a start that never held the
// directory. said reports that the word was this call's to write, and that
// it wrote it or said why not.
func (c Client) daemon(ctx context.Context, deps serve.Deps, said *bool) error {
	if err := forward.CheckAllowed(c.Forward); err != nil {
		return err
	}
	if c.Forward != (ForwardSpec{}) && c.Interface {
		return exitcodes.Wrap(exitcodes.Usage, errors.New("--forward cannot be used with --interface: a forwarding node stays in userspace"))
	}
	proxy, err := socks.Parse(c.Socks5, c.Socks5PasswordFile)
	if err != nil {
		return err
	}
	if (c.Socks5 != "" || c.ForwardShares) && c.Interface {
		return exitcodes.Wrap(exitcodes.Usage, errors.New(
			"--socks5 and --forward-shares are for --userspace: with an interface, programs on this machine use the overlay directly"))
	}
	if c.ForwardShares && (c.Forward != (ForwardSpec{}) || c.EgressPort != 0) {
		return exitcodes.Wrap(exitcodes.Usage, errors.New(
			"--forward-shares cannot be used on a node that forwards a service or offers an egress relay"))
	}
	letInterfaceGo := func() {}
	if c.Interface {
		if err := (Service{Product: c.Product}).CheckOwner(); err != nil {
			return err
		}
		if os.Geteuid() != 0 {
			return exitcodes.Wrap(exitcodes.Usage, errors.New("system interface requires root"))
		}
		// One host route and DNS owner, even across distinct state directories.
		release, err := holdInterface(interfaceLockPath)
		if err != nil {
			return err
		}
		letInterfaceGo = release
		defer func() { letInterfaceGo() }()
	}
	return c.hold(func(store *state.Store, over *state.PassedOver) (func(func()), error) {
		ctx, taken := c.besideAnother(ctx, over)
		// The daemon before this one may have left its last word. It goes
		// first, before anything that can fail: from here a daemon runs.
		if err := store.ClearStopped(); err != nil && c.Log != nil {
			c.Log("could not take back that the daemon stopped, so its status will say so until its first write: %v", err)
		}
		// The engine may still be closing when the daemon has ended, and the
		// directory is its own until it is down.
		var after func(func())
		store.LetGoAfter(func(letGo func()) { enroll.AfterClosing(store.Dir, letGo) })
		// And so is the interface. Only from here: an engine that is closing in a
		// directory that this daemon was refused is not its own.
		release := letInterfaceGo
		letInterfaceGo = func() { enroll.AfterClosing(store.Dir, release) }
		join := deps.Join
		deps.Join = func(ctx context.Context, env enroll.Env, noAddress func(context.Context) bool) (serve.Session, error) {
			session, err := join(ctx, env, noAddress)
			if err != nil {
				after = func(letGo func()) { tsnode.AfterFailed(err, letGo) }
			} else if session.Node != nil {
				after = session.Node.AfterClose
			}
			if after != nil {
				store.LetGoAfter(after)
			}
			return session, err
		}
		err := c.held(ctx, store, proxy, deps)
		// What is in the directory is the other program's to write by then.
		if other := taken(); other != nil {
			return after, other
		}
		// No defer: a daemon that panics has not stopped by its own account,
		// and writes nothing.
		c.lastWord(store, err)
		*said = true
		return after, err
	})
}

// besideAnother ends the daemon's context as what was passed over when the daemon took
// its state directory says (state.PassedOver): another 6net may run there by then. over
// is nil where nothing was. What could not be told of who has the lock is logged, and
// ends nothing. taken is asked once the daemon has ended, and answers what it was ended
// for then, which is state.ErrBusy, or what was found beside a stop.
func (c Client) besideAnother(ctx context.Context, over *state.PassedOver) (_ context.Context, taken func() error) {
	if over == nil {
		return ctx, func() error { return nil }
	}
	say := c.Log
	if say == nil {
		say = func(string, ...any) {}
	}
	say("%s has a lock on the state directory. This daemon holds the directory's lock file, which decides, and runs.", over.Holder)
	ctx, end := context.WithCancelCause(ctx)
	look := func() error {
		for {
			select {
			case <-ctx.Done():
				return nil
			case who := <-over.Untold:
				names := "no process"
				if who.PID != 0 {
					names = who.String()
				}
				say("the state directory is locked, and whether by an older 6net is not known: the system's lock table names %s for it. "+
					"This daemon runs on, and does not keep an older 6net from running beside it. Make sure that none does", names)
			case err := <-over.Ended:
				if err == nil {
					say("nothing else has a lock on the state directory now. This daemon has it.")
				}
				return err
			}
		}
	}
	ended := make(chan error, 1)
	go func() {
		err := look()
		ended <- err
		if err != nil {
			end(serve.ForAnother{Err: err})
		}
	}()
	return ctx, func() error {
		end(nil)
		if err := <-ended; err != nil {
			return err
		}
		// A stop may have come first, or at the same time. What was found before the
		// daemon writes its last word still says whose the directory is.
		select {
		case err := <-over.Ended:
			return err
		default:
			return nil
		}
	}
}

// hold takes the state directory for the daemon, until its engine is down. With
// an interface on Linux it is one in which all that the client keeps is root's
// (ErrStateNotRoots). Where it is refused the directory for what that is itself,
// the error has the code a supervisor does not start it again on
// (state.ForSupervisor). What fn answers is as fn answers it.
func (c Client) hold(fn func(*state.Store, *state.PassedOver) (func(func()), error)) error {
	dir, held := c.store().Dir, false
	err := state.ExclusiveBeside(dir, c.Interface, supervise.InstallGivesRoot(c.Product, dir), func(store *state.Store, over *state.PassedOver) (func(func()), error) {
		held = true
		return fn(store, over)
	})
	if held {
		return err
	}
	// Not state.ErrBusy, by which a caller ends for another program to run here.
	if errors.Is(err, state.ErrHeldHere) {
		return exitcodes.Wrap(exitcodes.Temporary, fmt.Errorf("%s: %w. Close that node, or wait for that call, and try again in this same program. If nothing of it is left there and this lasts, only a new process can have the directory", dir, state.ErrHeldHere))
	}
	return state.ForSupervisor(err, c.Interface)
}

// held is the daemon from the moment it holds the state directory to the
// moment it ends.
func (c Client) held(ctx context.Context, store *state.Store, proxy socks.Spec, deps serve.Deps) error {
	// An enrolment that is waiting already was left for an earlier daemon. It
	// goes before this one says that it takes them, so that what a command
	// leaves from then on, while the node is still coming up too, is there for
	// the watcher to present.
	// One that cannot be taken away is not presented either, and the daemon
	// takes none until it is started again.
	left := attach.Watcher{Store: store, Log: c.Log}.DiscardWaiting()
	// This is the program that takes an enrolment a command leaves in
	// the directory (attach.Watcher, once the node is up), and it says
	// so for as long as it holds the directory: a command leaves one
	// only for a program that does (state.Store.LockWatch). Not being
	// able to say it stops nothing here. A command then leaves nothing
	// and says why, and so does this daemon's status.
	var enrollments *state.EnrollmentsStatus
	if len(left) > 0 {
		enrollments = &state.EnrollmentsStatus{Reason: state.EnrollmentsLeftOver}
		if c.Log != nil {
			for i, name := range left {
				left[i] = filepath.Join(c.store().Dir, name)
			}
			c.Log("this daemon takes no enrolment that a command leaves for it until it is started again: what was left in %s before its start could not be taken away. Remove it, and start the daemon again",
				strings.Join(left, " and "))
		}
	} else if release, err := store.LockWatch(); err == nil {
		defer release()
	} else if enrollments = (&state.EnrollmentsStatus{Reason: state.EnrollmentsNotAnnounced}); c.Log != nil {
		c.Log("this daemon cannot say that it takes enrolments, so a command that adds this device to an organisation will leave it none while it runs: %v", err)
	}
	if _, err := store.LoadNode(); state.IsNotEnrolled(err) {
		if e, err := store.LoadEnrollment(); err == nil {
			// Unattended supervise.Install stages OVERLAY_* enrollments with an
			// empty Origin (which is filled from the first config document).
			// When Origin is present, still enforce strict canonicalization.
			if err := validateEnrollment(e, false); err != nil {
				if _, fatal := exitcodes.Of(err); !fatal {
					return exitcodes.Wrap(exitcodes.Usage, err)
				}
				return err
			}
		}
	}
	opts := serve.Options{
		StateDir:      store.Dir,
		Hostname:      c.Hostname,
		Interface:     c.Interface,
		Product:       c.Product,
		Lifecycle:     c.Lifecycle,
		EgressPort:    c.EgressPort,
		Forward:       c.Forward,
		Socks5:        proxy,
		ForwardShares: c.ForwardShares,
		Enrollments:   enrollments,
	}
	opts.LeaveWithdrawnOpen = c.LeaveWithdrawnOpen
	opts.RequireIngressFilter = c.RequireIngressFilter
	opts.AllowUnfilteredInterface = c.AllowUnfilteredInterface
	return serve.Run(ctx, opts, deps)
}

func (c Client) Status() (Status, error) { return status.Load(c.store(), time.Now()) }

// LoadStatus reads a status snapshot from dir using now to compute age and
// staleness.
func LoadStatus(dir string, now time.Time) (Status, error) {
	return status.Load(&state.Store{Dir: dir}, now)
}

func RenderStatus(s Status) string { return status.Render(s) }

// IngressLine is the overlay ingress filter in one line, as status prints it.
func IngressLine(in IngressStatus) string { return status.IngressLine(in) }

// RenderStatusFor renders a status snapshot using the product's CLI name in
// operator hints.
func RenderStatusFor(s Status, p ProductConfig) string { return status.RenderFor(s, p) }

// Revoke confirms whole-device withdrawal without removing local files.
func (c Client) Revoke(ctx context.Context) error {
	return enroll.RevokeNode(ctx, c.store())
}

// Leave discards a staged first join or revokes across every organization.
// Failure to confirm revocation preserves credentials for a retry.
//
// It is Depart and then the Departure's Leave: the state directory is held
// from the first look at it to the end.
func (c Client) Leave(ctx context.Context) error {
	d := c.Depart()
	defer d.Close()
	return d.Leave(ctx)
}

// Departure is a state directory held for a leave, from the first look at
// the identity in it to the last file deleted.
//
// A leave looks at the identity, may ask a person about it, may stop and
// remove the machine's service, which takes as long as the daemon takes to
// stop, and only then withdraws the device and deletes its key. Done by the
// directory's name, each of those is of whatever directory the name leads to
// at that moment: with the directory renamed away in between and another put
// in its place, the device a person agreed to withdraw is one and the device
// that is withdrawn and emptied is the other. So the directory is opened
// once (Client.Depart), and everything after is read from, withdrawn from
// and deleted in what was opened (state.Hold). The name is still asked
// about, before the device is withdrawn and before anything is deleted, and
// a name that has come to lead elsewhere ends the leave with nothing sent
// and nothing removed; and the identity that is withdrawn must be the one
// that was there at the first look.
type Departure struct {
	c Client
	// store is on the directory that was opened, or on its path when there
	// was none to open or none that could be taken.
	store *state.Store
	held  bool
	// info is the directory that is held, as the system knows it: what the
	// machine's service is asked about (Service.Of), whatever the name has
	// come to lead to.
	info os.FileInfo
	// absent is a directory that was not there to open, and unfit is why
	// one that was there could not be taken.
	absent bool
	unfit  error
	// node is the identity that was there at the first look, and had is
	// whether one was.
	node string
	had  bool
}

// Depart opens the client's state directory for a leave and notes the
// identity in it. A directory that is not there, or is not one this account
// may take, is not opened: Leave then says of it what it always has.
func (c Client) Depart() *Departure {
	d := &Departure{c: c, store: c.store()}
	held, err := state.Hold(d.store.Dir)
	switch {
	case err == nil:
		if d.info, err = held.Info(); err != nil {
			held.Close()
			d.unfit = err
			break
		}
		d.store, d.held = held, true
	case errors.Is(err, os.ErrNotExist):
		d.absent = true
	default:
		d.unfit = err
	}
	if node, err := d.store.LoadNode(); err == nil {
		d.node, d.had = node.NodeID, true
	}
	return d
}

// Store is the state directory as the departure holds it: what a command
// reads from it before the leave is what the leave then acts on.
func (d *Departure) Store() *state.Store { return d.store }

// Close lets the state directory go.
func (d *Departure) Close() error { return d.store.Close() }

// Directory is the state directory the departure is of, for whatever is
// asked about it by something other than a Service (Service.Of): the open
// directory as the system knows it, by device and inode, or absent for one
// that was not there to open. With neither, the directory was there and
// could not be taken, which Release says.
func (d *Departure) Directory() (held os.FileInfo, absent bool) { return d.info, d.absent }

// errWithdrawnAndKept is a leave that withdrew the device and then deleted
// nothing: the directory it held was no longer the one its name leads to.
// What is true of the machine afterwards is not what is true after any
// other leave that fails, so it is known for what it is (Unfinished).
type errWithdrawnAndKept struct{ replaced error }

func (e *errWithdrawnAndKept) Error() string {
	return fmt.Sprintf("%v, as the control service was being asked. The device that was in it has been withdrawn from 6net, and nothing was removed on this machine. Run leave again on the directory that holds the device: that deletes its key", e.replaced)
}
func (e *errWithdrawnAndKept) Unwrap() error { return e.replaced }

// Leave withdraws the device and deletes its key, or discards a staged first
// join, in the directory the departure holds.
func (d *Departure) Leave(ctx context.Context) error {
	if d.absent {
		return d.nothingThere()
	}
	if !d.held {
		return d.c.exclusive(d.leave(ctx))
	}
	if err := d.store.Lock(); err != nil {
		return err
	}
	return d.leave(ctx)(d.store)
}

// nothingThere is the leave of a state directory that was not there when the
// command first looked: there is no device in it to withdraw and nothing to
// delete, which is said, and is no failure, as a second leave of a
// directory that is there and empty is none. The directory is not made.
// Taking it (state.Exclusive) would make it, and a command that removes a
// device has no business leaving a directory behind where there was none,
// under a name that may have been mistyped.
//
// A directory that is there now was put there since. Nothing in it was
// looked at or asked about, so nothing is done to it.
func (d *Departure) nothingThere() error {
	dir := d.store.Dir
	switch _, err := os.Lstat(dir); {
	case err == nil:
		return fmt.Errorf("the state directory, %s, was not there when this command began, and is there now. Nothing was withdrawn, and nothing was removed. Run leave again", dir)
	case !errors.Is(err, os.ErrNotExist):
		return fmt.Errorf("the state directory, %s, was not there when this command began, and cannot be looked at now: %w. Nothing was withdrawn, and nothing was removed", dir, err)
	}
	if d.c.Log != nil {
		d.c.Log("There is no state directory at %s, so there is no device here to leave. Nothing was withdrawn, and nothing was made.", dir)
	}
	return nil
}

func (d *Departure) leave(ctx context.Context) func(*state.Store) error {
	c := d.c
	return func(store *state.Store) error {
		staged := store.Unexchanged()
		if c.taken != nil {
			c.taken()
		}
		// The directory is locked. Its name is asked about all the same: a
		// name that has come to lead to another directory is not followed
		// there, and the directory that is held is not emptied under a name
		// that no longer leads to it. It is asked before the device is
		// withdrawn, and again before anything is deleted, since the control
		// service may take a long time to answer.
		if !staged {
			if err := store.Held(); err != nil {
				return fmt.Errorf("%w. Nothing was withdrawn, and nothing was removed", err)
			}
			// And the identity is the one that was there at the first look,
			// which is the one a person was asked about. It is read once,
			// by the withdrawal itself, and what is checked is what is then
			// sent: read once to check and again to send, a file written
			// over in between would be one device agreed to and another
			// withdrawn.
			if err := enroll.RevokeChecked(ctx, store, func(now string) error {
				if d.had && now == d.node {
					return nil
				}
				was := "none that could be read"
				if d.had {
					was = d.node
				}
				return fmt.Errorf("the identity in the state directory, %s, is not the one that was there when this command began: it was %s, and is now %s. Nothing was withdrawn, and nothing was removed. Run leave again", store.Dir, was, now)
			}); err != nil {
				return err
			}
		}
		if err := store.Held(); err != nil {
			if staged {
				return fmt.Errorf("%w. Nothing was removed", err)
			}
			return &errWithdrawnAndKept{replaced: err}
		}
		// Keep the staged file if cleanup of the partial node key fails.
		if err := store.ClearIdentity(); err != nil {
			return err
		}
		if err := store.ClearEnrollment(); err != nil {
			return err
		}
		if c.Log != nil {
			if staged {
				c.Log("Staged enrollment removed. There was no exchanged node to revoke.")
			} else {
				c.Log("No local identity remains. Device withdrawal applies to all organizations.")
			}
		}
		return nil
	}
}
