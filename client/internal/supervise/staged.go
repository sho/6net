package supervise

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/terminal"
)

// staging is an enrollment an install has settled on putting in the daemon's
// state directory (settleEnrollment), and what goes with putting it there.
type staging struct {
	offer offer
	// discard says whatever identity the directory holds is discarded first:
	// Options.ReplaceIdentity. It is said of every staging such an install makes, and not
	// only of one that found a node: the half of an identity that tsnet
	// keeps outlives a node.json that is gone, and a daemon that joined on
	// fresh material over it would be refused (tsnode.ErrRejoinRefused).
	discard bool
	// node is the node the directory holds, when it holds one.
	node *state.Node
	// over says the offer takes the place of an enrollment already staged in
	// the daemon's directory.
	over bool
}

// offerMargin is the life an enrollment must still have when a daemon is
// about to be stopped for it, and again when an identity is about to be
// discarded for it. The daemon has to come up and exchange the material
// before it runs out, and an identity discarded for material that then runs
// out is a machine with neither.
const offerMargin = time.Minute

// inTime is nil for an offer that still has offerMargin of life, and
// otherwise says when it runs out. What was and was not done by then is the
// caller's to add.
func (s staging) inTime(opts Options) error {
	if unexpired(s.offer.enrollment, opts.Now().Add(offerMargin)) {
		return nil
	}
	return fmt.Errorf("supervise: the enrollment from %s runs out at %s%s, which is less than %s from now, and a daemon started on it would not have joined by then",
		s.offer.origin, s.offer.enrollment.ExpiresAt, s.offer.firstDated(opts), offerMargin)
}

// ErrJoinBegun is an install told to replace the identity, over a directory
// that holds none yet: the enrollment on offer is staged there already, and a
// daemon has begun to join with it.
var ErrJoinBegun = errors.New("a daemon has begun to join with this enrollment already")

// joinBegun is the refusal of a staging that would discard a join under way
// with the very enrollment it stages (ErrJoinBegun), and nil for any other.
//
// The pre-auth key in an enrollment is used once, and what the join earned
// with it is kept in tsnet's directory from then on: a daemon that is stopped
// before it has its identity goes on from there when it is started again, for
// as long as that directory and the enrollment are both there. An install
// that discarded it and staged the same enrollment would leave a daemon with
// a key the head has taken already. What tsnet's directory holds may also be
// left from an identity that went, which cannot be told apart here: it is
// refused as well, and the refusal says what goes on in either case.
//
// daemon is the store on the state directory that is asked: the one that
// holds the directory, once an install does.
func (s staging) joinBegun(opts Options, daemon *state.Store) error {
	if !s.discard || s.node != nil {
		return nil
	}
	staged, err := daemon.LoadStagedEnrollment()
	if err != nil || staged.EnrollmentID != s.offer.enrollment.EnrollmentID {
		return nil
	}
	if has, err := daemon.Has(state.TSNetDir); err != nil || !has {
		return nil
	}
	return fmt.Errorf("supervise: %w: the one %s offers (%s) is staged in %s, which holds no identity yet, and what a join keeps is beside it. "+
		"An enrollment is used once, so discarding that and staging the same one again could leave a daemon that cannot join",
		ErrJoinBegun, s.offer.origin, terminal.Text(s.offer.enrollment.EnrollmentID), opts.StateDir)
}

// awaitTheJoin is what to do about ErrJoinBegun.
const awaitTheJoin = "There is no identity here to replace. A service that is running goes on with the join, and this machine then has its identity. " +
	"If it does not come to that, run the install again without telling it to replace the identity, or mint a new enrollment for this machine"

// firstDated says, of an offer whose date is the one its staged copy carries
// (firstDate), where that date is from: whoever ran the install gave it none,
// and is about to be told one. It is "" for any other offer.
func (o offer) firstDated(opts Options) string {
	if !o.kept {
		return ""
	}
	return fmt.Sprintf(" (the date on the copy of it that is staged in %s: %s is not set, and an enrollment with no date of its own keeps the one its staged copy carries)",
		opts.StateDir, enroll.VarExpiresAt)
}

// anotherEnrollment is how an install that refused an offer for its age says
// to get another.
func anotherEnrollment(opts Options) string {
	return fmt.Sprintf("For a fresh enrollment, %s, or export the OVERLAY_* variables of a machine enrollment minted just now, and run install again.", joinAgain(opts.Product))
}

// identity is how a refusal names what a staging discards.
func (s staging) identity() string {
	if s.node != nil {
		return "the identity of node " + terminal.Text(s.node.NodeID)
	}
	return "what was left of an identity"
}

// lines are what the summary says of a staging that was carried out.
func (s staging) lines(opts Options) []string {
	var lines []string
	if s.node != nil {
		lines = append(lines, fmt.Sprintf("discarded node %s, its tsnet state and its status snapshot in %s", terminal.Text(s.node.NodeID), opts.StateDir))
	}
	if s.over {
		return append(lines, fmt.Sprintf("replaced the enrollment staged in %s with the one from %s", opts.StateDir, s.offer.origin))
	}
	return append(lines, s.offer.staged(opts.StateDir))
}

// written is what an install had written of the service itself, outside the
// state directory, by the time it came to stage an enrollment.
type written struct {
	// unit is the unit file, and hadUnit whether one was there before this
	// install. changed is one that was there and read differently.
	unit    string
	hadUnit bool
	changed bool
	// placed is a binary copied into place whose bytes were not the ones
	// there before, and binary is where.
	placed bool
	binary string
	// later writes the unit, and is nil once it is written. An install that
	// stops the service writes it last, so until then the service is what it
	// was.
	later func() error
	// goes is whose the daemon was and whose it is to be.
	goes change
}

