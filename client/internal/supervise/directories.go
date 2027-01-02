package supervise

import (
	"context"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"strings"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/product"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/terminal"
)

// ErrUntrustedDirectory is an install refused because the daemon would run as
// root on a state or log directory another account could change, or because
// something in one of them is another account's to change; and on Linux, one
// whose state directory is not to be given to the account the daemon runs as
// (stateDirectory). The error names the path, and says what is wrong with it.
var ErrUntrustedDirectory = errors.New("supervise: the daemon this installs runs as root, and its state and log directories must be ones only root can change")

// ErrDirectoryUnread is an install refused, or a question left unanswered
// (CheckDirectories), because something on the way to the state or the log
// directory, or in one of them, could not be looked at. It is no pass.
var ErrDirectoryUnread = errors.New("supervise: whether only root can change the daemon's state and log directories could not be told")

// CheckDirectories says whether root's install of opts would take the state
// and log directories opts names. See the public package for what it promises.
func CheckDirectories(opts Options) error {
	opts = opts.withDefaults()
	if err := stateDirNoLink(opts.StateDir); err != nil {
		return err
	}
	p, err := platformFor(opts)
	if err != nil {
		return err
	}
	return opts.directories(context.Background(), p, nil)
}

// CheckStart says whether the daemon that an install of opts sets up would
// refuse the state directory at its start. See the public package for what it
// promises. The look is the start's own (state.CheckRootsStart), and so is the
// exit code (state.ForSupervisor).
func CheckStart(opts Options) error {
	opts = opts.withDefaults()
	if !opts.Interface {
		return nil
	}
	return state.ForSupervisor(state.CheckRootsStart(opts.StateDir, InstallGivesRoot(opts.Product, opts.StateDir)), true)
}

// InstallGivesRoot is what a daemon with an interface says to do about a state
// directory in which something is not root's, in a sentence without its full
// stop. The directory is named wherever it is not the one an install takes when
// it is given none. What the configuration names says nothing of that: a command
// that was given a directory has put it there.
func InstallGivesRoot(p product.ProductConfig, dir string) string {
	command := "sudo " + p.Resolve().Name + " install"
	if dir != product.Default().StateDir {
		command += " --state-dir " + shellWord(dir)
	}
	return "Run `" + command + "`, which gives it to root"
}

// directories holds the daemon's directories to what the daemon needs of them.
// It is the one check behind Install, PrepareDirectories and CheckDirectories.
// held is the state directory where the install has it open, or nil.
//
// On Linux that is the state directory, which is given to the account the
// daemon runs as: stateDirectory. The log directory is not asked about there:
// the daemon's output goes to the journal, and a log directory that is there
// is left as it is (makeLogDir).
//
// On macOS the daemon runs as root and there is no service user to give them
// to. What is asked there is that only root can change them: each directory on
// the path, from the root down, is root's and writable by nobody else, and so
// is the directory itself. What is missing at the end of a path is made by the
// install, and is root's then. A symbolic link on the way is followed when it
// is root's, as macOS's own /var is, and leads to what is there: no directory
// can be made through one that does not.
//
// In the directories it looks at what root's daemon and its supervisor open:
// the two log files, the names the state store uses, and everything under the
// engine's directory. Each is missing, or is root's own, writable by nobody
// else, with no other name, and no link. Any other name is left alone, and may
// be: nobody but root can add a name to a directory that has passed, or put
// another thing in a name's place, and neither the daemon nor its supervisor
// opens it. It belongs to whoever put it there: a command of 6net's own, as
// the directory the account commands keep, or the program that embeds this one.
//
// For the same reason one look is enough, and looking is all this does. A
// directory that is another account's is refused and not taken over: giving it
// to root would leave that account its access lists, the other names of its
// files, and the files it has open.
func (o Options) directories(ctx context.Context, p platform, held *os.File) error {
	if p.needsServiceUser {
		return o.stateDirectory(ctx, held)
	}
	l := o.looks()
	logs := Unit{Label: o.Label, LogDir: o.LogDir}
	for _, look := range []func() error{
		func() error { return l.in(o.StateDir, l.stateFiles) },
		func() error {
			return l.in(filepath.Dir(logs.stdoutPath()), func(dir *os.File) error {
				return worst(l.file(dir, filepath.Base(logs.stdoutPath())), l.file(dir, filepath.Base(logs.stderrPath())))
			})
		},
	} {
		if err := l.found(look()); err != nil {
			return err
		}
	}
	// Said last: a path that is known to be wrong is the better answer.
	if l.unread != nil {
		return fmt.Errorf("%w: %w", ErrDirectoryUnread, l.unread)
	}
	return nil
}

