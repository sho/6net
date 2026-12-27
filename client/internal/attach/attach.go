// Package attach gives a device that is on 6net already to a second tenant,
// without the device leaving anything.
//
// A device is one node: one key, one credential, an address in each network
// that has it. A second tenant's enrolment is therefore not joined with. It is
// presented over the overlay by the node itself (enroll.Attach), and the
// process that can do that is whichever one holds the node's session.
//
//   - When nothing holds the state directory, this process takes it, brings
//     the node up on its stored identity for as long as the call takes, and
//     presents the enrolment itself.
//   - When a daemon holds it, the enrolment is left for the daemon in a private
//     file and the daemon's answer is waited for, for a bounded time (Watcher is
//     the daemon's half).
//
// Nothing in this package decides that a device should be attached. Run is
// reached from a command a person typed and agreed to; the daemon presents
// only what the owner of its state directory left for it, and joins nothing on
// its own account.
package attach

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"time"

	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/overlayhttp"
	"github.com/sho/6net/client/internal/product"
	"github.com/sho/6net/client/internal/state"
)

// DefaultWait is how long a running daemon is given to take an enrolment and
// say what happened. The daemon looks once a second and its one attempt is
// bounded at thirty, so this covers an attempt that used all of its time.
const DefaultWait = 60 * time.Second

// Options are one attach.
type Options struct {
	Product product.ProductConfig
	// Dir is the state directory of the node being attached.
	Dir        string
	Enrollment state.Enrollment
	// Via is how the claim is recorded: state.ViaLogin or state.ViaEnrollment.
	Via string
	// Wait bounds the wait for a running daemon. Zero is DefaultWait.
	Wait time.Duration
	// Log is where the session narrates itself. Nil is silence.
	Log func(format string, args ...any)
}

// Result is a device given to a second tenant.
type Result struct {
	NodeID    string
	NetworkID string
	// Daemon reports that the running daemon presented the enrolment.
	Daemon bool
}

// Deps is the network and the clock, behind func fields.
type Deps struct {
	// Session brings the node up on its stored identity and answers its hop to
	// the gateway. Only the path with no daemon reaches it.
	Session func(ctx context.Context, env enroll.Env, identity state.Node) (base string, client overlayhttp.Client, closeSession func(), err error)
	// Now is the clock. Nil is time.Now.
	Now func() time.Time
	// Poll is how often the daemon's answer is looked for. Zero is 250ms.
	Poll time.Duration
}

// Default is the real network.
func Default(logf func(string, ...any)) Deps {
	if logf == nil {
		logf = func(string, ...any) {}
	}
	return Deps{
		Session: func(ctx context.Context, env enroll.Env, identity state.Node) (string, overlayhttp.Client, func(), error) {
			node, addresses, err := enroll.Join(ctx, env, logf)
			if err != nil {
				return "", nil, nil, err
			}
			base, client, err := enroll.Mothership(env, identity, node, addresses)
			if err != nil {
				node.Close()
				return "", nil, nil, err
			}
			return base, client, func() {
				client.CloseIdleConnections()
				node.Close()
			}, nil
		},
	}
}

func (d Deps) now() time.Time {
	if d.Now != nil {
		return d.Now()
	}
	return time.Now()
}

// ErrNotTaken reports that no daemon took the enrolment in time and that it
// was withdrawn. It was not presented, so it is not spent.
var ErrNotTaken = errors.New("the running 6net daemon did not take the enrolment in time, and it was not spent; if the daemon is older than this command, restart it and try again")

// ErrUnsettled reports that the enrolment went to the daemon and nothing came
// back that says what happened to it.
var ErrUnsettled = errors.New("the running 6net daemon took the enrolment and has not said what happened, so the enrolment may have been spent; check `6net status`, and run the same command again with the same enrolment to find out")

