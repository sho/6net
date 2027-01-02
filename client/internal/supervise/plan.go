package supervise

import (
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"io"
	"path/filepath"
	"slices"
	"strings"

	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/terminal"
)

// InstallPlan, and what it is made of, is what PlanInstall answers. See the public
// package for what each says.
type InstallPlan struct {
	Way     InstallWay
	Service ServiceNow
	Reasons []InstallReason
}

// InstallWay is what an install does to the service.
type InstallWay string

const (
	InstallLeaves   InstallWay = "leaves"
	InstallRestarts InstallWay = "restarts"
	InstallStops    InstallWay = "stops"
)

// InstallReason is why it does more than leave it.
type InstallReason string

const (
	ReasonEnrollment InstallReason = "enrollment"
	ReasonAccount    InstallReason = "account"
	ReasonUnit       InstallReason = "unit"
	ReasonNotLoaded  InstallReason = "not-loaded"
	ReasonDaemon     InstallReason = "daemon"
	ReasonBinary     InstallReason = "binary"
	ReasonUnspawned  InstallReason = "unspawned"
)

// ServiceNow is whether there is anything to interrupt.
type ServiceNow string

const (
	ServiceUp      ServiceNow = "up"
	ServiceDown    ServiceNow = "down"
	ServiceUnknown ServiceNow = "unknown"
)

// Interrupts says whether the install stops or restarts a service that is up, or may
// be. It is true of the zero plan, which comes with every error.
func (p InstallPlan) Interrupts() bool {
	return p.Way != InstallLeaves && p.Service != ServiceDown
}

// reasonsWords is each reason as it follows a colon.
var reasonsWords = map[InstallReason]string{
	ReasonEnrollment: "there is an enrollment for its daemon",
	ReasonAccount:    "its daemon or its state directory changes accounts",
	ReasonUnit:       "its file changes",
	ReasonNotLoaded:  "its file or a drop-in has changed since systemd loaded it, and which of them is not known",
	ReasonDaemon:     "its daemon was started with another command, or as another account, than its file says",
	ReasonBinary:     "its program changes",
	ReasonUnspawned:  "launchd has given up starting it",
}

// String is the plan as a sentence for a person, with no full stop.
func (p InstallPlan) String() string {
	says := ""
	switch p.Way {
	case InstallLeaves:
		if p.Service == ServiceDown {
			return "the service is down, and will be started"
		}
		return "the service will be left as it is"
	case InstallRestarts:
		says = "the service will be restarted"
	case InstallStops:
		says = "the service will be stopped, and started again"
	default:
		return "it is not known what will be done to the service"
	}
	if p.Service == ServiceDown {
		says = "the service is down, and will be started"
	}
	var why []string
	for _, reason := range p.Reasons {
		words, known := reasonsWords[reason]
		if !known {
			words = terminal.Text(string(reason))
		}
		why = append(why, words)
	}
	if len(why) == 0 {
		return says
	}
	return says + ": " + strings.Join(why, "; ")
}

// ErrPlanNeedsRoot is a PlanInstall by another account than root.
var ErrPlanNeedsRoot = errors.New("supervise: only root can be told what an install would do to the service")

// onlyAsked is what a refusal of PlanInstall says was done.
const onlyAsked = "Nothing was written, and nothing was stopped"

// PlanInstall says what Install would do to the service, and does none of it. See the
// public package.
//
// It decides by what Install decides by (decision). Of what Install asks before it
// writes anything it leaves out the four things that act: whether a file can be linked
// where a first install puts the service's (unitDirLinksAFile), whether the kernel takes the
// overlay ingress filter, which puts a table in and takes it out (CheckIngress), whether
// another program has a lease on what is read, which takes the lease back (noLeases), and
// whether the state directory's lock is free, which takes the lock (lockAnswers). What
// the lock table says of the last is read all the same (anothersHaveIt).
func PlanInstall(ctx context.Context, opts Options, runner Runner) (InstallPlan, error) {
	opts = opts.withDefaults()
	if opts.Euid() != 0 {
		// Another account's install gives nothing to anybody, so what it would do
		// is not what root's would.
		return InstallPlan{}, exitcodes.Wrap(exitcodes.Usage, ErrPlanNeedsRoot)
	}
	return opts.planned(ctx, runner)
}

