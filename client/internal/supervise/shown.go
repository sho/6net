package supervise

import (
	"context"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/sho/6net/client/internal/terminal"
)

// shownProperties is what systemd is asked about a unit, by the names
// `systemctl show` knows them by. Every one of them is a property of systemd
// 252, which RHEL 9 and Debian 12 have. An older systemd leaves out the ones
// it does not have, which are settings a unit under it cannot make.
var shownProperties = slices.Concat([]string{
	"LoadState", "FragmentPath", "Names", "DropInPaths", "NeedDaemonReload", "ExecStart",
}, mountProperties, []string{"DynamicUser", "PAMName", "InaccessiblePaths"}, ownPlaces.names())

// What follows is every setting of systemd 239 and 252 that gives the daemon
// another directory than the one its path names for everybody else, or none
// at all. The directory read from the unit is the daemon's only when none of
// them applies to it. They are in three kinds.
//
// mountProperties put something else at a path the unit chooses, or change
// the root every path starts from. Which paths is theirs to say, in a syntax
// of sources, destinations and options, so they are not read: any of them set
// at all is a refusal.
var mountProperties = []string{
	"BindPaths", "BindReadOnlyPaths", "RootDirectory", "RootImage", "MountImages",
	"TemporaryFileSystem", "ExtensionImages", "ExtensionDirectories",
}

// ownPlaces are the settings that give the service places of its own at
// paths systemd fixes, and leave every other path alone. Each is a refusal
// when it is on and the state directory is at or under one of its places:
// the place as it is named, and the place it leads to when it is a symbolic
// link, which is where systemd puts the mount (loaded.under).
//
//   - PrivateTmp: a /tmp and a /var/tmp that nobody else sees. `install`
//     writes it for every directory but one that is in them.
//   - ProtectHome: `yes` leaves /home, /root and /run/user empty and
//     unreachable, and `tmpfs` puts an empty file system over each.
//     `read-only` is the same directories, which the daemon then cannot
//     write in: that is a service that does not work, not one that keeps its
//     identity somewhere else, so it is not a disagreement.
//   - PrivateDevices: a /dev with only the pseudo-devices in it.
//   - ProtectKernelModules: /usr/lib/modules, and /lib/modules which leads
//     to it, unreachable.
//   - LogNamespace (systemd 245 and later): another journal's sockets over
//     /run/systemd/journal.
//
// A value that is not known to be off is taken as on.
var ownPlaces = places{
	{name: "PrivateTmp", off: []string{"no"}, at: privateTmp, fix: ". `install` run again, as root, with this state directory writes the unit without PrivateTmp; a daemon that runs as root is installed on no directory in a place everybody can write, so for that one copy the directory elsewhere and name the copy"},
	{name: "ProtectHome", off: []string{"no", "read-only"}, at: []string{"/home", "/root", "/run/user"}},
	{name: "PrivateDevices", off: []string{"no"}, at: []string{"/dev"}},
	{name: "ProtectKernelModules", off: []string{"no"}, at: []string{"/usr/lib/modules", "/lib/modules"}},
	{name: "LogNamespace", off: []string{""}, at: []string{"/run/systemd/journal"}},
}

// The third kind is read one by one in agrees: DynamicUser, which implies
// PrivateTmp and more and moves the service's own directories under
// /var/lib/private, and which `install` never writes, so it is a refusal
// whenever it is on; PAMName, which opens a PAM session whose modules may
// give the service directories of its own (pam_namespace does, for /tmp and
// for home directories), a refusal whenever it is set; and InaccessiblePaths,
// which is a list of paths and a refusal when one of them is the state
// directory or above it.
//
// credentialsPlace is one more, which systemd cannot be asked about: the
// directory of a unit's credentials (LoadCredential, SetCredential and their
// encrypted forms, systemd 247 and later) is mounted there for a unit that
// has any, and `systemctl show` prints `[unprintable]` for all four, set or
// not. Nothing keeps a state directory there, so one that is there is
// refused without asking.
//
// And what is left out, with why, so that it is argued once:
//
//   - ProtectSystem, ReadOnlyPaths, ReadWritePaths, ProtectKernelTunables,
//     ProtectControlGroups, NoExecPaths, ExecPaths and RestrictFileSystems
//     change how a directory may be used and not which directory it is.
//   - StateDirectory, CacheDirectory, LogsDirectory, ConfigurationDirectory
//     and RuntimeDirectory make and own a directory at a fixed path, and
//     without DynamicUser it is that directory. (RuntimeDirectory is removed
//     when the service stops. A state directory under /run does not outlive
//     a restart of the machine either.)
//   - PrivateMounts and MountFlags decide whether the service's mounts are
//     seen outside it, and make none. JoinsNamespaceOf shares another unit's
//     private /tmp, which is PrivateTmp being on.
//   - PrivateUsers, PrivateNetwork, PrivateIPC, ProtectHostname, ProtectClock
//     and ProtectKernelLogs change accounts, the network, queues, names and
//     device nodes: no directory a state directory can be.
//   - ProtectProc, ProcSubset and MountAPIVFS are about /proc, /sys and /dev
//     under another root, where no state directory can be made.
//   - An ExecStartPre that mounts something does it for itself: each command
//     of a unit is given its own view, and ExecStart does not see it.
const credentialsPlace = "/run/credentials"

