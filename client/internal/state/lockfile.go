package state

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/exitcodes"
)

// lockFile is the file in a state directory whose lock is the directory's.
//
// The lock used to be on the directory alone. A lock (flock) needs nothing
// but an open descriptor, and a directory is opened by anyone who may read
// it: so anyone who could ever open a state directory, before it was closed
// to them or because it never was, could hold its lock for as long as they
// kept the descriptor, and a daemon ended busy on a directory nothing was
// running. A file made owner-only is opened by its owner and by root and by
// nobody else at any time in its life, so nobody else can hold its lock.
//
// A 6net that knows no lock file locks the directory alone. So this one takes
// both, the file first and then the directory (take), and needs both, but for a
// daemon where the file decides (passOver).
//
// `leave`, `logout` and a discard keep the file: it holds nothing, and a
// program that is holding its lock must go on holding the same file.
const lockFile = ".lock"

// LockFileError is a state directory whose lock file is not one this program
// made, or is no longer as it made it: something a lock on it would say
// nothing by. What answers with it carries the exit code Usage
// (exitcodes.Of): it is as wrong on the next start as on this one, and
// whoever keeps the directory has to look.
type LockFileError struct {
	// Path is the lock file.
	Path string
	// Why is what is wrong with it, as the rest of a sentence about it.
	Why string
}

func (e *LockFileError) Error() string {
	return fmt.Sprintf("the state directory's lock file, %s, %s, so a lock on it would not say who holds the directory. "+
		"6net makes that file itself, as a file only its owner can open. Look at what is there, remove it, and run this again", e.Path, e.Why)
}

// HeldDirError is a state directory that is itself locked while its lock
// file is free. A program of this version or later holds the file, and holds
// it first, so whatever holds the directory did not take the file that is
// there now: a 6net from before the lock was a file, a current 6net whose
// lock file was removed while it ran (it holds the one that was removed, and
// this program made another), or any other program that has the directory
// open and has locked it. Which of the three is not known, and is not said.
//
// It is busy like any other held directory (errors.Is ErrBusy), and what
// answers with it carries the exit code Temporary: the directory is free
// once that program is gone.
//
// A daemon that passed the directory's own lock over (PassedOver) ends with it too,
// where such a 6net has that lock by then or the daemon's lock file is not the
// directory's any more.
type HeldDirError struct {
	// Dir is the state directory.
	Dir string
	// PID is the process the system says holds the lock on the directory,
	// and 0 where it does not say: on a system with no lock table to read,
	// for a holder in another process namespace, for a lock held from
	// another machine, or when the table may not be read. Command is that
	// process's name, where it can be read, with the terminal's controls
	// taken out of it: a process names itself, and the name is printed.
	//
	// The table names whoever took the lock. That program may have handed
	// the open directory on and ended, and its number may be another
	// program's by now, so the name is a place to look and not a holder.
	PID     int
	Command string
	// UID is the account that process was started by, and -1 where that is not
	// known.
	UID int

	// of is what the lock file had to do with it.
	of heldOf
}

// heldOf is why a directory is held to one who would pass over its own lock.
type heldOf int

const (
	// notAsked is one who passes nothing over, or a directory whose lock file never
	// decides.
	notAsked heldOf = iota
	// unmarked is a lock file that does not say that it decides (marked).
	unmarked
	// notPassable is a lock file that decides, and a holder that is not passed over.
	notPassable
	// replaced is a daemon that passed the lock over, and whose lock file is no
	// longer the one in the directory.
	replaced
)

func (e *HeldDirError) Error() string {
	who := ""
	if e.PID != 0 {
		who = fmt.Sprintf(" The system's lock table names %s as the one that took the lock, which may not be what holds it now.", LockHolder{PID: e.PID, UID: e.UID, Command: e.Command})
	}
	switch e.of {
	case replaced:
		return fmt.Sprintf("the lock file (%s) in the state directory %s is not the one that this daemon holds: it was removed, or another was put in its place. "+
			"The daemon ran while another process had a lock on the directory itself, and its lock file no longer keeps another 6net from starting, so it has ended.%s "+
			"Once nothing has a lock on the directory, the next start puts this right", lockFile, e.Dir, who)
	case unmarked:
		who += " The lock file does not say that it alone decides who runs here, so no lock on the directory is passed over. The next start with the directory free writes that into it."
	case notPassable:
		if e.PID == 0 {
			who = " The system's lock table names no process for it, so whether it is an older 6net is not known."
		}
	}
	return fmt.Sprintf("the state directory %s is locked while its lock file (%s) is free, and a current 6net holds that file first. "+
		"What holds the directory is a 6net from before the lock was a file, a current 6net whose lock file was removed while it ran, or another program that has the directory open and has locked it.%s Stop whatever holds the directory, and run this again",
		e.Dir, lockFile, who)
}