// service is what became of the service by the time an install refuses, as
// far as the unit and the binary it wrote are concerned.
type service int

const (
	// untouched is a service this install did not stop: a daemon that runs, runs
	// as it was started.
	untouched service = iota
	// down is a service that has no daemon: this install stopped it and did
	// not start it, or found none and started none.
	down
)

// stays is the sentence a refusal ends on about the unit and the binary this
// install wrote before it refused, or "" when it wrote nothing that was not
// there already. They are not taken back: they are what the operator asked
// to have installed, and the identity is not in them.
//
// It says what the service makes of them, which depends on whether the unit was
// written, and on what became of the service.
func (w written) stays(now service) string {
	var what []string
	if w.later == nil && (w.changed || !w.hadUnit) {
		what = append(what, "the unit at "+w.unit)
	}
	if w.placed {
		what = append(what, "the binary at "+w.binary)
	}
	if len(what) == 0 {
		return ""
	}
	said := " What this install wrote before that is left in place: " + strings.Join(what, " and ") + "."
	switch {
	case !w.hadUnit:
		return said + " Nothing has been enabled or started from them."
	case w.later != nil:
		return said + " The unit was not written: the service runs that binary only where the unit it had names it."
	case now == down:
		return said + " The service takes them up when it is next started."
	default:
		return said + " A daemon that is still running was started from what was there before, and takes them up the next time it is started."
	}
}

// stagedDone is an install that brought the daemon up on the enrollment it
// staged.
type stagedDone struct {
	// lines are what the summary says was done in the state directory.
	lines []string
	// ran are the supervisor's commands, in the order they were run.
	ran [][]string
	// notes are what the summary says went otherwise than asked and did not
	// stop the install.
	notes []string
	// wasUp says the service was running, and was stopped for it.
	wasUp bool
}

// stagedRun is one install's staging, from the stop to the start.
type stagedRun struct {
	ctx context.Context
	// caller is the context the install was called with, which ends a wait for a
	// lease also where ctx is the install's own by then (ownTime).
	caller context.Context
	opts   Options
	runner Runner
	p      platform
	w      written
	s      staging
	done   *stagedDone
	// stopped says the service had a daemon and was told to stop, and
	// stopFailed that the supervisor did not do it.
	stopped    bool
	stopFailed bool
	// took is the state directory once root has taken it from the service
	// user, with what is this program's in it still to be given (Options.take).
	took *taking
	// waits is the look with the daemon stopped, for the leases it waits for.
	waits *leases
	// held is the state directory, and free lets it go (occupy).
	held *os.File
	free func()
}

// finishTime bounds what an install does once it can no longer be called
// off: the discard is made, or the service is stopped and owed a start. Those
// steps run on a context of their own, which the caller's ending does not
// end, and this is the whole of the time they have. A step of an uninstall
// that has begun has as long once its caller has given up (Finishing).
const finishTime = 2 * time.Minute

