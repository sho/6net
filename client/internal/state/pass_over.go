package state

import (
	"bytes"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"time"

	"golang.org/x/sys/unix"
)

// In a directory that is root's on Linux, and that nobody else may write in, the lock
// file decides who runs the device. The directory's own lock is anybody's who has the
// directory open, and is there for a 6net that knows no lock file. So root's daemon
// passes it over where the system's lock table shows that what has it is no such 6net.
//
// The lock file has to say itself that it decides (mark). A lock file is made by
// whoever first asks for the lock, so that one is there says nothing of what ran on the
// directory as it was made.

// PassedOver is the lock on a state directory itself, which another process had as
// this daemon took the directory. The daemon has the lock file, and tries for the
// other lock until it has that too.
type PassedOver struct {
	// Holder is the process the system's lock table named.
	Holder LockHolder
	// Ended answers once: nil as this daemon has the directory's lock too, and a
	// HeldDirError as the daemon has to end. That is where a process has the lock that
	// may be a 6net that knows no lock file, and where the directory's lock file is not
	// the one this daemon has. Nothing is tried after that.
	Ended <-chan error
	// Untold answers as two looks in a row could not tell whether who has the lock is
	// such a 6net, and again only once a look could: with the process the table names,
	// and with one with no number where it names none. That ends no daemon.
	Untold <-chan LockHolder

	stop, done chan struct{}
}

// passes is how often the lock table is read before a holder is not known, and
// passEvery how long there is between two tries for a lock that was passed over, by
// passAfter. A test shortens the one, or has the other come when it says.
const passes = 3

var (
	passEvery = time.Second
	passAfter = time.After
)

// standing is what the lock table says of who has a directory's lock.
type standing int

const (
	// nobody is no process named, or a table that was not read to its end.
	nobody standing = iota
	// passable is that every process named is one no 6net that runs here can be.
	passable
	// unsure is a process of which that cannot be told.
	unsure
	// older is a process that may be a 6net that knows no lock file: one that is wholly
	// root's, and has the lock or does not let it be seen whether it has.
	older
)

// rootsOwn says whether the open directory d and its lock file f, which this program
// has the lock on, are ones in which the file can decide: this is root on Linux, the
// directory is root's and nobody else may write in it, and the file is root's and
// nobody else may open it.
func rootsOwn(d, f *os.File) bool {
	if !rootsStart() {
		return false
	}
	var dir, file unix.Stat_t
	if unix.Fstat(int(d.Fd()), &dir) != nil || unix.Fstat(int(f.Fd()), &file) != nil {
		return false
	}
	return whose(d.Name(), dir.Uid) == 0 && dir.Mode&0o022 == 0 &&
		whose(filepath.Join(d.Name(), lockFile), file.Uid) == 0 && file.Mode&0o077 == 0
}

// markOf is what the lock file f says where it decides. It names the file, by device
// and inode, so that a copy of it says nothing of itself.
func markOf(f *os.File) ([]byte, error) {
	var st unix.Stat_t
	if err := unix.Fstat(int(f.Fd()), &st); err != nil {
		return nil, err
	}
	return fmt.Appendf(nil, "6net lock file 1 %d %d\n", st.Dev, st.Ino), nil
}

// marked says whether the lock file f says that it decides. All it holds has to be
// the mark: less is one that was being written as its writer ended.
func marked(f *os.File) bool {
	is, err := markOf(f)
	if err != nil {
		return false
	}
	has := make([]byte, len(is)+1)
	n, _ := f.ReadAt(has, 0)
	return bytes.Equal(has[:n], is)
}

// mark has the lock file f, in a directory where it can decide (rootsOwn), say that it
// does. It is for one that has both locks, exclusive. No 6net ran on the directory then,
// and from then on one that knows no lock file is root's, since nobody else can write
// there, and is known by that (processStands). One that only asks has f open to be read
// alone (openLockFile), and writes nothing.
//
// That is so of a directory that only `6net install` has given from one account to
// another (Unmark), and that one machine's 6net has. Nothing here sees that its owner was
// changed by hand and back, or that a container has it mounted with other accounts.
//
// One that cannot be written says nothing, and no daemon passes a lock over by it. That
// is no reason to refuse one that has both.
func mark(f *os.File) {
	is, err := markOf(f)
	if err != nil || marked(f) {
		return
	}
	if _, err := f.WriteAt(is, 0); err == nil {
		f.Truncate(int64(len(is)))
	}
}

// Unmark has the lock file in the open state directory d say no more that it decides.
// It is for whoever gives the directory to another account, before anything in it is
// given: a 6net of that account's may run there, and the directory be root's again. The
// directory is root's as it is called, so that nobody puts another file in the place of
// the one that is looked at. What is not there, or is empty, or is not a file with this
// one name says nothing of this directory as it is, and is left.
func Unmark(d *os.File) error {
	var st unix.Stat_t
	err := fstatat(int(d.Fd()), lockFile, &st)
	if err == unix.ENOENT || err == nil && (st.Mode&unix.S_IFMT != unix.S_IFREG || st.Nlink != 1 || st.Size == 0) {
		return nil
	}
	fd := -1
	if err == nil {
		fd, err = openToEmpty(int(d.Fd()), lockFile, unix.O_WRONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK)
	}
	if err == nil {
		err = unix.Ftruncate(fd, 0)
		unix.Close(fd)
	}
	if err != nil {
		return &os.PathError{Op: "emptying", Path: filepath.Join(d.Name(), lockFile), Err: err}
	}
	return nil
}

