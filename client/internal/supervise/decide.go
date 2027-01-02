package supervise

import (
	"context"
	"errors"
	"fmt"
	"io/fs"
	"path/filepath"
	"time"

	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/terminal"
)

// decision is what an install finds out before it writes or stops anything: what it
// was asked for, what is there, and from the two what it does to the service. Install
// carries it out, and PlanInstall says it.
type decision struct {
	opts Options // with its defaults, and rewrites
	p    platform
	// unit is the one to be written and text what it says. previous is what the one
	// that is installed says, where hadUnit, and changed that the two differ.
	unit             Unit
	text             string
	previous         []byte
	hadUnit, changed bool
	// notLoaded and otherwise say that what systemd has loaded, and the daemon that runs,
	// are of another unit than the one that is installed (daemonBehind).
	notLoaded, otherwise bool
	goes                 change
	// staged is nil until settles has found something to stage.
	staged *staging
}

// stops says whether the install stops the service first. One that changes what the
// daemon has in the state directory, or whose it is, does.
func (d *decision) stops() bool { return d.staged != nil || d.goes.stops() }

// way is what the install does to the service. placed says that it puts other bytes at
// the path of the binary.
func (d *decision) way(placed bool) InstallWay {
	switch {
	case d.stops():
		return InstallStops
	case d.changed || d.behind() || placed:
		return InstallRestarts
	}
	return InstallLeaves
}

// close lets go of what settles has opened.
func (d *decision) close() {
	if d.staged != nil {
		d.staged.offer.close()
	}
}

// looksFirst is the first half of it: everything but the enrollment. It reads, and
// writes nothing. o has its defaults.
func (o Options) looksFirst(ctx context.Context) (*decision, error) {
	if o.BinaryPath != "" && o.PlaceBinary != "" {
		return nil, ErrBinaryAndPlaceBinary
	}
	if o.PlaceBinary != "" && (!filepath.IsAbs(o.PlaceBinary) || filepath.Clean(o.PlaceBinary) != o.PlaceBinary) {
		return nil, fmt.Errorf("%w: got %q", ErrPlaceBinaryPath, o.PlaceBinary)
	}
	if err := stateDirNoLink(o.StateDir); err != nil {
		return nil, err
	}
	if err := stateDirNotByProc(o); err != nil {
		return nil, err
	}

	p, err := platformFor(o)
	if err != nil {
		return nil, err
	}
	// Before anything is written: a unit on a machine systemd did not start
	// is a file nothing will ever run, and one every later command then has
	// to be told about.
	if o.GOOS == "linux" && !o.booted() {
		name := o.Product.Resolve().Name
		return nil, fmt.Errorf("%w, so no service can be installed. Nothing was written. Run `%s serve --state-dir %s` under whatever starts programs on this machine, restarting it on any exit", ErrNotBooted, name, o.StateDir)
	}
	if o.GOOS == "linux" {
		if err := o.notMasked(p.unitPath); err != nil {
			return nil, err
		}
	}
	if err := o.unitIsAFile(p.unitPath); err != nil {
		return nil, fmt.Errorf("%w. Nothing was written, and nothing was stopped", err)
	}
	if err := unitCanBeReplaced(p.unitPath); err != nil {
		return nil, fmt.Errorf("%w. Nothing was written, and nothing was stopped", err)
	}
	if err := unitDirTakesAFile(filepath.Dir(p.unitPath)); err != nil {
		return nil, fmt.Errorf("%w. Nothing was written, and nothing was stopped", err)
	}
	if o.GOOS == "linux" {
		if err := o.notLoadedMasked(p.unitPath); err != nil {
			return nil, err
		}
		if err := o.noDaemonWithoutUnit(p.unitPath); err != nil {
			return nil, err
		}
	}
	unit, err := o.unit()
	if err != nil {
		return nil, err
	}
	// Rendering is also the validation — a relative binary path or an empty
	// directory is refused here, before the first mkdir.
	text, err := p.render(unit)
	if err != nil {
		return nil, err
	}

	// Only root's install is placing a binary for a root daemon, and only root
	// can own the directories it asks for. An unprivileged run is a test.
	if o.PlaceBinary != "" && o.Euid() == 0 {
		if err := CheckPlacement(filepath.Join(o.Root, o.PlaceBinary)); err != nil {
			return nil, err
		}
	}
	// Where the daemon will run as root, root's install will not run it from
	// where it stands unless root alone could have put it there. --place-binary
	// answers that by running a copy root owns instead. A server's daemon on
	// Linux runs as the service user, and its binary is not asked about.
	if p.daemonIsRoot(o.Interface) && o.PlaceBinary == "" && o.Euid() == 0 {
		if err := ownedByRoot(o.Product, unit.BinaryPath); err != nil {
			return nil, err
		}
	}

	// The directories the daemon keeps its state and its logs in are asked
	// about too, before anything in them is read: root's daemon may be given
	// only ones root alone can change, and the service user only what is its
	// own or root's to give.
	if o.Euid() == 0 {
		if err := o.directories(ctx, p, nil); err != nil {
			return nil, fmt.Errorf("%w. Nothing was written, and nothing was stopped", err)
		}
	}
	// Read before anything is written, so that whether the unit changed is
	// decided against what the supervisor was last given. No unit at all is a
	// first install, which activation alone starts.
	previous, err := readUnit(p.unitPath)
	if err != nil && !errors.Is(err, fs.ErrNotExist) {
		return nil, fmt.Errorf("supervise: reading %s: %w", p.unitPath, err)
	}
	hadUnit := err == nil
	changed := hadUnit && string(previous) != text
	now, err := o.loadedUnit(ctx, filepath.Base(p.unitPath), hadUnit)
	if err != nil {
		return nil, fmt.Errorf("%w. Nothing was written, and nothing was stopped", err)
	}
	goes, err := o.change(ctx, p, string(previous), now.user)
	if o.Euid() != 0 {
		// Only root gives anything. Anyone else's install is a test.
		goes.gives, goes.unit = false, false
	} else if err != nil {
		return nil, fmt.Errorf("%w. Nothing was written, and nothing was stopped", err)
	}
	if o.GOOS == "linux" && o.Euid() == 0 {
		if err := o.dropInsLeaveUser(ctx, filepath.Base(p.unitPath), goes.to, now); err != nil {
			return nil, err
		}
	}
	o.rewrites = goes.gives && o.Interface
	d := &decision{opts: o, p: p, unit: unit, text: text, previous: previous, hadUnit: hadUnit, changed: changed, goes: goes}
	if err := d.daemonBehind(ctx, now); err != nil {
		return nil, err
	}
	return d, nil
}

