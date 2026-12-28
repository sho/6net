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
	"syscall"
)

// maxLinks is how many symbolic links are followed in one path before it is
// given up as a loop, as the kernel gives one up.
const maxLinks = 40

// resolveUnder is where name leads for a process whose root directory is
// root: the path, written from that root, with every symbolic link in it
// followed inside that root. The directory /proc/<pid>/root is such a root.
//
// The system cannot be asked to do this by handing it root+name. It follows
// a relative link from where the link is, which stays under root, and a
// link whose target is absolute from the root of whoever asks, which is this
// command's and not the process's: such a link leads out of the process's
// file system and into this one's. So the path is walked here a name at a
// time, each looked at without being followed, and a link's target is taken
// up from root when it is absolute and from the link's own directory when it
// is not. `..` at the root stays at the root, as it does for the process.
//
// An error that is fs.ErrNotExist is a path that leads to nothing for that
// process. Any other is a path that could not be walked: a loop, a link that
// could not be read.
func resolveUnder(root, name string) (string, error) {
	at, rest, links := "/", name, 0
	for {
		rest = strings.TrimLeft(rest, "/")
		if rest == "" {
			return at, nil
		}
		part := rest
		if i := strings.IndexByte(rest, '/'); i >= 0 {
			part, rest = rest[:i], rest[i:]
		} else {
			rest = ""
		}
		switch part {
		case ".":
			continue
		case "..":
			at = path.Dir(at)
			continue
		}
		next := path.Join(at, part)
		info, err := os.Lstat(root + next)
		if err != nil {
			return "", err
		}
		if info.Mode()&os.ModeSymlink == 0 {
			if rest != "" && !info.IsDir() {
				return "", &os.PathError{Op: "lstat", Path: root + next, Err: syscall.ENOTDIR}
			}
			at = next
			continue
		}
		if links++; links > maxLinks {
			return "", &os.PathError{Op: "readlink", Path: root + next, Err: syscall.ELOOP}
		}
		target, err := os.Readlink(root + next)
		if err != nil {
			return "", err
		}
		if target == "" {
			return "", &os.PathError{Op: "readlink", Path: root + next, Err: syscall.ENOENT}
		}
		if strings.HasPrefix(target, "/") {
			at = "/"
		}
		rest = target + rest
	}
}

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
func apart(theirRoot, theirDir string, theirMounts []string, ourDir string, ourMounts []string) (string, error) {
	places := map[string]bool{}
	for _, rel := range under(theirMounts, theirDir) {
		places[rel] = true
	}
	for _, rel := range under(ourMounts, ourDir) {
		places[rel] = true
	}
	for rel := range places {
		theirs, theirErr := os.Lstat(theirRoot + path.Join(theirDir, rel))
		ours, ourErr := os.Lstat(filepath.Join(ourDir, rel))
		for _, err := range []error{theirErr, ourErr} {
			if err != nil && !errors.Is(err, fs.ErrNotExist) {
				return "", err
			}
		}
		if theirErr != nil && ourErr != nil {
			continue
		}
		if theirErr != nil || ourErr != nil || !os.SameFile(theirs, ours) {
			return rel, nil
		}
	}
	return "", nil
}

// apartFor is apart for a process of this machine, read from /proc.
func apartFor(pid int, dir string) (string, error) {
	var lists [2]string
	for i, file := range []string{fmt.Sprintf("/proc/%d/mountinfo", pid), "/proc/self/mountinfo"} {
		text, err := os.ReadFile(file)
		if err != nil {
			return "", err
		}
		lists[i] = string(text)
	}
	return apartUnder(fmt.Sprintf("/proc/%d/root", pid), dir, lists[0], lists[1])
}

// apartUnder is apart for the directory a unit names, dir, as a process with
// the root directory theirRoot and the mounts theirList finds it, against
// this command's own finding of it and ourList. The lists are the text of a
// mountinfo each.
//
// A mount is listed by the path it is at with no link left in it, so the
// name is followed to such a path on both sides before any mount is looked
// for under it: inside the process's root for the process (resolveUnder),
// and by the system for this command. A unit that names its directory
// through a link would otherwise have no mount under the name it gives, on
// either side, and whatever is mounted in the directory would not be seen.
func apartUnder(theirRoot, dir, theirList, ourList string) (string, error) {
	theirDir, err := resolveUnder(theirRoot, dir)
	if err != nil {
		return "", err
	}
	ourDir, err := filepath.EvalSymlinks(dir)
	if err != nil {
		return "", err
	}
	theirMounts, err := mountPoints(theirList)
	if err != nil {
		return "", fmt.Errorf("the mounts of the process: %w", err)
	}
	ourMounts, err := mountPoints(ourList)
	if err != nil {
		return "", fmt.Errorf("the mounts of this command: %w", err)
	}
	return apart(theirRoot, theirDir, theirMounts, ourDir, ourMounts)
}
