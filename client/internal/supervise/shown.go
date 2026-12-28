package supervise

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"time"
)

// shownProperties is what systemd is asked about a unit, by the names
// `systemctl show` knows them by. Every one of them is a property of systemd
// 252, which RHEL 9 and Debian 12 have. An older systemd leaves out the ones
// it does not have, which are settings a unit under it cannot make.
var shownProperties = append([]string{
	"LoadState", "FragmentPath", "Names", "DropInPaths", "NeedDaemonReload", "ExecStart",
}, mountProperties...)

// mountProperties are the settings that change what a path leads to for the
// daemon: the directory it is started on is then not the directory by that
// path for anybody else.
var mountProperties = []string{
	"BindPaths", "BindReadOnlyPaths", "RootDirectory", "RootImage", "MountImages",
	"TemporaryFileSystem", "ExtensionImages", "ExtensionDirectories",
}

// showTimeout is how long systemd is given to answer a question.
const showTimeout = 5 * time.Second

// unprintable is what a systemctl before 240 prints for a property it has no
// way to write out, set or not: BindPaths, BindReadOnlyPaths and
// TemporaryFileSystem on systemd 239, which RHEL 8 has. It is no answer, so
// the property is asked for again as the bus has it (Options.Property).
const unprintable = "[unprintable]"

// show asks systemd about unit: Options.Show, or systemctl itself.
func (o Options) show(unit string) (string, error) {
	if o.Show != nil {
		return o.Show(unit, shownProperties)
	}
	return systemctlShow(unit, shownProperties)
}

// systemctlShow is what `systemctl show <unit> -p <properties>` prints. It
// asks the system's manager over its bus, which any account may do. No
// answer in showTimeout is an error, and so is anything but a clean exit.
func systemctlShow(unit string, properties []string) (string, error) {
	ctx, cancel := context.WithTimeout(context.Background(), showTimeout)
	defer cancel()
	cmd := exec.CommandContext(ctx, "systemctl", "show", "--no-pager", "-p", strings.Join(properties, ","), "--", unit)
	// A systemctl that outlives its deadline is not waited on for its pipes.
	cmd.WaitDelay = time.Second
	out, err := cmd.Output()
	if ctx.Err() != nil {
		return "", fmt.Errorf("`systemctl show %s` did not answer in %s", unit, showTimeout)
	}
	if err != nil {
		var exit *exec.ExitError
		if errors.As(err, &exit) && len(exit.Stderr) > 0 {
			return "", fmt.Errorf("`systemctl show %s`: %w: %s", unit, err, strings.TrimSpace(string(exit.Stderr)))
		}
		return "", fmt.Errorf("`systemctl show %s`: %w", unit, err)
	}
	return string(out), nil
}

// property asks systemd for one property of a service as the bus has it:
// Options.Property, or busctl itself.
func (o Options) property(unit, name string) (string, error) {
	if o.Property != nil {
		return o.Property(unit, name)
	}
	return busctlProperty(unit, name)
}

// busctlProperty is what `busctl get-property` prints for a property of the
// service: its type, and then its value, which for a list starts with how
// many it holds. Any account may ask.
func busctlProperty(unit, name string) (string, error) {
	ctx, cancel := context.WithTimeout(context.Background(), showTimeout)
	defer cancel()
	cmd := exec.CommandContext(ctx, "busctl", "--system", "get-property", "org.freedesktop.systemd1", unitObjectPath(unit), "org.freedesktop.systemd1.Service", name)
	cmd.WaitDelay = time.Second
	out, err := cmd.Output()
	if ctx.Err() != nil {
		return "", fmt.Errorf("`busctl get-property` of %s did not answer in %s", name, showTimeout)
	}
	if err != nil {
		var exit *exec.ExitError
		if errors.As(err, &exit) && len(exit.Stderr) > 0 {
			return "", fmt.Errorf("`busctl get-property` of %s: %w: %s", name, err, strings.TrimSpace(string(exit.Stderr)))
		}
		return "", fmt.Errorf("`busctl get-property` of %s: %w", name, err)
	}
	return string(out), nil
}

