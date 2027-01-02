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
	"os/user"
	"path/filepath"
	"strconv"
	"time"

	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/overlayhttp"
	"github.com/sho/6net/client/internal/product"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/terminal"
	"github.com/sho/6net/client/internal/tsnode"
)

// DefaultWait is how long a running daemon is given to take an enrolment and
// say what happened. The daemon looks once a second, and its attach is inside
// thirty however many times a busy control plane makes it ask
// (enroll.AttachTime), so this covers an attach that used all of its time. A
// daemon whose node is still coming up begins later, and answerWait covers
// that.
const DefaultWait = 60 * time.Second

// answerWait is how much longer a command waits for the answer where its wait
// ended after a daemon had taken the enrolment: the whole of one attach, and a
// moment to write down what came of it. A daemon whose node came up late in
// the wait takes the enrolment late, and is still presenting it then.
const answerWait = enroll.AttachTime + 5*time.Second

// MaxWait is the longest a command waits for a daemon, whatever it was asked
// for. A daemon holds a handoff to it: one that says its command waits longer
// was not left by a command, and is not presented.
const MaxWait = 5 * time.Minute

// handoffMargin is how long past a command's own wait its handoff may still
// be taken: the moment between a wait ending and the handoff being taken back.
// A daemon that finds it later than that finds nobody waiting.
const handoffMargin = 5 * time.Second

// Options are one attach.
type Options struct {
	Product product.ProductConfig
	// Dir is the state directory of the node being attached.
	Dir string
	// NodeID is the node the caller means to add: the one a person was shown
	// and agreed to. The enrolment is used only while the state directory
	// still holds that node.
	NodeID     string
	Enrollment state.Enrollment
	// Via is how the claim is recorded: state.ViaLogin or state.ViaEnrollment.
	Via string
	// Confirm is asked once the control plane has said what the enrolment is
	// for, and before the enrolment is spent. An error ends the attach with
	// nothing spent, and so does a control plane that cannot say: Confirm is
	// never asked about an enrolment nothing is known of. Nil asks the control
	// plane nothing and goes straight on: the caller already knows what it is
	// adding the node to.
	Confirm func(Description) error
	// Wait bounds each wait for a running daemon to take the enrolment. Zero
	// is DefaultWait, and MaxWait is the most. One that was taken by then is
	// waited for a little longer (answerWait).
	Wait time.Duration
	// Log is where the session narrates itself. Nil is silence.
	Log func(format string, args ...any)
	// Say is told that this waits for the network to name its gateway, which a
	// node that has applied no config document does where no daemon runs, and
	// which ends with the enrolment or with the context. Nil is Log.
	Say func(format string, args ...any)
}

// Description is what the control plane says an enrolment is for: everything
// a person agrees to by adding the machine with it.
type Description struct {
	// NetworkID, NetworkName and NetworkSlug are the organisation the
	// enrolment was made in.
	NetworkID   string
	NetworkName string
	NetworkSlug string
	// Person reports an enrolment that is a person's. The machine then goes
	// wherever that person belongs, now and later.
	Person bool
	// Networks is every network the machine would be put in now, the
	// enrolment's own among them.
	Networks []Network
}

// Network is one network a description names.
type Network struct {
	ID   string
	Name string
	Slug string
}

// Result is a device given to a second tenant.
type Result struct {
	NodeID    string
	NetworkID string
	// Daemon reports that the running daemon presented the enrolment.
	Daemon bool
}

// Session is a node that was brought up for one Run, and its hop to the gateway.
type Session struct {
	Base   string
	Client overlayhttp.Client
	// Close ends it, and the node with it.
	Close func()
	// AfterClose runs f once the engine that Close closes is down
	// (tsnode.Node.AfterClose). Nil is an engine that is down when Close returns.
	AfterClose func(f func())
}

