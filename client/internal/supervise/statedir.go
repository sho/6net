package supervise

import (
	"encoding/xml"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
)

// UnitStateDir reads back, from the unit that is installed, the state
// directory it starts the daemon on: the word after `--state-dir`, as it was
// given to the renderer.
//
// It reads only what RenderSystemd and RenderLaunchd write, by undoing what
// they do, and then checks itself: the directory it found, rendered again,
// must be the text that is in the unit. A unit that does not read back that
// way (one edited by hand, one from another program, or one with no
// `--state-dir` or more than one) is an error that names the unit file. The
// caller must take that as not knowing which directory the service runs, and
// never as "another directory".
//
// On Linux the file is half of it. What systemd runs is what it loaded, from
// wherever it loaded it, with whatever it read on top, and this program is
// not going to read a unit the way systemd does. So systemd is asked what it
// runs, and anything it says that the file does not is a refusal
// (systemdUnitStateDir).
//
// The directory is a plain path, as every state directory is
// (state.ErrUncleanDir): a unit that names it any other way is refused too.
func UnitStateDir(opts Options) (string, error) {
	o := opts.withDefaults()
	p, err := platformFor(o)
	if err != nil {
		return "", err
	}
	var dir string
	if o.GOOS == "darwin" {
		content, err := readUnitLed(p.unitPath)
		if err != nil {
			return "", fmt.Errorf("the installed service's unit, %s, cannot be read: %w", p.unitPath, err)
		}
		u, err := launchdUnit(string(content))
		var differs *notAsRendered
		if errors.As(err, &differs) {
			// What puts it right: `install` does not read the file this
			// strictly, and writes it again whole for the directory it
			// is given, which has to be the one the file names.
			name := o.Product.Resolve().Name
			if !strings.Contains(string(content), launchdNames(differs.dir)) {
				// Not even that much of it is as written (its line ends,
				// say), and `install` takes it for another directory's.
				return "", notOurs(p.unitPath, fmt.Errorf("%w. `%s install` will not write over it either: stop the job (`sudo launchctl bootout system/%s`), remove the file, and run `sudo %s install --state-dir %s`", err, name, o.Label, name, shellWord(differs.dir)))
			}
			return "", notOurs(p.unitPath, fmt.Errorf("%w. `sudo %s install --state-dir %s` writes the file again as this program writes it, and restarts the service on it", err, name, shellWord(differs.dir)))
		}
		if err != nil {
			return "", notOurs(p.unitPath, err)
		}
		if u.Label != o.Label {
			// launchd knows the job by the label inside, and it is stopped
			// by the one the file is named for.
			return "", notOurs(p.unitPath, fmt.Errorf("its Label is %q, and the file is named for %q", u.Label, o.Label))
		}
		dir = u.StateDir
	} else if dir, err = systemdUnitStateDir(o, p.unitPath); err != nil {
		return "", err
	}
	if !filepath.IsAbs(dir) {
		// Unit.validate lets the renderers write no other kind.
		return "", notOurs(p.unitPath, errors.New("its --state-dir is not an absolute path"))
	}
	if plain := filepath.Clean(dir); plain != dir {
		// A client before this one wrote the path as it was given. The
		// daemon keeps its identity by the plain path whichever wrote it.
		name := o.Product.Resolve().Name
		return "", fmt.Errorf("the installed service's unit, %s, names its state directory as %q, which is not a plain path: it has `.` or `..` in it, a doubled slash, or a slash at its end. Run `%s install` again, as root, with `--state-dir %s`: that writes the unit with the path the daemon keeps its identity by", p.unitPath, dir, name, plain)
	}
	return dir, nil
}

// notOurs is the refusal of a unit that does not read back.
func notOurs(unitPath string, why error) error {
	return fmt.Errorf("the installed service's unit, %s, is not one this program wrote, so the state directory it runs on cannot be read from it: %w", unitPath, why)
}

// notWhatRuns is the refusal of a unit that reads back and may still not be
// what systemd runs.
func notWhatRuns(unitPath string, why error) error {
	return fmt.Errorf("the installed service's unit, %s, may not be what systemd runs, so the state directory the service runs on cannot be read from it: %w", unitPath, why)
}

// ErrNotBooted is a machine systemd did not start: a container whose first
// program is something else, a chroot, a rescue shell. A unit is a file
// there and no service, and nobody can be asked what it would run.
var ErrNotBooted = errors.New("systemd is not running here (there is no /run/systemd/system: a container with another first program, a chroot or a rescue shell)")