// installStaged is the rest of an install that has an enrollment to put in
// the daemon's state directory, once the binary and the directories are in
// place. In order:
//
//  1. the daemon is stopped, if the service has one;
//  2. the state directory's lock is taken, which is the proof that the
//     daemon, and anything else that runs the device, has let go of it
//     (state.OccupyNamed): a stop that returned says less. The directory is
//     the one its name leads to, by no link, and that is looked at again
//     before step 4;
//  3. the caller's context, the identity and its record, and the enrollment
//     are looked at again, for the time the stop took: the daemon may have
//     joined with this enrollment since they were read (UsedEnrollmentError),
//     or have begun to (ErrJoinBegun), or have joined with another that this
//     install was not told to replace (WouldReplaceError). Everything that may
//     be refused for what is in the directory is looked at here (lookAgain),
//     and a daemon that is root has the directory itself from here on (take);
//  4. the identity is discarded, when Options.ReplaceIdentity said so;
//  5. the enrollment is staged in the directory that is held, the directory's
//     name is looked at again, and what is in the directory is given to the
//     account the daemon runs as. To the service user the directory goes too,
//     as the last of it: root does not write where that account can change
//     things. And the enrollment goes with it under the name of an unfinished
//     file, and has its own once the directory is that account's
//     (state.Store.WriteEnrollment): until then root's old daemon may start on
//     the directory, and is to find nothing to join with;
//  6. the name is looked at once more, and the enrollment is cleared from
//     where it came;
//  7. the caller does what it has to before the service starts
//     (Options.BeforeStart);
//  8. the unit is written, the supervisor reads it, where it keeps one, and the
//     name is looked at a last time;
//  9. the lock is let go and the service is started.
//
// So nothing in the directory changes under a daemon that is running, which
// would otherwise go on as the node it has in memory over a directory that
// says something else, and write its key and its status back into it. And
// nothing that cannot be taken back happens before a step that can refuse:
// up to the discard, a failure leaves the directory as it was, and the
// service is started again if this install stopped it (unchanged). From the
// discard on, a failure leaves the service stopped, since what is in the
// directory is no longer something a daemon can come up on, and the error
// says what is left and how to go on. So the service is never started, by this,
// on a directory whose identity it discarded or whose enrollment it replaced.
//
// The caller's context ends an install at step 3 and before, and at no later
// step. One that ended while the daemon was being stopped is a refusal with
// nothing changed, and the service is started again on a context of its own
// (unchanged): the caller gave up on the install and not on the device. Once
// the discard is made, the steps after it are what brings the device back,
// so they are not called off either, and have finishTime between them.
//
// The lock is let go before the service is started again, on every path that
// starts it: a daemon started while the install still held the directory
// would find it busy and end, to be started again two seconds later.
//
// The unit is written after all that can leave the service as it was, so what
// is started again is started by the unit it had.
//
// What it answers is non-nil once the daemon has been started on the
// enrollment. The error beside that is the one thing that can be wrong by
// then, a copy of the enrollment left where it came from.
func installStaged(ctx context.Context, opts Options, runner Runner, p platform, s staging, w written) (*stagedDone, error) {
	r := &stagedRun{ctx: ctx, caller: ctx, opts: opts, runner: runner, p: p, w: w, s: s, done: &stagedDone{}}

	occupied, free, err := r.occupy()
	if err != nil {
		return nil, err
	}
	defer free()
	defer r.letGo()
	if err := r.noLeases(occupied.Directory()); err != nil {
		free()
		return nil, err
	}
	// The identity is read again now that no daemon is changing it. The
	// daemon that was stopped ran until then, and one that was joining on a
	// staged copy of this enrollment may have earned an identity with it
	// after settleEnrollment read the directory.
	//
	// All that is read from here on, to decide by, is read in the directory
	// that is held (occupied) and not by its name.
	switch node, err := occupied.LoadNodeInPlace(); {
	case err == nil:
		if used := s.offer.usedFor(opts, occupied, node); used != nil {
			used.Late = true
			r.s.node = &node
			free()
			return nil, r.unchanged(used, used.remedy()+".")
		}
		r.s.node = &node
		if !s.discard {
			would := s.offer.wouldReplace(opts, node)
			would.Late = true
			free()
			return nil, r.unchanged(would, "To keep that identity, run the install again with no enrollment on offer.")
		}
		// The one that is discarded, and named as discarded.
		s.node = &node
	case !state.IsNotEnrolled(err):
		// Something is there that cannot be read: it is not discarded, and
		// nothing is staged beside it.
		advice := "Run install again once the identity can be read."
		if errors.Is(err, state.ErrNodeNotAFile) {
			err, advice = identityNotAFile(opts, err), putTheIdentityThere+"."
		} else {
			err = fmt.Errorf("supervise: reading the identity again before anything in %s is changed: %w", opts.StateDir, err)
		}
		r.s.node = nil
		free()
		return nil, r.unchanged(err, advice)
	default:
		// The directory that is held has none, whatever was read before
		// it was: the install decides on none.
		s.node, r.s.node = nil, nil
	}
	if err := s.joinBegun(opts, occupied); err != nil {
		free()
		return nil, r.unchanged(err, awaitTheJoin+".")
	}
	if err := s.inTime(opts); err != nil {
		free()
		return nil, r.unchanged(err, anotherEnrollment(opts))
	}
	// What follows changes the directory that is held, by what was opened and
	// not by its name. The daemon is started on the name, so an install whose
	// name leads elsewhere by now has nothing to change it for.
	if err := occupied.Held(); err != nil {
		free()
		return nil, r.elsewhere(err)
	}
	// And the directories are still what they have to be (directories), as
	// they were when the install began. On macOS this is the last look at
	// them: what is staged is written by root in the directory that is held,
	// so it is root's, and the daemon is root too.
	if err := r.lookAgain(occupied); err != nil {
		return nil, err
	}
	// From here the install goes to its end whatever becomes of the caller.
	defer r.ownTime()()
	if err := r.take(occupied); err != nil {
		return nil, err
	}

	if s.discard {
		if beforeDiscard != nil {
			beforeDiscard()
		}
		before, listed := holds(occupied)
		if err := occupied.ClearIdentity(); err != nil {
			cause := fmt.Errorf("supervise: discarding the identity in %s: %w", opts.StateDir, err)
			after, again := holds(occupied)
			if discardFailed != nil {
				discardFailed()
			}
			if listed == nil && again == nil && after == before && occupied.Held() == nil {
				// Refused at the first thing it would have removed, by two
				// listings of the directory that is held, which is the one
				// it would have removed it from.
				free()
				return nil, r.unchanged(cause, "Run install again once the directory can be written.")
			}
			return nil, fmt.Errorf("%w. Part of %s is gone, so %s is left stopped: a daemon started on what remains could not join. "+
				"Run the same command again while the enrollment from %s is alive, until %s: it discards the rest and goes on. After that a new enrollment is needed.%s",
				cause, s.identity(), opts.Label, s.offer.origin, s.offer.enrollment.ExpiresAt, w.stays(down))
		}
	}

	if beforeStaging != nil {
		beforeStaging()
	}
	// Root's old daemon could start on a directory that is root's still, and would
	// join with what it found staged. So where the directory goes to the service
	// user, the enrollment has an unfinished file's name until it is that
	// account's.
	last := p.needsServiceUser && !opts.Interface
	notStaged := func(err error) error {
		if s.offer.inPlace() {
			return fmt.Errorf("%w. %s is left stopped%s. %s%s", err, opts.Label, r.discarded(), s.offer.stays(opts), w.stays(down))
		}
		return fmt.Errorf("%w. The enrollment is not staged in %s%s, and %s is left stopped. %s%s",
			err, opts.StateDir, r.discarded(), opts.Label, s.offer.stays(opts), w.stays(down))
	}
	written, err := occupied.WriteEnrollment(s.offer.enrollment)
	dropped := false
	if err == nil {
		defer written.Remove()
		if !last {
			if dropped, err = r.took.dropsKeys(); err == nil {
				err = written.Stage()
			}
		}
	}
	if err != nil {
		cause := fmt.Errorf("supervise: staging the enrollment in %s: %w", opts.StateDir, err)
		if dropped {
			return nil, notStaged(cause)
		}
		if !s.discard {
			advice := "Run install again once the directory can be written."
			if elsewhere := occupied.Held(); elsewhere != nil {
				// The service is started on the name, and so not on what
				// the directory held.
				cause, advice = fmt.Errorf("%w (%w)", cause, elsewhere), theDirectoryItself(opts)
			}
			free()
			return nil, r.unchanged(cause, advice)
		}
		if s.offer.inPlace() {
			return nil, fmt.Errorf("%w. %s has been discarded, and %s is left stopped. %s%s", cause, upperFirst(s.identity()), opts.Label, s.offer.stays(opts), w.stays(down))
		}
		return nil, fmt.Errorf("%w. %s has been discarded and nothing is staged in its place, so %s is left stopped. %s%s",
			cause, upperFirst(s.identity()), opts.Label, s.offer.stays(opts), w.stays(down))
	}
	// The directory that is held is given to the daemon's account, and the
	// daemon is started on it by its name. So the name has to lead to what was
	// staged, before the one and before the other.
	leadsThere := func() error {
		err := occupied.Held()
		if err == nil {
			return nil
		}
		if last {
			return notStaged(fmt.Errorf("supervise: before the enrollment is staged in %s: %w. %s", opts.StateDir, err, strings.TrimSuffix(theDirectoryItself(opts), ".")))
		}
		return fmt.Errorf("supervise: before %s is started: %w. The enrollment was staged by then%s, and %s is left stopped. %s The enrollment runs out at %s.%s",
			opts.Label, err, r.discarded(), opts.Label, theDirectoryItself(opts), s.offer.enrollment.ExpiresAt, r.w.stays(down))
	}
	if afterStaging != nil {
		afterStaging()
	}
	if err := leadsThere(); err != nil {
		return nil, err
	}
	// What was staged is root's, and the daemon may not be: it is given to
	// whoever the daemon runs as before the daemon is started on it.
	if _, err := r.giveIt(occupied); err != nil {
		if errors.Is(err, state.ErrReplaced) {
			if elsewhere := leadsThere(); elsewhere != nil {
				return nil, elsewhere
			}
		}
		if last {
			return nil, notStaged(err)
		}
		return nil, fmt.Errorf("%w. The enrollment is staged in %s, where the daemon could not read it, so %s is left stopped%s. "+
			"Run install again before the enrollment runs out at %s: it gives the directory to the daemon and starts it.%s",
			err, opts.StateDir, opts.Label, r.discarded(), s.offer.enrollment.ExpiresAt, w.stays(down))
	}
	// It is asked before the enrollment is cleared from where it came.
	if err := leadsThere(); err != nil {
		return nil, err
	}
	if last {
		// The directory is the service user's. What that account can put by the
		// file's name until then is read by its own daemon, and root gives
		// nothing more.
		if err := written.Stage(); err != nil {
			return nil, notStaged(fmt.Errorf("supervise: staging the enrollment in %s: %w", opts.StateDir, err))
		}
		last = false
	}
	// Staged first and cleared second: material lost between the two steps
	// is a re-login, material duplicated is a second copy of two secrets.
	var copyLeft error
	if s.offer.from != "" {
		if err := s.offer.clear(); err != nil {
			copyLeft = err
		}
	}

	notStarted := func(err error) error {
		return fmt.Errorf("%w. The enrollment is staged in %s%s, and nothing is running. "+
			"Run install again before the enrollment runs out at %s: it starts the service on what is staged.%s",
			err, opts.StateDir, r.discarded(), s.offer.enrollment.ExpiresAt, r.w.stays(down))
	}
	if err := r.startUp(leadsThere, notStarted); err != nil {
		return nil, err
	}

	r.done.lines = append(r.gave(), s.lines(opts)...)
	if copyLeft != nil {
		left := filepath.Join(s.offer.from, "enrollment.json")
		again := "an install that found it there would take it for a fresh enrollment, and stage it over the one the daemon is joining on"
		if s.discard {
			again = "an install that found it there would take it for a fresh enrollment, and one told to replace the identity would discard the identity the daemon has just earned with it, for material that has been spent"
		}
		return r.done, fmt.Errorf("supervise: clearing the enrollment from %s: %w. It is staged in %s and %s was started on it, so %s is a second copy of its key and its nonce that nothing needs: delete it. "+
			"Delete it before an install is run again, and do not run this one again to mend it: %s",
			s.offer.from, copyLeft, opts.StateDir, opts.Label, left, again)
	}
	return r.done, nil
}