// interfaceMode refuses what no daemon in interface mode can do: run only behind the
// overlay ingress filter and without it, and join for the first time on a system
// whose IPv6 cannot be used.
func (o Options) interfaceMode() error {
	if o.RequireIngressFilter && o.AllowUnfilteredInterface {
		return exitcodes.Wrap(exitcodes.Usage, fmt.Errorf(
			"%s and %s are both asked for: a daemon runs only behind the overlay ingress filter, or is allowed to run without it, and not both. Nothing was installed",
			requireFilterFlag, allowUnfilteredFlag))
	}
	if !o.Interface || o.GOOS != "linux" {
		return nil
	}
	err := o.CheckIPv6()
	if err == nil {
		return nil
	}
	_, identityErr := o.daemons().LoadNodeInPlace()
	if identityErr != nil && !state.IsNotEnrolled(identityErr) {
		return exitcodes.Wrap(exitcodes.Usage, fmt.Errorf(
			"supervise: the identity in %s cannot be read: %w. Nothing was installed and the head was not asked. "+
				"Run install again once the identity can be read",
			terminal.Text(o.StateDir), identityErr))
	}
	if identityErr != nil || o.ReplaceIdentity {
		return exitcodes.Wrap(exitcodes.Usage, fmt.Errorf(
			"%w: %v. Nothing was installed and the head was not asked. "+
				"The overlay is IPv6 only: make this system's IPv6 usable and install again, "+
				"or run the node in userspace mode, with `%s serve --userspace`, now and every time after",
			ErrNoIPv6, err, o.Product.Name))
	}
	return nil
}

// settles is the second half: the enrollment, and what has to hold for the service to
// come up on it. What it opens is open until close, after an error too.
func (d *decision) settles(ctx context.Context, runner Runner) error {
	// Read, and nothing written: which enrolment this install puts in the
	// daemon's state directory, if any, and whether an identity goes first.
	//
	// All of it is judged at one instant: an enrollment that has the life it
	// needs at the first ask has it at the next. It is asked again once the
	// daemon is stopped, for the time that took.
	opts, p := d.opts, d.p
	judged, at := opts, opts.Now()
	judged.Now = func() time.Time { return at }
	staged, err := settleEnrollment(judged)
	if err != nil {
		return err
	}
	if staged != nil {
		d.staged = staged
		if err := staged.joinBegun(opts, opts.daemons()); err != nil {
			return fmt.Errorf("%w. Nothing was written, and nothing was stopped. %s", err, awaitTheJoin)
		}
		if err := staged.inTime(judged); err != nil {
			return fmt.Errorf("%w. Nothing was written, and nothing was stopped. %s", err, anotherEnrollment(opts))
		}
		if opts.GOOS == "linux" {
			if err := opts.dropInsLeaveCommand(p.unitPath); err != nil {
				return err
			}
		}
		if d.hadUnit {
			if err := unitRunsOn(ctx, opts, runner, p, string(d.previous)); err != nil {
				return err
			}
		}
	}
	if opts.rewrites {
		if err := judged.toKeep(ctx, staged); err != nil {
			return err
		}
	}
	if d.stops() && staged == nil && opts.GOOS == "linux" {
		// The service is stopped, and started by `systemctl enable`.
		if err := opts.dropInsLeaveEnable(p.unitPath); err != nil {
			return err
		}
	}
	return nil
}