// privateTmp is what PrivateTmp gives a service its own of.
var privateTmp = []string{"/tmp", "/var/tmp"}

// place is one setting of ownPlaces: its name, the values it is off at, the
// paths it changes when it is on, and what to do about it where there is
// something to do.
type place struct {
	name string
	off  []string
	at   []string
	fix  string
}

type places []place

func (p places) names() []string {
	names := make([]string, len(p))
	for i, place := range p {
		names[i] = place.name
	}
	return names
}

// within reports whether path is dir or under it, by the names in each and
// not by their letters: /tmpfoo is not within /tmp. Both are plain paths.
func within(path, dir string) bool {
	return dir == "/" || path == dir || strings.HasPrefix(path, dir+"/")
}

// shownPaths are the paths `systemctl show` printed for a setting that is a
// list of them: words with a space between, one that has a space in it in
// double quotes, and each perhaps after the `-` and `+` a unit may write
// before a path. A list that cannot be read for certain, as one with an
// escape in it or with the `[unprintable]` systemd 239 prints for a path with
// a space, is an error.
func shownPaths(value string) ([]string, error) {
	var paths []string
	for rest := strings.TrimLeft(value, " "); rest != ""; rest = strings.TrimLeft(rest, " ") {
		var word string
		if quoted, ok := strings.CutPrefix(rest, `"`); ok {
			end := strings.IndexByte(quoted, '"')
			if end < 0 {
				return nil, errors.New("a quote that does not close")
			}
			word, rest = quoted[:end], quoted[end+1:]
			if rest != "" && rest[0] != ' ' {
				return nil, errors.New("a quote that ends inside a word")
			}
		} else if end := strings.IndexByte(rest, ' '); end >= 0 {
			word, rest = rest[:end], rest[end:]
		} else {
			word, rest = rest, ""
		}
		word = strings.TrimLeft(word, "-+")
		if strings.ContainsAny(word, "\\\"") || !filepath.IsAbs(word) {
			return nil, fmt.Errorf("%q is not a path that can be read for certain", word)
		}
		paths = append(paths, filepath.Clean(word))
	}
	return paths, nil
}

// asFound is dir as the system finds it: with every symbolic link in it
// followed, as far as the path exists, and what is not there yet left as it
// is written. A state directory that is reached through a link is in the
// place the link leads to.
func asFound(dir string) string {
	rest := ""
	for path := dir; ; path = filepath.Dir(path) {
		if found, err := filepath.EvalSymlinks(path); err == nil {
			return filepath.Join(found, rest)
		}
		if path == filepath.Dir(path) {
			return dir
		}
		rest = filepath.Join(filepath.Base(path), rest)
	}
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
	return o.ask(unit, shownProperties)
}

// ask asks systemd for properties of a unit: Options.Show, or systemctl itself.
func (o Options) ask(unit string, properties []string) (string, error) {
	if o.Show != nil {
		return o.Show(unit, properties)
	}
	if err := o.onThisMachine(); err != nil {
		return "", err
	}
	return systemctlShow(unit, properties)
}

// onThisMachine is an error for a root that is not the machine's own. The
// systemd that can be asked is the one that runs this machine, and what it
// says is about the units under /: of a tree somewhere else (an image being
// made, a test) it knows nothing, and is not asked.
func (o Options) onThisMachine() error {
	// No root named is the machine's own, as it is everywhere else.
	if o.Root != "" && filepath.Clean(o.Root) != "/" {
		return fmt.Errorf("the units are under %s and not under /, and the systemd that can be asked runs this machine", o.Root)
	}
	return nil
}

// systemctlShow is what `systemctl show <unit> -p <properties>` prints. It
// asks the system's manager over its bus, which any account may do. No
// answer in showTimeout is an error, and so is anything but a clean exit.
//
// systemctl, and busctl below, are run from the system's own directories
// (tool) and not found through PATH: what they answer decides whether a
// service is stopped, and the account that asks may be root with a PATH it
// did not choose.
func systemctlShow(unit string, properties []string) (string, error) {
	ctx, cancel := context.WithTimeout(context.Background(), showTimeout)
	defer cancel()
	path, err := findTool("systemctl")
	if err != nil {
		return "", err
	}
	cmd := exec.CommandContext(ctx, path, "show", "--no-pager", "-p", strings.Join(properties, ","), "--", unit)
	cmd.Env = toolEnv()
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
	if err := o.onThisMachine(); err != nil {
		return "", err
	}
	return busctlProperty(unit, name)
}