// Run gives the node in opts.Dir to the tenant opts.Enrollment was minted by.
func Run(ctx context.Context, opts Options, deps Deps) (Result, error) {
	if opts.Via != state.ViaLogin && opts.Via != state.ViaEnrollment {
		return Result{}, exitcodes.Wrap(exitcodes.Usage, errors.New("an attach must say how the claim is made"))
	}
	if opts.Enrollment.EnrollmentID == "" || opts.Enrollment.Nonce == "" {
		return Result{}, exitcodes.Wrap(exitcodes.Usage, errors.New("incomplete enrolment"))
	}
	if err := enroll.Unexpired(opts.Enrollment, deps.now()); err != nil {
		return Result{}, err
	}

	var result Result
	err := state.Exclusive(opts.Dir, func(store *state.Store) error {
		var err error
		result, err = inline(ctx, store, opts, deps)
		return err
	})
	if !errors.Is(err, state.ErrBusy) {
		return result, err
	}
	return handoff(ctx, &state.Store{Dir: opts.Dir}, opts, deps)
}

// inline is the path with no daemon: this process holds the state directory.
func inline(ctx context.Context, store *state.Store, opts Options, deps Deps) (Result, error) {
	identity, err := store.LoadNode()
	if state.IsNotEnrolled(err) {
		return Result{}, exitcodes.Wrap(exitcodes.Usage, errors.New("this machine is not on 6net yet, so there is nothing to add an organisation to; join with the enrolment instead"))
	}
	if err != nil {
		return Result{}, err
	}
	// Before the node is brought up for it: neither refusal needs the network.
	if err := enroll.SameInstallation(identity, opts.Enrollment); err != nil {
		return Result{}, exitcodes.Wrap(exitcodes.Usage, err)
	}

	env, err := enroll.EnvFromNode(identity, enroll.EnrollmentOptions{StateDir: store.Dir})
	if err != nil {
		return Result{}, err
	}
	if !env.GatewayAddr.IsValid() {
		return Result{}, exitcodes.Wrap(exitcodes.Usage, errors.New("this machine has no gateway on record to reach 6net through; start it once (`6net serve`) and try again"))
	}
	env.Product = opts.Product

	if deps.Session == nil {
		return Result{}, errors.New("attach: no way to bring the node up")
	}
	base, client, closeSession, err := deps.Session(ctx, env, identity)
	if err != nil {
		return Result{}, fmt.Errorf("bringing this machine up on 6net to add the organisation: %w", err)
	}
	defer closeSession()

	attached, err := enroll.Spend(ctx, client, base, store, identity, opts.Enrollment, opts.Via, deps.now())
	if err != nil {
		return Result{}, err
	}
	return Result{NodeID: attached.NodeID, NetworkID: attached.NetworkID}, nil
}

// handoff is the path with a daemon: the enrolment is left for it, and its
// answer waited for.
func handoff(ctx context.Context, store *state.Store, opts Options, deps Deps) (Result, error) {
	id, err := requestID()
	if err != nil {
		return Result{}, err
	}
	// An answer to an earlier question is not an answer to this one.
	if err := store.ClearAttachOutcome(); err != nil {
		return Result{}, err
	}
	request := state.AttachRequest{ID: id, Via: opts.Via, Enrollment: opts.Enrollment}
	if err := store.OfferAttach(request); err != nil {
		if errors.Is(err, state.ErrAttachPending) {
			return Result{}, errors.New("another enrolment is already waiting for the running 6net daemon; try again in a minute")
		}
		return Result{}, err
	}

	wait := opts.Wait
	if wait <= 0 {
		wait = DefaultWait
	}
	poll := deps.Poll
	if poll <= 0 {
		poll = 250 * time.Millisecond
	}
	deadline := time.NewTimer(wait)
	defer deadline.Stop()
	tick := time.NewTicker(poll)
	defer tick.Stop()

	for {
		select {
		case <-tick.C:
			outcome, err := store.LoadAttachOutcome()
			if err != nil || outcome.ID != id {
				continue
			}
			if err := store.ClearAttachOutcome(); err != nil && opts.Log != nil {
				opts.Log("could not remove the daemon's answer: %v", err)
			}
			return settled(outcome)

		case <-deadline.C:
			return unanswered(store, id, nil)

		case <-ctx.Done():
			return unanswered(store, id, ctx.Err())
		}
	}
}

