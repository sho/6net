package supervise

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"strconv"
	"strings"

	"github.com/sho/6net/client/internal/state"
)

// mountPoints is every place something is mounted, read from the text of a
// /proc/<pid>/mountinfo: the fifth field of each line, which is the place as
// that process names it from its own root, with the four characters the
// kernel writes as octal (space, tab, newline, backslash) put back.
//
// The kernel puts one space between two fields and a line feed after each
// line, and those four characters are the only ones it writes otherwise. So a
// line is cut at the space and at nothing else: every other character is
// part of a name, the spaces Unicode has besides (a no-break space, an
// ideographic one) and a carriage return among them. Cut at those, a place
// with one in its name is read as ending there, and a line whose fourth
// field has one reads as having its fifth somewhere else.
func mountPoints(mountinfo string) ([]string, error) {
	var points []string
	for _, line := range strings.Split(mountinfo, "\n") {
		if line == "" {
			continue
		}
		fields := strings.Split(line, " ")
		if len(fields) < 5 || !strings.HasPrefix(fields[4], "/") {
			return nil, fmt.Errorf("a line of it is not a mount's: %q", line)
		}
		point, err := unescapeMount(fields[4])
		if err != nil {
			return nil, err
		}
		points = append(points, point)
	}
	return points, nil
}

