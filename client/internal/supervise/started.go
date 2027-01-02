package supervise

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/sho/6net/client/internal/terminal"
)

// The unit's file says what the service is started with next. This file asks what the
// file does not say, of a unit that is installed on Linux: what systemd has loaded, which
// account its drop-ins give the service, and what the daemon that runs was started with.

// loadedProperties is what systemd is asked for that.
var loadedProperties = []string{"LoadState", "User", "NeedDaemonReload"}

// loadedUnit is what systemd has loaded of the unit that is installed, and the zero one
// where it has loaded none or cannot be asked.
type loadedUnit struct {
	// user is the account it starts the service as (account).
	user string
	// stale is systemd saying that the unit or a drop-in has changed on disk since.
	stale bool
	// loaded is false for the zero one.
	loaded bool
}

// loadedUnit asks systemd for it.
func (o Options) loadedUnit(ctx context.Context, unit string, hadUnit bool) (loadedUnit, error) {
	if !o.asksForDaemon(hadUnit) {
		return loadedUnit{}, nil
	}
	answer, err := o.ask(unit, loadedProperties)
	if err != nil {
		return loadedUnit{}, fmt.Errorf("supervise: systemd could not be asked which account it starts %s as: %w", unit, err)
	}
	said := map[string]string{}
	for _, line := range strings.Split(strings.TrimSuffix(answer, "\n"), "\n") {
		name, value, ok := strings.Cut(line, "=")
		if _, twice := said[name]; !ok || twice || !slices.Contains(loadedProperties, name) {
			return loadedUnit{}, fmt.Errorf("supervise: which account systemd starts %s as is not known: its answer has a line that was not asked for: %q", unit, line)
		}
		said[name] = value
	}
	if said["LoadState"] != "loaded" {
		return loadedUnit{}, nil
	}
	user, ok := said["User"]
	if !ok {
		return loadedUnit{}, fmt.Errorf("supervise: which account systemd starts %s as is not known: its answer does not say", unit)
	}
	return loadedUnit{user: o.account(ctx, user), stale: said["NeedDaemonReload"] == "yes", loaded: true}, nil
}

// account is the name of the account that a User of systemd's means, which may be its
// number: "root", the service user's name, or what it says where it is neither.
func (o Options) account(ctx context.Context, user string) string {
	uid, err := strconv.ParseUint(user, 10, 32)
	switch {
	case user == "", err == nil && uid == 0:
		return rootsName
	case err == nil:
		d := o.daemonsAccount(ctx)
		if is, err := d.isUser(uint32(uid)); err == nil && is {
			return d.name
		}
	}
	return user
}

// dropInsLeaveUser refuses a drop-in of the unit that has systemd start the service as
// another account than to, which is the one the unit that is written names and the state
// directory is given to. now is what systemd has loaded.
//
// The drop-ins are the ones systemd reads for the unit by its own name, loaded or not.
// Where systemd starts the service as another account than to, they are also the ones it
// has read by another name of the unit (loadedDropIns). One that systemd has loaded and
// that is there no longer is in the way of nothing: an install has systemd read its units
// again.
func (o Options) dropInsLeaveUser(ctx context.Context, unit, to string, now loadedUnit) error {
	inTheWay := func(what error) error {
		return fmt.Errorf("supervise: %w: of the unit %s, %w. systemd starts the service as the account a drop-in's User names, whatever the unit says, and this install is for a daemon that runs as %s. "+
			"Nothing was written, and nothing was stopped. Remove the drop-in, or take User out of it and make it readable, run `systemctl daemon-reload`, and run the install again",
			ErrUnitDropIn, unit, what, accountNamed(to))
	}
	files, err := dropInFiles(o.Root, unit)
	if err != nil {
		return inTheWay(err)
	}
	if now.user != "" && now.user != to {
		more, err := o.loadedDropIns(unit, files)
		if errors.Is(err, errDropInsUnasked) {
			return fmt.Errorf("supervise: of the unit %s, %w. Nothing was written, and nothing was stopped", unit, err)
		}
		if err != nil {
			return inTheWay(err)
		}
		files = append(files, more...)
	}
	for _, path := range files {
		users, err := dropInUsers(path)
		if errors.Is(err, errDropInGone) {
			continue // Gone since the directory was listed.
		}
		if err != nil {
			return inTheWay(fmt.Errorf("its drop-in %s cannot be read to see whether it sets User: %w", terminal.Text(path), err))
		}
		for _, user := range users {
			if o.account(ctx, user) != to {
				return inTheWay(fmt.Errorf("its drop-in %s sets User=%s", terminal.Text(path), terminal.Text(user)))
			}
		}
	}
	return nil
}