// notBooted is the refusal of a unit on such a machine, by a command that
// would have to know what the service runs. systemctl's own words for it
// ("System has not been booted with systemd as init system") say nothing of
// what to do, and what there is to do is to have `uninstall` remove the
// file: it needs nobody's answer for that, since nothing is running.
func notBooted(o Options, unitPath, dir string) error {
	return fmt.Errorf("%w, so it cannot be asked what the installed service's unit, %s, runs. Nothing was changed. Nothing starts or stops that service without systemd: if the unit is not wanted, `%s uninstall --state-dir %s`, as root, removes it, and this can then be run again", ErrNotBooted, unitPath, o.Product.Resolve().Name, dir)
}

// systemdUnitStateDir is UnitStateDir on Linux.
//
// The file is read first, strictly: it must be a regular file and no link
// (systemd knows a linked unit by the name of the file the link leads to as
// well, and reads that name's drop-ins), with nothing in it that systemd
// takes for a line end and this does not (a carriage return, a NUL, a
// byte-order mark anywhere but the very start), and with the one command
// RenderSystemd writes, in [Service]. Every drop-in found beside it is read
// the same way and must set no ExecStart.
//
// Then systemd is asked (Options.Show, and Options.Property for what an old
// systemctl cannot print), and every one of these must hold, or it is a
// refusal that says which did not (agrees):
//
//   - the unit is loaded, from the file that was read, under that one name;
//   - it has exactly one ExecStart command, whose program and words are the
//     ones read from the file;
//   - nothing changes what the daemon's paths lead to: no BindPaths,
//     BindReadOnlyPaths, RootDirectory, RootImage, MountImages,
//     TemporaryFileSystem, ExtensionImages or ExtensionDirectories;
//   - every drop-in systemd lists is one that was read here and found to
//     leave ExecStart alone;
//   - what systemd loaded is what is on disk now (NeedDaemonReload);
//   - the daemon that is running, if one is, was started with that command
//     (startedAsLoaded): a unit that was changed and loaded while the
//     service ran on is loaded for one directory and running on another.
//
// A machine systemd did not start has nobody to ask, and that is said for
// what it is (notBooted).
//
// When systemd cannot be asked, does not answer in time, or answers
// something that does not parse, that is a refusal as well. A wrong refusal
// costs a person a look at their unit; a wrong reading stops a service that
// runs another device, or withdraws a device and leaves its service running.
func systemdUnitStateDir(o Options, unitPath string) (string, error) {
	unit := filepath.Base(unitPath)
	command, seen, err := systemdUnitFile(o, unitPath)
	if err != nil {
		return "", err
	}
	if !o.booted() {
		return "", notBooted(o, unitPath, command.dir)
	}
	shown, err := o.show(unit)
	if err != nil {
		return "", notWhatRuns(unitPath, fmt.Errorf("systemd could not be asked what it runs: %w", err))
	}
	typed := func(property string) (string, error) { return o.property(unit, property) }
	if err := agrees(shown, loaded{unit: unit, fragment: unitPath, argv: command.argv(), dropIns: seen, dir: command.dir, found: asFound(command.dir), follow: o.found}, typed); err != nil {
		return "", notWhatRuns(unitPath, err)
	}
	if err := o.startedAsLoaded(unit, command); err != nil {
		return "", notWhatRuns(unitPath, err)
	}
	return command.dir, nil
}

// systemdUnitFile is the file's half of systemdUnitStateDir: the one command
// the unit file starts the daemon with, read strictly, and the drop-ins that
// were read and found to leave ExecStart alone.
func systemdUnitFile(o Options, unitPath string) (command, []string, error) {
	unit := filepath.Base(unitPath)
	info, err := os.Lstat(unitPath)
	if err != nil {
		return command{}, nil, fmt.Errorf("the installed service's unit, %s, cannot be read: %w", unitPath, err)
	}
	if info.Mode()&fs.ModeSymlink != 0 {
		to, _ := os.Readlink(unitPath)
		return command{}, nil, notOurs(unitPath, fmt.Errorf("%w: it is a symbolic link, to %q, and systemd then also knows the unit by the name of the file the link leads to. %s, run `systemctl daemon-reload`, and run this again", ErrUnitNotAFile, to, o.instead(unitPath, info)))
	}
	content, err := readUnit(unitPath)
	if errors.Is(err, ErrUnitNotAFile) {
		return command{}, nil, notOurs(unitPath, err)
	}
	if err != nil {
		return command{}, nil, fmt.Errorf("the installed service's unit, %s, cannot be read: %w", unitPath, err)
	}
	// systemd passes over a byte-order mark at the very start of a unit.
	text := strings.TrimPrefix(string(content), byteOrderMark)
	if err := oneReading(text); err != nil {
		return command{}, nil, notOurs(unitPath, err)
	}
	cmd, err := systemdCommand(text)
	if err != nil {
		return command{}, nil, notOurs(unitPath, err)
	}
	seen, err := dropInsLeaveExecStart(o.Root, unit)
	if err != nil {
		return command{}, nil, notWhatRuns(unitPath, err)
	}
	return cmd, seen, nil
}

