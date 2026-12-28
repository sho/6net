package supervise

import (
	"context"
	"errors"
	"fmt"
	"io/fs"
	"path/filepath"
	"strings"
	"time"

	"github.com/sho/6net/client/internal/state"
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
	return fmt.Errorf("supervise: the enrollment from %s runs out at %s, which is less than %s from now, and a daemon started on it would not have joined by then",
		s.offer.origin, s.offer.enrollment.ExpiresAt, offerMargin)
}

// anotherEnrollment is how an install that refused an offer for its age says
// to get another.
func anotherEnrollment(opts Options) string {
	return fmt.Sprintf("For a fresh enrollment, %s, or export the OVERLAY_* variables of a machine enrollment minted just now, and run install again.", joinAgain(opts.Product))
}

// identity is how a refusal names what a staging discards.
func (s staging) identity() string {
	if s.node != nil {
		return "the identity of node " + s.node.NodeID
	}
	return "what was left of an identity"
}

// lines are what the summary says of a staging that was carried out.
func (s staging) lines(opts Options) []string {
	var lines []string
	if s.node != nil {
		lines = append(lines, fmt.Sprintf("discarded node %s, its tsnet state and its status snapshot in %s", s.node.NodeID, opts.StateDir))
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
}

// stays is the sentence a refusal ends on about the unit and the binary this
// install wrote before it refused, or "" when it wrote nothing that was not
// there already. They are not taken back: they are what the operator asked
// to have installed, and the identity is not in them.
//
// up says the service has a daemon again, started after they were written:
// it runs them. One that was never stopped runs what it was started from.
func (w written) stays(up bool) string {
	var what []string
	if w.changed || !w.hadUnit {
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
	case up:
		return said + " The daemon was started after that, and runs as they say."
	case w.hadUnit:
		return said + " A daemon that is still running was started from what was there before, and takes them up the next time it is started."
	default:
		return said + " Nothing has been enabled or started from them."
	}
}

// stagedDone is an install that brought the daemon up on the enrollment it
// staged.
type stagedDone struct {
	// lines are what the summary says was done in the state directory.
	lines []string
	// ran are the supervisor's commands, in the order they were run.
	ran [][]string
	// wasUp says the service was running, and was stopped for it.
	wasUp bool
}

// stagedRun is one install's staging, from the stop to the start.
type stagedRun struct {
	ctx    context.Context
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
}

// installStaged is the rest of an install that has an enrollment to put in
// the daemon's state directory, once the binary, the directories and the
// unit are in place. In order:
//
//  1. the supervisor reads the unit just written, where it keeps one;
//  2. the daemon is stopped, if the service has one;
//  3. the state directory's lock is taken, which is the proof that the
//     daemon, and anything else that runs the device, has let go of it
//     (state.Occupy): a stop that returned says less;
//  4. the enrollment is looked at again, for the time the stop took;
//  5. the identity is discarded, when Options.ReplaceIdentity said so;
//  6. the enrollment is staged, given to the account the daemon runs as, and
//     cleared from where it came;
//  7. the lock is let go and the service is started.
//
// So nothing in the directory changes under a daemon that is running, which
// would otherwise go on as the node it has in memory over a directory that
// says something else, and write its key and its status back into it. And
// nothing that cannot be taken back happens before a step that can refuse:
// up to the discard, a failure leaves the directory as it was, and the
// service is started again if this install stopped it (unchanged). From the
// discard on, a failure leaves the service stopped, since what is in the
// directory is no longer something a daemon can come up on, and the error
// says what is left and how to go on.
//
// What it answers is non-nil once the daemon has been started on the
// enrollment. The error beside that is the one thing that can be wrong by
// then, a copy of the enrollment left where it came from.
func installStaged(ctx context.Context, opts Options, runner Runner, p platform, s staging, w written) (*stagedDone, error) {
	r := &stagedRun{ctx: ctx, opts: opts, runner: runner, p: p, w: w, s: s, done: &stagedDone{}}

	for _, argv := range p.reload {
		if err := r.run(argv); err != nil {
			return nil, fmt.Errorf("supervise: having the supervisor read %s: %w. Nothing in %s was changed, and %s was not stopped.%s",
				p.unitPath, err, opts.StateDir, opts.Label, w.stays(false))
		}
	}

	up, err := r.up()
	if err != nil {
		return nil, fmt.Errorf("supervise: %w. Nothing in %s was changed, and %s was not stopped.%s",
			err, opts.StateDir, opts.Label, w.stays(false))
	}
	r.done.wasUp = up
	if up {
		r.stopped = true
		if err := r.stop(); err != nil {
			r.stopFailed = true
			return nil, r.unchanged(fmt.Errorf("supervise: stopping %s, which is done before anything in %s is changed: %w", opts.Label, opts.StateDir, err),
				"Run install again once the service can be stopped.")
		}
	}

	release, err := state.Occupy(opts.StateDir)
	if err != nil {
		if errors.Is(err, state.ErrBusy) {
			was := "was not running"
			if up {
				was = "had been stopped by then"
			}
			return nil, r.unchanged(fmt.Errorf("supervise: %w. It is not the installed service, which %s", err, was),
				"Run install again once the directory is free.")
		}
		return nil, r.unchanged(fmt.Errorf("supervise: taking the state directory before anything in it is changed: %w", err), "")
	}
	held := true
	defer func() {
		if held {
			release()
		}
	}()

	if err := s.inTime(opts); err != nil {
		return nil, r.unchanged(err, anotherEnrollment(opts))
	}

	daemon := &state.Store{Dir: opts.StateDir}
	if s.discard {
		before, listed := holds(opts.StateDir)
		if err := daemon.ClearIdentity(); err != nil {
			cause := fmt.Errorf("supervise: discarding the identity in %s: %w", opts.StateDir, err)
			if after, again := holds(opts.StateDir); listed == nil && again == nil && after == before {
				// Refused at the first thing it would have removed.
				return nil, r.unchanged(cause, "Run install again once the directory can be written.")
			}
			return nil, fmt.Errorf("%w. Part of %s is gone, so %s is left stopped: a daemon started on what remains could not join. "+
				"Run the same command again while the enrollment from %s is alive, until %s: it discards the rest and goes on. After that a new enrollment is needed.%s",
				cause, s.identity(), opts.Label, s.offer.origin, s.offer.enrollment.ExpiresAt, w.stays(false))
		}
	}

	if err := daemon.SaveEnrollment(s.offer.enrollment); err != nil {
		cause := fmt.Errorf("supervise: staging the enrollment in %s: %w", opts.StateDir, err)
		if !s.discard {
			return nil, r.unchanged(cause, "Run install again once the directory can be written.")
		}
		return nil, fmt.Errorf("%w. %s has been discarded and nothing is staged in its place, so %s is left stopped. "+
			"The enrollment is still where it came from, %s, alive until %s: run the same command again before then. After that a new enrollment is needed.%s",
			cause, upperFirst(s.identity()), opts.Label, s.offer.origin, s.offer.enrollment.ExpiresAt, w.stays(false))
	}
	// What was staged is root's, and the daemon may not be: it is given to
	// whoever the daemon runs as before the daemon is started on it.
	if err := handOver(ctx, opts, runner, p); err != nil {
		return nil, fmt.Errorf("%w. The enrollment is staged in %s, where the daemon could not read it, so %s is left stopped%s. "+
			"Run install again before the enrollment runs out at %s: it gives the directory to the daemon and starts it.%s",
			err, opts.StateDir, opts.Label, r.discarded(), s.offer.enrollment.ExpiresAt, w.stays(false))
	}
	// Staged first and cleared second: material lost between the two steps
	// is a re-login, material duplicated is a second copy of two secrets.
	var copyLeft error
	if s.offer.from != "" {
		if err := (&state.Store{Dir: s.offer.from}).ClearEnrollment(); err != nil {
			copyLeft = err
		}
	}

	// The daemon takes the directory itself, and finds it busy while it is
	// held here.
	release()
	held = false

	for _, argv := range p.start {
		if err := r.run(argv); err != nil {
			return nil, fmt.Errorf("supervise: starting %s: %w. The enrollment is staged in %s%s, and nothing is running. "+
				"Run install again before the enrollment runs out at %s: it starts the service on what is staged.%s",
				opts.Label, err, opts.StateDir, r.discarded(), s.offer.enrollment.ExpiresAt, w.stays(false))
		}
	}

	r.done.lines = s.lines(opts)
	if copyLeft != nil {
		left := filepath.Join(s.offer.from, "enrollment.json")
		return r.done, fmt.Errorf("supervise: clearing the enrollment from %s: %w. It is staged in %s and %s was started on it, so %s is a second copy of its key and its nonce that nothing needs: delete it",
			s.offer.from, copyLeft, opts.StateDir, opts.Label, left)
	}
	return r.done, nil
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
// this install stops it.
//
// launchd is asked whether it holds the label. systemd is asked for the
// service's state and its process, and a service counts as up unless it has
// no process and is inactive or failed: one that is between two starts
// (activating, with no process yet) is stopped as well, or systemd would
// start it in the middle of the change. Under a root that is not this
// machine's there is no systemd that knows the unit, and a unit that was
// there already is taken to have a service.
func (r *stagedRun) up() (bool, error) {
	if len(r.p.loaded) > 0 {
		return probe(r.ctx, r.runner, r.p.loaded) != notLoaded, nil
	}
	if r.opts.Show == nil && r.opts.onThisMachine() != nil {
		return r.w.hadUnit, nil
	}
	unit := filepath.Base(r.p.unitPath)
	active, pid, err := r.opts.running(unit)
	if err != nil {
		return false, fmt.Errorf("systemd could not be asked whether %s is running, which decides whether it is stopped before the state directory is changed: %w", unit, err)
	}
	return pid != 0 || (active != "inactive" && active != "failed"), nil
}

// stop ends the daemon and waits for the supervisor to have let it go.
func (r *stagedRun) stop() error {
	for _, argv := range r.p.stop {
		if err := r.run(argv); err != nil {
			return err
		}
	}
	if len(r.p.loaded) > 0 && !awaitUnloaded(r.ctx, r.runner, r.p.loaded) {
		return fmt.Errorf("the supervisor still holds %s %v after it was told to let it go", r.opts.Label, unloadGrace)
	}
	return nil
}

// unchanged is the refusal of an install that changed nothing in the state
// directory. It starts the service again if this install stopped it, and
// says, after the cause: that the directory is as it was, what became of the
// service, what of the unit and the binary stays written, and then advice.
//
// A cause that carries an exit code (a directory that is held is Temporary)
// keeps it only when the service is as it should be. When the service could
// not be started again, somebody has to look, and the error is a plain
// failure.
func (r *stagedRun) unchanged(cause error, advice string) error {
	kept := fmt.Sprintf("Nothing in %s was changed.", r.opts.StateDir)
	if r.s.node != nil {
		kept = fmt.Sprintf("Nothing in %s was changed: the identity of node %s is whole.", r.opts.StateDir, r.s.node.NodeID)
	}
	if advice != "" {
		advice = " " + advice
	}

	if !r.stopped {
		return fmt.Errorf("%w. %s %s was not running, and was not started.%s%s", cause, kept, r.opts.Label, r.w.stays(false), advice)
	}
	// launchd may hold the label still, when it was the stop that failed.
	if len(r.p.loaded) > 0 && probe(r.ctx, r.runner, r.p.loaded) != notLoaded {
		return fmt.Errorf("%w. %s The supervisor still holds %s.%s%s", cause, kept, r.opts.Label, r.w.stays(false), advice)
	}
	for _, argv := range r.p.resume {
		if err := r.runner.Run(r.ctx, argv[0], argv[1:]...); err != nil {
			return fmt.Errorf("%v. %s %s was stopped by this install and could not be started again: %v. Start it with `%s`.%s%s",
				cause, kept, r.opts.Label, err, strings.Join(argv, " "), r.w.stays(false), advice)
		}
	}
	if r.stopFailed {
		// Whether the stop ended the daemon is not known. One it did not end
		// runs on as it was started, and the start just made did nothing.
		return fmt.Errorf("%w. %s %s was told to start again, in case the stop had ended its daemon.%s%s", cause, kept, r.opts.Label, r.w.stays(false), advice)
	}
	return fmt.Errorf("%w. %s %s, which this install had stopped, was started again on the identity it had.%s%s", cause, kept, r.opts.Label, r.w.stays(true), advice)
}

// holds is every name under a state directory, as one string. It is taken
// before a discard and after one that failed, to tell a discard that was
// refused at the first thing it would have removed from one that stopped
// part of the way.
func holds(dir string) (string, error) {
	var names []string
	err := filepath.WalkDir(dir, func(path string, _ fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		names = append(names, path)
		return nil
	})
	return strings.Join(names, "\n"), err
}

// handOver gives the daemon's two directories, and what was just staged in
// one of them, to the account the daemon runs as. It is the second time an
// install does: the first is before the daemon is stopped, where a machine
// that cannot make the account refuses with nothing changed.
func handOver(ctx context.Context, opts Options, runner Runner, p platform) error {
	if !p.needsServiceUser {
		return nil
	}
	if opts.Interface {
		return ownByRoot(ctx, opts, runner)
	}
	return ownByServiceUser(ctx, opts, runner)
}

// upperFirst is s with its first letter a capital, for the start of a
// sentence.
func upperFirst(s string) string {
	if s == "" {
		return s
	}
	return strings.ToUpper(s[:1]) + s[1:]
}