// busctlProperty is what `busctl get-property` prints for a property of the
// service: its type, and then its value, which for a list starts with how
// many it holds. Any account may ask.
func busctlProperty(unit, name string) (string, error) {
	ctx, cancel := context.WithTimeout(context.Background(), showTimeout)
	defer cancel()
	path, err := findTool("busctl")
	if err != nil {
		return "", err
	}
	cmd := exec.CommandContext(ctx, path, "--system", "get-property", "org.freedesktop.systemd1", unitObjectPath(unit), "org.freedesktop.systemd1.Service", name)
	cmd.Env = toolEnv()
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
	// dir is the state directory the command names, a plain path, and found
	// is the same as the system finds it (asFound). The two differ where the
	// path goes through a symbolic link.
	dir, found string
	// follow is where the system finds a place a setting names, nil for
	// asFound. systemd mounts over the place a path leads to: with /home a
	// link to /var/home, as it is on an ostree system, ProtectHome hides
	// /var/home, and a state directory there is named by no path that
	// starts with /home.
	follow func(place string) string
}

// under reports whether dir is at or under place, as the place is named or
// as the system finds it, and says which of the two it was.
func (l loaded) under(dir, place string) (at string, is bool) {
	if within(dir, place) {
		return place, true
	}
	follow := l.follow
	if follow == nil {
		follow = asFound
	}
	if found := follow(place); found != place && within(dir, found) {
		return found, true
	}
	return "", false
}

// ledTo is how a place is written in a refusal: by its name, and where that
// leads when it is a link to somewhere else.
func ledTo(place, at string) string {
	if at == place {
		return place
	}
	return place + " (which leads to " + at + ")"
}

// dirs are the paths the state directory is at: as it is named, and as it is
// found where that is somewhere else.
func (l loaded) dirs() []string {
	if l.found == "" || l.found == l.dir {
		return []string{l.dir}
	}
	return []string{l.dir, l.found}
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
		// A newer systemd (252 and 257) goes on saying so, however often it
		// reads its units, of one with a drop-in whose reading ended at a
		// heading that does not end. An older one (239) says it of a change
		// alone, and the heading is ended for either.
		if path, line := unendedHeading(want.dropIns); path != "" {
			return fmt.Errorf("its drop-in %s has a section heading that does not end, on line %d: systemd reads the file no further, and may say that the unit has changed on disk for as long as the heading is there, whatever it is told to read again. End the heading with `]`, or remove the drop-in, run `systemctl daemon-reload` as root, and try again", terminal.Text(path), line)
		}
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

	// The settings that leave most paths alone. One that is not in the
	// answer is one this systemd does not have.
	if values, asked := shown["DynamicUser"]; asked && (len(values) != 1 || values[0] != "no") {
		return fmt.Errorf("the service is started with DynamicUser=%s, which gives it a user and directories of its own", strings.Join(values, " "))
	}
	if values, asked := shown["PAMName"]; asked && (len(values) != 1 || values[0] != "") {
		return fmt.Errorf("the service is started with PAMName=%s, and what a PAM session's modules do with the service's directories cannot be told from here", strings.Join(values, " "))
	}
	for _, dir := range want.dirs() {
		at := "the state directory, " + want.dir
		if dir != want.dir {
			at += ", which is " + dir + " once its symbolic links are followed"
		}
		for _, place := range ownPlaces {
			values, asked := shown[place.name]
			if !asked || (len(values) == 1 && slices.Contains(place.off, values[0])) {
				continue
			}
			for _, changed := range place.at {
				if found, is := want.under(dir, changed); is {
					return fmt.Errorf("the service is started with %s=%s, which gives it a %s of its own: %s, is another directory for the daemon than for anybody else%s", place.name, strings.Join(values, " "), ledTo(changed, found), at, place.fix)
				}
			}
		}
		if values, asked := shown["InaccessiblePaths"]; asked {
			if len(values) != 1 {
				return fmt.Errorf("systemd's answer has InaccessiblePaths %d times, and it is asked for once", len(values))
			}
			hidden, err := shownPaths(values[0])
			if err != nil {
				return fmt.Errorf("the service is started with InaccessiblePaths=%s, and what that hides cannot be told: %w", values[0], err)
			}
			for _, path := range hidden {
				if found, is := want.under(dir, path); is {
					return fmt.Errorf("the service is started with InaccessiblePaths=%s, which hides %s from the daemon: %s, is not there for it", values[0], ledTo(path, found), at)
				}
			}
		}
		if found, is := want.under(dir, credentialsPlace); is {
			return fmt.Errorf("%s is where systemd mounts a unit's credentials (LoadCredential, SetCredential), and it does not say whether this unit has any: %s, may be another directory for the daemon", ledTo(credentialsPlace, found), at)
		}
	}

	dropIns, err := one("DropInPaths")
	if err != nil {
		return err
	}
	return allRead(dropIns, want.dropIns)
}

