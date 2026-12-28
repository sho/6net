package supervise

import (
	"errors"
	"os"
	"path"
	"strings"
	"syscall"

	"golang.org/x/sys/unix"
)

// maxLinks is how many symbolic links are followed in one path before it is
// given up as a loop, as the kernel gives one up.
const maxLinks = 40

// followUnder is where name leads for a process whose root directory is the
// open directory root: the path, written from that root, with every
// symbolic link in it followed inside that root, and what is there, open.
// The directory /proc/<pid>/root, opened, is such a root.
//
// The system cannot be asked to do this by handing it root's path and name
// joined. It follows a relative link from where the link is, which stays
// under root, and a link whose target is absolute from the root of whoever
// asks, which is this command's and not the process's: such a link leads
// out of the process's file system and into this one's. So the path is
// walked here a name at a time, and a link's target is taken up from root
// when it is absolute and from the link's own directory when it is not.
// `..` at the root stays at the root, as it does for the process.
//
// Nor is it walked by paths. Each name is opened in the open directory
// before it, without following a link, and what is answered is what the
// last one opened is. A walk that worked the path out as text and then
// handed that text to the system to look at would be two walks, and a name
// in it replaced by a link in between would be followed by the system, from
// this command's root, on the second. Here there is no second: what is
// opened is what was walked to, and `..` goes back to a directory that is
// already open, never through the system.
//
// One kind of link has no text to take up. In a proc file system the links
// `self`, `cwd`, `exe`, the open files under `fd` and the rest lead whoever
// follows them to something of their own, and what is read from one here is
// this command's: `self` reads as this command's process, and `cwd` as this
// command's working directory, where the process would go to its own. A
// walk through one would say where this command is led and call it the
// process's. So a link found in a proc file system is not followed, and the
// walk ends with errProcLink, but for two: `self` with `root` after it,
// which is the process's own root and is taken up from the root, and `root`
// in a process's directory there, which reads as a path and is taken up as
// one (for another process's root that is not where the process goes, which
// errs toward finding a difference: the README says how).
//
// The caller closes what is answered. An error that is fs.ErrNotExist is a
// path that leads to nothing for that process. Any other is a path that
// could not be walked: a loop, a link that could not be read, a link in a
// proc file system.
func followUnder(root *os.File, name string) (at string, led *os.File, err error) {
	if walked != nil {
		defer func() {
			if err == nil {
				walked(at)
			}
		}()
	}
	return follow(root, name)
}

// errProcLink is a link in a proc file system, which the walk does not
// follow (followUnder).
var errProcLink = errors.New("it is a link in /proc, which leads each process that follows it to something of its own (its working directory, its program, a file it has open), so where it leads another process cannot be read")

// walked is told of every walk that ended on something, after it has ended
// and before its caller looks at what it ended on. Nothing sets it but a
// test, which changes the path then, as something else on the machine could.
var walked func(at string)

// linkFound is told of every link a walk finds, before the link's text is
// read. Nothing sets it but a test, which makes the name something else
// then, as something else on the machine could.
var linkFound func(dir *os.File, name string)