// Is makes a directory held this way busy to everything that asks whether a
// directory is busy.
func (e *HeldDirError) Is(target error) bool { return target == ErrBusy }

// held is a state directory's lock as take took it: the lock file, open and
// locked, and the directory, locked on the descriptor take was given.
type held struct {
	dir  *os.File
	file *os.File
	// over is the directory's own lock, where that was passed over.
	over *PassedOver
	// here counts it among what this program holds, and alone says that it is exclusive.
	here  *hereHeld
	alone bool
}

// release lets the lock go, in the reverse of the order it was taken in: the
// directory and then the file. A program that arrives in between finds the
// file held and is busy. The other way round, it would get the file, find
// the directory held, and take this program for one that is not a current
// 6net. The directory's descriptor is the caller's to close.
func (h *held) release() {
	if h == nil {
		return
	}
	if h.here != nil {
		h.here.Lock()
		defer h.here.Unlock()
		delete(h.here.locks, h)
		if h.alone {
			h.here.alone--
		}
		h.here = nil
	}
	if h.over != nil {
		h.over.end()
		h.over = nil
	}
	if h.dir != nil {
		unlock(h.dir)
		h.dir = nil
	}
	if h.file != nil {
		unlock(h.file)
		h.file.Close()
		h.file = nil
	}
}

// unlock lets go of the lock on the open file f. Closing f is not enough: a command that
// this program is starting has all its open files until it runs, and the lock with them.
func unlock(f *os.File) {
	for flock(int(f.Fd()), unix.LOCK_UN) == unix.EINTR {
	}
}

// take takes the lock on the open state directory d without waiting:
// exclusive (unix.LOCK_EX) for a program that runs the device or changes its
// identity, shared (unix.LOCK_SH) for one that asks whether anything does.
// It is the one way the lock is taken, whoever takes it.
//
// The lock is the file's and the directory's, both, in that order. Every
// program of this version takes them in that order and without waiting, so:
//
//   - none waits for another, and there is nothing to deadlock on;
//   - a program holds the directory only while it holds the file, so of two
//     that arrive together one is refused at the file and never tries the
//     directory. Neither is left holding one while the other holds the
//     other;
//   - a failure at the directory lets the file go before it answers.
//
// A program from before the file locks the directory alone. It refuses this
// one at the directory, and this one, holding the directory, refuses it:
// each still excludes the other, both ways round.
//
// The file is made when it is not there, by whoever asks, a program that
// only asks included: one that asked the directory alone could hold it at
// the moment another made the file and came for the directory, and be taken
// for a program that is not a current 6net. Where a program that only asks
// cannot make the file (a file system that is read-only, a directory it may
// not write in), it asks the directory alone, since nothing that could make
// the file there has made it.
//
// A directory held while the file is free is a HeldDirError. One that runs the
// daemon (beside) passes that lock over where the file decides and what holds the
// directory is no 6net (passOver): it has the file, and tries on for the directory.
// Everything else needs both.
//
// Root's lock file says that it decides once one that has both has said so in it
// (mark).
//
// A file that is not one this program made is a LockFileError. A directory that this
// same program holds is ErrHeldHere beside what it is (heldHere).
//
// A directory that this program has exclusively is refused, to one that only asks too,
// whatever the system's locks say of it (hereHeld.refusal).
func take(d *os.File, how int, beside bool) (*held, error) {
	here, err := hereOf(d)
	if err != nil {
		return nil, err
	}
	here.Lock()
	defer here.Unlock()
	if err := here.refusal(d); err != nil {
		return nil, err
	}
	h, err := takeBoth(d, how, beside)
	if err != nil {
		return nil, here.holder(err)
	}
	here.locks[h] = struct{}{}
	if h.here, h.alone = here, how == unix.LOCK_EX; h.alone {
		here.alone++
	}
	return h, nil
}

// takeBoth is take, for one that says nothing of this program.
func takeBoth(d *os.File, how int, beside bool) (*held, error) {
	for tries := 0; ; tries++ {
		f, err := openLockFile(d, how == unix.LOCK_EX)
		if err != nil {
			if how == unix.LOCK_SH && cannotMake(err) {
				// Nothing made, and nothing that can be made: the directory
				// is all there is to ask.
				if err := lock(d, how); err != nil {
					return nil, err
				}
				return &held{dir: d}, nil
			}
			return nil, err
		}
		if err := lock(f, how); err != nil {
			f.Close()
			return nil, err
		}
		// The lock is on the file that was opened. Whether that is still the
		// file by this name is looked at with the lock held: one removed and
		// made again in between is another file, which another program can
		// lock while this one holds the first.
		if !sameFileAt(d, f) {
			unlock(f)
			f.Close()
			if tries < 3 {
				continue
			}
			return nil, fmt.Errorf("the state directory's lock file, %s, is being replaced as fast as it is opened", filepath.Join(d.Name(), lockFile))
		}
		took := &held{dir: d, file: f}
		err = lock(d, how)
		switch {
		case err == nil && rootsOwn(d, f):
			mark(f)
		case !errors.Is(err, ErrBusy):
		case !beside || !rootsOwn(d, f):
			err = heldBy(d, holderOf(d), notAsked)
		case !marked(f):
			err = heldBy(d, holderOf(d), unmarked)
		default:
			took.over, err = passOver(d, f)
		}
		if err != nil {
			unlock(f)
			f.Close()
			return nil, err
		}
		return took, nil
	}
}