// unescapeMount undoes the kernel's octal escapes in a mount point.
func unescapeMount(s string) (string, error) {
	if !strings.Contains(s, `\`) {
		return s, nil
	}
	var out strings.Builder
	for i := 0; i < len(s); i++ {
		if s[i] != '\\' {
			out.WriteByte(s[i])
			continue
		}
		if i+3 >= len(s) {
			return "", fmt.Errorf("a mount point ends in the middle of an escape: %q", s)
		}
		code, err := strconv.ParseUint(s[i+1:i+4], 8, 8)
		if err != nil {
			return "", fmt.Errorf("a mount point has an escape that is not three octal digits: %q", s)
		}
		out.WriteByte(byte(code))
		i += 3
	}
	return out.String(), nil
}

// under is the places among points that are inside dir, each written from
// dir. The directory itself is not one: it is compared already.
func under(points []string, dir string) []string {
	var inside []string
	for _, point := range points {
		if rel, ok := strings.CutPrefix(point, strings.TrimSuffix(dir, "/")+"/"); ok && rel != "" {
			inside = append(inside, rel)
		}
	}
	return inside
}

// apart is the first place inside the state directory where a process has
// something else than is found here, or "" when there is none.
//
// The directory is theirDir under theirRoot for the process and ourDir here,
// and is one directory, by device and inode. What is in one directory is the
// same for everybody, except where something is mounted over a name in it:
// a process with a mount of its own there has another file, or another
// directory, under that name. So every place either side has a mount inside
// the directory (theirMounts and ourMounts, as mountPoints reads them) is
// looked at from both sides, and must be one thing by device and inode.
//
// The process's side is walked inside its root (followUnder), and not handed
// to the system as a path: a mount is listed at a path with no link in it,
// and a name in that path made a link since would be followed by the system
// from this command's root.
func apart(theirRoot *os.File, theirDir string, theirMounts []string, ourDir string, ourMounts []string) (string, error) {
	places := map[string]bool{}
	for _, rel := range under(theirMounts, theirDir) {
		places[rel] = true
	}
	for _, rel := range under(ourMounts, ourDir) {
		places[rel] = true
	}
	for rel := range places {
		same, err := sameUnder(theirRoot, path.Join(theirDir, rel), filepath.Join(ourDir, rel))
		if err != nil {
			return "", err
		}
		if !same {
			return rel, nil
		}
	}
	return "", nil
}

// sameUnder reports whether theirs, a path inside the process's root, and
// ours, a path of this command's, lead to one thing by device and inode, or
// both to nothing. An error is a path that could not be followed, on
// either side.
func sameUnder(theirRoot *os.File, theirs, ours string) (bool, error) {
	_, led, theirErr := followUnder(theirRoot, theirs)
	var theirInfo os.FileInfo
	if theirErr == nil {
		theirInfo, theirErr = led.Stat()
		led.Close()
	}
	ourInfo, ourErr := os.Stat(ours)
	for _, err := range []error{theirErr, ourErr} {
		if err != nil && !errors.Is(err, fs.ErrNotExist) {
			return false, err
		}
	}
	if theirErr != nil && ourErr != nil {
		return true, nil
	}
	return theirErr == nil && ourErr == nil && os.SameFile(theirInfo, ourInfo), nil
}

// difference is a place inside the state directory where a process has
// something else than is found here. The zero difference is none.
type difference struct {
	// place is where, written from the state directory.
	place string
	// link is the link in the state directory, or in its key directory,
	// that leads there, written from the state directory. It is "" for a
	// place something is mounted over in the directory itself.
	link string
}

// linkError is a link in the state directory that could not be followed,
// for the process or for this command, or under which a place could not be
// looked at. The link is as this command names it.
type linkError struct {
	link string
	err  error
}

func (e *linkError) Error() string { return "the link " + strconv.Quote(e.link) + ": " + e.err.Error() }
func (e *linkError) Unwrap() error { return e.err }

// linksApart is the first name in the state directory, or in its key
// directory, that is a link which leads the process somewhere else than it
// leads here, or no difference when there is none.
//
// What apart compares is what is mounted inside the directory. A name in
// the directory that is a link leads out of it, and what the daemon found
// at the end of the link is decided by what was mounted there for the
// daemon, which is nowhere inside the directory: with node.json a link to
// /srv/ids/node.json and the daemon started when something else was bound
// over /srv/ids, the directory is one directory, nothing is mounted in it,
// and the daemon runs another device's identity. An operator's own layout
// does that, with nobody planting anything. So each link is followed for
// the process, inside its root, and for this command, and the two must
// reach one thing by device and inode, or both nothing; and where they
// reach a directory, what is mounted inside it is compared as apart
// compares the state directory's own.
//
// Two directories are gone through: the state directory, and its key
// directory (state.TSNetDir) wherever that is, which holds the machine's
// key. A link deeper than those is not followed. Nor is anything seen that
// was replaced after the daemon opened its files, which no look at names
// can show.
//
// The names are read here, by this command: the directory is one directory
// for both, so what is in it is the same list for both, but for a name
// something is mounted over, and those apart has compared already.
func linksApart(theirRoot *os.File, theirDir string, theirMounts []string, ourDir string, ourMounts []string) (difference, error) {
	in := func(theirs, ours, shown string) (difference, error) {
		entries, err := os.ReadDir(ours)
		if err != nil {
			return difference{}, err
		}
		for _, entry := range entries {
			if entry.Type()&os.ModeSymlink == 0 {
				continue
			}
			name := entry.Name()
			theirLed, led, theirErr := followUnder(theirRoot, path.Join(theirs, name))
			var theirInfo os.FileInfo
			if theirErr == nil {
				theirInfo, theirErr = led.Stat()
				led.Close()
			}
			ourLed, ourErr := filepath.EvalSymlinks(filepath.Join(ours, name))
			var ourInfo os.FileInfo
			if ourErr == nil {
				ourInfo, ourErr = os.Stat(ourLed)
			}
			for _, err := range []error{theirErr, ourErr} {
				if err != nil && !errors.Is(err, fs.ErrNotExist) {
					return difference{}, &linkError{filepath.Join(ours, name), err}
				}
			}
			if theirErr != nil && ourErr != nil {
				// A link that leads nowhere, for both.
				continue
			}
			link := path.Join(shown, name)
			if theirErr != nil || ourErr != nil || !os.SameFile(theirInfo, ourInfo) {
				return difference{place: link, link: link}, nil
			}
			if !theirInfo.IsDir() {
				continue
			}
			inside, err := apart(theirRoot, theirLed, theirMounts, ourLed, ourMounts)
			if err != nil {
				return difference{}, &linkError{filepath.Join(ours, name), err}
			}
			if inside != "" {
				return difference{place: path.Join(link, inside), link: link}, nil
			}
		}
		return difference{}, nil
	}
	if found, err := in(theirDir, ourDir, ""); err != nil || found != (difference{}) {
		return found, err
	}
	// The key directory, wherever its name leads. It is one directory for
	// both by now: its name is in the state directory, a mount over it was
	// compared by apart, and a link was compared just above.
	theirKey, led, theirErr := followUnder(theirRoot, path.Join(theirDir, state.TSNetDir))
	isDir := false
	if theirErr == nil {
		info, err := led.Stat()
		led.Close()
		if err != nil {
			return difference{}, err
		}
		isDir = info.IsDir()
	}
	ourKey, ourErr := filepath.EvalSymlinks(filepath.Join(ourDir, state.TSNetDir))
	for _, err := range []error{theirErr, ourErr} {
		if err != nil && !errors.Is(err, fs.ErrNotExist) {
			return difference{}, err
		}
	}
	switch {
	case theirErr != nil && ourErr != nil:
		return difference{}, nil
	case theirErr != nil || ourErr != nil:
		return difference{place: state.TSNetDir}, nil
	case !isDir:
		return difference{}, nil
	}
	return in(theirKey, ourKey, state.TSNetDir)
}

// apartFor is apartUnder for a process of this machine, read from /proc.
func apartFor(pid int, dir string) (difference, error) {
	var lists [2]string
	for i, file := range []string{fmt.Sprintf("/proc/%d/mountinfo", pid), "/proc/self/mountinfo"} {
		text, err := os.ReadFile(file)
		if err != nil {
			return difference{}, err
		}
		lists[i] = string(text)
	}
	return apartUnder(fmt.Sprintf("/proc/%d/root", pid), dir, lists[0], lists[1])
}

// apartUnder is the first place where the directory a unit names, dir, holds
// something else for a process with the root directory theirRoot and the
// mounts theirList than it holds for this command, with ourList: a place
// something is mounted over (apart), or a link that leads the two apart
// (linksApart). The lists are the text of a mountinfo each.
//
// A mount is listed by the path it is at with no link left in it, so the
// name is followed to such a path on both sides before any mount is looked
// for under it: inside the process's root for the process (followUnder),
// and by the system for this command. A unit that names its directory
// through a link would otherwise have no mount under the name it gives, on
// either side, and whatever is mounted in the directory would not be seen.
func apartUnder(theirRoot, dir, theirList, ourList string) (difference, error) {
	return apartAt(theirRoot, dir, dir, theirList, ourList)
}

// apartAt is apartUnder for a directory the process names theirs and this
// command names ours. On a machine they are one name. A test, which has no
// second file system to be the process's, gives this command the name the
// directory has from outside the root it made.
func apartAt(theirRoot, theirs, ours, theirList, ourList string) (difference, error) {
	root, err := os.Open(theirRoot)
	if err != nil {
		return difference{}, err
	}
	defer root.Close()
	theirDir, led, err := followUnder(root, theirs)
	if err != nil {
		return difference{}, err
	}
	led.Close()
	ourDir, err := filepath.EvalSymlinks(ours)
	if err != nil {
		return difference{}, err
	}
	theirMounts, err := mountPoints(theirList)
	if err != nil {
		return difference{}, fmt.Errorf("the mounts of the process: %w", err)
	}
	ourMounts, err := mountPoints(ourList)
	if err != nil {
		return difference{}, fmt.Errorf("the mounts of this command: %w", err)
	}
	if place, err := apart(root, theirDir, theirMounts, ourDir, ourMounts); err != nil || place != "" {
		return difference{place: place}, err
	}
	return linksApart(root, theirDir, theirMounts, ourDir, ourMounts)
}
