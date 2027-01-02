package supervise

import (
	"cmp"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"syscall"

	"github.com/sho/6net/client/internal/terminal"
)

// This file reads a unit's drop-ins as systemd reads them, for what an
// install asks of them: whether any sets ExecStart (dropInsLeaveCommand), and
// whether any sets another User (dropInsLeaveUser). It is the reading of
// conf-parser.c and of unit_file_find_dropin_paths, and where two releases of
// systemd read one file differently, both readings are made and either one
// counts.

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
	return firstOfEachName(dirs)
}

// firstOfEachName is every *.conf in the directories, one for each file
// name, and the first of a name where several directories have one.
func firstOfEachName(dirs []string) ([]string, error) {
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

// errDropInNoFile is a drop-in that leads to no file, in the place where
// `systemctl enable` looks for one.
var errDropInNoFile = errors.New("a drop-in has to be a file, or a link to one")

// errDropInHeading is a drop-in with a section heading that does not end, in
// the same place.
var errDropInHeading = errors.New("a section heading ends in `]`")

// ownDropInsEnable is nil unless one of the unit's own drop-ins is a link
// that leads nowhere, a directory (or a link to one), or a file with a
// section heading that does not end.
//
// systemd starts a service that has such a drop-in. `systemctl enable`
// refuses it: 239, 252 and 257 all do. An install
// enables the unit when it starts the service, with the service stopped and
// the enrollment staged, so it is refused before that.
//
// The unit's own are those in `<unit>.d`. Those are the only ones `systemctl
// enable` looks at: the same link in the directory for a shorter name, for
// every service or for another name of the unit is no obstacle, and is not
// one here. It takes the first of each name along the load path, as the
// reading of a drop-in does, so one that is masked is none either.
//
// A file that cannot be read is passed over here: one that systemd reads for
// the unit is refused for that where its command is looked for
// (dropInSetsExecStart).
func ownDropInsEnable(root, unit string) error {
	var dirs []string
	for _, base := range unitLoadPath {
		dirs = append(dirs, filepath.Join(root, base, unit+".d"))
	}
	files, err := firstOfEachName(dirs)
	if err != nil {
		return err
	}
	for _, path := range files {
		link, err := os.Lstat(path)
		if err != nil {
			// Gone since the directory was listed, or not to be looked at,
			// which is the reader's to say (dropInSetsExecStart).
			continue
		}
		isLink := link.Mode()&fs.ModeSymlink != 0
		info, err := os.Stat(path)
		switch {
		case err != nil && isLink && leadsNowhere(err):
			return fmt.Errorf("its drop-in %s is a link that leads nowhere: %w", terminal.Text(path), errDropInNoFile)
		case err == nil && info.IsDir() && isLink:
			return fmt.Errorf("its drop-in %s is a link to a directory: %w", terminal.Text(path), errDropInNoFile)
		case err == nil && info.IsDir():
			return fmt.Errorf("its drop-in %s is a directory: %w", terminal.Text(path), errDropInNoFile)
		case err == nil && info.Mode().IsRegular():
			text, err := readDropIn(path)
			if err != nil {
				continue
			}
			if line := headingUnclosed(text); line > 0 {
				return fmt.Errorf("its drop-in %s has a section heading that does not end, on line %d: %w", terminal.Text(path), line, errDropInHeading)
			}
		}
	}
	return nil
}

// leadsNowhere reports whether err, of following a link, says that there is
// nothing at the end of it.
func leadsNowhere(err error) bool {
	return errors.Is(err, fs.ErrNotExist) || errors.Is(err, syscall.ENOTDIR) || errors.Is(err, syscall.ELOOP)
}

// errDropInGone is a drop-in that is not there at all.
var errDropInGone = errors.New("it is not there")

// errDropInNotRead is a drop-in that is there and is nothing with a text to read.
var errDropInNotRead = errors.New("it is neither a file nor a link to " + os.DevNull)

// readDropIn is the text of the drop-in at path, by way of the links there, and waits for
// nobody: not for a pipe to be written to, and not for a lease to be given back. What is
// no file is an error, but for the null device, which has nothing in it.
func readDropIn(path string) (string, error) {
	info, err := os.Stat(path)
	if err != nil {
		return "", err
	}
	if !info.Mode().IsRegular() {
		if null, err := os.Stat(os.DevNull); err == nil && os.SameFile(info, null) {
			return "", nil
		}
		return "", errDropInNotRead
	}
	f, err := openNow(path, 0)
	if err != nil {
		return "", err
	}
	defer f.Close()
	if info, err = f.Stat(); err == nil && !info.Mode().IsRegular() {
		err = errors.New("it is no file any more")
	}
	if err != nil {
		return "", err
	}
	text, err := io.ReadAll(f)
	return string(text), err
}

// dropInText is the text systemd reads in the file at path as a drop-in, and none for
// what systemd cannot read.
//
// What systemd cannot read sets nothing: a link that leads nowhere, a
// directory with a file's name, and a link to /dev/null, which is how a
// drop-in is masked. (The first two are refused all the same where they stop
// the unit from being enabled: ownDropInsEnable.) A regular file that
// cannot be read is an error, since systemd, which is root, reads it. So is a
// file with a byte in it that one systemd takes for the end of a line and
// another does not (oneReading), and anything else that is no file.
func dropInText(path string) (string, error) {
	if _, err := os.Lstat(path); err != nil {
		if errors.Is(err, fs.ErrNotExist) || errors.Is(err, syscall.ENOTDIR) {
			return "", errDropInGone
		}
		return "", fmt.Errorf("it cannot be looked at: %w", err)
	}
	info, err := os.Stat(path)
	if err != nil {
		if leadsNowhere(err) {
			// A link that leads to nothing: systemd finds no file to read.
			return "", nil
		}
		return "", fmt.Errorf("it cannot be looked at: %w", err)
	}
	if info.IsDir() {
		return "", nil
	}
	text, err := readDropIn(path)
	if err != nil && !errors.Is(err, errDropInNotRead) {
		err = fmt.Errorf("it cannot be read: %w", err)
	}
	return text, err
}

// dropInSetsExecStart reports whether the file at path, read as a drop-in of a service
// (dropInText), sets ExecStart.
func dropInSetsExecStart(path string) (bool, error) {
	text, err := dropInText(path)
	if err != nil {
		return false, err
	}
	if err := oneReading(text); err != nil {
		return false, fmt.Errorf("it cannot be read as systemd reads it: %w", err)
	}
	return readsAsExecStart(text), nil
}

// dropInUsers are the values of User that the file at path, read as a drop-in of a
// service, leaves a systemd with: one, or two where the two readings (readsAsExecStart)
// come to another each, and none where it sets none.
func dropInUsers(path string) ([]string, error) {
	text, err := dropInText(path)
	if err != nil || !strings.Contains(text, "User") {
		// However its lines are read, it has no such key.
		return nil, err
	}
	if err := oneReading(text); err != nil {
		return nil, fmt.Errorf("it cannot be read as systemd reads it: %w", err)
	}
	var users []string
	for _, commentsFirst := range []bool{true, false} {
		if set, _ := parseService(text, "User", commentsFirst); len(set) > 0 {
			users = append(users, set[len(set)-1])
		}
	}
	return slices.Compact(users), nil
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
	newer, _ := parseDropIn(text, true)
	older, _ := parseDropIn(text, false)
	return newer || older
}

// headingUnclosed is the line, counted from 1, of the section heading that
// does not end in `]` at which systemd, by either of the same two readings,
// ends its reading of the text. It is 0 where neither comes to one, and the
// newer systemd's where each comes to another.
func headingUnclosed(text string) (line int) {
	_, newer := parseDropIn(text, true)
	_, older := parseDropIn(text, false)
	return cmp.Or(newer, older)
}

// unendedHeading is the first of the drop-ins that has such a heading, and
// its line. One that cannot be read is passed over. The path is "" where none
// has one.
func unendedHeading(dropIns []string) (path string, line int) {
	for _, path := range dropIns {
		text, err := readDropIn(path)
		if err != nil {
			continue
		}
		if line := headingUnclosed(text); line > 0 {
			return path, line
		}
	}
	return "", 0
}

// unitWhite is what systemd strips from the ends of a line, a key and a
// value (WHITESPACE in its source).
const unitWhite = " \t\n\r"

// parseDropIn is parseService for two questions: whether the text sets
// ExecStart, and at which line the reading ended at a heading.
//
// What systemd makes of the value is not asked: an ExecStart it would then
// refuse, or one that is empty and so takes the unit's own command away, is
// an ExecStart that was set.
func parseDropIn(text string, commentsFirst bool) (sets bool, unclosed int) {
	values, unclosed := parseService(text, "ExecStart", commentsFirst)
	return len(values) > 0, unclosed
}

// parseService is conf-parser.c's config_parse and parse_line: every value the
// text gives the key wanted in the section [Service], in order, and the line,
// counted from 1, at which the reading ended at a section heading that does not
// end (0 when it did not). commentsFirst is the reading of the newer systemd.
//
// A line that ends in a backslash that is not itself escaped runs on: the
// backslash is read as a space and the next line is joined to it. `[name]`
// starts a section; one a service unit has no section by the name of
// (anything but Unit, Service and Install) is passed over to the next
// heading, and so is everything before the first. A heading that does not
// end in `]` ends the reading of the file, with what came before it
// standing. An assignment is a key, `=`, and a value, and the key is what
// is left of the first `=` with the white space taken off its ends, and the
// value what is right of it, so taken off.
func parseService(text, wanted string, commentsFirst bool) (values []string, unclosed int) {
	section, joined, running := "", "", false
	// at is the line that what is being put together begins on: the first
	// with anything in it but white space.
	at := 0
	// parse is parse_line. The file is not read on after a heading that does
	// not end.
	parse := func(line string) {
		line = strings.Trim(line, unitWhite)
		if line == "" || line[0] == '#' || line[0] == ';' {
			return
		}
		if line[0] == '[' {
			if line[len(line)-1] != ']' {
				unclosed = at
				return
			}
			switch name := line[1 : len(line)-1]; name {
			case "Unit", "Service", "Install":
				section = name
			default:
				section = ""
			}
			return
		}
		key, value, assigned := strings.Cut(line, "=")
		if assigned && section == "Service" && strings.Trim(key, unitWhite) == wanted {
			values = append(values, strings.Trim(value, unitWhite))
		}
	}
	for i, line := range strings.Split(text, "\n") {
		if commentsFirst {
			line = strings.TrimLeft(line, unitWhite)
			if line != "" && (line[0] == '#' || line[0] == ';') {
				continue
			}
		}
		if strings.Trim(joined, unitWhite) == "" {
			at = i + 1
		}
		if running {
			line = joined + line
		}
		if runsOn(line) {
			joined, running = line[:len(line)-1]+" ", true
			continue
		}
		joined, running = "", false
		if parse(line); unclosed > 0 {
			return values, unclosed
		}
	}
	if running {
		parse(joined)
	}
	return values, unclosed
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

// loadedDropInsSetNoExecStart is nil unless a drop-in that systemd has read for
// the unit, and read does not have (loadedDropIns), sets ExecStart, or cannot be
// read to see whether it does. Each is read as the others were.
func (o Options) loadedDropInsSetNoExecStart(unit string, read []string) error {
	more, err := o.loadedDropIns(unit, read)
	if err != nil {
		return err
	}
	for _, path := range more {
		sets, err := dropInSetsExecStart(path)
		switch {
		case errors.Is(err, errDropInGone):
			// Gone since systemd read its units, which it does again before
			// the install starts the service.
			continue
		case err != nil:
			return fmt.Errorf("its drop-in %s, which systemd reads for it by another name of the unit, cannot be read to see whether it sets ExecStart: %w", terminal.Text(path), err)
		case sets:
			return fmt.Errorf("its drop-in %s, which systemd reads for it by another name of the unit, sets ExecStart", terminal.Text(path))
		}
	}
	return nil
}

// loadedDropIns asks systemd which drop-ins it has read for the unit, and
// answers with those that read does not have. There are none where the systemd
// that could be asked does not run the machine the units are on (onThisMachine).
//
// systemd reads drop-ins by more names than the unit's own: a unit that has
// another name, by a link to its file, has that name's drop-in directories
// read as well, and those are not found by the unit's name. systemd names
// every file it read, so the ones it names are read here.
//
// It answers with what it read when it last read its units. A drop-in it
// names that is not there any more sets nothing: an install has systemd read
// its units again before it starts the service.
//
// The paths come in one line with spaces between them (dropInPaths). A piece
// of the answer that is no whole path, and no piece of a path that was read,
// is an error: the file it is a piece of cannot be found to be read.
func (o Options) loadedDropIns(unit string, read []string) (more []string, err error) {
	paths, err := o.listedDropIns(unit)
	if err != nil {
		return nil, err
	}
	known := map[string]bool{}
	for _, path := range read {
		known[path] = true
		for _, piece := range strings.Fields(path) {
			known[piece] = true
		}
	}
	for _, path := range paths {
		if known[path] {
			continue
		}
		if !filepath.IsAbs(path) {
			return nil, fmt.Errorf("systemd reads a drop-in for it whose name cannot be told from its answer, which has %q in it", terminal.Text(path))
		}
		more = append(more, path)
	}
	return more, nil
}

// listedDropIns are the paths in systemd's answer, as loadedDropIns has them.
func (o Options) listedDropIns(unit string) ([]string, error) {
	if o.Show == nil && o.onThisMachine() != nil {
		return nil, nil
	}
	answer, err := o.ask(unit, dropInProperties)
	if err != nil {
		return nil, fmt.Errorf("%w: systemd could not be asked which drop-ins it reads for it: %w", errDropInsUnasked, err)
	}
	listed, found := "", 0
	for _, line := range strings.Split(strings.TrimSuffix(answer, "\n"), "\n") {
		name, value, ok := strings.Cut(line, "=")
		if !ok || name != dropInProperties[0] {
			return nil, fmt.Errorf("%w: systemd's answer has a line that is no property that was asked for: %q", errDropInsUnasked, line)
		}
		listed, found = value, found+1
	}
	if found != 1 {
		return nil, fmt.Errorf("%w: systemd's answer has DropInPaths %d times, and it is asked for once", errDropInsUnasked, found)
	}
	return dropInPaths(listed)
}

// dropInPaths are the paths in systemd's answer to DropInPaths.
//
// A newer systemd (252 and 257) writes a path that has a character of the
// shell's in it between double quotes. In those, a quote, a backslash, a `$`
// and a backquote have a backslash before them, and a tab is `\t`. It writes
// any other path as it is, and an older systemd (239) writes every path so. So
// a backslash means itself in a path that is not between quotes, and what is
// between them is read back to the name the file has.
//
// A name with a space in it is between quotes in the newer one's answer, and
// is not in the older one's at all (unprintable).
func dropInPaths(listed string) ([]string, error) {
	var paths []string
	for rest := strings.TrimLeft(listed, unitWhite); rest != ""; rest = strings.TrimLeft(rest, unitWhite) {
		if rest[0] != '"' {
			end := strings.IndexAny(rest, unitWhite)
			if end < 0 {
				end = len(rest)
			}
			paths = append(paths, rest[:end])
			rest = rest[end:]
			continue
		}
		path, after, ok := unquotePath(rest[1:])
		if !ok {
			return nil, fmt.Errorf("systemd reads a drop-in for it whose name cannot be told from its answer, which has %q in it", terminal.Text(rest))
		}
		paths = append(paths, path)
		rest = after
	}
	return paths, nil
}

// allRead is nil when every path in systemd's answer to DropInPaths is one of
// read, and otherwise an error that names the first that is not.
func allRead(listed string, read []string) error {
	paths, err := dropInPaths(listed)
	if err != nil {
		return err
	}
	for _, path := range paths {
		switch {
		case path == unprintable:
			return errors.New("this systemd does not print the name of a drop-in it reads for the unit, as an older one does not where the name has a space in it")
		case !slices.Contains(read, path):
			return fmt.Errorf("systemd reads a drop-in for the unit that was not read here: %s", terminal.Text(path))
		}
	}
	return nil
}

// unquotePath reads a path that systemd wrote between double quotes, from
// after the first of them, and answers what follows the last. It is not ok
// when the quotes do not end, or when an escape in them is none that is known
// here.
func unquotePath(quoted string) (path, rest string, ok bool) {
	const letters, controls = "abfnrtv", "\a\b\f\n\r\t\v"
	var name strings.Builder
	for i := 0; i < len(quoted); i++ {
		switch c := quoted[i]; c {
		case '"':
			return name.String(), quoted[i+1:], true
		case '\\':
			if i++; i == len(quoted) {
				return "", "", false
			}
			if at := strings.IndexByte(letters, quoted[i]); at >= 0 {
				name.WriteByte(controls[at])
			} else if strings.IndexByte("\"\\$`", quoted[i]) >= 0 {
				name.WriteByte(quoted[i])
			} else {
				return "", "", false
			}
		default:
			name.WriteByte(c)
		}
	}
	return "", "", false
}

// errDropInsUnasked is systemd not answering which drop-ins it reads.
var errDropInsUnasked = errors.New("which drop-ins systemd reads is not known")