// looks is a look that has found nothing yet: a test's, or the system's.
func (o Options) looks() *rootsLook {
	if o.look != nil {
		l := *o.look
		return &l
	}
	return &rootsLook{top: "/", owner: func(_ string, uid uint32) uint32 { return uid }}
}

// rootsLook is one look at the two directories.
type rootsLook struct {
	// top is where every path starts, and owner whose a thing is. They are /
	// and the account the system names. A test stands in a directory of its
	// own, and root for the account that runs it.
	top   string
	owner func(path string, uid uint32) uint32
	// give stands in for changing the owner of what is open (giveOpen), which
	// only root can do. Nil changes it.
	give func(f *os.File, uid, gid int) error
	// locked stands in for the system's lock table (state.LockedBy, keptOut, and
	// state.LocksOn, CheckTakeable).
	locked func(dir string) ([]state.LockHolder, error)
	// runsAs stands in for the account a process runs as (daemonsUID).
	runsAs func(pid int) (uid int, err error)
	// unread is the first thing that could not be looked at.
	unread error
}

// notRoots is a path that fails the check, and why.
type notRoots struct{ path, why string }

func (e *notRoots) Error() string { return terminal.Text(e.path) + ": " + e.why }

// secondName is why a file with a second name is refused: whoever can change it
// there changes it here.
const secondName = "the file has another name as well, in a place that is not known"

// found sorts what a look ended with: a path that fails the check is the
// answer, and anything else is kept as unread.
func (l *rootsLook) found(err error) error {
	if not, is := err.(*notRoots); is {
		return fmt.Errorf("%w: %w", ErrUntrustedDirectory, not)
	}
	if err != nil && l.unread == nil {
		l.unread = err
	}
	return nil
}

// worst is the answer of several looks: the first path that fails, or else the
// first that could not be looked at.
func worst(errs ...error) error {
	var unread error
	for _, err := range errs {
		if _, not := err.(*notRoots); not {
			return err
		}
		if unread == nil {
			unread = err
		}
	}
	return unread
}

// in walks to the directory at name, which is a plain path, and has files look
// at what is in it. A directory that is not there yet has nothing in it.
func (l *rootsLook) in(name string, files func(dir *os.File) error) error {
	dir, there, err := l.walk(name)
	if err != nil {
		return err
	}
	defer dir.Close()
	if err := leadsTo(name, dir, there); err != nil || !there {
		return err
	}
	return files(dir)
}

// leadsTo is nil when the system, given the whole of name, comes to dir too, or
// where name is not there, comes as far as dir and no further. macOS has paths
// it does not take name by name (below /.vol, /.nofollow and /.resolve), and
// the install makes a directory, and the daemon and its supervisor open what is
// in it, by the whole path.
func leadsTo(name string, dir *os.File, there bool) error {
	whole, err := os.Stat(name)
	for at := name; !there && errors.Is(err, fs.ErrNotExist) && at != filepath.Dir(at); {
		at = filepath.Dir(at)
		whole, err = os.Stat(at)
	}
	if err != nil {
		return err
	}
	walked, err := dir.Stat()
	if err != nil {
		return err
	}
	if !os.SameFile(whole, walked) {
		return fmt.Errorf("%s leads somewhere else than its names do one by one", name)
	}
	return nil
}