// UnitFileNamesStateDir reports whether the unit file that is installed
// names the state directory in hand, on a machine systemd did not start
// (ErrNotBooted), where the file is all there is: nothing is loaded from it
// and nothing runs under it. It is for `uninstall`, which there removes a
// file and stops nothing, and must still not remove the unit of another
// directory. The file is read as strictly as ever, and a unit that does not
// read back is an error.
func UnitFileNamesStateDir(opts Options) (bool, error) {
	o := opts.withDefaults()
	p, err := platformFor(o)
	if err != nil {
		return false, err
	}
	if o.GOOS != "linux" || o.booted() {
		return false, errors.New("supervise: a unit is read from its file alone only where systemd is not running")
	}
	command, _, err := systemdUnitFile(o, p.unitPath)
	if err != nil {
		return false, err
	}
	if !filepath.IsAbs(command.dir) || filepath.Clean(command.dir) != command.dir {
		return false, notOurs(p.unitPath, errors.New("its --state-dir is not a plain absolute path"))
	}
	same, err := o.isStateDir(command.dir)
	if err != nil {
		return false, fmt.Errorf("the installed service's unit, %s, names %s, and whether that is %s cannot be told: %w", p.unitPath, command.dir, o.StateDir, err)
	}
	return same, nil
}

const byteOrderMark = "\ufeff"

// oneReading is an error for a unit or a drop-in with a byte in it that makes
// systemd read different lines than strings.Split(text, "\n") gives. systemd
// ends a line at a carriage return and at a NUL as well as at a newline, and
// passes over the first byte-order mark it finds at the start of any line.
func oneReading(text string) error {
	switch {
	case strings.Contains(text, "\r"):
		return errors.New("it has a carriage return in it, which systemd reads as the end of a line")
	case strings.Contains(text, "\x00"):
		return errors.New("it has a NUL byte in it, which systemd reads as the end of a line")
	case strings.Contains(text, byteOrderMark):
		return errors.New("it has a byte-order mark in it, which systemd passes over at the start of a line")
	}
	return nil
}

// unitLoadPath is where systemd looks for a system unit and for the drop-ins
// that add to one or replace parts of it (systemd.unit(5)), in the order it
// looks: what an administrator or the system set at run time, what a portable
// service attached, what generators wrote, and what is installed.
var unitLoadPath = []string{
	"/etc/systemd/system.control",
	"/run/systemd/system.control",
	"/run/systemd/transient",
	"/run/systemd/generator.early",
	"/etc/systemd/system",
	"/etc/systemd/system.attached",
	"/run/systemd/system",
	"/run/systemd/system.attached",
	"/run/systemd/generator",
	"/usr/local/lib/systemd/system",
	"/usr/lib/systemd/system",
	"/lib/systemd/system",
	"/run/systemd/generator.late",
}

// dropInDirs names the directories whose *.conf files systemd reads on top of
// the unit: `<unit>.d`, one for each shorter name the unit's ends in a dash
// at (`6net-.service.d` for `6net-connector.service`), and the one for every
// unit of its type (`service.d`).
func dropInDirs(unit string) []string {
	name, kind, _ := strings.Cut(unit, ".")
	dirs := []string{unit + ".d"}
	for i := len(name) - 1; i > 0; i-- {
		if name[i] == '-' {
			dirs = append(dirs, name[:i+1]+"."+kind+".d")
		}
	}
	return append(dirs, kind+".d")
}

