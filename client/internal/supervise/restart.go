package supervise

import (
	"context"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"syscall"
)

// These are what `6net update` asks of the supervisor. An update changes one
// thing, the binary, so everything here leaves the rest as it found it: a
// service that was disabled stays disabled, one that was stopped stays
// stopped, and nothing is enabled, loaded or reread that was not already.
//
// Each command is run from the directory the system installs it in and never
// found through PATH: an update runs as root, and may be started from an
// environment root did not choose.

// toolDirs are the directories a supervisor's or the system's own command is
// run from, in the order they are looked in. Each is one only root can put a
// program in.
//
// The last is where NixOS has them, which has no /usr/bin to speak of:
// /run/current-system is a link the system's activation makes, as root, in
// /run, which is root's and which nobody else can write in, and it leads
// into /nix/store, which is mounted read-only and written only by the Nix
// daemon. On any other system there is no such path, and only root could
// make one.
var toolDirs = []string{"/usr/bin", "/bin", "/usr/sbin", "/sbin", "/run/current-system/sw/bin"}

// findTool is the absolute path of a supervisor's or a package manager's
// command: the first of the system's own directories that holds it. A name
// that is a path already is left as it is. One that is in none of them is an
// error that says where it was looked for: it is not looked for anywhere
// else, PATH least of all.
func findTool(name string) (string, error) {
	if filepath.IsAbs(name) {
		return name, nil
	}
	for _, dir := range toolDirs {
		path := filepath.Join(dir, name)
		if info, err := os.Stat(path); err == nil && info.Mode().IsRegular() {
			return path, nil
		}
	}
	return "", fmt.Errorf("%s was not found in %s, which are the only places this program runs it from (it is never found through PATH)", name, strings.Join(toolDirs, ", "))
}

// tool is findTool, and the first of the directories when none holds the
// command, so that what fails names a path.
func tool(name string) string {
	if path, err := findTool(name); err == nil {
		return path
	}
	return filepath.Join(toolDirs[0], name)
}

// toolEnv is the environment every such command is run with: this program's
// own, and nothing of the one it was started in. systemctl and busctl take
// the bus they talk to from DBUS_SYSTEM_BUS_ADDRESS and a good deal else from
// SYSTEMD_* variables, so an environment somebody else arranged could have
// them ask another manager than the machine's, as surely as a PATH could
// have another program answer. The locale is fixed too: what they print is
// compared with what was recorded from them in that one.
func toolEnv() []string {
	return []string{"PATH=" + strings.Join(toolDirs, ":"), "LC_ALL=C"}
}

// Tool is tool, for the updater's own questions of a package manager.
func Tool(name string) string { return tool(name) }

// onSystemPaths is argv with its command named by tool.
func onSystemPaths(argv []string) []string {
	if len(argv) == 0 || filepath.IsAbs(argv[0]) {
		return argv
	}
	return append([]string{tool(argv[0])}, argv[1:]...)
}

func run(ctx context.Context, runner Runner, argv []string) error {
	argv = onSystemPaths(argv)
	return runner.Run(ctx, argv[0], argv[1:]...)
}

// Restart puts the running daemon onto the binary now at the path its unit
// names, and changes nothing else about the service.
//
// On systemd that is `systemctl restart` alone. Install's activation is not
// run: `enable --now` would enable a service someone had disabled.
//
// On launchd it is a kickstart of the loaded label. When the supervisor has
// given up spawning the label, which a swapped binary can bring about (see
// platform.loaded), the label is unloaded and bootstrapped afresh first: it
// was loaded, so loading it again changes nothing a person chose. A label
// that is not loaded is not loaded here.
func Restart(ctx context.Context, opts Options, runner Runner) error {
	opts = opts.withDefaults()
	p, err := platformFor(opts)
	if err != nil {
		return err
	}
	var steps [][]string
	if len(p.loaded) > 0 {
		loaded := onSystemPaths(p.loaded)
		switch probe(ctx, runner, loaded) {
		case notLoaded:
			return fmt.Errorf("supervise: the supervisor does not hold %s, and an update does not load it", opts.Label)
		case loadedWedged:
			fmt.Fprintf(opts.Out, "note: the supervisor holds %s but cannot spawn it (job state = spawn failed); unloading it and bootstrapping it afresh\n", opts.Label)
			for _, argv := range p.unload {
				if err := run(ctx, runner, argv); err != nil {
					fmt.Fprintf(opts.Out, "note: %v\n", err)
				}
			}
			if !awaitUnloaded(ctx, runner, loaded) {
				fmt.Fprintf(opts.Out, "note: the supervisor still holds %s %v after unloading it; bootstrapping anyway\n", opts.Label, unloadGrace)
			}
			steps = append(steps, p.activate...)
		}
	}
	for _, argv := range append(steps, p.restart...) {
		if err := run(ctx, runner, argv); err != nil {
			return fmt.Errorf("supervise: restarting %s: %w", opts.Label, err)
		}
	}
	return nil
}

// Service is what the supervisor says of the daemon at one moment.
type Service struct {
	// Stopped says the supervisor holds no daemon and is not starting one: a
	// unit that is inactive or failed, or a label that is not loaded.
	Stopped bool
	// Running says a daemon process is up.
	Running bool
	// Instance names that process, and is another name whenever the daemon
	// has been started again. Empty unless Running.
	Instance string
}