// installChanged is the rest of an install that gives the state directory from
// one account to the other (change) and has nothing to put in it, once the
// binary and the log directory are in place. It is installStaged with its order
// and without an enrollment:
//
//  1. the daemon is stopped, if the service has one, and the directory's lock
//     is taken;
//  2. the caller's context, the directory's name and the directories are looked
//     at again;
//  3. to root, root takes the directory, and looks at it and the daemon's names
//     in it once nobody else can change them (Options.take), and then has what is
//     this program's in it. To the service user, that account is given what is
//     this program's in it, and the directory last;
//  4. the name is looked at once more;
//  5. the caller does what it has to before the service starts
//     (Options.BeforeStart);
//  6. the unit is written, the supervisor reads it, and the name is looked at a
//     last time;
//  7. the lock is let go and the service is started.
//
// Up to where something in the directory has been given, a failure leaves the
// directory whose it was, and the service is started again by the unit it had,
// if this install stopped it (unchanged). From there on it leaves the service
// stopped, since the daemon that unit starts may not be able to read the
// directory, and the next install goes on from there. What the service user was
// given is not given back to root: that account could have written in it since.
func installChanged(ctx context.Context, opts Options, runner Runner, p platform, w written) (*stagedDone, error) {
	r := &stagedRun{ctx: ctx, caller: ctx, opts: opts, runner: runner, p: p, w: w, done: &stagedDone{}}
	occupied, free, err := r.occupy()
	if err != nil {
		return nil, err
	}
	defer free()
	defer r.letGo()
	if err := r.noLeases(occupied.Directory()); err != nil {
		free()
		return nil, err
	}
	if err := occupied.Held(); err != nil {
		free()
		return nil, r.elsewhere(err)
	}
	if err := r.lookAgain(occupied); err != nil {
		return nil, err
	}
	// From here the install goes to its end whatever becomes of the caller.
	defer r.ownTime()()
	if err := r.take(occupied); err != nil {
		return nil, err
	}

	leftDown := func(err error, advice string) error {
		return fmt.Errorf("%w. %s is left stopped. %s%s", err, opts.Label, advice, r.w.stays(down))
	}
	if given, err := r.giveIt(occupied); err != nil && !given {
		free()
		return nil, r.unchanged(err, "Run install again once that is put right.")
	} else if err != nil {
		again := fmt.Sprintf("An install that is run again once that is put right gives %s the rest and starts it.", w.goes.account())
		if r.took != nil && r.took.keeps != nil && r.took.keeps.head != nil {
			again += " Tell it again which control server to expect."
		}
		return nil, leftDown(err, again)
	}
	leadsThere := func() error {
		if err := occupied.Held(); err != nil {
			return leftDown(fmt.Errorf("supervise: before %s is started: %w", opts.Label, err), theDirectoryItself(opts))
		}
		return nil
	}
	if err := leadsThere(); err != nil {
		return nil, err
	}
	if err := r.startUp(leadsThere, func(err error) error { return leftDown(err, "Run install again: it starts the service.") }); err != nil {
		return nil, err
	}
	r.done.lines = r.gave()
	return r.done, nil
}

