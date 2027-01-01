// Package supervise renders the supervisor units that keep `6net serve`
// running — across a reboot, a crash, and a binary swap.
//
// A server connector is not a command someone runs; it is a process the
// machine owes the organization. So it belongs to the machine's own
// supervisor — launchd on macOS, systemd on Linux — which starts it at boot
// and starts it again when it goes away for a reason worth retrying. The node
// itself never re-execs: it swaps its binary, exits with exitcodes.Restart,
// and the supervisor brings the new binary up. That code is owned by the
// exitcodes package, which reserved it for exactly this; nothing here defines
// an exit code — it only reads them, to know which exits are refusals a
// restart would only repeat.
//
// Everything in this package is a pure renderer: a Unit in, the text of a
// unit file out, no I/O and no exec. Writing that text to
// /Library/LaunchDaemons or /etc/systemd/system and running
// `launchctl bootstrap` or `systemctl enable --now` is the impure half, and
// lives in Install/Uninstall (to come). Keeping the two apart is what lets
// the shape of the units be checked against golden files on any machine,
// including one that has neither supervisor.
package supervise

import (
	"fmt"
	"path/filepath"
	"slices"

	"github.com/sho/6net/client/internal/product"
)

// Unit is what a supervisor needs to know about one connector: the binary to
// run, the state directory to run it against, the name to file it under, and
// the directory its output goes to.
type Unit struct {
	Product product.ProductConfig
	// BinaryPath is the absolute path of the connector binary.
	BinaryPath string
	// StateDir is the absolute path passed to `serve --state-dir`.
	StateDir string
	// StateDirFound is the state directory as the system finds it, with the
	// symbolic links in its path followed, where that is another path than
	// StateDir. Install fills it in. It is not written into a unit: it
	// decides whether a systemd service can be given a /tmp of its own.
	StateDirFound string
	// TmpFound is where /tmp and /var/tmp lead, for each that is a symbolic
	// link to somewhere else. Install fills it in, and it is not written
	// into a unit either: a private /tmp is mounted where the link leads.
	TmpFound []string
	// Label names the service — the launchd Label, and the identifier the
	// systemd description and the log file names carry.
	Label string
	// LogDir is the absolute directory the connector's stdout and stderr go
	// to, and which it is allowed to write to under systemd's hardening.
	LogDir string
	// Interface runs the connector with a real network interface — `serve
	// --interface` — which is a person's machine joining the overlay as itself
	// rather than a server reaching it from userspace. Creating an interface
	// and pointing the machine's DNS at the overlay is root's work, so the unit
	// gives up the hardening that would forbid it.
	Interface bool
	// RequireIngressFilter has the daemon refuse to run in interface mode
	// without the overlay ingress filter, in every case
	// (`--require-ingress-filter`).
	RequireIngressFilter bool
	// AllowUnfilteredInterface has the daemon start in interface mode
	// without the filter where it cannot be installed, whatever is written
	// down of how the node last ran (`--allow-unfiltered-interface`).
	AllowUnfilteredInterface bool
}

// stateInTmp reports whether the state directory is in /tmp or /var/tmp, as
// it is named or as it is found, and as they are named or where they lead.
// systemd gives a service with PrivateTmp its own of both, and a daemon
// whose state is kept there would then be started on a directory with
// nothing in it.
func (u Unit) stateInTmp() bool {
	for _, dir := range []string{u.StateDir, u.StateDirFound} {
		for _, tmp := range slices.Concat(privateTmp, u.TmpFound) {
			if dir != "" && within(dir, tmp) {
				return true
			}
		}
	}
	return false
}

// The two flags of a unit that say how it starts where the overlay ingress
// filter cannot be installed.
const (
	requireFilterFlag   = "--require-ingress-filter"
	allowUnfilteredFlag = "--allow-unfiltered-interface"
)

// validate refuses a Unit that would render a unit file the supervisor
// accepts but the operator did not mean: a relative binary path starts
// whatever is in the supervisor's working directory, and an empty directory
// or label renders a path like "/out.log".
func (u Unit) validate() error {
	for _, f := range []struct {
		name, value string
		abs         bool
	}{
		{"BinaryPath", u.BinaryPath, true},
		{"StateDir", u.StateDir, true},
		{"LogDir", u.LogDir, true},
		{"Label", u.Label, false},
	} {
		if f.value == "" {
			return fmt.Errorf("supervise: %s is empty", f.name)
		}
		if f.abs && !filepath.IsAbs(f.value) {
			return fmt.Errorf("supervise: %s must be an absolute path, got %q", f.name, f.value)
		}
	}
	// The daemon makes the path plain before it uses it, so a unit written
	// with any other would name a directory by a path nothing else knows it
	// by (state.ErrUncleanDir). Install makes it plain before it gets here.
	if filepath.Clean(u.StateDir) != u.StateDir {
		return fmt.Errorf("supervise: StateDir must be a plain path, with no `.` or `..`, no doubled slash and no slash at its end, got %q", u.StateDir)
	}
	return nil
}

// args is the command the supervisor runs, as its separate words.
func (u Unit) args() []string {
	args := []string{u.BinaryPath, "serve", "--state-dir", u.StateDir}
	if u.Interface {
		args = append(args, "--interface")
	}
	if u.RequireIngressFilter {
		args = append(args, requireFilterFlag)
	}
	if u.AllowUnfilteredInterface {
		args = append(args, allowUnfilteredFlag)
	}
	return args
}

// stdoutPath and stderrPath are where the connector's output lands. systemd
// keeps its own journal; launchd does not, so it needs the files.
func (u Unit) stdoutPath() string { return filepath.Join(u.LogDir, u.Label+".out.log") }
func (u Unit) stderrPath() string { return filepath.Join(u.LogDir, u.Label+".err.log") }