// State asks the supervisor about the daemon. The runner must be one that can
// hand back what a command printed, as Exec is.
func State(ctx context.Context, opts Options, runner Runner) (Service, error) {
	opts = opts.withDefaults()
	p, err := platformFor(opts)
	if err != nil {
		return Service{}, err
	}
	asker, ok := runner.(outputRunner)
	if !ok {
		return Service{}, errors.New("supervise: this runner cannot read what the supervisor answers")
	}
	if len(p.loaded) > 0 {
		argv := onSystemPaths(p.loaded)
		out, err := asker.Output(ctx, argv[0], argv[1:]...)
		if err != nil {
			return Service{Stopped: true}, nil
		}
		return launchdService(out), nil
	}
	argv := []string{tool("systemctl"), "show", "--property=ActiveState", "--property=MainPID",
		"--property=ExecMainStartTimestampMonotonic", serviceName(opts.Label)}
	out, err := asker.Output(ctx, argv[0], argv[1:]...)
	if err != nil {
		return Service{}, fmt.Errorf("supervise: asking systemd about %s: %w", opts.Label, err)
	}
	return systemdService(out)
}

// systemdService reads `systemctl show` for the three properties State asks.
func systemdService(shown string) (Service, error) {
	properties := map[string]string{}
	for _, line := range strings.Split(shown, "\n") {
		if key, value, ok := strings.Cut(strings.TrimSpace(line), "="); ok {
			properties[key] = value
		}
	}
	active, pid := properties["ActiveState"], properties["MainPID"]
	if active == "" {
		return Service{}, errors.New("supervise: systemd did not say what state the service is in")
	}
	switch active {
	case "inactive", "failed":
		return Service{Stopped: true}, nil
	case "active":
		if pid != "" && pid != "0" {
			return Service{Running: true, Instance: pid + "@" + properties["ExecMainStartTimestampMonotonic"]}, nil
		}
	}
	// Starting, stopping, or waiting to be started again.
	return Service{}, nil
}

// launchdService reads `launchctl print` of a loaded label: the job's own
// state and pid, which are the first of each on the page.
func launchdService(printed string) Service {
	var state, pid string
	for _, line := range strings.Split(printed, "\n") {
		key, value, ok := strings.Cut(strings.TrimSpace(line), " = ")
		switch {
		case !ok:
		case key == "state" && state == "":
			state = value
		case key == "pid" && pid == "":
			pid = value
		}
	}
	if state == "running" && pid != "" {
		return Service{Running: true, Instance: pid}
	}
	return Service{}
}

// Wedged says whether the supervisor holds the daemon's label as a job it can
// no longer spawn. Only launchd can say so; every other supervisor answers
// false. A Restart of a wedged label is what brings it back.
func Wedged(ctx context.Context, opts Options, runner Runner) bool {
	opts = opts.withDefaults()
	p, err := platformFor(opts)
	if err != nil || len(p.loaded) == 0 {
		return false
	}
	return probe(ctx, runner, onSystemPaths(p.loaded)) == loadedWedged
}

// CheckBinary says whether root may replace, and run, the binary at path
// where it stands. It is the rule Install holds the binary a root daemon runs
// to: a regular file and not a symlink, owned by root, writable by nobody
// else, in directories of which the same is true all the way up. A binary
// another account owns or can write is that account's to change between the
// moment root checks it and the moment root runs it.
func CheckBinary(path string) error {
	info, err := os.Lstat(path)
	if err != nil {
		return fmt.Errorf("supervise: reading %s: %w", path, err)
	}
	sys, ok := info.Sys().(*syscall.Stat_t)
	switch {
	case info.Mode()&fs.ModeSymlink != 0:
		return fmt.Errorf("%s: it is a symlink, which could be repointed", path)
	case !info.Mode().IsRegular():
		return fmt.Errorf("%s: it is not a regular file", path)
	case !ok:
		return fmt.Errorf("supervise: %s has no owner this machine reports", path)
	}
	chain, err := ancestry(filepath.Dir(path))
	if err != nil {
		return err
	}
	return trustedForRoot(append([]dirOwner{{path: path, uid: sys.Uid, mode: info.Mode()}}, chain...))
}

// RestartCommand is what a person types to restart the daemon by hand, for a
// message that has to leave them something to do. Empty where this machine
// has no supervisor.
func RestartCommand(opts Options) string {
	opts = opts.withDefaults()
	p, err := platformFor(opts)
	if err != nil {
		return ""
	}
	commands := make([]string, len(p.restart))
	for i, argv := range p.restart {
		commands[i] = "sudo " + strings.Join(argv, " ")
	}
	return strings.Join(commands, " && ")
}

// UnitRuns says whether the unit installed for label starts the binary at
// path. A unit names its binary with symlinks resolved, so path must be
// resolved too. No unit, or one this process cannot read, runs nothing.
func UnitRuns(goos, root, label, path string) bool {
	p, err := platformFor(Options{GOOS: goos, Root: root, Label: label})
	if err != nil {
		return false
	}
	text, err := os.ReadFile(p.unitPath)
	if err != nil {
		return false
	}
	// The same spelling the renderers give the first word of the command.
	if goos == "darwin" {
		return strings.Contains(string(text),
			"<key>ProgramArguments</key>\n\t<array>\n\t\t<string>"+escapeXML(path)+"</string>\n")
	}
	return strings.Contains(string(text), "\nExecStart="+quoteArg(path)+" ")
}