// ownTime gives the steps that follow a context of their own, which the
// caller's ending does not end, with finishTime to do them in.
func (r *stagedRun) ownTime() context.CancelFunc {
	var cancel context.CancelFunc
	r.ctx, cancel = context.WithTimeout(context.WithoutCancel(r.ctx), finishTime)
	return cancel
}

// startUp is the end of an install that stopped the service, once the directory
// is the daemon's account's: the caller's step, the unit, and the start. The
// name is looked at once more before the start (leadsThere), which may be a good
// while after. failed says of any other error after the caller's step what is
// left.
func (r *stagedRun) startUp(leadsThere func() error, failed func(error) error) error {
	if r.opts.BeforeStart != nil {
		// The caller's step and those after it each have the whole time: one
		// that is slow does not take it from the start.
		cancel := r.ownTime()
		err := r.opts.beforeStart(r.ctx, r.p, r.w.goes, r.held)
		cancel()
		if err != nil {
			return r.notBefore(err)
		}
	}
	// So has the start: to take away what is not kept may have taken long.
	defer r.ownTime()()
	if err := r.writeLate(); err != nil {
		return failed(err)
	}
	if err := leadsThere(); err != nil {
		return err
	}
	// The daemon takes the directory itself, and finds it busy while it is held
	// here.
	r.free()
	for _, argv := range r.p.start {
		if err := r.run(argv); err != nil {
			return failed(fmt.Errorf("supervise: starting %s: %w", r.opts.Label, err))
		}
	}
	return nil
}

// notBefore is what is left where the caller's step failed (beforeStart).
// Nothing is given back and nothing started: the caller may have changed files
// of its own for the account by then.
func (r *stagedRun) notBefore(err error) error {
	unit := ", with its unit as it was"
	if !r.w.hadUnit {
		unit = ", and has no unit yet"
	}
	in, until := "", ""
	if r.s.offer.origin != "" {
		in = ", the enrollment is staged in it" + r.discarded()
		until = " before the enrollment runs out at " + r.s.offer.enrollment.ExpiresAt
	}
	return fmt.Errorf("%w. %s is %s's by now%s, and %s is left stopped%s. Run install again%s: it goes on from there, and does this step again.%s",
		err, r.opts.StateDir, r.w.goes.account(), in, r.opts.Label, unit, until, r.w.stays(down))
}

// reload has the supervisor read the unit, where it keeps one.
func (r *stagedRun) reload() error {
	for _, argv := range r.p.reload {
		if err := r.run(argv); err != nil {
			return err
		}
	}
	return nil
}

// occupy stops the service, if it has a daemon, and takes the state
// directory's lock. free lets the directory go, and a refusal that starts the
// service again calls it first, so that the start is of a directory nothing
// holds. An error is a refusal, with the service started again.
//
// It is the last place the caller can call the install off: nothing in the
// directory has been changed.
func (r *stagedRun) occupy() (occupied *state.Store, free func(), err error) {
	opts := r.opts
	up, err := r.up()
	if err != nil {
		return nil, nil, fmt.Errorf("supervise: %w. Nothing in %s was changed, and %s was not stopped.%s",
			err, opts.StateDir, opts.Label, r.w.stays(untouched))
	}
	r.done.wasUp = up
	if up {
		r.stopped = true
		if err := r.stop(); err != nil {
			r.stopFailed = true
			return nil, nil, r.unchanged(fmt.Errorf("supervise: stopping %s, which is done before anything in %s is changed: %w", opts.Label, opts.StateDir, err),
				"Run install again once the service can be stopped.")
		}
	}

	occupied, release, err := state.OccupyNamed(opts.StateDir)
	if err != nil {
		if errors.Is(err, state.ErrBusy) {
			was := "was not running"
			if up {
				was = "had been stopped by then"
			}
			return nil, nil, r.unchanged(fmt.Errorf("supervise: %w. It is not the installed service, which %s", err, was),
				"Run install again once the directory is free.")
		}
		if notTheDirectory(err) {
			return nil, nil, r.elsewhere(err)
		}
		return nil, nil, r.unchanged(fmt.Errorf("supervise: taking the state directory before anything in it is changed: %w", err), "")
	}
	if opts.rewrites {
		occupied = occupied.ToRewrite()
	}
	free = sync.OnceFunc(release)
	r.free, r.held = free, occupied.Directory()
	if r.ctx.Err() != nil {
		free()
		return nil, nil, r.unchanged(fmt.Errorf("supervise: the install was called off before anything in %s was changed (%w)", opts.StateDir, context.Cause(r.ctx)),
			"Run install again.")
	}
	return occupied, free, nil
}