// heldBy is a HeldDirError for the open directory d. who is the process the lock
// table names, and one with no number where it names none.
func heldBy(d *os.File, who LockHolder, of heldOf) error {
	e := &HeldDirError{Dir: d.Name(), PID: who.PID, UID: who.UID, Command: who.Command, of: of}
	if who.PID == 0 {
		e.UID = -1
	}
	return exitcodes.Wrap(exitcodes.Temporary, e)
}

// cannotMake reports whether err is the lock file not being there and not
// being makeable by this program.
func cannotMake(err error) bool { return errors.Is(err, errCannotMake) }

// errCannotMake is what a makeError is, to whoever asks.
var errCannotMake = errors.New("the lock file cannot be made")

// makeError is the lock file not there, and the system refusing to make it.
type makeError struct {
	path string
	err  error
}

func (e *makeError) Error() string {
	return fmt.Sprintf("making the state directory's lock file, %s: %v. The directory must be one this program can write in", e.path, e.err)
}

func (e *makeError) Unwrap() error { return e.err }

func (e *makeError) Is(target error) bool { return target == errCannotMake }

// openLockFile opens the lock file in the open state directory d, by way of
// d and not by a path, and makes it when it is not there.
//
// For an exclusive lock it is opened for writing as well as reading: a file
// system that keeps its locks on a server (NFS) gives an exclusive one only
// to a descriptor that may write. Where the file is there and cannot be
// opened for writing (a file system that is read-only, a file its owner
// took its own write bit off, one marked immutable), it is opened for
// reading, which is all a local file system asks: a state directory that
// cannot be written in is then locked as it was before, with a file an
// earlier run made.
//
// A file it makes is empty, owner-only, and the directory owner's: a command
// run as root on a directory the service's account owns leaves a file that
// account's daemon can open.
//
// A file it finds is refused (LockFileError) unless it is what this would
// have made: a regular file and no link, that nobody but its owner may open,
// and whose owner is the directory's, root, or the account this program
// runs as. Anything else is something another account put there or changed,
// and a lock on it is one that account can hold, or a lock on some other
// file. So is one that is there and that this program may not open at all.
// Who may open the file is decided by its owner and mode, so how many names
// it has is not asked. Nothing is changed in a file that was found: it is
// not this program's to mend.
func openLockFile(d *os.File, exclusive bool) (*os.File, error) {
	dirfd := int(d.Fd())
	path := filepath.Join(d.Name(), lockFile)
	var dir unix.Stat_t
	if err := unix.Fstat(dirfd, &dir); err != nil {
		return nil, err
	}
	access := unix.O_RDONLY
	if exclusive {
		access = unix.O_RDWR
	}
	for tries := 0; ; tries++ {
		// Without waiting on what is opened: a pipe put there by this name
		// would otherwise hold the open until somebody wrote to it.
		fd, err := openat(dirfd, lockFile, access|unix.O_NOFOLLOW|unix.O_NONBLOCK)
		if exclusive && (err == unix.EROFS || err == unix.EACCES || err == unix.EPERM) {
			// Not to be written: on a read-only file system, with its
			// owner's write bit off, or marked so that nothing may change
			// it. It is read, as it was before it was opened for writing.
			fd, err = openat(dirfd, lockFile, unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK)
		}
		made := false
		if err == unix.ENOENT {
			fd, err = makeAt(dirfd, lockFile, access|unix.O_CREAT|unix.O_EXCL|unix.O_NOFOLLOW)
			if err == unix.EEXIST && tries < 3 {
				// Made by another program in between: it is opened as found.
				continue
			}
			if err != nil {
				return nil, &makeError{path: path, err: err}
			}
			made = true
		}
		if err != nil {
			// The name is there and was not opened. What a link, a socket or
			// a directory in the last place answers differs from one system
			// to the next, so what is there is looked at and not read off
			// the error. Each of these is as wrong on the next start as on
			// this one, and is refused as such: answered with the system's
			// error alone, a daemon would be started again every two
			// seconds to find the same thing.
			var st unix.Stat_t
			if unix.Fstatat(dirfd, lockFile, &st, unix.AT_SYMLINK_NOFOLLOW) == nil {
				why := ""
				switch {
				case st.Mode&unix.S_IFMT == unix.S_IFLNK:
					why = "is a symbolic link"
				case st.Mode&unix.S_IFMT != unix.S_IFREG:
					why = notAFile(&st)
				case err == unix.EACCES || err == unix.EPERM:
					if why = wrongOwner(&st, &dir); why == "" {
						why = fmt.Sprintf("cannot be opened by the account this runs as, uid %d: it belongs to uid %d and has mode %04o", euid(), ownerOf(&st), st.Mode&0o7777)
					}
				}
				if why != "" {
					return nil, exitcodes.Wrap(exitcodes.Usage, &LockFileError{Path: path, Why: why})
				}
			}
			return nil, fmt.Errorf("opening the state directory's lock file, %s: %w", path, err)
		}
		f := os.NewFile(uintptr(fd), d.Name())
		if made {
			if err := madeOurs(f, &dir); err != nil {
				f.Close()
				unix.Unlinkat(dirfd, lockFile, 0)
				return nil, &makeError{path: path, err: err}
			}
		}
		var st unix.Stat_t
		if err := unix.Fstat(fd, &st); err != nil {
			f.Close()
			return nil, err
		}
		why := ""
		switch {
		case st.Mode&unix.S_IFMT != unix.S_IFREG:
			why = notAFile(&st)
		case st.Mode&0o077 != 0:
			why = fmt.Sprintf("can be opened by more than its owner (mode %04o)", st.Mode&0o7777)
		default:
			why = wrongOwner(&st, &dir)
		}
		if why != "" {
			f.Close()
			return nil, exitcodes.Wrap(exitcodes.Usage, &LockFileError{Path: path, Why: why})
		}
		return f, nil
	}
}