// NoUnitElsewhere is nil when the machine has no unit by this product's name
// other than the one `install` writes, and an error that says where one is
// when it has.
//
// UnitInstalled looks in one place, /etc/systemd/system, which is where
// install puts the unit. systemd looks in a dozen (unitLoadPath). A unit by
// the same name in any of the others is one systemd runs and this program
// did not write, so what directory it runs cannot be read, and `systemctl
// stop` would stop it all the same. So a caller that found no unit
// installed asks this before it concludes that the machine has no service.
//
// The files are looked for, and then systemd is asked whether it knows the
// name, which covers a unit made at run time with no file anywhere. A
// machine that was not started by systemd has nothing to ask: there the
// files are the whole of it. macOS has one place, and nothing to add.
//
// One thing systemd may still know the name by is not a unit from somewhere
// else: the unit `install` wrote, after its file was removed. systemd keeps
// what it loaded until it is told to read its units again, and keeps a unit
// that failed for longer than that, so a service whose daemon had stopped
// with an error (a device that was refused or revoked does) is still there,
// loaded from a file that is gone, when an uninstall that removed the file
// did not get as far as the reload, or was a client from before it made one.
// That is this program's own leftover, and no service: nil, as long as
// nothing of it is running (leftover).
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
	if !o.booted() {
		// Not started by systemd, so nothing is loaded.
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
		// No unit, and systemd has none loaded. It may run one all the same:
		// a unit whose file was taken away and whose units were then read
		// again is not-found from that moment, and its daemon runs on.
		return o.stillRuns(unit, "a unit whose file is gone")
	}
	if fragment[0] == "" {
		return elsewhere("no file: systemd has it loaded (" + state[0] + ")")
	}
	if fragment[0] == p.unitPath {
		return o.leftover(unit, p.unitPath)
	}
	return elsewhere(fragment[0])
}

// leftover is nil when what systemd still holds of a unit whose file,
// unitPath, has been removed is only its memory of it: no process, and
// nothing on its way to starting one. It is an error that says what to do
// when the service is still running, or about to: the file that said which
// directory it runs is gone, so nothing here can say whose daemon that is.
func (o Options) leftover(unit, unitPath string) error {
	if _, err := os.Lstat(unitPath); !errors.Is(err, fs.ErrNotExist) {
		// It was not there a moment ago, and the question was asked because
		// it was not.
		return fmt.Errorf("the unit %s appeared while it was being asked about. Run this again", unitPath)
	}
	return o.stillRuns(unit, "a unit it loaded from "+unitPath+", which has been removed")
}

// stillRuns is nil when a service that has no unit file has no process
// either, and nothing on its way to starting one. One that runs, from, is
// an error that says how to stop it: nothing says which state directory it
// runs on, and `systemctl stop` would stop it by its name whatever
// that is.
func (o Options) stillRuns(unit, from string) error {
	active, pid, err := o.running(unit)
	if err != nil {
		return fmt.Errorf("no unit file for %s is installed (systemd may know the service from %s), and systemd could not be asked whether it still runs a service by that name: %w", unit, from, err)
	}
	if pid == 0 && (active == "inactive" || active == "failed") {
		return nil
	}
	return fmt.Errorf("systemd still runs the service %s (it is %s) from %s, so the state directory that service runs on cannot be read. Stop it with `systemctl stop %s`, as root, and run this again", unit, active, from, unit)
}

// booted reports whether systemd started this machine and can be asked
// about its units, which is whether /run/systemd/system is there
// (sd_booted(3)). It is not in a container that has another program as its
// first, in a chroot, or in a rescue shell.
func (o Options) booted() bool {
	if o.Booted != nil {
		return o.Booted()
	}
	_, err := os.Stat(filepath.Join(o.Root, "/run/systemd/system"))
	return err == nil
}

// runningProperties is the second thing systemd is asked about a unit: what
// state the service is in, which process is its daemon, 0 for none, and which
// job it has for the unit that is not done. It names no Job where there is none.
var runningProperties = []string{"ActiveState", "MainPID", "Job"}

// queued is running's word for a service that is inactive, or has failed, and that
// systemd has a job for: one that is being restarted, or is started once what it waits
// for is there. It is on its way to a daemon.
const queued = "queued"

