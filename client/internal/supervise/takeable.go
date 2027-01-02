package supervise

import (
	"context"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"syscall"

	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/terminal"
)

// ErrTakeableUnknown is a CheckTakeable that could not tell.
var ErrTakeableUnknown = errors.New("whether another program has the state directory is not known")

// CheckTakeable says whether another program than the installed service has the state
// directory. See the public package.
//
// It goes by who the system's lock table names, and by whether that is a process of the
// service. That the service has a daemon says nothing of the directory: the daemon may
// hold no lock, and another program have it.
//
// Where the directory is held open (Options.Held), it is asked about the directory the
// name leads to as long as that is the one.
func CheckTakeable(ctx context.Context, opts Options) error {
	return opts.withDefaults().takeable(ctx)
}

// takeable is CheckTakeable. o has its defaults.
func (o Options) takeable(ctx context.Context) error {
	if ctx.Err() != nil {
		return fmt.Errorf("supervise: asking who has the state directory: %w", context.Cause(ctx))
	}
	dir := o.StateDir
	// What it was is said and not wrapped: a process that is gone, or a table that is
	// not there, is no missing state directory.
	unknown := func(why string) error {
		return fmt.Errorf("supervise: %s: %w: %s", terminal.Text(dir), ErrTakeableUnknown, why)
	}
	switch at, err := os.Lstat(dir); {
	case err != nil:
		return fmt.Errorf("supervise: looking at the state directory: %w", err)
	case at.Mode()&fs.ModeSymlink != 0:
		return fmt.Errorf("supervise: %s: %w", terminal.Text(dir), state.ErrLinkedDir)
	case !at.IsDir():
		return fmt.Errorf("supervise: looking at the state directory: %w", &fs.PathError{Op: "open", Path: dir, Err: syscall.ENOTDIR})
	case o.Held != nil && !os.SameFile(at, o.Held):
		return unknown("that name leads to another directory now than the one this command opened")
	}
	if o.GOOS != "linux" {
		return fmt.Errorf("%w: %w", unknown("this system has no table of locks to read, and only taking the lock would tell"), errors.ErrUnsupported)
	}
	holders, err := o.locksOn(dir)
	if slices.ContainsFunc(holders, func(h state.LockHolder) bool { return h.Ended }) {
		// It may have ended since the table was read, and its lock gone with it. One that
		// is named again handed on what it opened.
		holders, err = o.locksOn(dir)
	}
	switch {
	case errors.Is(err, state.ErrNoLockTable):
		return unknown(err.Error())
	case err != nil:
		return fmt.Errorf("supervise: %w", err)
	case len(holders) == 0:
		return nil
	}

	whose := o.ofTheService()
	if ctx.Err() != nil {
		return fmt.Errorf("supervise: asking who has the state directory: %w", context.Cause(ctx))
	}
	// A daemon of the service that has the lock file and not the directory started
	// beside another's lock on the directory. So a process that took that one and has
	// ended was none of the service's either.
	fileAlone := false
	for _, h := range holders {
		if its, _ := whose(h); its == theServices && !h.Directory {
			fileAlone = true
		}
	}
	var others, wait, unsure []string
	here := false
	for _, h := range holders {
		who := holderNamed(h).String()
		if h.PID == 0 && h.Waits {
			unsure = append(unsure, "the system's lock table has a program waiting for a lock on it, and does not say which")
			continue
		}
		if h.PID == 0 {
			unsure = append(unsure, "the system's lock table has a lock on it, and does not say whose")
			continue
		}
		if h.PID == os.Getpid() {
			others, here = append(others, who+" which is this one,"), true
			continue
		}
		its, why := whose(h)
		if h.Waits {
			switch its {
			case notTheServices:
				wait = append(wait, who)
			case mayBeTheServices:
				unsure = append(unsure, fmt.Sprintf("%s waits for a lock on it, and may be the installed service's: %v", who, why))
			}
			continue
		}
		switch {
		case its == notTheServices, h.Ended && fileAlone:
			others = append(others, who)
		case its == mayBeTheServices:
			unsure = append(unsure, fmt.Sprintf("%s has a lock on it, and may be the installed service's: %v", who, why))
		}
	}
	switch {
	case len(others) > 0:
		err := fmt.Errorf("supervise: %s: %w. The system's lock table names %s as what took a lock on it, and that is not the installed service, so stopping the service need not free it",
			terminal.Text(dir), state.ErrBusy, strings.Join(others, " and "))
		if here {
			err = fmt.Errorf("%w: %w", err, state.ErrHeldHere)
		}
		return exitcodes.Wrap(exitcodes.Temporary, err)
	case len(wait) > 0:
		return exitcodes.Wrap(exitcodes.Temporary, fmt.Errorf("supervise: %s: %w. The system's lock table names %s as waiting for a lock on it, and has it as soon as the installed service lets go",
			terminal.Text(dir), state.ErrBusy, strings.Join(wait, " and ")))
	case len(unsure) > 0:
		return unknown(strings.Join(unsure, ", and "))
	}
	return nil
}

// locksOn is state.LocksOn, or what stands in for it.
func (o Options) locksOn(dir string) ([]state.LockHolder, error) {
	switch locked := o.looks().locked; {
	case locked != nil:
		return locked(dir)
	case o.Holders != nil:
		return o.holders(dir), nil
	}
	return state.LocksOn(dir)
}

// ofTheService answers whether a process that took a lock is one of the installed
// service's, which systemd is asked about once, here. Where systemd does not run this
// machine no process is.
func (o Options) ofTheService() func(state.LockHolder) (belonging, error) {
	if o.Show == nil && !o.booted() {
		return func(state.LockHolder) (belonging, error) { return notTheServices, nil }
	}
	p, err := platformFor(o)
	unit, main := filepath.Base(p.unitPath), 0
	if err == nil {
		_, main, err = o.running(unit)
	}
	return func(h state.LockHolder) (belonging, error) {
		switch {
		case err != nil:
			return mayBeTheServices, fmt.Errorf("systemd could not be asked for the service's process: %w", err)
		case main == 0:
			// The unit may have processes all the same, between two starts.
			return o.ofService(unit, h)
		}
		if _, _, gone := o.kin(main); gone != nil && !h.Ended {
			// The service's process ended after systemd named it, as one does that finds
			// the directory taken.
			return o.ofService(unit, h)
		}
		its := o.belongs(unit, main, h.PID)
		if its == theServices && o.left(unit, main, h.PID) {
			return mayBeTheServices, errors.New("the service's daemon started it, and it has left the service's control group, so stopping the service need not end it")
		}
		return its, errors.New("what it was started by, or its control group, cannot be read")
	}
}