func follow(root *os.File, name string) (string, *os.File, error) {
	// The directories gone into below the root, each open, and their names.
	var dirs []*os.File
	var names []string
	closeAll := func() {
		for _, dir := range dirs {
			dir.Close()
		}
	}
	at := func() string { return "/" + strings.Join(names, "/") }
	rest, links := name, 0
	for {
		rest = strings.TrimLeft(rest, "/")
		if rest == "" {
			// A directory, or the root itself, which is opened again so that
			// what is answered is the caller's to close.
			last := root
			if len(dirs) > 0 {
				last = dirs[len(dirs)-1]
				dirs = dirs[:len(dirs)-1]
			}
			closeAll()
			if last != root {
				return at(), last, nil
			}
			again, err := openIn(root, ".")
			if err != nil {
				return "", nil, &os.PathError{Op: "open", Path: root.Name(), Err: err}
			}
			return "/", again, nil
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
			if len(dirs) > 0 {
				dirs[len(dirs)-1].Close()
				dirs, names = dirs[:len(dirs)-1], names[:len(names)-1]
			}
			continue
		}
		in := root
		if len(dirs) > 0 {
			in = dirs[len(dirs)-1]
		}
		shown := root.Name() + path.Join(at(), part)
		opened, err := openIn(in, part)
		var st unix.Stat_t
		link := false
		switch {
		case err == unix.ELOOP || err == unix.EMLINK:
			// A link, on a system that will not open one.
			link = true
		case err != nil:
			closeAll()
			return "", nil, &os.PathError{Op: "open", Path: shown, Err: err}
		default:
			if err := unix.Fstat(int(opened.Fd()), &st); err != nil {
				opened.Close()
				closeAll()
				return "", nil, &os.PathError{Op: "stat", Path: shown, Err: err}
			}
			link = st.Mode&unix.S_IFMT == unix.S_IFLNK
		}
		if link {
			if opened != nil {
				opened.Close()
			}
			if links++; links > maxLinks {
				closeAll()
				return "", nil, &os.PathError{Op: "readlink", Path: shown, Err: syscall.ELOOP}
			}
			proc, err := inProc(in)
			if err != nil {
				closeAll()
				return "", nil, &os.PathError{Op: "statfs", Path: in.Name(), Err: err}
			}
			if proc {
				after, isRoot := cutName(rest, "root")
				switch {
				case part == "self" && isRoot:
					// The process's own root.
					closeAll()
					dirs, names = nil, nil
					rest = after
					continue
				case part != "root":
					closeAll()
					return "", nil, &os.PathError{Op: "readlink", Path: shown, Err: errProcLink}
				}
			}
			if linkFound != nil {
				linkFound(in, part)
			}
			target, err := readlinkIn(in, part)
			if err == unix.EINVAL {
				// No longer a link: it is looked at again, as whatever it
				// has become, and counted, so that a name that keeps
				// changing is given up like a loop.
				rest = part + rest
				continue
			}
			if err != nil {
				closeAll()
				return "", nil, &os.PathError{Op: "readlink", Path: shown, Err: err}
			}
			if target == "" {
				closeAll()
				return "", nil, &os.PathError{Op: "readlink", Path: shown, Err: syscall.ENOENT}
			}
			if strings.HasPrefix(target, "/") {
				closeAll()
				dirs, names = nil, nil
			}
			rest = target + rest
			continue
		}
		if st.Mode&unix.S_IFMT == unix.S_IFDIR {
			dirs, names = append(dirs, opened), append(names, part)
			continue
		}
		// Not a directory: the end of the path, or a path through a file.
		if rest != "" {
			opened.Close()
			closeAll()
			return "", nil, &os.PathError{Op: "open", Path: shown, Err: syscall.ENOTDIR}
		}
		led := path.Join(at(), part)
		closeAll()
		return led, opened, nil
	}
}

// cutName reports whether the next name in rest is name, and what is left
// of rest after it.
func cutName(rest, name string) (after string, ok bool) {
	rest = strings.TrimLeft(rest, "/")
	after, ok = strings.CutPrefix(rest, name)
	if !ok || (after != "" && !strings.HasPrefix(after, "/")) {
		return "", false
	}
	return after, true
}

// openIn opens name in the open directory dir, itself and not what a link
// there leads to, for looking at and for opening what is in it: nothing is
// read through what it answers. A link is opened as a link where the system
// has a way to (walkFlags), and is ELOOP where it has none.
func openIn(dir *os.File, name string) (*os.File, error) {
	for {
		fd, err := unix.Openat(int(dir.Fd()), name, walkFlags|unix.O_NOFOLLOW|unix.O_NONBLOCK|unix.O_CLOEXEC, 0)
		if err == unix.EINTR {
			continue
		}
		if err != nil {
			return nil, err
		}
		return os.NewFile(uintptr(fd), path.Join(dir.Name(), name)), nil
	}
}

// readlinkIn is the target of the link name in the open directory dir.
func readlinkIn(dir *os.File, name string) (string, error) {
	for size := 256; ; size *= 2 {
		buf := make([]byte, size)
		n, err := unix.Readlinkat(int(dir.Fd()), name, buf)
		if err == unix.EINTR {
			size /= 2
			continue
		}
		if err != nil {
			return "", err
		}
		if n < size {
			return string(buf[:n]), nil
		}
	}
}