// unitObjectPath is the object systemd has a unit at on the bus: every byte
// of the name that is not a letter, or a digit after the first place, as an
// underscore and its two hex digits.
func unitObjectPath(unit string) string {
	var b strings.Builder
	b.WriteString("/org/freedesktop/systemd1/unit/")
	for i := 0; i < len(unit); i++ {
		c := unit[i]
		if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (i > 0 && c >= '0' && c <= '9') {
			b.WriteByte(c)
			continue
		}
		fmt.Fprintf(&b, "_%02x", c)
	}
	return b.String()
}

// emptyList reports whether what busctl printed is a list with nothing in
// it: a type that starts with `a`, and then `0`.
func emptyList(printed string) bool {
	fields := strings.Fields(printed)
	return len(fields) == 2 && strings.HasPrefix(fields[0], "a") && fields[1] == "0"
}

// loaded is what the file reader found, which systemd is then held to.
type loaded struct {
	// unit is the unit's name, and fragment the file it was read from.
	unit, fragment string
	// argv is the one command the file starts: the program, then its words.
	argv []string
	// dropIns are the drop-ins that were read and found to set no ExecStart.
	dropIns []string
}

// parseShown reads what `systemctl show -p` prints: a line for each
// property, `Name=value`, and one for each value of a property that has
// several commands. Anything else is not an answer.
func parseShown(text string) (map[string][]string, error) {
	shown := map[string][]string{}
	for _, line := range strings.Split(strings.TrimSuffix(text, "\n"), "\n") {
		name, value, ok := strings.Cut(line, "=")
		if !ok || !slices.Contains(shownProperties, name) {
			return nil, fmt.Errorf("systemd's answer has a line that is no property that was asked for: %q", line)
		}
		shown[name] = append(shown[name], value)
	}
	return shown, nil
}

// startTimes is the rest of what systemd prints of a command after the three
// things that are compared: when it last ran and how that ended.
var startTimes = regexp.MustCompile(`^start_time=\[[^\[\];]*\] ; stop_time=\[[^\[\];]*\] ; pid=[0-9]+ ; code=[^ ;]+ ; status=[^ ;]+$`)

// shownCommand is the start of what systemd prints for a command it runs as
// argv: the program by its path, then the words, argv[0] among them, with a
// space between. systemd keeps a `$` it will not expand as the `$$` it was
// written as, in every word but the program.
func shownCommand(argv []string) string {
	words := make([]string, len(argv))
	for i, word := range argv {
		if i > 0 {
			word = strings.ReplaceAll(word, "$", "$$")
		}
		words[i] = word
	}
	return "{ path=" + argv[0] + " ; argv[]=" + strings.Join(words, " ") + " ; ignore_errors=no ; "
}

// agrees is nil when what systemd says it has loaded is what the file reader
// read, and an error that says what differs when it is not. See
// systemdUnitStateDir for what is held to what, and why a difference is a
// refusal whichever of the two is right.
//
// typed asks for one property again as the bus has it, which is how a
// property that systemctl could not print is read.
func agrees(answer string, want loaded, typed func(property string) (string, error)) error {
	shown, err := parseShown(answer)
	if err != nil {
		return err
	}
	// one is the single value of a property that has one.
	one := func(name string) (string, error) {
		if values := shown[name]; len(values) != 1 {
			return "", fmt.Errorf("systemd's answer has %s %d times, and it is asked for once", name, len(values))
		}
		return shown[name][0], nil
	}

	state, err := one("LoadState")
	if err != nil {
		return err
	}
	if state != "loaded" {
		return fmt.Errorf("systemd has not loaded the unit as a service it can start (its LoadState is %q)", state)
	}
	fragment, err := one("FragmentPath")
	if err != nil {
		return err
	}
	if fragment != want.fragment {
		return fmt.Errorf("systemd runs the unit from %s", fragment)
	}
	names, err := one("Names")
	if err != nil {
		return err
	}
	if names != want.unit {
		return fmt.Errorf("systemd knows the unit by more names than its own (%s), and reads the drop-ins of each", names)
	}
	// Absent from an answer that has everything else: a systemd from before
	// the property, which is never one that holds something stale.
	if stale := shown["NeedDaemonReload"]; len(stale) > 1 || (len(stale) == 1 && stale[0] != "no") {
		return errors.New("the unit or one of its drop-ins has changed on disk since systemd loaded it. Run `systemctl daemon-reload` as root, and try again")
	}

	commands := shown["ExecStart"]
	if len(commands) != 1 {
		return fmt.Errorf("systemd has %d commands for ExecStart, and the unit sets one", len(commands))
	}
	rest, ok := strings.CutPrefix(commands[0], shownCommand(want.argv))
	if rest, closed := strings.CutSuffix(rest, " }"); !ok || !closed || !startTimes.MatchString(rest) {
		return fmt.Errorf("systemd starts the service with another command than the unit's: %s", commands[0])
	}

	for _, name := range mountProperties {
		values, asked := shown[name]
		if !asked {
			// A systemd that has no such setting.
			continue
		}
		if len(values) == 1 && values[0] == unprintable {
			printed, err := typed(name)
			if err != nil {
				return fmt.Errorf("this systemd does not print what %s is set to, and it could not be asked another way: %w", name, err)
			}
			if !emptyList(printed) {
				return fmt.Errorf("the service is started with %s set (%s), which changes what a path leads to for the daemon", name, strings.TrimSpace(printed))
			}
			continue
		}
		if len(values) != 1 || values[0] != "" {
			return fmt.Errorf("the service is started with %s=%s, which changes what a path leads to for the daemon", name, strings.Join(values, " "))
		}
	}

	dropIns, err := one("DropInPaths")
	if err != nil {
		return err
	}
	for _, path := range strings.Fields(dropIns) {
		if !slices.Contains(want.dropIns, path) {
			return fmt.Errorf("systemd reads a drop-in for the unit that was not read here: %s", path)
		}
	}
	return nil
}

