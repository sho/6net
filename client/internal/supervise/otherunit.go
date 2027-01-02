package supervise

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"strings"

	"github.com/sho/6net/client/internal/terminal"
)

// OtherUnitError is an Uninstall that found a link to another unit at the service's
// path. See the public package.
type OtherUnitError struct {
	// Unit is the other unit's name, as systemd gave it, with its suffix. Where
	// Unconfirmed is true it is the name that the link leads to, as the link has it. It
	// is never empty.
	Unit string
	// Unconfirmed is true where systemd did not say whose the service's name is.
	Unconfirmed bool
	// linked is true where the service's file was a link to Unit, and false where only
	// systemd has the service's name as Unit's.
	linked bool
	// holder says which process has a lock on the state directory, where one is seen.
	holder string
}

func (e *OtherUnitError) Error() string {
	unit := terminal.Text(e.Unit)
	text := fmt.Sprintf("the service's file was a link to another service, %s. The link was removed", unit)
	if !e.linked {
		// It may be a file of this service's own, kept elsewhere or installed by that name.
		text = fmt.Sprintf("systemd had the service's name as the unit %s. What was at the service's path was removed", unit)
	}
	text += fmt.Sprintf(", and %s was left as it was: it was neither stopped nor disabled", unit)
	if e.Unconfirmed {
		text += ". systemd did not say whether it still had this service under its own name, so this service may still be running"
	}
	return text + e.holder
}

// OtherUnitFailure is an Uninstall that found the service's name to be another unit's and
// could not finish: Err says at what. It is no OtherUnitError, which says that the rest
// was done.
type OtherUnitFailure struct {
	Unit string
	Err  error
}

func (e *OtherUnitFailure) Error() string {
	return fmt.Sprintf("supervise: the service's file or its name was the unit %s's, which was left as it was, and the uninstall did not finish: %v", terminal.Text(e.Unit), e.Err)
}
func (e *OtherUnitFailure) Unwrap() error { return e.Err }

// step is one step of a link: a name, in a directory (directory).
type step struct{ dir, name string }

// another says whether the step has a name of its own that is not path's.
func (s step) another(path string) bool {
	return strings.Trim(s.name, ".") != "" && s.name != filepath.Base(path)
}

// directory is dir with no link in it, and dir as it is written where nothing is there.
func directory(dir string) (string, error) {
	to, err := filepath.EvalSymlinks(dir)
	if leadsNowhere(err) {
		return filepath.Clean(dir), nil
	}
	return to, err
}

// steps are where the link at path leads, one link at a time, and none for what is no
// link. The last may be there or not. A link that leads round is followed for a while.
func steps(path string) (all []step, err error) {
	for at := path; len(all) < 40; at = filepath.Join(all[len(all)-1].dir, all[len(all)-1].name) {
		to, err := os.Readlink(at)
		if err != nil {
			return all, nil
		}
		if !filepath.IsAbs(to) {
			to = filepath.Dir(at) + "/" + to
		}
		dir, name := filepath.Split(to)
		if dir, err = directory(dir); err != nil {
			return all, err
		}
		all = append(all, step{dir, name})
	}
	return all, nil
}

// otherUnit is the name of another unit that a link at path leads to or through: a file,
// or one more link, by another name than path's in a directory systemd loads units from.
// Another unit may itself be a link to a file kept elsewhere (`systemctl link`), and this
// service's name is then that unit's all the same. Of several it is the last. It is empty
// for anything else at path, a link to a file kept elsewhere and one that leads nowhere
// among them. A link that cannot be followed is an error.
func (o Options) otherUnit(path string) (string, error) {
	_, err := os.Stat(path)
	if leadsNowhere(err) {
		return "", nil
	}
	var all []step
	if err == nil {
		all, err = steps(path)
	}
	if err != nil {
		return "", fmt.Errorf("supervise: %s is a link, and where it leads cannot be read: %w. Nothing was stopped, and nothing was removed", terminal.Text(path), err)
	}
	other := ""
	for _, s := range all {
		if s.another(path) && o.readsServicesFrom(path, s.dir) {
			other = s.name
		}
	}
	return other, nil
}

