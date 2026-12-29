package supervise

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"syscall"

	"github.com/sho/6net/client/internal/terminal"
)

// This file reads a unit's drop-ins as systemd reads them, for the one
// thing an install asks of them: whether any sets ExecStart
// (dropInsLeaveCommand). It is the reading of conf-parser.c and of
// unit_file_find_dropin_paths, and where two releases of systemd read one
// file differently, both readings are made and either one that sets
// ExecStart counts.

// dropInFiles are the drop-ins systemd reads on top of a unit of this name:
// every *.conf in the unit's drop-in directories along the load path, one
// for each file name, and the first of a name where several directories
// have one. That is how a drop-in is masked: a file of the same name
// earlier on the path, empty or a link to /dev/null, is read in its place.
//
// The directories are taken in systemd's order: for each place on the load
// path, `<unit>.d` and then the directory of each shorter name the unit's
// ends in a dash at, longest first; and after all of those, for each place
// again, the directory for every unit of the type (`service.d`), which an
// older systemd may not read at all.
//
// A name that starts with a dot is not read by systemd, and is not here.
func dropInFiles(root, unit string) ([]string, error) {
	named := dropInDirs(unit)
	kind := named[len(named)-1]
	named = named[:len(named)-1]
	var dirs []string
	for _, base := range unitLoadPath {
		for _, name := range named {
			dirs = append(dirs, filepath.Join(root, base, name))
		}
	}
	for _, base := range unitLoadPath {
		dirs = append(dirs, filepath.Join(root, base, kind))
	}
	var files []string
	taken := map[string]bool{}
	for _, dir := range dirs {
		entries, err := os.ReadDir(dir)
		if errors.Is(err, fs.ErrNotExist) || errors.Is(err, syscall.ENOTDIR) {
			continue
		}
		if err != nil {
			return nil, fmt.Errorf("its drop-ins in %s cannot be listed: %w", dir, err)
		}
		for _, entry := range entries {
			name := entry.Name()
			if !strings.HasSuffix(name, ".conf") || strings.HasPrefix(name, ".") || taken[name] {
				continue
			}
			taken[name] = true
			files = append(files, filepath.Join(dir, name))
		}
	}
	return files, nil
}

// errDropInGone is a drop-in that is not there at all.
var errDropInGone = errors.New("it is not there")

// dropInSetsExecStart reports whether the file at path, read as a drop-in
// of a service, sets ExecStart.
//
// What systemd cannot read sets nothing: a link that leads nowhere, a
// directory with a file's name, and a link to /dev/null, which is how a
// drop-in is masked. A regular file that cannot be read is an error, since
// systemd, which is root, reads it. So is a file with a byte in it that one
// systemd takes for the end of a line and another does not (oneReading),
// and anything else that is no file.
func dropInSetsExecStart(path string) (bool, error) {
	if _, err := os.Lstat(path); err != nil {
		if errors.Is(err, fs.ErrNotExist) || errors.Is(err, syscall.ENOTDIR) {
			return false, errDropInGone
		}
		return false, fmt.Errorf("it cannot be looked at: %w", err)
	}
	info, err := os.Stat(path)
	if err != nil {
		if errors.Is(err, fs.ErrNotExist) || errors.Is(err, syscall.ENOTDIR) || errors.Is(err, syscall.ELOOP) {
			// A link that leads to nothing: systemd finds no file to read.
			return false, nil
		}
		return false, fmt.Errorf("it cannot be looked at: %w", err)
	}
	switch {
	case info.IsDir():
		return false, nil
	case !info.Mode().IsRegular():
		if null, err := os.Stat(os.DevNull); err == nil && os.SameFile(info, null) {
			return false, nil
		}
		return false, errors.New("it is neither a file nor a link to " + os.DevNull)
	}
	text, err := os.ReadFile(path)
	if err != nil {
		return false, fmt.Errorf("it cannot be read: %w", err)
	}
	if err := oneReading(string(text)); err != nil {
		return false, fmt.Errorf("it cannot be read as systemd reads it: %w", err)
	}
	return readsAsExecStart(string(text)), nil
}

// readsAsExecStart reports whether systemd reads a drop-in's text as
// setting ExecStart for a service: the key, in the section [Service], on a
// line as systemd puts lines together.
//
// It is read twice. A newer systemd (252 and 257, of those this was held
// against) passes over a comment line before it joins lines, so a comment
// inside a line that runs on is dropped, and one that ends in a backslash
// joins nothing. An older one (239) joins first and looks for the comment
// after. A file can be written to set ExecStart
// for the one and not for the other, either way round, and which systemd
// reads it next is not this program's to know.
func readsAsExecStart(text string) bool {
	return execStartIn(text, true) || execStartIn(text, false)
}

// unitWhite is what systemd strips from the ends of a line, a key and a
// value (WHITESPACE in its source).
const unitWhite = " \t\n\r"