// dropInsLeaveExecStart reads every drop-in of the unit it can find and
// returns the ones it read, each of which sets no ExecStart. It is an error
// that names the first one that does, or that cannot be read to see whether
// it does, or that systemd may read otherwise than this does (oneReading).
//
// A drop-in that sets ExecStart replaces the command in the unit, or adds one
// to it, so the service runs something the unit does not say. One that sets
// anything else is passed over: a limit or an environment variable does not
// change the directory, and one that changes what a path leads to is found
// by asking systemd (agrees). An Environment= or EnvironmentFile= line, in
// the unit or in a drop-in, would matter only if the command in the unit took
// its directory from a variable, and it never does: the renderer writes every
// `$` of an argument as `$$`, and a unit with one that is not is refused
// (unquoteArgs).
//
// The drop-ins systemd reads are the ones it says it reads. These are the
// ones this could find by the unit's own name, so that one systemd lists and
// this did not find is known for what it is.
//
// It is the reading of `leave`, `logout` and `uninstall`, which go on to ask
// systemd for the command it starts the service with and compare it. So it
// refuses more than systemd reads (a file systemd would pass over, the key
// outside [Service]) and loses nothing by it. An install puts the question
// by the files where systemd is not there to be asked, and reads them as
// systemd does (dropInsSetNoExecStart).
func dropInsLeaveExecStart(root, unit string) (seen []string, err error) {
	for _, base := range unitLoadPath {
		for _, name := range dropInDirs(unit) {
			dir := filepath.Join(root, base, name)
			entries, err := os.ReadDir(dir)
			if errors.Is(err, fs.ErrNotExist) || errors.Is(err, syscall.ENOTDIR) {
				continue
			}
			if err != nil {
				return nil, fmt.Errorf("its drop-ins in %s cannot be listed: %w", dir, err)
			}
			for _, entry := range entries {
				if !strings.HasSuffix(entry.Name(), ".conf") {
					continue
				}
				path := filepath.Join(dir, entry.Name())
				// A link to nothing is one that cannot be read: systemd lists
				// it among the unit's drop-ins all the same.
				text, err := os.ReadFile(path)
				if err != nil {
					return nil, fmt.Errorf("its drop-in %s cannot be read: %w", path, err)
				}
				if err := oneReading(string(text)); err != nil {
					return nil, fmt.Errorf("its drop-in %s cannot be read as systemd reads it: %w", path, err)
				}
				// By systemd's reading of the file, which joins a line that
				// ends in a backslash to the next (readsAsExecStart), and by
				// any one line of it as well: this reading is for commands
				// that ask systemd what it runs besides, and it refuses more
				// than systemd reads.
				if readsAsExecStart(string(text)) {
					return nil, fmt.Errorf("its drop-in %s sets ExecStart", path)
				}
				for _, line := range strings.Split(string(text), "\n") {
					if setsExecStart(line) {
						return nil, fmt.Errorf("its drop-in %s sets ExecStart", path)
					}
				}
				seen = append(seen, path)
			}
		}
	}
	return seen, nil
}

// setsExecStart reports whether systemd would read a line of a unit as
// ExecStart: the key at the start of the line, after any white space, and
// then `=`, after any more.
func setsExecStart(line string) bool {
	const blank = " \t\r\v\f"
	rest, ok := strings.CutPrefix(strings.TrimLeft(line, blank), "ExecStart")
	return ok && strings.HasPrefix(strings.TrimLeft(rest, blank), "=")
}

// stateDirOf is the word after the one `--state-dir` among a command's words.
func stateDirOf(words []string) (string, error) {
	found := -1
	for i, word := range words {
		if word != "--state-dir" {
			continue
		}
		if found >= 0 {
			return "", errors.New("it names --state-dir more than once")
		}
		found = i
	}
	switch {
	case found < 0:
		return "", errors.New("it names no --state-dir")
	case found+1 >= len(words) || words[found+1] == "":
		return "", errors.New("its --state-dir has no directory after it")
	}
	return words[found+1], nil
}

// launchdStateDir reads a plist RenderLaunchd wrote: the directory after
// `--state-dir` among the strings of ProgramArguments, of a plist that is
// then, byte for byte, the one RenderLaunchd writes for what was read.
//
// launchd cannot be asked what it runs the way systemd can, and a plist has
// keys that give the daemon another directory than its arguments name, or
// another program than the first of them: RootDirectory, Program,
// WorkingDirectory, EnvironmentVariables, and whatever a later macOS adds.
// So nothing is looked for by name. The label, the command and the log
// directory are read, the whole plist is rendered again from them, and a
// file that differs from that in anything is not one this program wrote. The
// one exception is the plist without ExitTimeOut, which is as clients before
// this one wrote it.
func launchdStateDir(plist string) (string, error) {
	u, err := launchdUnit(plist)
	return u.StateDir, err
}

