package supervise

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/terminal"
)

// An install that has started the service looks, on Linux, who has the lock on its
// state directory. systemd calls a daemon started that ends a moment later because
// something else has the directory, and starts it again for as long as that lasts:
// that the start went well says nothing of it.

// KeptOutError is an install that did all it does, and whose daemon does not run
// because a process that is not the service's has the lock on its state directory.
//
// It is the last thing an install does on Linux: the unit is written, the service
// is enabled and started, and all of that is said on Options.Out. Nothing of it is
// undone, and nothing is left to do but to end that process: systemd starts the
// daemon again until it has the directory. So it is not state.ErrBusy, which is an
// install that changed nothing.
//
// It is what the system's lock table said at the end of a short check. The same
// process was named at every look of its last part. No process of the service had the
// directory at any look, nor its lock file at every look of that part: a daemon that
// runs as root has the lock file alone where it passes the directory's lock over
// (state.PassedOver). So it may be out of date when it is read. It is not made
// where nobody is named, as for a daemon that is slow to start, one that takes no
// lock, and one that ended for a reason of its own, nor where the table, or whose a
// process is, could not be read, which is said on Out. macOS has no such table, and
// nothing is looked at there.
type KeptOutError struct {
	// Label is the service, and StateDir its state directory.
	Label, StateDir string
	// Holders are the processes that were named, one or more.
	Holders []KeptOutHolder
}

// KeptOutHolder is a process that is named for the lock on a state directory.
type KeptOutHolder struct {
	// PID is the process that took the lock. Ended says that it has ended, and that
	// another process has what it opened, and the lock with it: which one is not
	// known.
	PID   int
	Ended bool
	// UID is the account that runs it, and -1 where that is not known.
	UID int
	// Command is its name, and "" where that is not known. A process names itself:
	// control and format characters are replaced in it here.
	Command string
}

// holderNamed is h as it is said, and as an application has it.
func holderNamed(h state.LockHolder) KeptOutHolder {
	return KeptOutHolder{PID: h.PID, Ended: h.Ended, UID: h.UID, Command: terminal.Name(h.Command)}
}

func (h KeptOutHolder) String() string {
	return state.LockHolder{PID: h.PID, Ended: h.Ended, UID: h.UID, Command: h.Command}.String()
}

func (e *KeptOutError) Error() string {
	where, left := "its state directory, "+terminal.Text(e.StateDir)+",", "that process. End it"
	var who []string
	for i, h := range e.Holders {
		if i > 0 {
			where, left = "that directory", "those processes. End them"
		}
		if h.Ended {
			who = append(who, fmt.Sprintf("%s took the lock on %s and what it handed the directory to still holds it", h, where))
			continue
		}
		who = append(who, fmt.Sprintf("%s holds the lock on %s and is no process of the service", h, where))
	}
	for _, h := range e.Holders {
		if h.Ended {
			left = "what holds it. Stop whatever has the directory open"
		}
	}
	return fmt.Sprintf("supervise: %s is installed and was started, and cannot run yet: %s. "+
		"Nothing was done to %s, and the service runs: systemd starts it again every two seconds. Install need not be run again",
		terminal.Text(e.Label), strings.Join(who, ", and "), left)
}

// startWait is how long an install looks for the daemon on its state directory,
// startLast how long at the end of that another process has to have been named, and
// startStep the time between two looks. A daemon has its lock in a small part of the
// first, and one that found the directory taken is started once more in it
// (RestartSec). A test shortens them.
var startWait, startLast, startStep = 3 * time.Second, time.Second, 100 * time.Millisecond

