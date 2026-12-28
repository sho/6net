package supervise

import (
	"encoding/xml"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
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
func UnitStateDir(opts Options) (string, error) {
	o := opts.withDefaults()
	p, err := platformFor(o)
	if err != nil {
		return "", err
	}
	content, err := os.ReadFile(p.unitPath)
	if err != nil {
		return "", fmt.Errorf("the installed service's unit, %s, cannot be read: %w", p.unitPath, err)
	}
	read := systemdStateDir
	if o.GOOS == "darwin" {
		read = launchdStateDir
	}
	dir, err := read(string(content))
	if err == nil && !filepath.IsAbs(dir) {
		// Unit.validate lets the renderers write no other kind.
		err = errors.New("its --state-dir is not an absolute path")
	}
	if err != nil {
		return "", fmt.Errorf("the installed service's unit, %s, is not one this program wrote, so the state directory it runs on cannot be read from it: %w", p.unitPath, err)
	}
	if o.GOOS == "linux" {
		// What systemd runs is the unit and every drop-in beside it.
		if err := dropInsLeaveExecStart(o.Root, filepath.Base(p.unitPath)); err != nil {
			return "", fmt.Errorf("the installed service's unit, %s, may not be what systemd runs, so the state directory the service runs on cannot be read from it: %w", p.unitPath, err)
		}
	}
	return dir, nil
}

// unitLoadPath is where systemd looks for a system unit and for the drop-ins
// that add to one or replace parts of it (systemd.unit(5)), less the
// directories its generators write.
var unitLoadPath = []string{
	"/etc/systemd/system.control",
	"/run/systemd/system.control",
	"/run/systemd/transient",
	"/etc/systemd/system",
	"/run/systemd/system",
	"/usr/local/lib/systemd/system",
	"/usr/lib/systemd/system",
	"/lib/systemd/system",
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

// dropInsLeaveExecStart is an error that names the first drop-in of the unit
// that sets ExecStart, or that cannot be read to see whether it does.
//
// A drop-in that sets ExecStart replaces the command in the unit, or adds one
// to it, so the service runs something the unit does not say. One that sets
// anything else is passed over: a limit or an environment variable does not
// change the directory. An Environment= or EnvironmentFile= line, in the unit
// or in a drop-in, would matter only if the command in the unit took its
// directory from a variable, and it never does: the renderer writes every `$`
// of an argument as `$$`, and a unit with one that is not is refused
// (unquoteArgs).
func dropInsLeaveExecStart(root, unit string) error {
	for _, base := range unitLoadPath {
		for _, name := range dropInDirs(unit) {
			dir := filepath.Join(root, base, name)
			entries, err := os.ReadDir(dir)
			if errors.Is(err, fs.ErrNotExist) || errors.Is(err, syscall.ENOTDIR) {
				continue
			}
			if err != nil {
				return fmt.Errorf("its drop-ins in %s cannot be listed: %w", dir, err)
			}
			for _, entry := range entries {
				if !strings.HasSuffix(entry.Name(), ".conf") {
					continue
				}
				path := filepath.Join(dir, entry.Name())
				text, err := os.ReadFile(path)
				if errors.Is(err, fs.ErrNotExist) {
					// A link to nothing, which systemd passes over too.
					continue
				}
				if err != nil {
					return fmt.Errorf("its drop-in %s cannot be read: %w", path, err)
				}
				for _, line := range strings.Split(string(text), "\n") {
					if setsExecStart(line) {
						return fmt.Errorf("its drop-in %s sets ExecStart", path)
					}
				}
			}
		}
	}
	return nil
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

// launchdStateDir reads a plist RenderLaunchd wrote: the strings of the array
// under ProgramArguments.
func launchdStateDir(plist string) (string, error) {
	d := xml.NewDecoder(strings.NewReader(plist))
	var words []string
	seen := false
	for {
		token, err := d.Token()
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return "", errors.New("it is not a property list")
		}
		start, ok := token.(xml.StartElement)
		if !ok || start.Name.Local != "key" {
			continue
		}
		var key string
		if err := d.DecodeElement(&key, &start); err != nil {
			return "", errors.New("it is not a property list")
		}
		if key != "ProgramArguments" {
			continue
		}
		if seen {
			return "", errors.New("it has ProgramArguments more than once")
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
			return "", errors.New("its ProgramArguments is not an array of strings")
		}
		words = array.Strings
	}
	if !seen {
		return "", errors.New("it has no ProgramArguments")
	}
	dir, err := stateDirOf(words)
	if err != nil {
		return "", err
	}
	// What OwnsState looks for. A directory that would be written otherwise is
	// not the one this plist was rendered from.
	if !strings.Contains(plist, "<string>--state-dir</string>\n\t\t<string>"+escapeXML(dir)+"</string>") {
		return "", errors.New("its --state-dir is not written as this program writes one")
	}
	return dir, nil
}

// systemdStateDir reads a unit RenderSystemd wrote: the words of ExecStart,
// each undone as quoteCommand did it.
//
// The unit must set ExecStart on one line and no more, by systemd's reading
// of a line (setsExecStart) and not only by this program's writing of one: a
// second that is indented, or has a space before its `=`, is one systemd
// runs. That one line must then be written as RenderSystemd writes it. Nor
// may any line end in a backslash, which joins the next line to it, so that
// what this reads as a line is one to systemd as well.
func systemdStateDir(unit string) (string, error) {
	command, found := "", 0
	for _, line := range strings.Split(unit, "\n") {
		if strings.HasSuffix(strings.TrimRight(line, " \t\r"), `\`) {
			return "", errors.New("it has a line that runs on to the next")
		}
		if setsExecStart(line) {
			command = line
			found++
		}
	}
	switch {
	case found == 0:
		return "", errors.New("it has no ExecStart")
	case found > 1:
		return "", errors.New("it has ExecStart more than once")
	}
	value, ok := strings.CutPrefix(command, "ExecStart=")
	if !ok {
		return "", errors.New("its ExecStart line is not written as this program writes one")
	}
	words, err := unquoteArgs(value)
	if err != nil {
		return "", err
	}
	return stateDirOf(words)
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
// on opts.StateDir: the same directory, by whatever path either names it.
//
// The unit's directory is read back from the unit (UnitStateDir). The two are
// the same when they are named alike, give or take a slash at the end, and
// otherwise when the system says they are one directory: both are looked up
// as the daemon would look its own up, and are the same by device and inode.
// That follows a symbolic link anywhere in either path, takes `..` for the
// directory above the one a link leads to (and not for the one above the
// link, as striking `x/..` from the name would), and knows a path that
// differs only in case on a filesystem that ignores it. They differ when
// they are named differently and at least one of them is not there: a
// directory that does not exist is not the one in hand.
//
// An error is not knowing: a unit that cannot be read or does not read back,
// or a directory that is there and cannot be looked at. The caller must
// remove nothing.
func RunsStateDir(opts Options) (bool, error) {
	o := opts.withDefaults()
	unitDir, err := UnitStateDir(o)
	if err != nil {
		return false, err
	}
	same, err := sameDirectory(unitDir, o.StateDir)
	if err != nil {
		p, _ := platformFor(o)
		return false, fmt.Errorf("the installed service's unit, %s, runs on %s, and whether that is %s cannot be told: %w", p.unitPath, unitDir, o.StateDir, err)
	}
	return same, nil
}

// sameDirectory decides by name only what a name can decide. Nothing is
// worked out from the text of a path beyond that: `/var/lib/x/../6net` is
// `/var/lib/6net` only where `x` is no link.
//
// The real paths (filepath.EvalSymlinks) are not compared as well. Two paths
// with one real path are one directory by device and inode, so that
// comparison could only ever agree with this one.
func sameDirectory(a, b string) (bool, error) {
	if withoutTrailingSlashes(a) == withoutTrailingSlashes(b) {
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

// withoutTrailingSlashes leaves the root as it is.
func withoutTrailingSlashes(path string) string {
	if trimmed := strings.TrimRight(path, "/"); trimmed != "" {
		return trimmed
	}
	return path
}