// walk opens the directory at name, going down from the top through
// directories that are open, each of which has passed before a name in it is
// looked up: so nobody but root can change what a name leads to between the
// look and the open. Where the directory is not there, it answers the last one
// on the way that is.
func (l *rootsLook) walk(name string) (dir *os.File, there bool, err error) {
	if !filepath.IsAbs(name) {
		return nil, false, fmt.Errorf("%q is not an absolute path", name)
	}
	top, err := os.Open(l.top)
	if err != nil {
		return nil, false, err
	}
	dirs := []*os.File{top}
	defer func() {
		for _, d := range dirs {
			if d != dir {
				d.Close()
			}
		}
	}()
	var st unix.Stat_t
	if err := unix.Fstat(int(top.Fd()), &st); err != nil {
		return nil, false, &os.PathError{Op: "stat", Path: l.top, Err: err}
	}
	if err := worst(l.fit(l.top, &st), l.access(top, l.top)); err != nil {
		return nil, false, err
	}

	// missing counts the names gone through below the last directory that is
	// there. The install makes them, as root.
	links, missing := 0, 0
	// behind is how many names come after the link that is being followed, and
	// is -1 once what it leads to is there.
	link, behind := "", -1
	rest, err := l.below(name)
	if err != nil {
		return nil, false, err
	}
	for len(rest) > 0 {
		if len(rest) <= behind {
			behind = -1
		}
		part := rest[0]
		rest = rest[1:]
		switch {
		case part == "" || part == ".":
			continue
		case part == ".." && missing > 0:
			missing--
			continue
		case part == "..":
			if len(dirs) > 1 {
				dirs[len(dirs)-1].Close()
				dirs = dirs[:len(dirs)-1]
			}
			continue
		case missing > 0:
			missing++
			continue
		}
		in := dirs[len(dirs)-1]
		at := path.Join(in.Name(), part)
		if err := lookAt(in, part, &st); err != nil {
			if errors.Is(err, fs.ErrNotExist) {
				if behind >= 0 {
					return nil, false, fmt.Errorf("%s is a symbolic link that leads nowhere, and no directory can be made through it: %w", link, err)
				}
				missing = 1
				continue
			}
			return nil, false, err
		}
		if st.Mode&unix.S_IFMT == unix.S_IFLNK {
			if uid := l.owner(at, st.Uid); uid != 0 {
				return nil, false, &notRoots{at, fmt.Sprintf("it is a symbolic link owned by uid %d, not root, so that account could repoint it", uid)}
			}
			if links++; links > maxLinks {
				return nil, false, &os.PathError{Op: "open", Path: name, Err: unix.ELOOP}
			}
			to, err := readlinkIn(in, part)
			if err != nil {
				return nil, false, &os.PathError{Op: "readlink", Path: at, Err: err}
			}
			parts := strings.Split(to, "/")
			if filepath.IsAbs(to) {
				if parts, err = l.below(to); err != nil {
					return nil, false, err
				}
				for _, d := range dirs[1:] {
					d.Close()
				}
				dirs = dirs[:1]
			}
			if behind < 0 {
				link, behind = at, len(rest)
			}
			rest = append(parts, rest...)
			continue
		}
		next, err := l.open(in, part, &st)
		if err != nil {
			return nil, false, err
		}
		dirs = append(dirs, next)
	}
	return dirs[len(dirs)-1], missing == 0, nil
}

// below is the names of an absolute path, from the top down. Everything is
// below /. A test's path that is not below the test's top is an error.
func (l *rootsLook) below(name string) ([]string, error) {
	rest, ok := strings.CutPrefix(name, l.top)
	if !ok {
		return nil, fmt.Errorf("%s is not below %s", name, l.top)
	}
	return strings.Split(rest, "/"), nil
}

// open opens the directory by name in the open directory in, which st is of,
// once it has passed.
func (l *rootsLook) open(in *os.File, name string, st *unix.Stat_t) (*os.File, error) {
	at := path.Join(in.Name(), name)
	if st.Mode&unix.S_IFMT != unix.S_IFDIR {
		return nil, &os.PathError{Op: "open", Path: at, Err: unix.ENOTDIR}
	}
	if err := l.fit(at, st); err != nil {
		return nil, err
	}
	dir, err := openToLook(in, name, unix.O_DIRECTORY)
	if err != nil {
		return nil, err
	}
	if err := l.access(dir, at); err != nil {
		dir.Close()
		return nil, err
	}
	return dir, nil
}

// fit is whose a file or a directory is, and who may write to it by its mode.
func (l *rootsLook) fit(at string, st *unix.Stat_t) error {
	if uid := l.owner(at, st.Uid); uid != 0 {
		return &notRoots{at, fmt.Sprintf("it is owned by uid %d, not root, so that account could change it", uid)}
	}
	return writableByOthers(at, st)
}

// writableByOthers is who may write to a file or a directory by its mode.
func writableByOthers(at string, st *unix.Stat_t) error {
	if st.Mode&0o022 != 0 {
		mode := fs.FileMode(st.Mode & 0o777)
		if st.Mode&unix.S_IFMT == unix.S_IFDIR {
			mode |= fs.ModeDir
		}
		if st.Mode&unix.S_ISVTX != 0 {
			mode |= fs.ModeSticky
		}
		return &notRoots{at, fmt.Sprintf("it is %s, writable by accounts other than root", listed(mode))}
	}
	return nil
}

