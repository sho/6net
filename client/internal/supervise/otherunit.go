package supervise

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"syscall"

	"github.com/sho/6net/client/internal/terminal"
)

// OtherUnitError is an Uninstall that found a link to another unit at the service's
// path. See the public package.
type OtherUnitError struct {
	// Unit is the other unit's name, with its suffix. It is never empty.
	Unit string
	// Unconfirmed is true where systemd did not say whose the service's name is.
	Unconfirmed bool
	// holder says which process has a lock on the state directory, where one is seen.
	holder string
}

func (e *OtherUnitError) Error() string {
	text := fmt.Sprintf("the service's file was a link to another service, %s. The link was removed, and %s was left as it was: it was neither stopped nor disabled", terminal.Text(e.Unit), terminal.Text(e.Unit))
	if e.Unconfirmed {
		text += ". systemd did not say whether it still had this service under its own name, so this service may still be running"
	}
	return text + e.holder
}

// OtherUnitFailure is an Uninstall that found such a link and could not finish with it:
// Err says at what. It is no OtherUnitError, which says that the rest was done.
type OtherUnitFailure struct {
	Unit string
	Err  error
}

func (e *OtherUnitFailure) Error() string {
	return fmt.Sprintf("supervise: the service's file is a link to another service, %s, which was left as it was, and the uninstall did not finish: %v", terminal.Text(e.Unit), e.Err)
}
func (e *OtherUnitFailure) Unwrap() error { return e.Err }

// otherUnit is the name of the file that a link at path leads to, where that is another
// unit's: a file by another name than path's in a directory systemd loads units from.
// It is empty for anything else at path, a link to a file kept elsewhere and one that
// leads nowhere among them: whatever systemd calls such a unit, it is the service's. A
// link that cannot be followed is an error.
func (o Options) otherUnit(path string) (string, error) {
	to, err := filepath.EvalSymlinks(path)
	if err != nil {
		switch _, stat := os.Stat(path); {
		case errors.Is(stat, fs.ErrNotExist), errors.Is(stat, syscall.ELOOP), errors.Is(stat, syscall.ENOTDIR):
			return "", nil
		}
		return "", fmt.Errorf("supervise: %s is a link, and where it leads cannot be read: %w. Nothing was stopped, and nothing was removed", terminal.Text(path), err)
	}
	if name := filepath.Base(to); name != filepath.Base(path) && o.linksToAnother(path) {
		return name, nil
	}
	return "", nil
}

// unitID is the name systemd itself has for a unit that is asked about by the name unit,
// which is the other unit's where unit is an alias of it. It is empty where systemd does
// not answer, or answers with no name of a service.
func (o Options) unitID(unit string) string {
	answer, err := o.ask(unit, []string{"Id"})
	if err != nil {
		return ""
	}
	id := ""
	for _, line := range strings.Split(strings.TrimSuffix(answer, "\n"), "\n") {
		name, value, _ := strings.Cut(line, "=")
		if name != "Id" {
			continue
		}
		if id != "" {
			return ""
		}
		id = value
	}
	if strings.TrimSuffix(id, ".service") == id || strings.ContainsAny(id, "/ \t") {
		return ""
	}
	return id
}

// stillLocked says which other processes the system's lock table names for the state
// directory, as the end of a sentence, and nothing where it names none or cannot be read.
// systemd does not know a process of the service whose unit it read again as another's.
func (o Options) stillLocked() string {
	if at, err := os.Lstat(o.StateDir); err != nil || !at.IsDir() {
		return ""
	}
	holders, _ := o.locksOn(o.StateDir)
	var who []string
	for _, h := range holders {
		if h.PID != 0 && h.PID != os.Getpid() && !h.Ended {
			who = append(who, holderNamed(h).String())
		}
	}
	if len(who) == 0 {
		return ""
	}
	return fmt.Sprintf(". The system's lock table names %s for the state directory, %s: that may be this service's daemon, which nothing stopped", strings.Join(who, " and "), terminal.Text(o.StateDir))
}