// launchdUnit is the unit a plist RenderLaunchd wrote was rendered from.
func launchdUnit(plist string) (Unit, error) {
	d := xml.NewDecoder(strings.NewReader(plist))
	var words []string
	seen := false
	// The first string after each of the two keys the rest is rendered from.
	read := map[string]string{}
	for {
		token, err := d.Token()
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return Unit{}, errors.New("it is not a property list")
		}
		start, ok := token.(xml.StartElement)
		if !ok || start.Name.Local != "key" {
			continue
		}
		var key string
		if err := d.DecodeElement(&key, &start); err != nil {
			return Unit{}, errors.New("it is not a property list")
		}
		if key == "Label" || key == "StandardOutPath" {
			if _, again := read[key]; again {
				return Unit{}, fmt.Errorf("it has %s more than once", key)
			}
			var value struct {
				XMLName xml.Name
				Text    string `xml:",chardata"`
			}
			if err := d.Decode(&value); err != nil || value.XMLName.Local != "string" {
				return Unit{}, fmt.Errorf("its %s is not a string", key)
			}
			read[key] = value.Text
			continue
		}
		if key != "ProgramArguments" {
			continue
		}
		if seen {
			return Unit{}, errors.New("it has ProgramArguments more than once")
		}
		seen = true
		var array struct {
			XMLName xml.Name
			Strings []string `xml:"string"`
			Other   []struct {
				XMLName xml.Name
			} `xml:",any"`
		}
		if err := d.Decode(&array); err != nil || array.XMLName.Local != "array" || len(array.Other) != 0 {
			return Unit{}, errors.New("its ProgramArguments is not an array of strings")
		}
		words = array.Strings
	}
	if !seen {
		return Unit{}, errors.New("it has no ProgramArguments")
	}
	dir, err := stateDirOf(words)
	if err != nil {
		return Unit{}, err
	}
	u := Unit{Label: read["Label"], BinaryPath: words[0], StateDir: dir}
	u.Interface, u.RequireIngressFilter, u.AllowUnfilteredInterface = modeOf(words)
	// The log files are <LogDir>/<Label>.out.log and .err.log.
	logDir, named := strings.CutSuffix(read["StandardOutPath"], "/"+u.Label+".out.log")
	if !named || u.Label == "" {
		return Unit{}, errors.New("it does not name its label and its log files as this program writes them")
	}
	u.LogDir = logDir
	if !slices.Equal(words, u.args()) {
		return Unit{}, errors.New("its ProgramArguments are not the command this program writes: the daemon's binary, then `serve --state-dir` and the directory, and nothing after, or `--interface` with at most the overlay ingress filter's flag")
	}
	// As it is written, with nothing refused for what it names: a directory
	// that is not a plain path is one a client before this one wrote, and
	// UnitStateDir says what to do about it.
	// Clients before this one wrote the same without launchdStop, which changes
	// nothing of what the daemon is or runs on.
	written := renderLaunchd(u)
	if plist != written && plist != strings.Replace(written, launchdStop, "", 1) {
		return Unit{}, &notAsRendered{dir: dir}
	}
	return u, nil
}

// notAsRendered is a plist that reads back as a command of this program's
// and is not, in the rest of it, the file this program writes for that
// command. dir is the directory its command names, which is the one
// `install` has to be given to write the file again.
type notAsRendered struct{ dir string }

func (e *notAsRendered) Error() string {
	return "it is not, in every byte, the property list this program writes for that command: it has a key added, changed or taken away, and what such a key does to the daemon cannot be asked of launchd"
}

// command is the one command a unit RenderSystemd wrote starts the daemon
// with: `<binary> serve --state-dir <dir>`, and `--interface` after it for an
// interface unit, with the flag that says how it starts where the overlay
// ingress filter cannot be installed, if it has one.
type command struct {
	binary, dir string
	iface       bool
	// require and allow are requireFilterFlag and allowUnfilteredFlag.
	require, allow bool
}

func (c command) argv() []string {
	return Unit{BinaryPath: c.binary, StateDir: c.dir, Interface: c.iface,
		RequireIngressFilter: c.require, AllowUnfilteredInterface: c.allow}.args()
}