// lookAgain holds the directories to what they have to be (directories) with
// the state directory held. An error is a refusal, with the service started
// again.
func (r *stagedRun) lookAgain(occupied *state.Store) error {
	if r.opts.Euid() != 0 {
		return nil
	}
	err := r.opts.directories(r.ctx, r.p, occupied.Directory())
	if err == nil {
		return nil
	}
	r.free()
	advice := "Run install again once only root can change it."
	if r.p.needsServiceUser {
		advice = "Run install again once that is put right."
	}
	return r.unchanged(err, advice)
}

// take has root take the directory that is held (Options.take), where the daemon
// on Linux is to run as root. An error is a refusal, with the directory whose it
// was and the service started again.
func (r *stagedRun) take(occupied *state.Store) (err error) {
	if !r.p.needsServiceUser || !r.opts.Interface {
		return nil
	}
	if r.took, err = r.opts.take(r.ctx, r.runner, occupied.Directory(), occupied.LockAnew); err != nil {
		r.free()
		return r.unchanged(err, "Run install again once that is put right.")
	}
	if r.took == nil { // The name is gone since.
		r.free()
		return r.elsewhere(fmt.Errorf("the state directory, %s, %w", r.opts.StateDir, state.ErrReplaced))
	}
	if !r.took.gives {
		return nil
	}
	// Nobody but root changes what is read from here on, and it is this that is
	// kept: the daemon may have written since the first look, and so may anything
	// else of that account's.
	var staged *staging
	if r.s.offer.origin != "" {
		staged = &r.s
	}
	// What came by one of the names until the directory was root's may be leased too.
	if err := r.noLeases(r.took.dir); err != nil {
		r.free()
		return err
	}
	r.took.keeps, err = r.opts.readKept(r.took.g.d, r.took.dir, staged, r.took.from, true)
	if err == nil && r.opts.nothingToRunOn(r.took.keeps) {
		r.free()
		return r.unchanged(fmt.Errorf("supervise: %w in %s any more, and no identity: what the install found there has gone since, has run out, or runs out too soon for a daemon to join with", state.ErrNoEnrollment, r.opts.StateDir), anotherEnrollment(r.opts))
	}
	if err == nil {
		return nil
	}
	r.free()
	var unfit *unfitError
	var head *UnconfirmedHeadError
	switch {
	case errors.As(err, &unfit):
		return r.unchanged(err, unfit.remedy()+".")
	case errors.As(err, &head):
		return r.unchanged(err, head.remedy()+".")
	}
	return r.unchanged(fmt.Errorf("supervise: reading what %s holds: %w", r.opts.StateDir, err), "Run install again once that is put right.")
}

// noLeases waits for the leases on what is read in the open state directory dir,
// with the daemon stopped. Both times it is asked it has the one limit.
func (r *stagedRun) noLeases(dir *os.File) error {
	if !r.opts.rewrites {
		return nil
	}
	if r.waits == nil {
		r.waits = newLeases()
	}
	err := r.opts.unleased(r.caller, dir, r.waits, true)
	var unfit *unfitError
	if errors.As(err, &unfit) {
		return r.unchanged(err, unfit.remedy()+".")
	} else if err != nil {
		return r.unchanged(fmt.Errorf("supervise: waiting for what %s holds: %w", r.opts.StateDir, err), "Run install again.")
	}
	return nil
}

// giveIt gives what is in the directory that is held to the account the daemon
// runs as, and to the service user the directory too. given says whether any of
// it was, by the time of an error.
func (r *stagedRun) giveIt(occupied *state.Store) (given bool, err error) {
	if r.took != nil {
		return true, r.took.finish()
	}
	return r.opts.handOver(r.ctx, r.runner, r.p, occupied.Directory())
}

// letGo closes what take and noLeases opened.
func (r *stagedRun) letGo() {
	if r.waits != nil {
		r.waits.close()
	}
	if r.took != nil {
		r.took.close()
	}
}

// writeLate writes the unit that is not written yet, and has the supervisor
// read it.
func (r *stagedRun) writeLate() error {
	if r.w.later == nil {
		return nil
	}
	if err := r.w.later(); err != nil {
		return err
	}
	r.w.later = nil
	if err := r.reload(); err != nil {
		return fmt.Errorf("supervise: having the supervisor read %s: %w", r.p.unitPath, err)
	}
	return nil
}

// gave is what the summary says of a directory that was given.
func (r *stagedRun) gave() []string {
	if !r.w.goes.gives {
		return nil
	}
	return []string{fmt.Sprintf("gave %s to %s, with no daemon running on it", r.opts.StateDir, r.w.goes.account())}
}

// beforeDiscard is told that an install is about to discard the identity, with
// the directory's name looked at. Nothing sets it but a test, as beforeStaging.
var beforeDiscard func()

// discardFailed is told that a discard failed, with the directory listed again
// and its name not looked at yet. Nothing sets it but a test, as beforeStaging.
var discardFailed func()

// afterStaging is told that an install to root has staged the enrollment, with what is in
// the directory still to be given. Nothing sets it but a test, as beforeStaging.
var afterStaging func()

