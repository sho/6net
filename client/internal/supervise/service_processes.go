package supervise

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"

	"github.com/sho/6net/client/internal/state"
)

// belonging is whether a process is one of a service's.
type belonging int

const (
	// mayBeTheServices is not knowing: something that would say could not
	// be read. Nothing is refused on it.
	mayBeTheServices belonging = iota
	// theServices is the service's main process, a process it started, or
	// one in its control group.
	theServices
	// notTheServices is a process whose parents were read up to the first
	// process without meeting the service's, and whose control group was
	// read and is not the service's.
	notTheServices
)

// belongs says whether pid is a process of the service whose main process
// is main.
//
// The process the lock table names for a directory is the one that took the
// lock, and that need not be the one systemd calls the service's: a unit
// whose command is a wrapper that stays has the wrapper as its main process
// and the daemon as the wrapper's child. An install that held the two to be
// the same number refused that service as busy every time, with the device
// up, and said its daemon was on another directory. So a process is the
// service's when it is its main process, when its parents lead to it, or
// when it is in the unit's control group, which a process that left its
// parent is still in.
//
// The control group is read from the process side: the group the main
// process is in, up to the unit's own name in it, and whether pid's group
// is that one or one inside it (/proc/<pid>/cgroup). That is the membership
// systemd keeps in cgroup.procs under the unit's ControlGroup, read without
// having to know where this machine mounts its groups or which of the two
// layouts it has.
//
// It says notTheServices only of a process it could read everything of. One
// that ended while it was read, or whose service's group is not known, may
// be the service's.
func (o Options) belongs(unit string, main, pid int) belonging {
	if pid == main {
		return theServices
	}
	parent, group, err := o.kin(pid)
	if err != nil {
		return mayBeTheServices
	}
	_, mainGroup, err := o.kin(main)
	service := unitGroup(mainGroup, unit)
	grouped := err == nil && service != ""
	if grouped && (group == service || strings.HasPrefix(group, service+"/")) {
		return theServices
	}
	// Its parents, to the first process. A machine has no more than a few
	// in a row; one that seems to has changed while it was read.
	for steps := 0; parent > 1; steps++ {
		if parent == main {
			return theServices
		}
		if steps == 64 {
			return mayBeTheServices
		}
		if parent, _, err = o.kin(parent); err != nil {
			return mayBeTheServices
		}
	}
	if !grouped {
		return mayBeTheServices
	}
	return notTheServices
}

// left says whether pid, a process of the service whose main process is main (belongs),
// is known to be in another control group than the service's. systemd ends what is in the
// service's when it stops the service, and nothing else.
func (o Options) left(unit string, main, pid int) bool {
	_, group, err := o.kin(pid)
	_, mainGroup, mainErr := o.kin(main)
	service := unitGroup(mainGroup, unit)
	return err == nil && mainErr == nil && service != "" && group != service && !strings.HasPrefix(group, service+"/")
}

// unitGroup is the unit's control group, found in the group its main
// process is in: that path up to the element that is the unit's name, or ""
// when the path has no such element. A service that delegates has its
// processes in groups inside its own.
func unitGroup(group, unit string) string {
	elements := strings.Split(group, "/")
	for i, element := range elements {
		if element == unit {
			return strings.Join(elements[:i+1], "/")
		}
	}
	return ""
}

// kin is what the system says of a process: Options.Kin, or /proc.
func (o Options) kin(pid int) (parent int, group string, err error) {
	if o.Kin != nil {
		return o.Kin(pid)
	}
	return kinOf("/proc", pid)
}

// kinOf reads a process's parent and control group under proc.
func kinOf(proc string, pid int) (parent int, group string, err error) {
	of := proc + "/" + strconv.Itoa(pid)
	stat, err := os.ReadFile(of + "/stat")
	if err != nil {
		return 0, "", err
	}
	// 1234 (a name, which may hold spaces and brackets) S 1 ...
	// The name is the process's own to choose, so what follows it is read
	// from the last bracket that closes.
	at := strings.LastIndex(string(stat), ") ")
	if at < 0 {
		return 0, "", fmt.Errorf("%s/stat is not what is expected", of)
	}
	fields := strings.Fields(string(stat)[at+2:])
	if len(fields) < 2 {
		return 0, "", fmt.Errorf("%s/stat is not what is expected", of)
	}
	if parent, err = strconv.Atoi(fields[1]); err != nil || parent < 0 {
		return 0, "", fmt.Errorf("%s/stat names no parent", of)
	}
	groups, err := os.ReadFile(of + "/cgroup")
	if err != nil {
		return 0, "", err
	}
	// 0::/system.slice/6net-connector.service is the one hierarchy of a
	// machine that has one; 1:name=systemd:/system.slice/... is systemd's
	// own on a machine that has several, and is the one it keeps units in.
	var unified, named string
	for _, line := range strings.Split(strings.TrimSuffix(string(groups), "\n"), "\n") {
		parts := strings.SplitN(line, ":", 3)
		if len(parts) != 3 {
			continue
		}
		switch parts[1] {
		case "":
			unified = parts[2]
		case "name=systemd":
			named = parts[2]
		}
	}
	switch {
	case named != "":
		return parent, named, nil
	case unified != "":
		return parent, unified, nil
	}
	return 0, "", errors.New(of + "/cgroup names no group systemd keeps units in")
}

// heldElsewhere is the evidence that the service's daemon is on another
// directory than the one in hand: a directory the system's lock table names
// a process of the service as holding, which is not the one in hand, while
// no process of the service holds the one in hand.
//
// A directory counts when the process holds it as a 6net holds its state
// directory: by a lock on the directory itself, or on the file .lock in it,
// found among the process's own open descriptors (state.HeldDirectories). A
// lock on anything else is no evidence: a daemon with an interface holds
// one on a file that is no directory's, and may hold others.
//
// It is false wherever the table does not say: for a daemon that takes no
// lock, for one the table does not name to this reader, and for a process
// that may or may not be the service's.
func (o Options) heldElsewhere(unit string, main int) (state.HeldDirectory, bool) {
	inHand := o.Held
	if inHand == nil && !o.Absent {
		inHand, _ = os.Stat(o.StateDir)
	}
	var elsewhere *state.HeldDirectory
	for _, held := range o.holds() {
		if o.belongs(unit, main, held.PID) != theServices {
			continue
		}
		if inHand != nil && os.SameFile(held.Info, inHand) {
			// The service holds the directory in hand after all: it came
			// for it since the lock was asked.
			return state.HeldDirectory{}, false
		}
		if elsewhere == nil {
			first := held
			elsewhere = &first
		}
	}
	if elsewhere == nil {
		return state.HeldDirectory{}, false
	}
	return *elsewhere, true
}

// named is how a refusal names a directory the lock table gave. One that
// goes by the name of the directory in hand is another directory all the
// same: the one that was there before something was mounted over it.
func (o Options) named(held state.HeldDirectory) string {
	if held.Path == o.StateDir || held.Path == filepath.Clean(o.StateDir) {
		return "the directory that was at " + held.Path + " before another was mounted there"
	}
	return held.Path
}

// holds are the directories the system's lock table names processes as
// holding: Options.Holds, or the table itself (state.HeldDirectories).
func (o Options) holds() []state.HeldDirectory {
	if o.Holds != nil {
		return o.Holds()
	}
	return state.HeldDirectories()
}
