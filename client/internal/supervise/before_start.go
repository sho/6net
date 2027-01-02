package supervise

import (
	"context"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"strings"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/state"
)

// Starting is what an install has come to as it calls Options.BeforeStart. See
// the public package for what it promises.
type Starting struct {
	// From is the account the daemon ran as until now, by its name, and To the
	// one it runs as from here on. Each is "root" or the service user's name.
	// From is "" where no daemon has run on the state directory.
	From, To string
	// UID and GID are To's.
	UID, GID int
	// Stopped says that no daemon of the service runs and that the install
	// holds the state directory's lock.
	Stopped bool
	// Dir is the state directory, open for reading, for as long as the call
	// lasts. Where Stopped is true it is the one the install holds.
	Dir *os.File
}

const rootsName = "root"

// change is whose daemon has run on the state directory, and whose runs there
// from this install on.
type change struct {
	// from and to are as in Starting.
	from, to string
	// gives says that something the daemon opens in the state directory, or the
	// directory itself, is given to its account.
	gives bool
	// unit says that nothing of that is, and that the unit that is installed
	// runs the daemon as the other account all the same, or the one systemd has
	// loaded does, or the daemon that runs is that account's: an install before this
	// one gave the directory, and did not come to its end.
	unit bool
}

// stops says whether the install stops the daemon first: whenever the state
// directory comes from one account to another, no daemon runs on it.
func (c change) stops() bool { return c.gives || c.unit }

// account is to, as a sentence has it.
func (c change) account() string { return accountNamed(c.to) }

func accountNamed(name string) string {
	if name == rootsName {
		return name
	}
	return "the " + name + " account"
}

// change finds that out, and changes nothing. unit is the text of the unit that
// is installed, and "" for none.
//
// Whose the files are decides, and the unit is asked where they say nothing of
// it: where they are all the account's by now. The look (directories) has
// passed, so what is not root's is the service user's. loaded is the account systemd has
// loaded the unit for, and "" where that is not known: a unit that was written and not
// loaded since says nothing of a daemon that ran before.
func (o Options) change(ctx context.Context, p platform, unit, loaded string) (change, error) {
	c, other := change{to: rootsName}, ""
	if p.needsServiceUser {
		other = o.daemonsAccount(ctx).name
		if !o.Interface {
			c.to, other = other, rootsName
		}
	}
	lived, others := false, false
	dir, err := os.OpenFile(o.StateDir, os.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW, 0)
	if err == nil {
		defer dir.Close()
		var at string
		at, err = state.FirstOpened(dir, state.FromADaemon(), func(path string, _ *unix.Stat_t) (bool, error) { return path != dir.Name(), nil })
		lived = at != ""
		if err == nil && other != "" {
			isOthers := func(path string, st *unix.Stat_t) (bool, error) { return o.isOthers(path, st), nil }
			if at, err = state.FirstOpened(dir, append(state.Names(), state.TSNetDir), isOthers); err == nil {
				c.gives = at != ""
				at, err = state.FirstOpened(dir, state.FromADaemon(), isOthers)
				others = at != ""
			}
		}
	}
	if err != nil && !errors.Is(err, fs.ErrNotExist) {
		return change{}, o.daemonsAccount(ctx).sorted(err)
	}
	switch {
	case lived && others:
		c.from = other
	case unit != "" && other != "" && (runsAs(unit) == other || loaded == other):
		c.from, c.unit = other, !c.gives
	case lived || unit != "":
		c.from = c.to
	}
	return c, nil
}

// isOthers reports whether the thing at a path in the state directory is the
// account's that the daemon does not run as, and keeps the install from being
// done: for root anything at all, and for the service user what it is given, which
// is no link and no device (giving.neverGiven).
func (o Options) isOthers(path string, st *unix.Stat_t) bool {
	roots := o.looks().owner(path, st.Uid) == 0
	if o.Interface {
		return !roots
	}
	switch st.Mode & unix.S_IFMT {
	case unix.S_IFDIR, unix.S_IFREG, unix.S_IFSOCK, unix.S_IFIFO:
		return roots
	}
	return false
}

// runsAs is the account a systemd unit runs its service as.
func runsAs(unit string) string {
	as := ""
	for line := range strings.Lines(unit) {
		if name, is := strings.CutPrefix(strings.TrimSpace(line), "User="); is {
			as = strings.TrimSpace(name)
		}
	}
	if as == "" || as == "0" {
		return rootsName
	}
	return as
}

// beforeStart calls what the caller has to do before the service is started
// (Options.BeforeStart). held is the state directory an install that stopped the
// service holds, and nil for one that stops nothing, which holds none.
func (o Options) beforeStart(ctx context.Context, p platform, c change, held *os.File) error {
	if o.BeforeStart == nil {
		return nil
	}
	dir, err := o.forTheStep(ctx, p, held)
	if err != nil {
		return err
	}
	defer dir.Close()
	at := Starting{From: c.from, To: c.to, Stopped: held != nil, Dir: dir}
	if c.to != rootsName {
		d := o.daemonsAccount(ctx)
		if at.UID, at.GID, err = d.ids(); err != nil {
			return fmt.Errorf("supervise: looking up the %s service user: %w", d.name, err)
		}
	}
	if err := o.BeforeStart(ctx, at); err != nil {
		return fmt.Errorf("supervise: before %s is started: %w", o.Label, err)
	}
	return nil
}

// forTheStep opens the state directory for the caller's step. It is opened once
// more where it is held, so that what the caller does with it, reading what is in
// it to the end or closing it, is nothing to the install. Where it is not, it is
// opened by its name, and looked at as it was when the install began.
func (o Options) forTheStep(ctx context.Context, p platform, held *os.File) (*os.File, error) {
	if held != nil {
		dir, err := openToLook(held, ".", unix.O_DIRECTORY)
		if err != nil {
			return nil, fmt.Errorf("supervise: opening the state directory before %s is started: %w", o.Label, err)
		}
		return dir, nil
	}
	dir, err := os.OpenFile(o.StateDir, os.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW, 0)
	if err != nil {
		return nil, fmt.Errorf("supervise: opening the state directory before %s is started: %w", o.Label, err)
	}
	if o.Euid() == 0 {
		if err := o.directories(ctx, p, dir); err != nil {
			dir.Close()
			return nil, err
		}
	}
	return dir, nil
}