// beforeStaging is told that an install is about to stage the enrollment,
// with everything asked that it asks before. Nothing sets it but a test, which
// makes the directory's name lead elsewhere then, as something else on the
// machine could.
var beforeStaging func()

// notTheDirectory reports whether err is the state directory's name not
// leading to the directory itself: a link, or another directory than the one
// that is held.
func notTheDirectory(err error) bool {
	return errors.Is(err, state.ErrLinkedDir) || errors.Is(err, state.ErrReplaced)
}

// elsewhere is the refusal of an install that has changed nothing in the state
// directory, for that. The identity that was read is not known to be in what
// the name leads to now, so nothing is said of it.
func (r *stagedRun) elsewhere(err error) error {
	r.s.node = nil
	return r.unchanged(fmt.Errorf("supervise: looking at %s again before anything in it is changed: %w", r.opts.StateDir, err), theDirectoryItself(r.opts))
}

// theDirectoryItself is what to do about that.
func theDirectoryItself(opts Options) string {
	return fmt.Sprintf("Run install again once %s is the state directory itself, or name the directory that is.", opts.StateDir)
}

// run runs one of the supervisor's commands and keeps it for the summary.
func (r *stagedRun) run(argv []string) error {
	if err := r.runner.Run(r.ctx, argv[0], argv[1:]...); err != nil {
		return err
	}
	r.done.ran = append(r.done.ran, argv)
	return nil
}

// discarded is what a refusal says of the identity once the discard is done,
// and nothing for an install that discarded none.
func (r *stagedRun) discarded() string {
	if !r.s.discard {
		return ""
	}
	return fmt.Sprintf(" and %s has been discarded", r.s.identity())
}

// up says whether the service has a daemon, or is on its way to one, before
// this install stops it (serviceUp).
func (r *stagedRun) up() (bool, error) {
	return serviceUp(r.ctx, r.opts, r.runner, r.p, r.w.hadUnit)
}

// serviceUp says whether the installed service has a daemon, or is on its
// way to one: whether there is anything for an install to stop.
//
// launchd is asked whether it holds the label. systemd is asked for the
// service's state and its process, and a service counts as up unless it has
// no process and is inactive or failed: one that is between two starts
// (activating, with no process yet) is stopped as well, or systemd would
// start it in the middle of the change. Under a root that is not this
// machine's there is no systemd that knows the unit, and a unit that was
// there already is taken to have a service.
func serviceUp(ctx context.Context, opts Options, runner Runner, p platform, hadUnit bool) (bool, error) {
	if len(p.loaded) > 0 {
		switch probe(ctx, runner, p.loaded) {
		case notLoaded:
			return false, nil
		case unasked:
			return false, fmt.Errorf("launchd could not be asked whether it holds %s, which decides whether it is stopped before the state directory is changed: %w", opts.Label, context.Cause(ctx))
		}
		return true, nil
	}
	if opts.Show == nil && opts.onThisMachine() != nil {
		return hadUnit, nil
	}
	unit := filepath.Base(p.unitPath)
	active, pid, err := opts.running(unit)
	if err != nil {
		return false, fmt.Errorf("systemd could not be asked whether %s is running, which decides whether it is stopped before the state directory is changed: %w", unit, err)
	}
	return pid != 0 || (active != "inactive" && active != "failed"), nil
}

// serviceHasProcess says whether the installed service has a daemon that is
// running now: a process, which is the one thing of the service's that can
// hold the state directory's lock.
//
// It is a narrower question than serviceUp. A service between two starts
// (systemd's activating with no process, a label launchd holds and has
// spawned nothing for) is one an install stops, and it holds no lock: a
// directory that is held while the service is so is held by something else.
//
// systemd is asked for the service's process. launchd is asked for its page
// about the label, which names the job's state and its process; a runner that
// cannot hand the page back knows only whether launchd holds the label, and
// that is taken for a process. Under a root that is not this machine's there
// is nobody to ask, and a unit that was there already is taken to have one.
func serviceHasProcess(ctx context.Context, opts Options, runner Runner, p platform, hadUnit bool) (bool, error) {
	if len(p.loaded) > 0 {
		noAnswer := func() error {
			return fmt.Errorf("launchd could not be asked whether %s has a process: %w", opts.Label, context.Cause(ctx))
		}
		asker, ok := runner.(outputRunner)
		if !ok {
			switch probe(ctx, runner, p.loaded) {
			case notLoaded:
				return false, nil
			case unasked:
				return false, noAnswer()
			}
			return true, nil
		}
		page, err := asker.Output(ctx, p.loaded[0], p.loaded[1:]...)
		switch {
		case err != nil && ctx.Err() != nil:
			return false, noAnswer()
		case err != nil:
			// launchd does not hold the label.
			return false, nil
		}
		return launchdService(page).Running, nil
	}
	if opts.Show == nil && opts.onThisMachine() != nil {
		return hadUnit, nil
	}
	unit := filepath.Base(p.unitPath)
	_, pid, err := opts.running(unit)
	if err != nil {
		return false, fmt.Errorf("systemd could not be asked whether %s has a process: %w", unit, err)
	}
	return pid != 0, nil
}

// stop ends the daemon and waits for the supervisor to have let it go.
//
// systemd's stop returns when the service's processes are gone, and its
// failure is the stop's. launchd's bootout is waited for, and not taken at its
// word (awaitStopped): the label would go a moment later with nothing to load it
// again. The wait goes on when the install's own context has ended. An install
// that stopped waiting then would find the label still held and start nothing,
// and the label would go a moment later for good.
func (r *stagedRun) stop() error {
	if len(r.p.loaded) == 0 {
		for _, argv := range r.p.stop {
			if err := r.run(argv); err != nil {
				return err
			}
		}
		return nil
	}
	var said error
	for _, argv := range r.p.stop {
		if said = r.run(argv); said != nil {
			break
		}
	}
	note, err := awaitStopped(r.ctx, r.runner, r.opts.Label, r.p.loaded, said)
	if note != "" {
		r.done.notes = append(r.done.notes, note)
	}
	return err
}

