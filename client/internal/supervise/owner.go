package supervise

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

// OwnsState reports whether the installed unit is this state directory's, for
// an `install` that is about to write it over. A mismatched --state-dir
// must never replace a different device's supervisor.
//
// A unit the renderers wrote for the directory, by the path it is given
// here, is its unit. So is one that names it by a path that is not plain: a
// client before this one may have written one with a slash at its end, the
// daemon keeps its identity by the plain path whichever wrote the unit, and
// `install` is what a person is told to run about such a unit
// (UnitStateDir).
//
// And so is one that names the same directory by another name: the service
// installed on /srv/a/6net and an install asked for /srv/link/6net, with
// /srv/link a link to /srv/a, are of one directory, by device and inode,
// and one device. Told apart by their names alone, that install is refused
// as being for "a different state directory", which it is not. It writes
// the unit again with the name it was given.
//
// An error is a unit that cannot be read, or two names that are not alike
// and cannot be looked at to compare.
func OwnsState(opts Options) (bool, error) {
	o := opts.withDefaults()
	p, err := platformFor(o)
	if err != nil {
		return false, err
	}
	content, err := os.ReadFile(p.unitPath)
	if err != nil {
		return false, err
	}
	var needle string
	if o.GOOS == "darwin" {
		needle = launchdNames(o.StateDir)
	} else {
		needle = " --state-dir " + quoteArg(o.StateDir) + " --interface\n"
	}
	if strings.Contains(string(content), needle) {
		return true, nil
	}
	var dir string
	if o.GOOS == "darwin" {
		if dir, err = launchdStateDir(string(content)); err != nil {
			return false, nil
		}
	} else {
		c, err := systemdCommand(string(content))
		if err != nil || !c.iface {
			return false, nil
		}
		dir = c.dir
	}
	same, err := sameDirectory(filepath.Clean(dir), o.StateDir)
	if err != nil {
		return false, fmt.Errorf("the installed service runs on %s, and whether that is %s cannot be told: %w", dir, o.StateDir, err)
	}
	return same, nil
}

// launchdNames is how a plist RenderLaunchd wrote names dir as its state
// directory. A plist that has it is one `install` takes for that
// directory's, and writes again.
func launchdNames(dir string) string {
	return "<string>--state-dir</string>\n\t\t<string>" + escapeXML(dir) + "</string>"
}