// daemonBehind finds what the unit's file does not say of the service that it would be
// restarted or stopped for: what systemd has loaded, and the daemon that runs. Both may be
// from before the unit that is installed was written, by an install that ended before it
// came to the restart.
//
// d.notLoaded is systemd having the unit as changed since it was loaded, or a drop-in that
// it has not read, whether or not a daemon runs, and d.otherwise a daemon that runs with another command, or as a third
// account. Each has the service restarted. Where the daemon runs as the other account than
// it is to run as, d.goes says so, and the service is stopped as it is for a unit of that
// account.
//
// Each is counted only where it is over once the service was started again, so that an
// install straight after has nothing to do (reloadEnds, runsTheUnits, startedAs). What
// cannot be read of the process is not known, and changes nothing. Nor is it known that the
// daemon that runs read another file by the same path, its program among them.
func (d *decision) daemonBehind(ctx context.Context, now loadedUnit) error {
	o, unit := d.opts, filepath.Base(d.p.unitPath)
	if !o.asksForDaemon(d.hadUnit) {
		return nil
	}
	d.notLoaded = now.stale && o.reloadEnds(unit) || now.loaded && o.dropInNotRead(unit)
	if d.goes.stops() {
		return nil
	}
	_, pid, err := o.running(unit)
	if err != nil || pid == 0 {
		return nil
	}
	argv, err := o.process(ctx, pid)
	if ctx.Err() != nil {
		return fmt.Errorf("supervise: reading what %s was started with: %w. Nothing was written, and nothing was stopped", o.Label, context.Cause(ctx))
	}
	if err != nil {
		return nil
	}
	if uid, err := o.daemonsUID(pid); err == nil && o.Euid() == 0 {
		switch runs := o.account(ctx, strconv.Itoa(uid)); runs {
		case d.goes.to:
		case rootsName, o.Product.Resolve().ServiceUser:
			d.goes.from, d.goes.unit = runs, true
			return nil
		default:
			d.otherwise = true
		}
	}
	// A unit that changes is the reason for another command.
	if !d.changed && !slices.Equal(argv, d.unit.args()) && o.runsTheUnits(d.unit.BinaryPath, pid, argv) {
		if read, err := dropInsSetNoExecStart(o.Root, unit); err == nil && o.loadedDropInsSetNoExecStart(unit, read) == nil {
			d.otherwise = true
		}
	}
	return nil
}

// behind says whether the service is restarted for what daemonBehind found.
func (d *decision) behind() bool { return d.notLoaded || d.otherwise }

// reloadEnds says whether systemd has the unit as it is on disk once it has read its units
// again. It goes on saying that a drop-in has changed where it cannot look at it, where the
// date on it is still to come, and where it has a section heading that does not end. One
// that it has read and that is gone is forgotten.
func (o Options) reloadEnds(unit string) bool {
	files, err := dropInFiles(o.Root, unit)
	if err != nil {
		return false
	}
	more, err := o.loadedDropIns(unit, files)
	if err != nil {
		return false
	}
	files = append(files, more...)
	for _, path := range files {
		if _, err := os.Lstat(path); errors.Is(err, fs.ErrNotExist) {
			continue
		}
		if info, err := os.Stat(path); err != nil || info.IsDir() || info.ModTime().After(time.Now()) {
			return false
		}
	}
	path, _ := unendedHeading(files)
	return path == ""
}