// running asks systemd whether the service has a daemon now: its ActiveState, or queued,
// and its MainPID.
func (o Options) running(unit string) (active string, pid int, err error) {
	answer, err := o.ask(unit, runningProperties)
	if err != nil {
		return "", 0, err
	}
	values := map[string][]string{}
	for _, line := range strings.Split(strings.TrimSuffix(answer, "\n"), "\n") {
		name, value, ok := strings.Cut(line, "=")
		if !ok || !slices.Contains(runningProperties, name) {
			return "", 0, fmt.Errorf("systemd's answer has a line that is no property that was asked for: %q", line)
		}
		values[name] = append(values[name], value)
	}
	for _, name := range runningProperties[:2] {
		if len(values[name]) != 1 {
			return "", 0, fmt.Errorf("systemd's answer has %s %d times, and it is asked for once", name, len(values[name]))
		}
	}
	pid, err = strconv.Atoi(values["MainPID"][0])
	if err != nil || pid < 0 {
		return "", 0, fmt.Errorf("systemd's answer has a MainPID that is no process: %q", values["MainPID"][0])
	}
	active = values["ActiveState"][0]
	if job := strings.Join(values["Job"], " "); (active == "inactive" || active == "failed") && job != "" && job != "0" {
		active = queued
	}
	return active, pid, nil
}

// programWait is how long a process of the service that does not run the
// daemon's program yet is given to start it, and programStep how long it is
// left between two looks. A test shortens them.
var programWait, programStep = 5 * time.Second, 20 * time.Millisecond

// errProgramNotStarted is a process that systemd made for the service and
// that has not started the daemon's program in all of programWait.
var errProgramNotStarted = errors.New("systemd has made the process and has not started the daemon's program in it yet. Run this again")

// errNoCommandLine is a process whose command line is empty.
var errNoCommandLine = errors.New("it has no command line, as a process that has just ended has none")

// process is the command line the service's process was started with, as its
// words: Options.Process, or /proc.
//
// systemd names a process as the service's from the moment it is made, which
// is before the daemon's program is started in it, and `systemctl restart`
// returns in between. Until then the command line is systemd's own
// (notStarted) and says nothing of the daemon, so it is read again, for
// programWait, or until ctx ends, which is then the error (its cause).
func (o Options) process(ctx context.Context, pid int) ([]string, error) {
	read, manager := o.Process, managerCommand
	if read == nil {
		read = func(pid int) ([]string, error) { return commandLine(pid, os.ReadFile, o.root(), othersHidden) }
	}
	for deadline := time.Now().Add(programWait); ; {
		argv, err := read(pid)
		switch {
		case err == nil && !notStarted(argv, manager()):
			return argv, nil
		case err == nil:
			err = errProgramNotStarted
		case !errors.Is(err, errNoCommandLine):
			return nil, err
		}
		if !time.Now().Before(deadline) {
			return nil, err
		}
		select {
		case <-ctx.Done():
			return nil, context.Cause(ctx)
		case <-time.After(programStep):
		}
	}
}

// managerCommand is the command line of the machine's first process, and nil
// where it cannot be read. A test sets it.
var managerCommand = func() []string {
	argv, err := commandLine(1, os.ReadFile, true, nil)
	if err != nil {
		return nil
	}
	return argv
}

// notStarted reports whether a command line is one that a process of a
// service has before the service's program is started in it. That is, in
// turn: the manager's own, whose child the process is; on a newer systemd
// (257) that of systemd-executor, which sets the process up; and the
// program's name in brackets, written over the command line that was there:
// cut short where that one was shorter, and with what is left of it after.
// A unit starts a program by its whole path, so no daemon's command line
// begins with a bracket.
func notStarted(argv, manager []string) bool {
	if len(argv) == 0 {
		return false
	}
	if len(manager) > 0 && slices.Equal(argv, manager) {
		return true
	}
	if filepath.Base(argv[0]) == "systemd-executor" {
		return true
	}
	return strings.HasPrefix(argv[0], "(")
}

// commandLine reads a process's command line from /proc by way of read, and
// says of one that could not be read whether it is this account that may
// not (errProcessHidden).
func commandLine(pid int, read func(string) ([]byte, error), root bool, othersHidden func() bool) ([]string, error) {
	raw, err := read(fmt.Sprintf("/proc/%d/cmdline", pid))
	if err != nil {
		if hiddenFrom(err, root, othersHidden) {
			return nil, fmt.Errorf("%w: %w", errProcessHidden, err)
		}
		return nil, err
	}
	if len(raw) == 0 {
		return nil, errNoCommandLine
	}
	return strings.Split(strings.TrimSuffix(string(raw), "\x00"), "\x00"), nil
}