// modeOf says which of the flags a unit may have after its state directory
// words has: --interface, and after that the overlay ingress filter's. What
// it does not know it passes over: whoever asks renders the command again
// from the answer and compares it word for word (Unit.args).
func modeOf(words []string) (iface, require, allow bool) {
	if len(words) < 5 || words[4] != "--interface" {
		return false, false, false
	}
	return true, slices.Contains(words[5:], requireFilterFlag), slices.Contains(words[5:], allowUnfilteredFlag)
}

// systemdCommand reads a unit RenderSystemd wrote: the words of ExecStart,
// each undone as quoteCommand did it.
//
// The unit must set ExecStart on one line and no more, by systemd's reading
// of a line (setsExecStart) and not only by this program's writing of one: a
// second that is indented, or has a space before its `=`, is one systemd
// runs. That one line must be in [Service], where systemd reads it, and
// written as RenderSystemd writes it. Nor may any line end in a backslash,
// which joins the next line to it, so that what this reads as a line is one
// to systemd as well.
//
// The words must then be the command the renderer writes and nothing else:
// a program by its absolute path, with nothing before it that systemd reads
// as an instruction (`-`, `@`, `+`, `!`, `:`), then `serve --state-dir <dir>`
// and at most `--interface` and the overlay ingress filter's flag. So a shell
// that is handed the daemon's command as words, with a `--state-dir` after it
// for this to find, is not read as the daemon.
func systemdCommand(unit string) (command, error) {
	line, found, section := "", 0, ""
	for _, text := range strings.Split(unit, "\n") {
		if strings.HasSuffix(strings.TrimRight(text, " \t"), `\`) {
			return command{}, errors.New("it has a line that runs on to the next")
		}
		if trimmed := strings.Trim(text, " \t"); strings.HasPrefix(trimmed, "[") {
			if !strings.HasSuffix(trimmed, "]") {
				return command{}, errors.New("it has a section heading that does not end")
			}
			section = trimmed
			continue
		}
		if setsExecStart(text) {
			if section != "[Service]" {
				return command{}, errors.New("it sets ExecStart outside [Service], where systemd does not read it")
			}
			line = text
			found++
		}
	}
	switch {
	case found == 0:
		return command{}, errors.New("it has no ExecStart")
	case found > 1:
		return command{}, errors.New("it has ExecStart more than once")
	}
	value, ok := strings.CutPrefix(line, "ExecStart=")
	if !ok {
		return command{}, errors.New("its ExecStart line is not written as this program writes one")
	}
	words, err := unquoteArgs(value)
	if err != nil {
		return command{}, err
	}
	dir, err := stateDirOf(words)
	if err != nil {
		return command{}, err
	}
	c := command{binary: words[0], dir: dir}
	c.iface, c.require, c.allow = modeOf(words)
	if !filepath.IsAbs(c.binary) {
		return command{}, errors.New("its ExecStart does not start with a program's absolute path")
	}
	if _, bad := unstartable(c.binary); bad {
		return command{}, errors.New("its ExecStart starts a program from a path this program does not write")
	}
	if !slices.Equal(words, c.argv()) {
		return command{}, errors.New("its ExecStart is not the command this program writes: the daemon's binary, then `serve --state-dir` and the directory, and nothing after, or `--interface` with at most the overlay ingress filter's flag")
	}
	return c, nil
}

// systemdStateDir is the state directory of the command a unit RenderSystemd
// wrote starts.
func systemdStateDir(unit string) (string, error) {
	c, err := systemdCommand(unit)
	return c.dir, err
}

// unquoteArgs is the inverse of quoteCommand over one directive's value: the
// words up to the first newline that is not inside a quoted word, each as it
// was before it was quoted. A word is taken only if quoteCommand writes it
// back exactly as it stands, so anything it could not have written is
// refused: an escape other than `\\` and `\"`, a `%` that is not doubled,
// quotes around a word that needs none, or a word that needed them and has
// none. So is an argument with a `$` that is not doubled, which is how a
// client before this one wrote it, and which systemd may read as a variable.
func unquoteArgs(value string) ([]string, error) {
	var words []string
	for i := 0; i < len(value) && value[i] != '\n'; {
		if value[i] == ' ' {
			i++
			continue
		}
		start := i
		var word strings.Builder
		if value[i] == '"' {
			closed := false
			for i++; i < len(value) && !closed; i++ {
				switch value[i] {
				case '"':
					closed = true
				case '\\':
					if i++; i >= len(value) || (value[i] != '\\' && value[i] != '"') {
						return nil, errors.New("its ExecStart has an escape this program does not write")
					}
					word.WriteByte(value[i])
				default:
					word.WriteByte(value[i])
				}
			}
			if !closed {
				return nil, errors.New("its ExecStart has a quoted word that does not end")
			}
		} else {
			for ; i < len(value) && value[i] != ' ' && value[i] != '\n'; i++ {
				word.WriteByte(value[i])
			}
		}
		if i < len(value) && value[i] != ' ' && value[i] != '\n' {
			return nil, errors.New("its ExecStart has a word that runs into the next")
		}
		raw := value[start:i]
		plain, ok := undouble(word.String(), '%')
		quote := quoteWord
		if ok && len(words) > 0 {
			// An argument, not the program.
			if plain, ok = undouble(plain, '$'); !ok {
				return nil, errors.New("its ExecStart has a `$` that is not written `$$`, which systemd may read as a variable")
			}
			quote = quoteArg
		}
		if !ok || quote(plain) != raw {
			return nil, errors.New("its ExecStart has a word that is not quoted as this program quotes one")
		}
		words = append(words, plain)
	}
	return words, nil
}

// undouble undoes the doubling of c, `%` or `$`, that keeps systemd from
// reading a specifier or a variable. One that stands alone was not written
// that way.
func undouble(s string, c byte) (string, bool) {
	var out strings.Builder
	for i := 0; i < len(s); i++ {
		if s[i] == c {
			if i++; i >= len(s) || s[i] != c {
				return "", false
			}
		}
		out.WriteByte(s[i])
	}
	return out.String(), true
}

// RunsStateDir reports whether the unit that is installed starts the daemon
// on opts.StateDir: the same directory, by whatever plain path either names
// it.
//
// The unit's directory is read back from the unit (UnitStateDir), and both it
// and opts.StateDir are plain paths: the directory a daemon locks by such a
// path is the one it keeps its files in. The two are the same when they are
// named alike, and otherwise when the system says they are one directory, by
// device and inode. That follows a symbolic link anywhere in either path, and
// knows a path that differs only in case on a filesystem that ignores it.
// They differ when they are named differently and at least one of them is
// not there: a directory that does not exist is not the one in hand.
//
// That is for a command that asks once and acts at once. One that holds the
// directory it was asked about (Options.Held) has the unit's directory
// compared with what it holds, by device and inode alone, and opts.StateDir
// is not looked at: by the time it asks, that name may lead to another
// directory, the service's own among them. And where a daemon is running,
// the directory that daemon is on must itself be the one held. A command
// that found no directory to hold (Options.Absent) has only the name: the
// unit is its directory's when it names it letter for letter.
//
// An error is not knowing: a unit that cannot be read or does not read back,
// one systemd does not run as it is written, or a directory that is there
// and cannot be looked at. The caller must remove nothing.
func RunsStateDir(opts Options) (bool, error) {
	o := opts.withDefaults()
	unitDir, err := UnitStateDir(o)
	if err != nil {
		return false, err
	}
	p, _ := platformFor(o)
	same, err := o.isStateDir(unitDir)
	if err != nil {
		return false, fmt.Errorf("the installed service's unit, %s, runs on %s, and whether that is %s cannot be told: %w", p.unitPath, unitDir, o.StateDir, err)
	}
	if same && o.Held != nil && o.GOOS == "linux" {
		if err := o.daemonOnHeld(filepath.Base(p.unitPath), unitDir); err != nil {
			return false, err
		}
	}
	return same, nil
}

// isStateDir reports whether unitDir, the directory a unit names, is the
// state directory in hand: the directory that is held when one is, the name
// alone when there was none to hold, and otherwise whatever opts.StateDir
// leads to now (sameDirectory).
func (o Options) isStateDir(unitDir string) (bool, error) {
	switch {
	case o.Held != nil:
		named, err := os.Stat(unitDir)
		if errors.Is(err, fs.ErrNotExist) {
			return false, nil
		}
		if err != nil {
			return false, err
		}
		return os.SameFile(named, o.Held), nil
	case o.Absent:
		return unitDir == o.StateDir, nil
	}
	return sameDirectory(unitDir, o.StateDir)
}

// daemonOnHeld is nil when the service has no daemon running, or the daemon
// that is running is on the directory this command holds.
//
// The unit's directory has just been found, by its name, to be the one that
// is held, and a little before that (UnitStateDir) to be the one the daemon
// is on. Those are two looks at one name, and a name can be made to lead
// somewhere else between two looks. So the daemon's own directory is looked
// at once more and compared with what is held, with no name of this
// command's in between: the service is stopped only for a daemon that is on
// the very directory in hand.
func (o Options) daemonOnHeld(unit, unitDir string) error {
	_, pid, err := o.running(unit)
	if err != nil {
		return fmt.Errorf("systemd could not be asked whether the service is running: %w", err)
	}
	if pid == 0 {
		return nil
	}
	seen, err := o.seen(pid, unitDir)
	var unseen *unseenError
	if errors.As(err, &unseen) && !o.root() && errors.Is(err, fs.ErrPermission) {
		// As seesAsNamed: an account that may not look can stop nothing.
		return nil
	}
	if err != nil {
		return fmt.Errorf("the service is running (process %d), and the directory its daemon is on, %s, cannot be looked at as that process sees it: %w. Nothing was stopped. Run this again", pid, unitDir, err)
	}
	if !os.SameFile(seen, o.Held) {
		return fmt.Errorf("the service is running (process %d) on %s, and that is no longer the state directory this command was given: a name in its path came to lead somewhere else while this command ran. Nothing was stopped. Run this again", pid, unitDir)
	}
	return o.daemonHolds(unit, unitDir, pid)
}

// ErrDaemonElsewhere is a service whose daemon the system's lock table
// names as holding another state directory than the one in hand, which
// nothing holds.
var ErrDaemonElsewhere = errors.New("the service's daemon holds another state directory than the one this command was given")

// daemonHolds is nil unless the directory in hand is free and the system's
// lock table names a process of the service as holding another.
//
// Everything before this compares names: the unit's directory, and what the
// daemon finds by it, are the directory that is held. A name says where a
// path leads now and not where it led when the daemon started. A directory
// put in the place of the daemon's own, by a rename, a copy or a mount the
// daemon also sees, answers to every name the daemon's did, and the daemon
// is still on the one that was there before. What it cannot be made to do
// is hold the daemon's lock. So a service whose daemon holds another
// directory, while the one in hand is free, is a service for that other
// directory, and it is not stopped.
//
// It is refused on what the table shows, and not on a directory being free
// under a daemon. A daemon that takes no lock is a daemon all the same
// (daemonHasIt names which do and which do not): a service whose daemon
// holds nothing is the directory's by its names, as it was before the lock
// was asked at all, and is stopped as the names say. The lock is asked once
// and nothing is waited for: the ask takes the lock for a moment, and a
// daemon that comes for its directory in that moment ends busy.
func (o Options) daemonHolds(unit, unitDir string, pid int) error {
	if o.Free == nil {
		return nil
	}
	free, err := o.Free()
	if err != nil {
		return fmt.Errorf("the service is running (process %d), and whether its daemon holds the state directory this command was given cannot be told: %w. Nothing was stopped", pid, err)
	}
	if !free {
		return nil
	}
	if elsewhere, onAnother := o.heldElsewhere(unit, pid); onAnother {
		return fmt.Errorf("the service is running (process %d), and %w: its unit names %s, which leads to this directory now, and the system's lock table names process %d, which is that service's, as holding %s, which that name led to when the daemon started. "+
			"Nothing was stopped. Restart the service so that it runs where its unit says, or stop it, and run this again", pid, ErrDaemonElsewhere, unitDir, elsewhere.PID, o.named(elsewhere))
	}
	return nil
}

// sameDirectory decides by name only what a name can decide: two plain paths
// that are written alike are one directory. Nothing more is worked out from
// the text.
//
// The real paths (filepath.EvalSymlinks) are not compared as well. Two paths
// with one real path are one directory by device and inode, so that
// comparison could only ever agree with this one.
func sameDirectory(a, b string) (bool, error) {
	if a == b {
		return true, nil
	}
	infoA, errA := os.Stat(a)
	infoB, errB := os.Stat(b)
	for _, err := range []error{errA, errB} {
		if err != nil && !errors.Is(err, fs.ErrNotExist) {
			return false, err
		}
	}
	if errA != nil || errB != nil {
		return false, nil
	}
	return os.SameFile(infoA, infoB), nil
}

// shellWord is s as one word of a command a person can paste: as it is when
// it has nothing a shell reads, and in single quotes otherwise.
func shellWord(s string) string {
	plain := s != ""
	for _, r := range s {
		if !(r >= 'a' && r <= 'z' || r >= 'A' && r <= 'Z' || r >= '0' && r <= '9' || strings.ContainsRune("/._-+:@%", r)) {
			plain = false
		}
	}
	if plain {
		return s
	}
	return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'"
}