// planned is PlanInstall by whichever account. o has its defaults.
func (o Options) planned(ctx context.Context, runner Runner) (InstallPlan, error) {
	o.Out = io.Discard
	d, err := o.looksFirst(ctx)
	if err != nil {
		return InstallPlan{}, err
	}
	defer d.close()
	if err := d.interfaceModeAsked(); err != nil {
		return InstallPlan{}, err
	}
	if err := d.settles(ctx, runner); err != nil {
		return InstallPlan{}, err
	}
	if d.stops() {
		if err := d.anothersHaveIt(ctx, runner); err != nil {
			return InstallPlan{}, err
		}
	}
	places, err := d.opts.placesOther()
	if err != nil {
		return InstallPlan{}, err
	}
	plan := InstallPlan{Way: d.way(places), Service: ServiceUnknown}
	if d.staged != nil {
		plan.Reasons = append(plan.Reasons, ReasonEnrollment)
	}
	if d.goes.stops() {
		plan.Reasons = append(plan.Reasons, ReasonAccount)
	}
	if d.changed {
		plan.Reasons = append(plan.Reasons, ReasonUnit)
	}
	if d.notLoaded {
		plan.Reasons = append(plan.Reasons, ReasonNotLoaded)
	}
	if d.otherwise {
		plan.Reasons = append(plan.Reasons, ReasonDaemon)
	}
	if places {
		plan.Reasons = append(plan.Reasons, ReasonBinary)
	}
	// As activateUnit asks it.
	if !d.stops() && !d.changed && len(d.p.loaded) > 0 && probe(ctx, runner, d.p.loaded) == loadedWedged {
		plan.Way = InstallRestarts
		plan.Reasons = append(plan.Reasons, ReasonUnspawned)
	}
	switch up, err := serviceUp(ctx, d.opts, runner, d.p, d.hadUnit); {
	case err != nil:
	case up:
		plan.Service = ServiceUp
	case len(d.p.loaded) == 0 || saysNotHeld(ctx, runner, d.p.loaded):
		// A launchctl that failed for another reason says nothing of the label.
		plan.Service = ServiceDown
	}
	if ctx.Err() != nil {
		// What was asked on it may not have been answered.
		return InstallPlan{}, fmt.Errorf("supervise: asking what an install would do to %s: %w", o.Label, context.Cause(ctx))
	}
	return plan, nil
}

// interfaceModeAsked is interfaceMode, with the system asked about its IPv6 only where
// the answer decides: the question can add a rule to the kernel's and take it out.
func (d *decision) interfaceModeAsked() error {
	o := d.opts
	if _, err := o.daemons().LoadNodeInPlace(); err == nil && !o.ReplaceIdentity {
		o.CheckIPv6 = func() error { return nil }
	}
	return o.interfaceMode()
}

// placesOther says whether the install would put other bytes at the path of the binary.
func (o Options) placesOther() (bool, error) {
	if o.PlaceBinary == "" {
		return false, nil
	}
	source, err := o.program()
	if err != nil {
		return false, fmt.Errorf("supervise: %w. Nothing was placed", err)
	}
	defer source.File.Close()
	_, before, err := binaryAt(filepath.Join(o.Root, o.PlaceBinary))
	if err != nil {
		return false, err
	}
	var after [sha256.Size]byte
	if after, err = copyHashing(io.Discard, source.File); err != nil {
		return false, fmt.Errorf("supervise: reading %s: %w", source.File.Name(), err)
	}
	return after != before, nil
}

// anothersHaveIt is the refusal of an install that would stop the service, where the
// system's lock table already shows that the state directory is another program's
// (daemonHasIt). It takes no lock, so what the table does not show is not known: the
// install goes on there, or finds it at the lock.
func (d *decision) anothersHaveIt(ctx context.Context, runner Runner) error {
	o := d.opts
	if o.GOOS != "linux" || !o.showsItHeld() {
		return nil
	}
	if unit := filepath.Base(d.p.unitPath); o.asksForDaemon(d.hadUnit) {
		_, main, err := o.running(unit)
		if err != nil {
			return nil // The plan says that the service is not known.
		}
		if main != 0 {
			return o.anothersBeside(unit, main, onlyAsked)
		}
		return o.heldByAnother(onlyAsked)
	}
	if has, err := serviceHasProcess(ctx, o, runner, d.p, d.hadUnit); err != nil || has {
		return nil
	}
	return o.heldByAnother(onlyAsked)
}

// showsItHeld says whether the system's lock table shows a lock on the state directory,
// or on its lock file, that keeps an install out. A shared one keeps out nobody that
// only asks, which is how an install asks.
func (o Options) showsItHeld() bool {
	if o.Holders != nil {
		return len(o.Holders(o.StateDir)) > 0
	}
	holders, _ := o.lockedBy(o.StateDir)
	return slices.ContainsFunc(holders, func(h state.LockHolder) bool { return !h.Shared })
}