// startedAsLoaded is nil when the daemon that is running, if one is, was
// started with the command systemd has loaded, which agrees has just held to
// the unit's file.
//
// What systemd has loaded is what it starts the service with next time. A
// unit that was written again and loaded, with the service never restarted,
// is loaded for one directory while the daemon that is still running was
// started on another: stopping "the service" then stops that daemon, whose
// directory nothing here was asked about. So when the service has a main
// process, its command line is read and must be the unit's, word for word. A
// process that cannot be read is a refusal, and so is a service systemd
// calls active and names no process for.
//
// It is a refusal for every directory, the one the daemon is running on
// among them: which of the two the service "runs" has no answer that is safe
// to act on, since stopping it stops the one and removing its unit removes
// the other. Restarted or stopped, the service is what its unit says again.
//
// With no process there is nothing to compare: a service that is stopped or
// has failed, one between two starts (Restart=on-failure waits two seconds
// with none), or one running only its ExecStopPost.
func (o Options) startedAsLoaded(unit string, want command) error {
	active, pid, err := o.running(unit)
	if err != nil {
		return fmt.Errorf("systemd could not be asked whether the service is running: %w", err)
	}
	if pid == 0 {
		switch active {
		case "inactive", "failed", "activating", "deactivating":
			return nil
		}
		return fmt.Errorf("systemd says the service is %s and names no process as its daemon, so what is running cannot be held to the unit", active)
	}
	name := strings.TrimSuffix(unit, ".service")
	// UnitStateDir and RunsStateDir are given no context: the wait is their
	// caller's to sit out.
	argv, err := o.process(context.Background(), pid)
	if errors.Is(err, errProcessHidden) {
		return fmt.Errorf("the service is running (process %d), and this account may not read that process on this machine, so the daemon cannot be held to the unit: /proc is mounted so that an account sees only its own processes (hidepid). Stop the service first (`systemctl stop %s`, as root) and run this again, or run this as root where the state directory is root's (%w)", pid, name, err)
	}
	if err != nil {
		return fmt.Errorf("the service is running (process %d), and the command it was started with cannot be read, so it cannot be held to the unit: %w", pid, err)
	}
	restart := restartAdvice(name)
	if slices.Equal(argv, want.argv()) {
		return o.seesAsNamed(pid, want.dir, name)
	}
	if dir, err := stateDirOf(argv); err == nil && dir != want.dir {
		return fmt.Errorf("the unit names the state directory %s, and the daemon that is running (process %d) was started on %s: the unit was changed and loaded after that daemon was started, and the service was not restarted. %s", want.dir, pid, dir, restart)
	}
	return fmt.Errorf("the unit starts the daemon on %s, and the daemon that is running (process %d) was started with another command (%s): the unit was changed and loaded after that daemon was started, and the service was not restarted. %s", want.dir, pid, strings.Join(argv, " "), restart)
}

// errProcessHidden is a process this account may not look at: one of another
// account's, on a machine whose /proc shows an account only its own
// (hidepid).
var errProcessHidden = errors.New("the process is hidden from this account")

// hiddenFrom reports whether err, from reading another account's process, is
// this account not being let to: a refusal by name (hidepid=1 shows the
// process and refuses what is in it), or no such process on a machine that
// shows an account none but its own (hidepid=2, where the answer is "no such
// file"). Root is refused nothing, so for root it is the process that is
// gone.
func hiddenFrom(err error, root bool, othersHidden func() bool) bool {
	return !root && (errors.Is(err, fs.ErrPermission) || othersHidden())
}

// othersHidden reports whether this account sees no process but its own in
// /proc, which is so when the first process, which is always there and is
// never an ordinary account's, is not.
func othersHidden() bool {
	_, err := os.Stat("/proc/1")
	return errors.Is(err, fs.ErrNotExist)
}

// seen is the state directory as the daemon finds it by that name:
// Options.Seen, or the directory under the root the process has
// (/proc/<pid>/root), which is the file system as that process sees it, with
// whatever systemd mounted for it alone. The name is followed inside that
// root, link by link (followUnder): a link in it whose target is absolute
// leads, for the daemon, to that path in the daemon's file system, and not
// to the one in this command's.
func (o Options) seen(pid int, dir string) (os.FileInfo, error) {
	if o.Seen != nil {
		return o.Seen(pid, dir)
	}
	return seenUnder(fmt.Sprintf("/proc/%d/root", pid), dir)
}

// seenUnder is what dir is for a process whose root directory is root: what
// the walk inside that root ends on, looked at through the walk's own open
// descriptor and not by a path, so that there is one walk and no second by
// the system (followUnder). A root that cannot be opened is an unseenError.
func seenUnder(root, dir string) (os.FileInfo, error) {
	in, err := os.Open(root)
	if err != nil {
		return nil, &unseenError{err}
	}
	defer in.Close()
	_, led, err := followUnder(in, dir)
	if err != nil {
		return nil, err
	}
	defer led.Close()
	return led.Stat()
}