// execStartIn is conf-parser.c's config_parse and parse_line, for the one
// question: commentsFirst is the reading of the newer systemd.
//
// A line that ends in a backslash that is not itself escaped runs on: the
// backslash is read as a space and the next line is joined to it. `[name]`
// starts a section; one a service unit has no section by the name of
// (anything but Unit, Service and Install) is passed over to the next
// heading, and so is everything before the first. A heading that does not
// end in `]` ends the reading of the file, with what came before it
// standing. An assignment is a key, `=`, and a value, and the key is what
// is left of the first `=` with the white space taken off its ends.
//
// What systemd makes of the value is not asked: an ExecStart it would then
// refuse, or one that is empty and so takes the unit's own command away, is
// an ExecStart that was set.
func execStartIn(text string, commentsFirst bool) bool {
	section, joined, running := "", "", false
	// parse is parse_line: whether the line sets ExecStart, and whether the
	// file is read on after it.
	parse := func(line string) (sets, goOn bool) {
		line = strings.Trim(line, unitWhite)
		if line == "" || line[0] == '#' || line[0] == ';' {
			return false, true
		}
		if line[0] == '[' {
			if line[len(line)-1] != ']' {
				return false, false
			}
			switch name := line[1 : len(line)-1]; name {
			case "Unit", "Service", "Install":
				section = name
			default:
				section = ""
			}
			return false, true
		}
		key, _, assigned := strings.Cut(line, "=")
		return assigned && section == "Service" && strings.Trim(key, unitWhite) == "ExecStart", true
	}
	for _, line := range strings.Split(text, "\n") {
		if commentsFirst {
			line = strings.TrimLeft(line, unitWhite)
			if line != "" && (line[0] == '#' || line[0] == ';') {
				continue
			}
		}
		if running {
			line = joined + line
		}
		if runsOn(line) {
			joined, running = line[:len(line)-1]+" ", true
			continue
		}
		joined, running = "", false
		sets, goOn := parse(line)
		if sets || !goOn {
			return sets
		}
	}
	if running {
		sets, _ := parse(joined)
		return sets
	}
	return false
}

// runsOn reports whether a line ends in a backslash that no backslash
// before it escapes.
func runsOn(line string) bool {
	escaped := false
	for i := 0; i < len(line); i++ {
		escaped = !escaped && line[i] == '\\'
	}
	return escaped
}

// dropInsSetNoExecStart reads the drop-ins systemd reads for the unit by
// its own name (dropInFiles) and returns them. It is an error that names
// the first one that sets ExecStart, or that cannot be read to see whether
// it does.
func dropInsSetNoExecStart(root, unit string) (read []string, err error) {
	files, err := dropInFiles(root, unit)
	if err != nil {
		return nil, err
	}
	for _, path := range files {
		sets, err := dropInSetsExecStart(path)
		switch {
		case errors.Is(err, errDropInGone):
			// Gone since the directory was listed.
			continue
		case err != nil:
			return nil, fmt.Errorf("its drop-in %s cannot be read to see whether it sets ExecStart: %w", path, err)
		case sets:
			return nil, fmt.Errorf("its drop-in %s sets ExecStart", path)
		}
		read = append(read, path)
	}
	return read, nil
}

// dropInProperties is what systemd is asked for the drop-ins it has read
// for a unit.
var dropInProperties = []string{"DropInPaths"}

// loadedDropInsSetNoExecStart asks systemd which drop-ins it has read for
// the unit, and reads each one that read does not have, as the others were
// read. It is nil where the systemd that could be asked does not run the
// machine the units are on (onThisMachine).
//
// systemd reads drop-ins by more names than the unit's own: a unit that has
// another name, by a link to its file, has that name's drop-in directories
// read as well, and those are not found by the unit's name. systemd names
// every file it read, so the ones it names are read here.
//
// It answers with what it read when it last read its units. A drop-in it
// names that is not there any more is one it still starts the service by,
// until it is told to read its units again: that is an error which says so.
//
// The paths come in one line with spaces between them, and a systemd writes
// a path with a space in it in quotes, or as it is. A piece of the answer
// that is no whole path, and no piece of a path that was read, is an error:
// the file it is a piece of cannot be found to be read.
func (o Options) loadedDropInsSetNoExecStart(unit string, read []string) error {
	if o.Show == nil && o.onThisMachine() != nil {
		return nil
	}
	var answer string
	var err error
	if o.Show != nil {
		answer, err = o.Show(unit, dropInProperties)
	} else {
		answer, err = systemctlShow(unit, dropInProperties)
	}
	if err != nil {
		return fmt.Errorf("%w: systemd could not be asked which drop-ins it reads for it: %w", errDropInsUnasked, err)
	}
	listed, found := "", 0
	for _, line := range strings.Split(strings.TrimSuffix(answer, "\n"), "\n") {
		name, value, ok := strings.Cut(line, "=")
		if !ok || name != dropInProperties[0] {
			return fmt.Errorf("%w: systemd's answer has a line that is no property that was asked for: %q", errDropInsUnasked, line)
		}
		listed, found = value, found+1
	}
	if found != 1 {
		return fmt.Errorf("%w: systemd's answer has DropInPaths %d times, and it is asked for once", errDropInsUnasked, found)
	}
	known := map[string]bool{}
	for _, path := range read {
		for _, piece := range strings.Fields(path) {
			known[piece] = true
		}
	}
	for _, piece := range strings.Fields(listed) {
		path := strings.Trim(piece, `"'`)
		if known[piece] || known[path] {
			continue
		}
		if !filepath.IsAbs(path) {
			return fmt.Errorf("systemd reads a drop-in for it whose name cannot be told from its answer, which has %q in it", terminal.Text(piece))
		}
		sets, err := dropInSetsExecStart(path)
		switch {
		case errors.Is(err, errDropInGone):
			return fmt.Errorf("systemd reads its drop-in %s, which is not there now: it has not read its units since the file went, and starts the service by what was in it", terminal.Text(path))
		case err != nil:
			return fmt.Errorf("its drop-in %s, which systemd reads for it by another name of the unit, cannot be read to see whether it sets ExecStart: %w", terminal.Text(path), err)
		case sets:
			return fmt.Errorf("its drop-in %s, which systemd reads for it by another name of the unit, sets ExecStart", terminal.Text(path))
		}
	}
	return nil
}

// errDropInsUnasked is systemd not answering which drop-ins it reads.
var errDropInsUnasked = errors.New("which drop-ins systemd reads is not known")
