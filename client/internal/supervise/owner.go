package supervise

import (
	"os"
	"path/filepath"
	"strings"
)

// OwnsState checks the exact argument emitted by our unit renderers. A
// mismatched --state-dir must never remove a different device's supervisor.
//
// A unit that a client before this one wrote may name the directory by a
// path that is not plain: with a slash at its end, say. The daemon keeps its
// identity by the plain path whichever wrote the unit, so that unit is this
// directory's too, and `install` may write it over, which is what a person
// is told to do about one (UnitStateDir).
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
	if o.GOOS == "darwin" {
		dir, err := launchdStateDir(string(content))
		return err == nil && filepath.Clean(dir) == o.StateDir, nil
	}
	c, err := systemdCommand(string(content))
	return err == nil && c.iface && filepath.Clean(c.dir) == o.StateDir, nil
}

// launchdNames is how a plist RenderLaunchd wrote names dir as its state
// directory. A plist that has it is one `install` takes for that
// directory's, and writes again.
func launchdNames(dir string) string {
	return "<string>--state-dir</string>\n\t\t<string>" + escapeXML(dir) + "</string>"
}