// apart is the first place inside the state directory where the daemon has
// something else than is found here, under a mount or at the end of a link:
// Options.Apart, or what /proc says of both (apartFor). With Options.Seen standing in for /proc and no
// Options.Apart there is nothing to ask, and nothing is apart.
func (o Options) apart(pid int, dir string) (difference, error) {
	if o.Apart != nil {
		place, err := o.Apart(pid, dir)
		return difference{place: place}, err
	}
	if o.Seen != nil {
		return difference{}, nil
	}
	return apartFor(pid, dir)
}

// unseenError is a process whose root could not be looked at, as opposed to
// a directory that is not there under it.
type unseenError struct{ err error }

func (e *unseenError) Error() string { return e.err.Error() }
func (e *unseenError) Unwrap() error { return e.err }

// seesAsNamed is nil when the state directory the unit names is, for the
// daemon that is running, the directory that name leads to for this command.
//
// The command line says which name the daemon was started on, and systemd
// may have put another directory under that name for the daemon alone: a
// BindPaths over it, a private /tmp around it. What is loaded now says
// nothing of that when the setting was taken out of the unit and loaded
// while the service ran on: the unit reads as an ordinary one, the command
// line is the unit's, and the daemon is still on the other directory. So the
// directory is looked at from where the daemon stands, and must be the one
// (by device and inode) this command finds by the name. One that is not is a
// refusal for every directory, as a command line that differs is.
//
// Only root, or the daemon's own account, may look at a process's root, and
// only root can stop or remove the service, which is the harm in getting
// this wrong. So where the process cannot be looked at for want of
// permission and this is not root, nothing is compared: what such an account
// goes on to do is withdraw a directory of its own, which it must first take
// (state.Exclusive), and a daemon running on that directory holds it. For
// root, a process that cannot be looked at is not knowing, and a refusal.
func (o Options) seesAsNamed(pid int, dir, name string) error {
	restart := restartAdvice(name)
	seen, seenErr := o.seen(pid, dir)
	var unseen *unseenError
	if errors.As(seenErr, &unseen) {
		if !o.root() && errors.Is(seenErr, fs.ErrPermission) {
			return nil
		}
		return fmt.Errorf("the service is running (process %d), and the state directory cannot be looked at as that process sees it, so whether it is the directory %s names here cannot be told: %w. Run this again; %s", pid, dir, seenErr, lowerFirst(restart))
	}
	named, namedErr := os.Stat(dir)
	switch {
	case errors.Is(seenErr, errProcLink):
		// A name that goes through a link in /proc, which leads the daemon
		// somewhere of its own that cannot be read from here. No restart
		// changes where such a name leads.
		return fmt.Errorf("the service is running (process %d), and the unit names the state directory %s by a path that cannot be followed as that process follows it, so whether it is the directory that name leads to here cannot be told: %w. A restart does not change that. Stop the service (`systemctl stop %s`, as root) and run this again, or install the service on a path that goes through nothing in /proc", pid, dir, seenErr, name)
	case seenErr != nil && !errors.Is(seenErr, fs.ErrNotExist):
		// A name that could not be followed as the daemon follows it: a
		// loop, a link that could not be read. Where it leads is not known.
		return fmt.Errorf("the service is running (process %d), and the state directory %s cannot be looked at as that process sees it, so whether it is the directory that name leads to here cannot be told: %w. %s", pid, dir, seenErr, restart)
	case namedErr != nil && !errors.Is(namedErr, fs.ErrNotExist):
		return fmt.Errorf("the service is running (process %d), and the state directory %s cannot be looked at: %w", pid, dir, namedErr)
	case seenErr != nil && namedErr != nil:
		// There for neither.
		return nil
	case seenErr == nil && namedErr == nil && os.SameFile(seen, named):
		return o.sameInside(pid, dir, name)
	}
	return fmt.Errorf("the unit names the state directory %s, and for the daemon that is running (process %d) that name leads to another directory than it does here: systemd mounted something of the daemon's own there (a setting such as BindPaths or PrivateTmp) which the unit no longer has, because the unit was changed and loaded after that daemon was started, and the service was not restarted. %s", dir, pid, restart)
}