// unanswered ends a wait that got no answer. Taking the handoff back is what
// tells the two cases apart: if it was still there, nothing presented it.
func unanswered(store *state.Store, id string, cause error) (Result, error) {
	withdrawn, err := store.WithdrawAttach()
	if err != nil {
		return Result{}, fmt.Errorf("%w (%v)", ErrUnsettled, err)
	}
	if withdrawn {
		if cause != nil {
			return Result{}, fmt.Errorf("stopped before the running 6net daemon took the enrolment, and it was not spent: %w", cause)
		}
		return Result{}, exitcodes.Wrap(exitcodes.Temporary, ErrNotTaken)
	}
	// Taken between the last look and the withdrawal: the answer may be a
	// moment behind it.
	if outcome, err := store.LoadAttachOutcome(); err == nil && outcome.ID == id {
		_ = store.ClearAttachOutcome()
		return settled(outcome)
	}
	return Result{}, exitcodes.Wrap(exitcodes.Temporary, ErrUnsettled)
}

// settled turns the daemon's answer into this call's.
func settled(outcome state.AttachOutcome) (Result, error) {
	switch outcome.Result {
	case state.AttachAttached:
		return Result{NodeID: outcome.NodeID, NetworkID: outcome.NetworkID, Daemon: true}, nil

	case state.AttachRefused:
		refused := &enroll.AttachError{StatusCode: outcome.Status, Reason: outcome.Reason}
		switch {
		case outcome.Reason == reasonCapver:
			return Result{}, exitcodes.Wrap(exitcodes.CapverTooOld, errors.New("the running 6net daemon is too old for this 6net; upgrade it"))
		case outcome.Status == 403:
			return Result{}, exitcodes.Wrap(exitcodes.EnrollRefused, refused)
		default:
			return Result{}, exitcodes.Wrap(exitcodes.Usage, refused)
		}

	case state.AttachDiscarded:
		switch outcome.Reason {
		case reasonExpired:
			return Result{}, exitcodes.Wrap(exitcodes.MaterialExpired, enroll.ErrAttachExpired)
		case reasonOtherInstallation:
			return Result{}, exitcodes.Wrap(exitcodes.Usage, enroll.ErrOtherInstallation)
		default:
			return Result{}, fmt.Errorf("the running 6net daemon would not present the enrolment (%s); it was not spent", known(outcome.Reason))
		}

	default:
		return Result{}, exitcodes.Wrap(exitcodes.Temporary, fmt.Errorf(
			"the running 6net daemon presented the enrolment and got no answer that settles it (%s), so the enrolment may have been spent; run the same command again with the same enrolment",
			known(outcome.Reason),
		))
	}
}

// The words a daemon gives for an enrolment it would not, or could not,
// present. The control plane's own words are enroll.AttachError's.
const (
	reasonExpired           = "expired"
	reasonOtherInstallation = "other_installation"
	reasonInvalid           = "invalid_request"
	reasonNoIdentity        = "no_identity"
	reasonState             = "state_not_writable"
	reasonCapver            = "capver_too_old"
	reasonUnreachable       = "unreachable"
	reasonUnanswered        = "no_answer"
)

// known keeps what is printed to the words above and the control plane's: the
// outcome is a file, and a file can say anything.
func known(reason string) string {
	switch reason {
	case reasonExpired, reasonOtherInstallation, reasonInvalid, reasonNoIdentity, reasonState,
		reasonCapver, reasonUnreachable, reasonUnanswered,
		"refused", "compromised", "already_claimed", "organization_closed",
		"unknown_peer", "no_overlay_peer", "ambiguous_peer", "peer_unverified",
		"no_credential", "bad_credential", "node_revoked":
		return reason
	default:
		return "no reason given"
	}
}

func requestID() (string, error) {
	var raw [16]byte
	if _, err := rand.Read(raw[:]); err != nil {
		return "", fmt.Errorf("attach: %w", err)
	}
	return hex.EncodeToString(raw[:]), nil
}