// whose is the name of the unit that systemd has by the service's name: the service's own
// name where that is this service's, and another unit's where it is that one's. It is
// empty where systemd does not say. path is the service's.
//
// The path alone does not tell. systemd may have read it before it was changed, and it may
// have a file kept elsewhere for a unit that is installed by that file's name.
func (o Options) whose(path string) string {
	unit := filepath.Base(path)
	id, fragment := o.unitRead(unit)
	if id != "" && id != unit && o.readHere(path, id, fragment) {
		return unit
	}
	return id
}

// unitAt says whether there is anything by the name unit in a directory systemd loads
// units from, or one that cannot be looked at. path is the service's.
func (o Options) unitAt(path, unit string) bool {
	return slices.ContainsFunc(o.serviceDirs(path), func(dir string) bool {
		_, err := os.Lstat(filepath.Join(dir, unit))
		return !errors.Is(err, fs.ErrNotExist)
	})
}

// disablesAnother says whether a disable by the service's name may be one of another unit
// too. A disable reads the files, and follows the link at path: so it is where a step of
// that link has another unit's name, wherever that step is.
func (o Options) disablesAnother(path string) bool {
	all, err := steps(path)
	return err != nil || slices.ContainsFunc(all, func(s step) bool {
		return s.another(path) && o.unitAt(path, s.name)
	})
}

// readHere says whether a unit that systemd has by another name than path's, id, is this
// service's all the same. Some systemds call a service whose file is kept elsewhere by that
// file's name. So it is where the file systemd read, fragment, is the one that path leads
// to now and is in no directory systemd loads units from, and no unit is installed by the
// name. Whatever else the answer is, it does not tell this service from another, and the
// service's name is taken for the other's.
func (o Options) readHere(path, id, fragment string) bool {
	if o.unitAt(path, id) {
		return false
	}
	all, err := steps(path)
	if err != nil || len(all) == 0 {
		return false
	}
	// Not cleaned: a `..` in it is the one above what a link before it leads to.
	in, name := filepath.Split(fragment)
	dir, err := directory(in)
	return err == nil && !o.readsServicesFrom(path, dir) && all[len(all)-1] == step{dir, name}
}

// unitRead is the name systemd itself has for a unit that is asked about by the name unit,
// which is the other unit's where unit is an alias of it, and the file it read for it. The
// name is empty where systemd does not answer, or answers with no name of a service.
func (o Options) unitRead(unit string) (id, fragment string) {
	answer, err := o.ask(unit, []string{"Id", "FragmentPath"})
	if err != nil {
		return "", ""
	}
	said := map[string]string{}
	for _, line := range strings.Split(strings.TrimSuffix(answer, "\n"), "\n") {
		name, value, _ := strings.Cut(line, "=")
		if _, twice := said[name]; twice && name == "Id" {
			return "", ""
		}
		said[name] = value
	}
	id = said["Id"]
	if strings.TrimSuffix(id, ".service") == id || strings.ContainsAny(id, "/ \t") {
		return "", ""
	}
	return id, said["FragmentPath"]
}

// stillLocked says which other processes the system's lock table names for the state
// directory, as the end of a sentence, and nothing where it names none or cannot be read.
// Once systemd has read the service's name as another unit's, it may know a process of the
// service no longer, or have it as that unit's.
func (o Options) stillLocked() string {
	if at, err := os.Lstat(o.StateDir); err != nil || !at.IsDir() {
		return ""
	}
	holders, _ := o.locksOn(o.StateDir)
	var who []string
	for _, h := range holders {
		if h.PID != 0 && h.PID != os.Getpid() && !h.Ended && !h.Waits {
			who = append(who, holderNamed(h).String())
		}
	}
	if len(who) == 0 {
		return ""
	}
	return fmt.Sprintf(". The system's lock table names %s for the state directory, %s: that may be this service's daemon, which nothing stopped", strings.Join(who, " and "), terminal.Text(o.StateDir))
}