// makeAt makes name in the open directory dir and opens it, closed to any
// program this one starts.
func makeAt(dir int, name string, flags int) (int, error) {
	for {
		fd, err := unix.Openat(dir, name, flags|unix.O_CLOEXEC, filePerm)
		if err != unix.EINTR {
			return fd, err
		}
	}
}

// notAFile is what is said of a lock file that is not a regular file, with
// what it is.
func notAFile(st *unix.Stat_t) string {
	what := "something else"
	switch st.Mode & unix.S_IFMT {
	case unix.S_IFDIR:
		what = "a directory"
	case unix.S_IFIFO:
		what = "a pipe"
	case unix.S_IFSOCK:
		what = "a socket"
	case unix.S_IFCHR, unix.S_IFBLK:
		what = "a device"
	}
	return "is not a regular file (it is " + what + ")"
}

// wrongOwner is what is said of a lock file that belongs to an account whose
// file it may not be, and nothing of one that belongs to the directory's
// owner, to root, or to the account this program runs as.
//
// A program that is root reaches this with the file open. One that is not
// reaches it with the file refused to it, since another account's file that
// only its owner may open is not opened by anybody else.
func wrongOwner(st, dir *unix.Stat_t) string {
	owner := ownerOf(st)
	if owner == dir.Uid || owner == 0 || int(owner) == euid() {
		return ""
	}
	return fmt.Sprintf("belongs to uid %d, which is not the directory's owner (uid %d), root, or the account this runs as", owner, dir.Uid)
}

// madeOurs makes a lock file this program has just made what one is: owner
// only, whatever the mask it was made under, and the directory owner's when
// this program is root and the directory is another account's.
func madeOurs(f *os.File, dir *unix.Stat_t) error {
	fd := int(f.Fd())
	if err := unix.Fchmod(fd, filePerm); err != nil {
		return err
	}
	if euid() == 0 && dir.Uid != 0 {
		if err := chown(fd, int(dir.Uid), int(dir.Gid)); err != nil {
			return err
		}
	}
	return nil
}

// ownerOf is the account a lock file that was found belongs to. A test that
// is not root stands in another, since it can make no file that is not its
// own.
var ownerOf = func(st *unix.Stat_t) uint32 { return st.Uid }

// chown is the system's. A test that is not root stands in one that records
// what it was asked.
var chown = unix.Fchown

// sameFileAt reports whether the lock file's name in d still leads to the
// file that is open as f.
func sameFileAt(d, f *os.File) bool {
	var opened, named unix.Stat_t
	if unix.Fstat(int(f.Fd()), &opened) != nil {
		return false
	}
	if unix.Fstatat(int(d.Fd()), lockFile, &named, unix.AT_SYMLINK_NOFOLLOW) != nil {
		return false
	}
	return opened.Dev == named.Dev && opened.Ino == named.Ino
}
