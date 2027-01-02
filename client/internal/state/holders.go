package state

import (
	"errors"
	"fmt"
	"os"
	"slices"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/terminal"
)

// LockHolder is a process the system's lock table names as holding a lock:
// its number, and its own name for itself with the terminal's controls taken
// out.
type LockHolder struct {
	PID     int
	Command string

	// UID is the account the process was started by, and -1 where that is not known.
	// Ended says that it took the lock and has ended.
	UID   int
	Ended bool
	// Directory says that it is named for the directory itself, and not for the lock
	// file alone. LockedBy and LocksOn answer it, and Holders does not.
	Directory bool
	// Shared says that every lock it is named for is a shared one, which keeps out
	// nobody that only asks (Unoccupied). LockedBy and LocksOn answer it, and Holders
	// does not.
	Shared bool
	// Waits says that it is named for waiting, and has the lock as soon as whoever holds
	// it lets go. LocksOn answers it, and Holders and LockedBy leave such a process out.
	Waits bool
}

// String is how a sentence names it.
func (h LockHolder) String() string {
	who := fmt.Sprintf("process %d", h.PID)
	if h.Command != "" {
		who += " (" + terminal.Name(h.Command) + ")"
	}
	switch {
	case h.Ended:
		who += ", which has ended since,"
	case h.UID >= 0:
		who += fmt.Sprintf(", of uid %d,", h.UID)
	}
	return who
}

// LockedBy is Holders for a caller that has to tell nobody from not knowing: every
// process the table names for the state directory at dir or for its lock file, each
// once, with an error where the directory, the file or the table cannot be read. It
// takes no lock. A link by either name is not followed.
//
// Nobody is still no proof: see Holders for what the table leaves out.
func LockedBy(dir string) ([]LockHolder, error) {
	all, err := LocksOn(dir)
	return slices.DeleteFunc(all, func(h LockHolder) bool { return h.PID == 0 || h.Waits }), err
}

// LocksOn is LockedBy with the locks of which the table does not say who took them, which
// are a holder that is process 0, and with every process that waits for a lock there
// (LockHolder.Waits), which is named for that apart from a lock it has.
func LocksOn(dir string) ([]LockHolder, error) { return locksOn(dir) }

// ErrNoLockTable is a system that keeps no table of locks, or one that cannot be read.
// An error of LockedBy that is not this one is about the directory.
var ErrNoLockTable = errors.New("the system's table of locks cannot be read")

// Holders are the processes the system's lock table names as holding the
// lock on the state directory at dir: on the directory, which every 6net
// locks, and on its lock file, which a current one locks first. Each process
// is named once. It follows links, as Unoccupied does, and takes nothing.
//
// It is for a caller that knows the directory is held (Unoccupied) and has
// to know by whom before it stops a service for it: a lock says that
// something holds a directory, and only the table says what. It names nobody
// where the table names nobody (holderOf): for a holder in another process
// namespace, on a file system that reports another device for a file than
// the one it is locked by, on a system that keeps no such table, and for a
// lock file this account may not open. So an empty answer is not knowing,
// and never that the directory is free.
//
// What is named is who took each lock. A program that took one and handed
// the open directory to another, and ended, is still the one named.
func Holders(dir string) []LockHolder {
	d, err := os.OpenFile(dir, os.O_RDONLY|unix.O_DIRECTORY, 0)
	if err != nil {
		return nil
	}
	defer d.Close()
	all := holdersOf(d)
	fd, err := openat(int(d.Fd()), lockFile, unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK)
	if err != nil {
		return all
	}
	f := os.NewFile(uintptr(fd), lockFile)
	defer f.Close()
	for _, holder := range holdersOf(f) {
		named := false
		for _, have := range all {
			named = named || have.PID == holder.PID
		}
		if !named {
			all = append(all, holder)
		}
	}
	return all
}

// HeldDirectory is a directory the system's lock table names a process as
// holding, as a 6net holds its state directory.
type HeldDirectory struct {
	// PID is the process the table names.
	PID int
	// Path is the directory as that process's own open descriptor names it.
	Path string
	// Info is the directory itself: its device and inode.
	Info os.FileInfo
}

// HeldDirectories are the directories the system's lock table names
// processes as holding the way a 6net holds its state directory: by a lock
// (flock) on the directory itself, which every 6net that locks takes, or on
// a lock file (.lock) in it, which a current one takes first.
//
// It is read through each process's own open descriptors, and nothing is
// worked out from a name of this command's: a line of the table names a
// process, a device and an inode, and the process's descriptors say which
// of its open files that is. A lock on anything that is neither a directory
// nor a file called .lock in one is passed over: a daemon with an interface
// holds a lock on a file that is no state directory's, and may hold others.
//
// It is for one question: whether a service's daemon, over a state
// directory that nothing holds, is known to hold another. It answers
// nothing where that cannot be read: on a system that keeps no such table,
// for a process in another process namespace, for one whose descriptors
// this account may not read, on a file system that reports another device
// for a file than the one it is locked by, and for a process that ended
// between the two reads. So an empty answer is not knowing, and never that
// a process holds nothing.
func HeldDirectories() []HeldDirectory { return heldDirectories() }