// openToEmpty opens what Unmark has looked at. A test puts something else there first.
var openToEmpty = openat

// passOver asks who has the lock on the open directory d, which was refused to this
// daemon. f is the lock file, which the daemon has and which decides. It answers what
// is passed over, with the tries for that lock begun, or nil with the lock taken after
// all, or the error to refuse the directory with.
//
// Two looks in a row have to say it, and the lock is tried again in between: what is
// passed over has it still, and one that lets go and takes it again is met in one of
// the two.
//
// Nothing is where the system does not say of this daemon's own lock file that it has the
// lock: it would say nothing of another's either.
func passOver(d, f *os.File) (*PassedOver, error) {
	if !showsItsLock(f) {
		return nil, heldBy(d, holderOf(d), notAsked)
	}
	seen := false
	var who LockHolder
	for range passes {
		h, is := holderStands(d)
		if is != nobody {
			who = h
		}
		if is == passable && seen {
			p := &PassedOver{Holder: who}
			p.tries(d, f)
			return p, nil
		}
		seen = is == passable
		if err := lock(d, unix.LOCK_EX); !errors.Is(err, ErrBusy) {
			return nil, err
		}
	}
	return nil, heldBy(d, who, notPassable)
}

// tries tries for the lock on the open directory d until it has it, until the daemon
// has to end, or until end is called. The daemon has to end where a 6net that knows no
// lock file has the lock, and where the name of the lock file no longer leads to f: what
// it leads to is another program's to take. A holder that cannot be told from an older
// 6net is no reason to end a daemon that runs: any account can come and go there. It is
// said (Untold), and not at the first look, since a lock that was let go between the try
// and the look has nobody named for it.
func (p *PassedOver) tries(d, f *os.File) {
	ended, untold := make(chan error, 1), make(chan LockHolder, 1)
	p.Ended, p.Untold, p.stop, p.done = ended, untold, make(chan struct{}), make(chan struct{})
	every, after := passEvery, passAfter
	go func() {
		defer close(p.done)
		not := 0 // how many looks in a row could not tell
		for {
			select {
			case <-p.stop:
				return
			case <-after(every):
			}
			if replacedAt(d, f) {
				ended <- heldBy(d, holderOf(d), replaced)
				return
			}
			if lock(d, unix.LOCK_EX) == nil {
				ended <- nil
				return
			}
			switch who, is := holderStands(d); is {
			case older:
				ended <- heldBy(d, who, notPassable)
				return
			case passable:
				not = 0
			default:
				if not++; not == 2 {
					select {
					case untold <- who:
					default: // Nobody reads it, and the tries go on.
					}
				}
			}
		}
	}()
}

// replacedAt says whether the lock file's name in d leads to no file, or to another than
// f. Where that cannot be told it has not been found.
func replacedAt(d, f *os.File) bool {
	var named unix.Stat_t
	err := fstatat(int(d.Fd()), lockFile, &named)
	return err == unix.ENOENT || err == nil && !sameFileAt(d, f)
}

// end stops the tries, and answers once there are no more.
func (p *PassedOver) end() {
	close(p.stop)
	<-p.done
}

// LockAnew has the lock file of the directory that the store holds be a new one, which
// no other program can have open. It is for root's install, with the directory
// root's and the service stopped. The new file is locked before it has the name, and
// the old one is let go after that: whoever has the old one open finds that the name
// leads elsewhere, and opens it again (take). So is it marked before it has the name.
func (s *Store) LockAnew() error {
	if s.taken == nil || s.taken.file == nil {
		return errNotHeld
	}
	dir := int(s.held.Fd())
	// What an install that was killed here has left.
	names, err := s.names()
	if err != nil {
		return err
	}
	for _, name := range names {
		if of, ok := numbered(name); ok && of == "."+lockFile {
			if err := s.unlink(name); err != nil {
				return err
			}
		}
	}
	failed := func(err error) error {
		return fmt.Errorf("making the lock file %s anew: %w", filepath.Join(s.Dir, lockFile), err)
	}
	f, name, err := createIn(dir, s.Dir, "."+lockFile+".")
	if err != nil {
		return failed(err)
	}
	if err = f.Chmod(filePerm); err == nil {
		err = lock(f, unix.LOCK_EX)
	}
	if err == nil {
		if rootsOwn(s.held, f) {
			mark(f)
		}
		err = unix.Renameat(dir, name, dir, lockFile)
	}
	if err != nil {
		unix.Unlinkat(dir, name, 0)
		f.Close()
		return failed(err)
	}
	unlock(s.taken.file)
	s.taken.file.Close()
	s.taken.file = f
	return nil
}
