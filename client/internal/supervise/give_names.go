package supervise

import (
	"context"
	"errors"
	"fmt"
	"strings"

	"github.com/sho/6net/client/internal/terminal"
)

// ErrStateNotGiven is GiveNames asked for a state directory that is missing, or
// is not the account's that the daemon runs as. See the public package.
var ErrStateNotGiven = errors.New("the state directory is not that of the account the daemon runs as")

// OwnName is one name in the state directory that GiveNames gives.
type OwnName struct {
	// Name is one element of a path: no separator, and not `.` or `..`. It is
	// not one of the client's own names.
	Name string
	// Below says that everything under it is given too, where it is a
	// directory.
	Below bool
}

// Left is one thing that was not given: where it is and why.
type Left struct {
	// Path is where it is, from the state directory.
	Path string
	Why  LeftReason
	// UID is whose it is.
	UID uint32
	// Dir says it is a directory. Nothing in it was given either.
	Dir bool
}

// LeftReason is why a thing was not given.
type LeftReason int

const (
	// LeftThirdAccount is a thing that is neither root's nor the service
	// user's.
	LeftThirdAccount LeftReason = iota + 1
	// LeftLink is a symbolic link. What it leads to is not looked at.
	LeftLink
	// LeftDevice is a device.
	LeftDevice
	// LeftSecondName is a file that has a second name somewhere (a hard link).
	LeftSecondName
)

// GiveNames gives the daemon's account what a caller has in the state directory
// by names of its own, as handOver gives what is this program's. See the public
// package for what it promises.
func GiveNames(ctx context.Context, opts Options, names []OwnName) ([]Left, error) {
	give := make([]toBeGiven, len(names))
	for i, n := range names {
		if err := callersOwn(n.Name); err != nil {
			return nil, err
		}
		give[i] = toBeGiven{n.Name, n.Below}
	}
	opts = opts.withDefaults()
	if err := stateDirNoLink(opts.StateDir); err != nil {
		return nil, err
	}
	if err := stateDirNotByProc(opts); err != nil {
		return nil, err
	}
	p, err := platformFor(opts)
	if err != nil || !p.needsServiceUser {
		return nil, err
	}
	opts.handing = nil // The directory itself is not given here.
	g, dir, err := opts.toGive(ctx, nil, nil)
	if err != nil {
		return nil, err
	}
	notGiven := func(why string) error {
		return fmt.Errorf("supervise: %w (%s): %s %s. Nothing was changed", ErrStateNotGiven, g.to, terminal.Text(opts.StateDir), why)
	}
	if dir == nil {
		return nil, notGiven("is missing")
	}
	defer dir.Close()
	// It is root's or the service user's by now.
	switch not, err := g.changes(dir); {
	case err != nil:
		return nil, g.failed(err)
	case not && g.d.root:
		return nil, notGiven("is the " + g.d.name + " account's")
	case not:
		return nil, notGiven("is root's")
	}
	err = g.these(dir, give)
	g.leftMore()
	return g.so.left, g.failed(err)
}

// callersOwn refuses a name that is not one in the state directory itself, and
// one that is this program's.
func callersOwn(name string) error {
	if name == "" || name == "." || name == ".." || strings.ContainsAny(name, "/\x00") {
		return fmt.Errorf("supervise: %q is not a name in the state directory. Nothing was changed", name)
	}
	for _, own := range clientsOwn([]string{name}) {
		if own.name == name {
			return fmt.Errorf("supervise: %q in the state directory is the client's own, which Install gives. Nothing was changed", name)
		}
	}
	return nil
}