// Deps is the network and the clock, behind func fields.
type Deps struct {
	// Session brings the node up on its stored identity and answers its hop to
	// the gateway. Only the path with no daemon reaches it. Where it fails while
	// the engine of that node is still closing, its error is one that
	// tsnode.AfterFailed knows that by.
	Session func(ctx context.Context, env enroll.Env, identity state.Node) (Session, error)
	// Now is the clock. Nil is time.Now.
	Now func() time.Time
	// Poll is how often the daemon's answer is looked for. Zero is 250ms.
	Poll time.Duration
	// Owner reports a state directory that is another account's. Nil is
	// state.OwnedByAnother.
	Owner func(dir string) error
	// WatcherWait is how long a directory that is held is given for a
	// daemon on it to say that it takes enrolments. Zero is
	// DefaultWatcherWait.
	WatcherWait time.Duration
	// AnswerWait is how much longer the answer is waited for where a daemon
	// has the enrolment and the command's wait is over. Zero is answerWait.
	AnswerWait time.Duration
}

// join is enroll.Join, where a test can stand in for it.
var join = enroll.Join

// Default is the real network.
func Default(logf func(string, ...any)) Deps {
	if logf == nil {
		logf = func(string, ...any) {}
	}
	return Deps{
		Session: func(ctx context.Context, env enroll.Env, identity state.Node) (made Session, reterr error) {
			node, addresses, err := join(ctx, env, logf)
			if err != nil {
				return Session{}, err
			}
			defer func() {
				if made.Close == nil && reterr == nil {
					// A panic is passing, as of GatewayWait.Say, and nobody else has the node.
					node.CloseInPanic(filepath.Join(env.StateDir, state.TSNetDir))
				}
			}()
			base, client, err := enroll.Mothership(ctx, &env, identity, node, addresses)
			if err != nil {
				node.Close()
				return Session{}, node.WhileClosing(err)
			}
			return Session{Base: base, Client: client, Close: func() {
				client.CloseIdleConnections()
				node.Close()
			}, AfterClose: node.AfterClose}, nil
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

// ErrNoPlace reports a device whose daemon is running and waiting for a place
// in an organization: it has none in any, so it has no address on 6net to
// present an enrolment from. Nothing was presented, and the enrolment is not
// spent. Running the same command again answers the same until the device has
// a place, which is why this is not one to try again on.
var ErrNoPlace = errors.New("this machine has no place in any organization now, so it has no address on 6net to present the enrolment from, " +
	"and it cannot be added to another organization or account until it has one. Nothing was added, and the enrolment was not used. " +
	"`6net status` says what is known of why. Run this again once the machine has a place")

var errNotOnNet = errors.New("this machine is not on 6net yet, so there is nothing to add an organisation to; join with the enrolment instead")

// Run gives the node in opts.Dir to the tenant opts.Enrollment was minted by.
//
// One Run at a time works on a state directory. It holds the directory's
// attach lock from before it writes anything until it has its answer, so a
// second command neither replaces what the first left for the daemon nor takes
// the answer meant for it. The second is told to wait.
func Run(ctx context.Context, opts Options, deps Deps) (Result, error) {
	if opts.Via != state.ViaLogin && opts.Via != state.ViaEnrollment {
		return Result{}, exitcodes.Wrap(exitcodes.Usage, errors.New("an attach must say how the claim is made"))
	}
	if opts.Enrollment.Nonce == "" || enroll.Plain(opts.Enrollment.EnrollmentID, opts.Enrollment.Nonce) == "" {
		return Result{}, exitcodes.Wrap(exitcodes.Usage, errors.New("incomplete enrolment"))
	}
	if enroll.Plain(opts.NodeID, opts.Enrollment.Nonce) == "" {
		return Result{}, exitcodes.Wrap(exitcodes.Usage, errors.New("an attach must name the node it is adding"))
	}
	if err := enroll.Unexpired(opts.Enrollment, deps.now()); err != nil {
		return Result{}, err
	}

	store := &state.Store{Dir: opts.Dir}
	if _, err := store.LoadNode(); state.IsNotEnrolled(err) {
		return Result{}, exitcodes.Wrap(exitcodes.Usage, errNotOnNet)
	}
	// Before anything is written: a file this account left in another's
	// directory is not one a daemon there acts on, and a lock this account
	// made there is one its owner could not open.
	owner := deps.Owner
	if owner == nil {
		owner = state.OwnedByAnother
	}
	if err := owner(opts.Dir); err != nil {
		return Result{}, exitcodes.Wrap(exitcodes.Usage, otherAccount(err))
	}
	// The lock is the first thing written, and it is made inside the directory
	// it checked, so the answer above cannot have changed under it.
	release, err := store.LockAttach()
	var other *state.OtherOwnerError
	switch {
	case errors.Is(err, state.ErrAttachBusy):
		return Result{}, exitcodes.Wrap(exitcodes.Temporary, err)
	case errors.As(err, &other), errors.Is(err, state.ErrLinkedDir):
		return Result{}, exitcodes.Wrap(exitcodes.Usage, otherAccount(err))
	case err != nil:
		return Result{}, err
	}
	defer release()

	// The directory is taken and the work done here, or it is held by
	// something else. What holds it may be a daemon, which takes a handoff,
	// and says so with a lock of its own for as long as it does
	// (state.Store.LockWatch). Or it may be a program that runs the device
	// and takes none, an application that embeds the client or a relay, or
	// another command part of the way through. Nothing is left for one of
	// those: it would never be taken up. A daemon that is starting takes
	// the directory a moment before it says it takes handoffs, and a
	// command that is finishing lets the directory go, so the question is
	// put again for a few seconds before the answer is no.
	watcherWait := deps.WatcherWait
	if watcherWait <= 0 {
		watcherWait = DefaultWatcherWait
	}
	poll := deps.Poll
	if poll <= 0 {
		poll = 250 * time.Millisecond
	}
	for began := time.Now(); ; {
		var result Result
		err = state.ExclusiveUntil(opts.Dir, func(store *state.Store) (after func(func()), err error) {
			result, after, err = inline(ctx, store, opts, deps)
			return after, err
		})
		if !errors.Is(err, state.ErrBusy) {
			return result, err
		}
		busy := err
		watched, err := store.Watched()
		if err != nil {
			return Result{}, fmt.Errorf("the state directory is in use, and whether by a 6net daemon cannot be told: %w. Nothing was added and the enrolment was not spent", err)
		}
		if watched {
			return handoff(ctx, store, opts, deps)
		}
		if time.Since(began) >= watcherWait {
			return Result{}, exitcodes.Wrap(exitcodes.Temporary, noWatcher(busy))
		}
		select {
		case <-ctx.Done():
			return Result{}, fmt.Errorf("stopped before anything was added, and the enrolment was not spent: %w", ctx.Err())
		case <-time.After(poll):
		}
	}
}

// DefaultWatcherWait is how long a command that finds the state directory
// held waits for a daemon there to say that it takes enrolments.
const DefaultWatcherWait = 5 * time.Second

// ErrNoWatcher reports a state directory that is in use by something that
// takes no enrolments, so that none was left for it. Nothing was presented,
// and the enrolment is not spent.
var ErrNoWatcher = errors.New("the state directory is in use by a program that does not take enrolments: an application that runs this device itself, a relay or a proxy, a 6net daemon older than this command, or a command that is still changing the identity. Nothing was added, and the enrolment was not spent. Stop that program, or restart the older daemon, and run this again")

// noWatcher is ErrNoWatcher for a directory that busy found held. Where busy
// names the process the system's lock table has for the directory's lock
// (state.HeldDirError: a directory held while its lock file is free, by a
// 6net from before the lock was a file or by another program), the process
// is named here too. Every other command that finds such a directory says
// who holds it, and this one said only that something did.
func noWatcher(busy error) error {
	var held *state.HeldDirError
	if !errors.As(busy, &held) || held.PID <= 0 {
		return ErrNoWatcher
	}
	return &unwatched{held: held}
}

// unwatched is ErrNoWatcher with the holder the lock table names. It is
// ErrNoWatcher to errors.Is, and the state.HeldDirError it was made from to
// errors.As.
type unwatched struct{ held *state.HeldDirError }

func (e *unwatched) Error() string {
	who := fmt.Sprintf("process %d", e.held.PID)
	if name := terminal.Text(e.held.Command); name != "" {
		who += " (" + name + ")"
	}
	return fmt.Sprintf("%v. The system's lock table names %s as the one that took the directory's lock, which may not be what holds it now", ErrNoWatcher, who)
}

func (e *unwatched) Is(target error) bool { return target == ErrNoWatcher }
func (e *unwatched) Unwrap() error        { return e.held }

// inline is the path with no daemon: this process holds the state directory. The
// engine of the node it brings up may still be closing when it returns, whether or
// not that node came up, and the directory is its own until it is down: after is
// what the directory is let go with (state.ExclusiveUntil).
func inline(ctx context.Context, store *state.Store, opts Options, deps Deps) (_ Result, after func(letGo func()), _ error) {
	identity, err := store.LoadNode()
	if state.IsNotEnrolled(err) {
		return Result{}, nil, exitcodes.Wrap(exitcodes.Usage, errNotOnNet)
	}
	if err != nil {
		return Result{}, nil, err
	}
	// Before the node is brought up for it: none of these needs the network.
	if identity.NodeID != opts.NodeID {
		return Result{}, nil, exitcodes.Wrap(exitcodes.Usage, enroll.ErrOtherIdentity)
	}
	if err := enroll.SameInstallation(identity, opts.Enrollment); err != nil {
		return Result{}, nil, exitcodes.Wrap(exitcodes.Usage, err)
	}

	env, err := enroll.EnvFromNode(identity, enroll.EnrollmentOptions{StateDir: store.Dir})
	if err != nil {
		return Result{}, nil, err
	}
	if !env.GatewayAddr.IsValid() {
		return Result{}, nil, exitcodes.Wrap(exitcodes.Usage, errors.New("this machine has no gateway on record to reach 6net through; start it once (`6net serve`) and try again"))
	}
	env.Product = opts.Product

	if deps.Session == nil {
		return Result{}, nil, errors.New("attach: no way to bring the node up")
	}
	// A node that has applied no config document waits for the network to name
	// its gateway, and no longer than the enrolment lasts.
	say := opts.Say
	if say == nil {
		say = opts.Log
	}
	expires, _ := time.Parse(time.RFC3339, opts.Enrollment.ExpiresAt)
	ctx = enroll.WithGatewayWait(ctx, enroll.GatewayWait{Say: say, ExpiresAt: expires})
	store.LetGoAfter(func(letGo func()) { enroll.AfterClosing(store.Dir, letGo) })
	session, err := deps.Session(ctx, env, identity)
	if err != nil {
		return Result{}, func(letGo func()) { tsnode.AfterFailed(err, letGo) },
			fmt.Errorf("bringing this machine up on 6net to add the organisation: %w", err)
	}
	defer session.Close()
	store.LetGoAfter(session.AfterClose)

	result, err := present(ctx, session, store, identity, opts, deps)
	return result, session.AfterClose, err
}

// present presents the enrolment over session, asking first what it is for where
// there is somebody to ask.
func present(ctx context.Context, session Session, store *state.Store, identity state.Node, opts Options, deps Deps) (Result, error) {
	if opts.Confirm != nil {
		described, err := enroll.Describe(ctx, session.Client, session.Base, identity, opts.Enrollment)
		switch {
		case errors.Is(err, enroll.ErrNoDescription):
			// Nothing to put to a person, so nothing is put to them.
			return Result{}, exitcodes.Wrap(exitcodes.Usage, err)
		case err != nil:
			return Result{}, err
		}
		description := Description{
			NetworkID: described.NetworkID, NetworkName: described.NetworkName, NetworkSlug: described.NetworkSlug,
			Person: described.Person,
		}
		for _, network := range described.Networks {
			description.Networks = append(description.Networks, Network(network))
		}
		if err := opts.Confirm(description); err != nil {
			return Result{}, err
		}
	}

	attached, err := enroll.Spend(ctx, session.Client, session.Base, store, identity, opts.NodeID, opts.Enrollment, opts.Via, deps.now())
	if err != nil {
		return Result{}, err
	}
	return Result{NodeID: attached.NodeID, NetworkID: attached.NetworkID}, nil
}

// handoff is the path with a daemon: the enrolment is left for it, and its
// answer waited for. With a question to ask first, it goes to the daemon
// twice: once to be described, which spends nothing, and once to be presented.
func handoff(ctx context.Context, store *state.Store, opts Options, deps Deps) (Result, error) {
	// This command holds the attach lock, so whatever is here was left by one
	// that stopped: an offer it never left, a handoff nobody is waiting on, an
	// answer nobody will read. None of it is this command's, and the handoff
	// was not presented.
	if err := store.DiscardStaleOffers(); err != nil {
		return Result{}, err
	}
	if orphan, err := store.WithdrawAttach(); err != nil {
		return Result{}, err
	} else if orphan && opts.Log != nil {
		opts.Log("an enrolment a command left for the daemon and did not wait for was withdrawn, unspent")
	}

	if opts.Confirm != nil {
		outcome, err := exchange(ctx, store, opts, deps, state.AttachKindDescribe)
		if err != nil {
			return Result{}, err
		}
		var description Description
		switch outcome.Result {
		case state.AttachDescribed:
			description, err = descriptionOf(outcome, opts.Enrollment.Nonce)
			if err != nil {
				return Result{}, err
			}
		case state.AttachUndescribed:
			return Result{}, exitcodes.Wrap(exitcodes.Usage, enroll.ErrNoDescription)
		case state.AttachFailed:
			return Result{}, exitcodes.Wrap(exitcodes.Temporary, fmt.Errorf(
				"the running 6net daemon could not ask 6net what the enrolment is for (%s); the enrolment was not spent",
				known(outcome.Reason),
			))
		default:
			return settled(outcome)
		}
		if err := opts.Confirm(description); err != nil {
			return Result{}, err
		}
		// The question may have taken a person a while.
		if err := enroll.Unexpired(opts.Enrollment, deps.now()); err != nil {
			return Result{}, err
		}
	}

	outcome, err := exchange(ctx, store, opts, deps, state.AttachKindPresent)
	if err != nil {
		return Result{}, err
	}
	return settled(outcome)
}

// descriptionOf reads a description out of the daemon's answer. The answer is a
// file, so it is held to what the control plane's own must be: it says whether
// the enrolment is a person's and names every network, the enrolment's own
// among them, or it is not a description.
func descriptionOf(outcome state.AttachOutcome, nonce string) (Description, error) {
	description := Description{
		NetworkID:   enroll.Plain(outcome.NetworkID, nonce),
		NetworkName: enroll.Label(outcome.NetworkName, nonce),
		NetworkSlug: enroll.Label(outcome.NetworkSlug, nonce),
		Person:      outcome.Person,
	}
	home := false
	for _, network := range outcome.Networks {
		id := enroll.Plain(network.ID, nonce)
		if id == "" {
			return Description{}, exitcodes.Wrap(exitcodes.Temporary, enroll.ErrDescription)
		}
		home = home || id == description.NetworkID
		description.Networks = append(description.Networks, Network{
			ID: id, Name: enroll.Label(network.Name, nonce), Slug: enroll.Label(network.Slug, nonce),
		})
	}
	if description.NetworkID == "" || !home || (!description.Person && len(description.Networks) != 1) {
		return Description{}, exitcodes.Wrap(exitcodes.Temporary, enroll.ErrDescription)
	}
	return description, nil
}

// Owned reports, as an error that says what to do about it, a state directory
// this account must not write in: one that is another account's, or that a
// symbolic link stands in for. A caller that is about to write something of
// its own there, before Run would, asks first.
func Owned(dir string) error {
	if err := state.OwnedByAnother(dir); err != nil {
		return exitcodes.Wrap(exitcodes.Usage, otherAccount(err))
	}
	return nil
}

// otherAccount says what to do about a state directory that is another
// account's: the daemon's own, where it runs as a service user.
func otherAccount(err error) error {
	var other *state.OtherOwnerError
	if !errors.As(err, &other) {
		if errors.Is(err, state.ErrLinkedDir) {
			return fmt.Errorf("%w. Nothing was added and nothing was used", err)
		}
		return err
	}
	account := "#" + strconv.Itoa(other.UID)
	if found, err := user.LookupId(strconv.Itoa(other.UID)); err == nil && found.Username != "" {
		account = found.Username
	}
	return fmt.Errorf("this machine's 6net state (%s) belongs to the account %s, which is not the one this command is running as, "+
		"so nothing can be left there for 6net to act on. Run the same command as that account: `sudo -u '%s' 6net ...`, "+
		"with an enrollment file given on standard input (`-`) if that account cannot read it: "+
		"it asks on the terminal, and where there is none it needs --yes. "+
		"Nothing was added and nothing was used", other.Dir, account, account)
}

// exchange leaves one request for the daemon and waits for its answer.
func exchange(ctx context.Context, store *state.Store, opts Options, deps Deps, kind string) (state.AttachOutcome, error) {
	id, err := requestID()
	if err != nil {
		return state.AttachOutcome{}, err
	}
	// An answer to an earlier question is not an answer to this one.
	if err := store.ClearAttachOutcome(); err != nil {
		return state.AttachOutcome{}, err
	}
	wait := opts.Wait
	if wait <= 0 {
		wait = DefaultWait
	}
	if wait > MaxWait {
		wait = MaxWait
	}
	request := state.AttachRequest{
		ID: id, Kind: kind, NodeID: opts.NodeID, Via: opts.Via,
		NotAfter:   deps.now().Add(wait + handoffMargin).UTC().Format(time.RFC3339),
		Enrollment: opts.Enrollment.ForAttach(),
	}
	if err := store.OfferAttach(request); err != nil {
		if errors.Is(err, state.ErrAttachPending) {
			return state.AttachOutcome{}, exitcodes.Wrap(exitcodes.Temporary, state.ErrAttachBusy)
		}
		return state.AttachOutcome{}, err
	}

	poll := deps.Poll
	if poll <= 0 {
		poll = 250 * time.Millisecond
	}
	answer := deps.AnswerWait
	if answer <= 0 {
		answer = answerWait
	}
	taken := false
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
			return outcome, nil

		case <-deadline.C:
			withdrawn, err := store.WithdrawAttach()
			if err == nil && !withdrawn && !taken {
				// A daemon has it, and is presenting it or has just answered.
				taken = true
				deadline.Reset(answer)
				continue
			}
			return unanswered(store, id, kind, nil, withdrawn, err)

		case <-ctx.Done():
			withdrawn, err := store.WithdrawAttach()
			return unanswered(store, id, kind, ctx.Err(), withdrawn, err)
		}
	}
}

// unanswered ends a wait that got no answer. Taking the handoff back is what
// tells the two cases apart: withdrawn is that it was still there, so nothing
// acted on it, and err is why it could not be taken back.
func unanswered(store *state.Store, id, kind string, cause error, withdrawn bool, err error) (state.AttachOutcome, error) {
	if err != nil {
		return state.AttachOutcome{}, fmt.Errorf("%w (%v)", ErrUnsettled, err)
	}
	if withdrawn {
		if cause != nil {
			return state.AttachOutcome{}, fmt.Errorf("stopped before the running 6net daemon took the enrolment, and it was not spent: %w", cause)
		}
		return state.AttachOutcome{}, exitcodes.Wrap(exitcodes.Temporary, ErrNotTaken)
	}
	// Taken between the last look and the withdrawal: the answer may be a
	// moment behind it.
	if outcome, err := store.LoadAttachOutcome(); err == nil && outcome.ID == id {
		_ = store.ClearAttachOutcome()
		return outcome, nil
	}
	if kind == state.AttachKindDescribe {
		return state.AttachOutcome{}, exitcodes.Wrap(exitcodes.Temporary, errors.New("the running 6net daemon took the question about the enrolment and has not answered; the enrolment was not spent, try again"))
	}
	return state.AttachOutcome{}, exitcodes.Wrap(exitcodes.Temporary, ErrUnsettled)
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
			return Result{}, exitcodes.Wrap(exitcodes.CapverTooOld, errors.New("the running 6net daemon is too old for this 6net; upgrade it. Nothing was added and the enrolment was not used"))
		case outcome.Status == 401:
			// As the path with no daemon answers it: not a refusal of the
			// enrolment, which nothing looked at.
			return Result{}, refused
		case refused.Busy():
			// Nothing is wrong with the command or the enrolment: 6net was
			// busy every time the daemon asked, and the same command works
			// when it is not.
			return Result{}, exitcodes.Wrap(exitcodes.Temporary, refused)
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
		case reasonUnchecked:
			return Result{}, exitcodes.Wrap(exitcodes.Usage, enroll.ErrUncheckedInstallation)
		case reasonOtherCertificates:
			return Result{}, exitcodes.Wrap(exitcodes.Usage, enroll.ErrOtherCertificates)
		case reasonOtherIdentity:
			return Result{}, exitcodes.Wrap(exitcodes.Usage, enroll.ErrOtherIdentity)
		case reasonLate:
			return Result{}, exitcodes.Wrap(exitcodes.Temporary, errors.New("the running 6net daemon came to the enrolment after this command had stopped waiting for it, and did not present it; it was not spent, try again"))
		case reasonDaemonStarted:
			return Result{}, exitcodes.Wrap(exitcodes.Temporary, errors.New("the 6net daemon was starting and did not take up the enrolment that was waiting for it; it was not spent, try again"))
		case reasonNoPlace:
			return Result{}, exitcodes.Wrap(exitcodes.Usage, ErrNoPlace)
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
	reasonUnchecked         = "installation_unchecked"
	reasonOtherCertificates = "other_certificates"
	reasonLate              = "handoff_late"
	reasonDaemonStarted     = "daemon_started"
	reasonNoPlace           = "no_place"
	reasonUnsupported       = "attach_unsupported"
	reasonBadDescription    = "description_unreadable"
	reasonOtherIdentity     = "identity_changed"
	reasonNoDescription     = "no_description"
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
	case reasonExpired, reasonOtherInstallation, reasonUnchecked, reasonOtherCertificates, reasonOtherIdentity, reasonNoDescription,
		reasonLate, reasonDaemonStarted, reasonNoPlace, reasonUnsupported, reasonBadDescription,
		reasonInvalid, reasonNoIdentity, reasonState,
		reasonCapver, reasonUnreachable, reasonUnanswered,
		"refused", "compromised", "already_claimed", "organization_closed",
		"unknown_peer", "no_overlay_peer", "ambiguous_peer", "peer_unverified",
		"no_credential", "bad_credential", "node_revoked", "retry":
		return reason
	default:
		return "no reason given"
	}
}

// requestID is a random UUID: the one shape of identifier the daemon copies
// into its answer.
func requestID() (string, error) {
	var raw [16]byte
	if _, err := rand.Read(raw[:]); err != nil {
		return "", fmt.Errorf("attach: %w", err)
	}
	raw[6] = raw[6]&0x0f | 0x40
	raw[8] = raw[8]&0x3f | 0x80
	text := hex.EncodeToString(raw[:])
	return text[0:8] + "-" + text[8:12] + "-" + text[12:16] + "-" + text[16:20] + "-" + text[20:], nil
}