// keptOut is a KeptOutError where another process has the state directory of the
// service that was just started as unit, and nil otherwise. It reads the lock table
// and takes no lock, so no daemon finds the directory held by this install.
//
// It is nil as soon as a process of the service has the directory, and at the end where
// one has had the lock file for the last part: a daemon that is refused the directory
// lets the file go at once. The end is put off for one that has just come for the file,
// by startLast at most. What could not be read is said on Out and is no error.
func (o Options) keptOut(ctx context.Context, unit string) error {
	locked := o.looks().locked
	if locked == nil {
		// What stands in for the system's answers (Show) has none to this.
		if o.GOOS != "linux" || o.Show != nil || o.onThisMachine() != nil || !o.booted() {
			return nil
		}
		locked = state.LockedBy
	}
	unknown := func(why error) error {
		fmt.Fprintf(o.Out, "note: whether %s has its state directory could not be checked: %s\n", o.Label, terminal.Text(why.Error()))
		return nil
	}
	begun := time.Now()
	// until is when the check ends at the latest, once startWait is over.
	var until time.Time
	since := map[int]time.Time{} // since when each process was named at every look
	for {
		holders, err := locked(o.StateDir)
		if err != nil {
			return unknown(err)
		}
		now := time.Now()
		var lasted []KeptOutHolder
		var unsure error
		runs, comes := false, false
		named := map[int]time.Time{}
		for _, h := range holders {
			first, before := since[h.PID]
			if !before {
				first = now
			}
			named[h.PID] = first
			whose, err := o.ofService(unit, h)
			switch {
			case whose == theServices && h.Directory:
				return nil
			case whose == mayBeTheServices:
				unsure = err
			case now.Sub(first) < startLast:
				comes = comes || whose == theServices
			case whose == theServices:
				runs = true
			default:
				lasted = append(lasted, holderNamed(h))
			}
		}
		since = named
		// One that has come for the file is looked at until it has had it for the last
		// part, or has let it go.
		past := now.Sub(begun) >= startWait
		if past && until.IsZero() {
			until = now.Add(startLast)
		}
		if past && (!comes || !now.Before(until)) {
			switch {
			case runs:
				return nil
			case unsure != nil:
				return unknown(unsure)
			case len(lasted) > 0:
				return &KeptOutError{Label: o.Label, StateDir: o.StateDir, Holders: lasted}
			}
			return nil
		}
		select {
		case <-ctx.Done():
			return unknown(context.Cause(ctx))
		case <-time.After(startStep):
		}
	}
}

// ofService says whether the process that took a lock is one of unit's: whether it
// is, or one of its parents is, in the service's control group. It is not asked of
// the service's main process (belongs), since between two starts there is none. A
// process that has ended is none of the service's: what systemd starts next is
// another.
func (o Options) ofService(unit string, h state.LockHolder) (belonging, error) {
	if h.Ended {
		return notTheServices, nil
	}
	_, first, err := o.kin(1)
	if err != nil {
		return mayBeTheServices, fmt.Errorf("the control group of this machine's systemd cannot be read: %w", err)
	}
	for pid, steps := h.PID, 0; pid > 1; steps++ {
		parent, group, err := o.kin(pid)
		switch {
		case err != nil:
			return mayBeTheServices, fmt.Errorf("process %d, which has a lock on it, cannot be read: %w", h.PID, err)
		case inGroupOf(unit, first, group):
			return theServices, nil
		case strings.Trim(group, "/") == "" && pid == h.PID:
			return mayBeTheServices, fmt.Errorf("process %d, which has a lock on it, is in no control group", h.PID)
		case steps == 64:
			return mayBeTheServices, errors.New("the parents of a process changed while they were read")
		}
		pid = parent
	}
	return notTheServices, nil
}

// inGroupOf says whether group is that of the service unit, or one inside it, of the
// systemd that is in the group first. Another systemd may have a service by any name:
// a person's own has its groups inside user@<uid>.service, and a container's inside
// the container's, which is a service or a scope. So the unit is the first of either
// there is on the way down from where this machine's systemd has its groups.
func inGroupOf(unit, first, group string) bool {
	below, its := strings.CutPrefix(group, strings.TrimSuffix(strings.TrimSuffix(first, "/init.scope"), "/")+"/")
	if !its {
		return false
	}
	for _, element := range strings.Split(below, "/") {
		if strings.HasSuffix(element, ".service") || strings.HasSuffix(element, ".scope") {
			return element == unit
		}
	}
	return false
}