// access is what the owner and the mode of an open file or directory do not
// say on macOS: an access list that lets somebody change it, and a volume on
// which the owner that is shown means nothing.
func (l *rootsLook) access(f *os.File, at string) error {
	ignores, err := ignoresOwners(f)
	if err != nil {
		return &os.PathError{Op: "statfs", Path: at, Err: err}
	}
	if ignores {
		return &notRoots{at, "it is on a volume that ignores ownership, so any account could change it"}
	}
	allows, err := listAllowsChange(f)
	if err != nil {
		return &os.PathError{Op: "reading the access list of", Path: at, Err: err}
	}
	if allows {
		return &notRoots{at, "its access list (`ls -lde`) lets an account change it, whatever its mode says"}
	}
	return nil
}

// file looks at a file root's daemon or its supervisor opens by name.
//
// The first look is beside a daemon that may be running, whose engine writes a
// file under another name and renames it over the old one. So a name may go
// between the look at it and the open. It is missing then, as it would be a
// moment later: the directory has passed, and only root can have taken it out.
func (l *rootsLook) file(dir *os.File, name string) error {
	var st unix.Stat_t
	at := path.Join(dir.Name(), name)
	switch err := lookAt(dir, name, &st); {
	case errors.Is(err, fs.ErrNotExist):
		return nil
	case err != nil:
		return err
	}
	switch st.Mode & unix.S_IFMT {
	case unix.S_IFREG:
	case unix.S_IFLNK:
		return &notRoots{at, "it is a symbolic link, where there has to be a file or nothing"}
	default:
		return &notRoots{at, "it is not a regular file, where there has to be one or nothing"}
	}
	if err := l.fit(at, &st); err != nil {
		return err
	}
	if st.Nlink > 1 {
		return &notRoots{at, secondName}
	}
	f, err := openToLook(dir, name, 0)
	if errors.Is(err, fs.ErrNotExist) {
		return nil // Gone since, which is missing.
	}
	if err != nil {
		return err
	}
	defer f.Close()
	return l.access(f, at)
}

// stateFiles looks at what the daemon opens in its state directory.
func (l *rootsLook) stateFiles(dir *os.File) error {
	var all []error
	for _, name := range state.Names() {
		all = append(all, l.file(dir, name))
	}
	var st unix.Stat_t
	switch err := lookAt(dir, state.TSNetDir, &st); {
	case errors.Is(err, fs.ErrNotExist):
	case err != nil:
		all = append(all, err)
	default:
		all = append(all, l.tree(dir, state.TSNetDir, &st))
	}
	return worst(all...)
}

// tree looks at everything in the directory by name in the open directory in,
// however deep. The engine has names of its own there, which change with its
// releases, and nothing else keeps anything there.
func (l *rootsLook) tree(in *os.File, name string, st *unix.Stat_t) error {
	if st.Mode&unix.S_IFMT != unix.S_IFDIR {
		return &notRoots{path.Join(in.Name(), name), "it is not a directory, where there has to be one or nothing"}
	}
	dir, err := l.open(in, name, st)
	if errors.Is(err, fs.ErrNotExist) {
		return nil // Gone since, which is missing.
	}
	if err != nil {
		return err
	}
	defer dir.Close()
	names, err := dir.Readdirnames(-1)
	// Linux says so of a directory that is gone since it was opened.
	if err != nil && !errors.Is(err, fs.ErrNotExist) {
		return err
	}
	var all []error
	for _, name := range names {
		var st unix.Stat_t
		switch err := lookAt(dir, name, &st); {
		case errors.Is(err, fs.ErrNotExist):
		case err != nil:
			all = append(all, err)
		case st.Mode&unix.S_IFMT == unix.S_IFDIR:
			all = append(all, l.tree(dir, name, &st))
		default:
			all = append(all, l.file(dir, name))
		}
	}
	return worst(all...)
}

// lookAt is what is by name in the open directory dir, and not what it leads
// to.
func lookAt(dir *os.File, name string, st *unix.Stat_t) error {
	for {
		switch err := unix.Fstatat(int(dir.Fd()), name, st, unix.AT_SYMLINK_NOFOLLOW); err {
		case nil:
			return nil
		case unix.EINTR:
		default:
			return &os.PathError{Op: "lstat", Path: path.Join(dir.Name(), name), Err: err}
		}
	}
}

// openToLook opens what is by name in the open directory dir for reading, by
// no link, without waiting on it, and changes nothing.
func openToLook(dir *os.File, name string, flags int) (*os.File, error) {
	at := path.Join(dir.Name(), name)
	for {
		fd, err := unix.Openat(int(dir.Fd()), name, unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK|unix.O_CLOEXEC|flags, 0)
		switch err {
		case nil:
			return os.NewFile(uintptr(fd), at), nil
		case unix.EINTR:
		default:
			return nil, &os.PathError{Op: "open", Path: at, Err: err}
		}
	}
}