// NoUnitElsewhere is nil when the machine has no unit by this product's name
// other than the one `install` writes, and an error that says where one is
// when it has.
//
// UnitInstalled looks in one place, /etc/systemd/system, which is where
// install puts the unit. systemd looks in a dozen (unitLoadPath). A unit by
// the same name in any of the others is one systemd runs and this program
// did not write, so what directory it runs cannot be read, and `systemctl
// disable --now` would stop it all the same. So a caller that found no unit
// installed asks this before it concludes that the machine has no service.
//
// The files are looked for, and then systemd is asked whether it knows the
// name, which covers a unit made at run time with no file anywhere. A
// machine that was not started by systemd has nothing to ask: there the
// files are the whole of it. macOS has one place, and nothing to add.
func NoUnitElsewhere(opts Options) error {
	o := opts.withDefaults()
	p, err := platformFor(o)
	if err != nil || o.GOOS != "linux" {
		return nil
	}
	unit := filepath.Base(p.unitPath)
	elsewhere := func(where string) error {
		return fmt.Errorf("a unit named %s is at %s, where `%s install` does not put one. It is not one this program wrote, so the state directory it runs on cannot be read from it", unit, where, o.Product.Resolve().Name)
	}
	for _, base := range unitLoadPath {
		path := filepath.Join(o.Root, base, unit)
		if path == p.unitPath {
			continue
		}
		if _, err := os.Lstat(path); err == nil {
			return elsewhere(path)
		}
	}
	if _, err := os.Stat(filepath.Join(o.Root, "/run/systemd/system")); err != nil {
		// Not started by systemd (sd_booted(3)), so nothing is loaded.
		return nil
	}
	answer, err := o.show(unit)
	if err != nil {
		return fmt.Errorf("no unit named %s is installed, and systemd could not be asked whether it has one loaded from somewhere else: %w", unit, err)
	}
	shown, err := parseShown(answer)
	if err != nil {
		return fmt.Errorf("no unit named %s is installed, and whether systemd has one loaded from somewhere else cannot be told: %w", unit, err)
	}
	state, fragment := shown["LoadState"], shown["FragmentPath"]
	if len(state) != 1 || len(fragment) != 1 {
		return fmt.Errorf("no unit named %s is installed, and whether systemd has one loaded from somewhere else cannot be told: its answer has no one LoadState and FragmentPath", unit)
	}
	if state[0] == "not-found" && fragment[0] == "" {
		return nil
	}
	if fragment[0] == "" {
		return elsewhere("no file: systemd has it loaded (" + state[0] + ")")
	}
	return elsewhere(fragment[0])
}