// unchanged is the refusal of an install that changed nothing in the state
// directory. It starts the service again if this install stopped it, and
// says, after the cause: that the directory is as it was, what became of the
// service, what of the unit and the binary stays written, and then advice.
//
// The service is started on a context of its own. The caller's may be why
// the install is refusing, and a caller that gave up on the install did not
// ask for the device to be left down.
//
// What it says of a service it started is what it knows. The start is by the
// unit it had, which this install had not written over yet (written.later). That
// it was started is not said when the cause is a directory another
// program holds: the daemon that was started cannot take the directory
// either, and what is true is that it was told to start. The same is so of a
// name that does not lead to the directory itself (notTheDirectory).
//
// A cause that carries an exit code (a directory that is held is Temporary)
// keeps it only when the service is as it should be. When the service could
// not be started again, somebody has to look, and the error is a plain
// failure.
func (r *stagedRun) unchanged(cause error, advice string) error {
	kept := fmt.Sprintf("Nothing in %s was changed.", r.opts.StateDir)
	if r.s.node != nil {
		kept = fmt.Sprintf("Nothing in %s was changed: the identity of node %s is whole.", r.opts.StateDir, terminal.Text(r.s.node.NodeID))
	}
	if advice != "" {
		advice = " " + advice
	}

	// The daemon the unit runs is the service user's, and so is the directory
	// again before it is started.
	if r.took != nil {
		if err := r.took.back(); err != nil {
			cause = fmt.Errorf("%w. %w", cause, err)
		}
	}
	var roots *notGivenBack
	if errors.As(cause, &roots) {
		return fmt.Errorf("%w. Nothing else in %s was changed. %s is left stopped: the daemon it has could not open that directory.%s%s",
			cause, r.opts.StateDir, r.opts.Label, r.w.stays(down), advice)
	}

	if r.stopped && !r.w.hadUnit {
		return fmt.Errorf("%v. %s %s was stopped by this install, and has no unit file at %s to be started again by.%s%s",
			cause, kept, r.opts.Label, r.w.unit, r.w.stays(down), advice)
	}
	if !r.stopped {
		return fmt.Errorf("%w. %s %s was not running, and was not started.%s%s", cause, kept, r.opts.Label, r.w.stays(down), advice)
	}
	ctx, cancel := context.WithTimeout(context.WithoutCancel(r.ctx), finishTime)
	defer cancel()
	// launchd may hold the label still, when it was the stop that failed.
	// Only its saying so counts. No answer (unasked) goes on to the start,
	// whose own failure then says what there is to say.
	if len(r.p.loaded) > 0 {
		if held := probe(ctx, r.runner, r.p.loaded); held == loadedLive || held == loadedWedged {
			return fmt.Errorf("%w. %s The supervisor still holds %s. If it lets go of it later, nothing loads it again: `%s` does.%s%s",
				cause, kept, r.opts.Label, strings.Join(r.p.resume[0], " "), r.w.stays(untouched), advice)
		}
	}
	for _, argv := range r.p.resume {
		if err := r.runner.Run(ctx, argv[0], argv[1:]...); err != nil {
			return fmt.Errorf("%v. %s %s was stopped by this install and could not be started again: %v. Start it with `%s`.%s%s",
				cause, kept, r.opts.Label, err, strings.Join(argv, " "), r.w.stays(down), advice)
		}
	}
	if r.stopFailed {
		// Whether the stop ended the daemon is not known. One it did not end
		// runs on as it was started, and the start just made did nothing.
		return fmt.Errorf("%w. %s %s was told to start again, in case the stop had ended its daemon.%s%s", cause, kept, r.opts.Label, r.w.stays(untouched), advice)
	}
	if errors.Is(cause, state.ErrBusy) {
		// Started, and not known to run: the daemon takes the directory before it
		// does anything else. Where it finds it held it ends as Temporary, which
		// both supervisors start again, and root's may pass the lock over.
		return fmt.Errorf("%w. %s %s, which this install had stopped, was told to start again. Where its daemon cannot take the directory while that program holds it, it ends, and the supervisor starts it again, until the directory is free.%s%s",
			cause, kept, r.opts.Label, r.w.stays(untouched), advice)
	}
	if notTheDirectory(cause) {
		return fmt.Errorf("%w. %s %s, which this install had stopped, was told to start again. Its daemon starts on the directory that name leads to, and on none while it is a link.%s%s",
			cause, kept, r.opts.Label, r.w.stays(untouched), advice)
	}
	return fmt.Errorf("%w. %s %s, which this install had stopped, was started again by the unit it had.%s%s", cause, kept, r.opts.Label, r.w.stays(untouched), advice)
}

// holds is every name the daemon's state has under a store's directory, as one
// string (state.Under). Another program's names are not among them: it may be at
// work there, and its directories are not opened. It is taken
// before a discard and after one that failed, to tell a discard that was
// refused at the first thing it would have removed from one that stopped
// part of the way.
func holds(daemon *state.Store) (string, error) {
	names, err := state.Under(daemon)
	return strings.Join(names, "\n"), err
}

// upperFirst is s with its first letter a capital, for the start of a
// sentence.
func upperFirst(s string) string {
	if s == "" {
		return s
	}
	return strings.ToUpper(s[:1]) + s[1:]
}