// dropInNotRead says whether there is a drop-in on disk that systemd has not read for the
// unit. Some releases do not report the unit as changed for the first one in a directory
// that is new. It goes by what every release reads: a file with something in it, under the
// unit's own name, in one of the two directories that a person's are in.
func (o Options) dropInNotRead(unit string) bool {
	files, err := dropInFiles(o.Root, unit)
	if err != nil {
		return false
	}
	files = slices.DeleteFunc(files, func(path string) bool {
		dir := filepath.Dir(path)
		return dir != filepath.Join(o.Root, "/etc/systemd/system", unit+".d") && dir != filepath.Join(o.Root, "/run/systemd/system", unit+".d") ||
			!plainName(filepath.Base(path))
	})
	if len(files) == 0 {
		return false
	}
	listed, err := o.listedDropIns(unit)
	if err != nil {
		return false
	}
	return slices.ContainsFunc(files, func(path string) bool {
		info, err := os.Stat(path)
		if err != nil || !info.Mode().IsRegular() || info.Size() == 0 {
			return false
		}
		return !slices.ContainsFunc(listed, func(read string) bool {
			if read == path {
				return true
			}
			it, err := os.Stat(read)
			return err == nil && os.SameFile(it, info)
		})
	})
}

// plainName says whether every release of systemd writes the file's name as it is.
func plainName(name string) bool {
	return !strings.ContainsFunc(name, func(r rune) bool {
		return (r < 'a' || r > 'z') && (r < 'A' || r > 'Z') && (r < '0' || r > '9') && !strings.ContainsRune("._-@", r)
	})
}

// runsTheUnits says whether the process, which was started with argv, runs the file at the
// unit's path. One that runs another may be what the unit's program became: a script is run
// by its interpreter, and a program may start another in its place. Its command is not the
// unit's then, however often it is started.
func (o Options) runsTheUnits(binary string, pid int, argv []string) bool {
	if o.Process != nil {
		return len(argv) > 0 && argv[0] == binary // What stands in for the processes has no more of them.
	}
	runs, err := os.Readlink(filepath.Join("/proc", strconv.Itoa(pid), "exe"))
	if err != nil {
		return false
	}
	at, err := filepath.EvalSymlinks(filepath.Join(o.Root, binary))
	// The file may have been replaced at its path since.
	return err == nil && strings.TrimSuffix(runs, " (deleted)") == at
}

// daemonsUID is the account a process runs as.
func (o Options) daemonsUID(pid int) (int, error) {
	if runsAs := o.looks().runsAs; runsAs != nil {
		return runsAs(pid)
	}
	if o.Process != nil {
		return 0, errors.New("what stands in for the system's processes does not say")
	}
	return startedAs("/proc", pid)
}

// startedAs is the account under proc that systemd started a process as. One that runs as
// another than root may have been root's and have given that up itself: so it is an error
// where the process was not started with the name of an account in USER, which systemd sets
// for a service that has a User. Where that cannot be read the account does not count.
func startedAs(proc string, pid int) (int, error) {
	uid, err := uidOf(proc, pid)
	if err != nil || uid == 0 {
		return uid, err
	}
	environment, err := os.ReadFile(filepath.Join(proc, strconv.Itoa(pid), "environ"))
	if err != nil {
		return 0, err
	}
	for one := range bytes.SplitSeq(environment, []byte{0}) {
		if name, ok := strings.CutPrefix(string(one), "USER="); ok && name != "" && name != rootsName {
			return uid, nil
		}
	}
	return 0, fmt.Errorf("process %d runs as uid %d, and nothing says that it was started so", pid, uid)
}

// uidOf is the account that a process runs as under proc.
func uidOf(proc string, pid int) (int, error) {
	status, err := os.ReadFile(filepath.Join(proc, strconv.Itoa(pid), "status"))
	if err != nil {
		return 0, err
	}
	for line := range bytes.Lines(status) {
		// Uid: the real one, the effective, the saved and the file system's.
		if fields := strings.Fields(string(line)); len(fields) > 1 && fields[0] == "Uid:" {
			return strconv.Atoi(fields[1])
		}
	}
	return 0, fmt.Errorf("%s/%d/status names no account", proc, pid)
}