// sameInside is nil when the state directory, which is one directory for the
// daemon and for this command, also holds the same things for both.
//
// One directory holds the same files for everybody, except under a name
// that something is mounted over. systemd can mount over a name in the
// directory for the daemon alone (BindPaths of a node.json, or of the key
// directory, from another device's), and a unit that had such a setting,
// was changed and loaded, and whose service was never restarted, reads as an
// ordinary unit on the right directory while its daemon runs on another
// device's identity. So wherever the daemon, or this command, has a mount
// inside the directory, both must find one and the same thing there (apart).
// And a name in the directory that is a link leads out of it, to a place
// where the daemon may have had something else mounted: each link in the
// directory, and in its key directory, must lead both to one and the same
// thing (linksApart). A difference is a refusal for every directory, as a
// directory that differs is.
//
// Who may not read the daemon's mounts is treated as seesAsNamed treats who
// may not look at its root: for root it is not knowing, and a refusal.
func (o Options) sameInside(pid int, dir, name string) error {
	restart := restartAdvice(name)
	differs, err := o.apart(pid, dir)
	if err != nil {
		if !o.root() && errors.Is(err, fs.ErrPermission) {
			return nil
		}
		var link *linkError
		if errors.As(err, &link) {
			return unfollowedLink(link, pid, dir, name)
		}
		return fmt.Errorf("the service is running (process %d), and what is mounted in the state directory %s for that process, or where a link in it leads for it, cannot be read, so whether it holds there what is found here cannot be told: %w. Run this again; %s", pid, dir, err, lowerFirst(restart))
	}
	switch {
	case differs == (difference{}):
		return nil
	case differs.link != "":
		return linkLeadsApart(differs, pid, dir, name)
	}
	return fmt.Errorf("the unit names the state directory %s, and the daemon that is running (process %d) has something else at %s in it than is found there here: systemd mounted something of the daemon's own over it (a setting such as BindPaths) which the unit no longer has, because the unit was changed and loaded after that daemon was started, and the service was not restarted. %s", dir, pid, filepath.Join(dir, differs.place), restart)
}

// unfollowedLink is the refusal for a link in the state directory that
// could not be followed as the daemon follows it: a loop, a path through a
// file, a link in /proc. Nothing a restart does changes where such a link
// leads, so it says what was found and what does clear it. The link's name
// is somebody's to choose, and is printed quoted.
func unfollowedLink(link *linkError, pid int, dir, name string) error {
	return fmt.Errorf("the service is running (process %d), and the state directory %s has a link in it, %s, that cannot be followed as that process follows it, so whether it leads the daemon where it leads this command cannot be told: %w. A restart does not change that. Put the file or the directory itself in the state directory in place of the link, or lead the link by a path that can be followed (with no loop in it, through no file, and through nothing in /proc but a process's root), or stop the service (`systemctl stop %s`, as root), and run this again", pid, dir, strconv.Quote(link.link), link.err, name)
}

// linkLeadsApart is the refusal for a link in the state directory that
// leads the daemon to something else than it leads this command.
//
// A link leads out of the directory, and where it leads may be another
// place for the daemon with nothing stale at all: the unit's own PrivateTmp
// for a link into /tmp, whatever systemd mounts for a service under a link
// to / or /run. That cannot be told from a setting that was taken out of
// the unit and loaded with the service left running, so both are said, and
// what clears each.
func linkLeadsApart(found difference, pid int, dir, name string) error {
	under := ""
	if found.place != found.link {
		under = fmt.Sprintf(": what the daemon has at %s is not what is found there here", strconv.Quote(filepath.Join(dir, found.place)))
	}
	return fmt.Errorf("the state directory %s has a link in it, %s, and it leads the daemon that is running (process %d) to something else than it leads this command%s. Where a link leads is another place for the daemon wherever the unit gives the daemon a view of its own: PrivateTmp, for a link into /tmp or /var/tmp, and what systemd mounts for a service, for a link to a directory with such a place under it (/, /var, /run). A restart changes none of that. Put the file or the directory itself in the state directory in place of the link, or lead the link to a place the daemon and everybody see alike, or stop the service (`systemctl stop %s`, as root), and run this again. If the unit was changed and loaded after that daemon was started (a setting such as BindPaths taken out of it) and the service was not restarted, that is the cause instead, and a restart clears it: %s", dir, strconv.Quote(filepath.Join(dir, found.link)), pid, under, name, lowerFirst(restartAdvice(name)))
}

// restartAdvice is what clears a daemon that runs something its unit no
// longer says.
func restartAdvice(name string) string {
	return fmt.Sprintf("Restart the service (`systemctl restart %s`, as root) so that it runs what its unit says, or stop it (`systemctl stop %s`), and run this again", name, name)
}

func lowerFirst(s string) string {
	if s == "" {
		return s
	}
	return strings.ToLower(s[:1]) + s[1:]
}

// root reports whether this command runs as root.
func (o Options) root() bool {
	if o.Euid != nil {
		return o.Euid() == 0
	}
	return os.Geteuid() == 0
}
