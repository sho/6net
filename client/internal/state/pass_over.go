package state

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"time"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/exitcodes"
)

// In a directory that is root's on Linux, and that nobody else may write in, the lock
// file decides who runs the device. The directory's own lock is anybody's who has the
// directory open, and is there for a 6net that knows no lock file. So root passes it
// over where the system's lock table shows that what has it is no such 6net.

// PassedOver is the lock on a state directory itself, which another process had as
// this program took the directory. This program has the lock file, and tries for the
// other lock until it has that too.
type PassedOver struct {
	// Holder is the process the system's lock table named.
	Holder LockHolder
	// Ended answers once: nil as this program has the directory's lock too, and a
	// HeldDirError as a process has it that may be another 6net, and is not passed
	// over. Nothing is tried after that.
	Ended <-chan error

	stop, done chan struct{}
}

// PassedOver is what was passed over as the store's directory was taken, and nil where
// nothing was.
func (s *Store) PassedOver() *PassedOver {
	if s.taken == nil {
		return nil
	}
	return s.taken.over
}

// passes is how often the lock table is read before a holder is not known, and
// passEvery how long there is between two tries for a lock that was passed over. A
// test shortens it.
const passes = 3

var passEvery = time.Second

// standing is what the lock table says of who has a directory's lock.
type standing int

const (
	// nobody is no process named, or a table that was not read to its end.
	nobody standing = iota
	// passable is that every process named is one no 6net that runs here can be.
	passable
	// unsure is a process of which that cannot be told.
	unsure
	// older is a process that may be a 6net that knows no lock file.
	older
)

// decides says whether the lock file f, which this program has the lock on, decides
// for the open directory d: by root on Linux, where the directory is root's and
// nobody else may write in it, and the file is root's and nobody else may open it.
func decides(d, f *os.File) bool {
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

// passOver asks who has the lock on the open directory d, which was refused to this
// program. It answers what is passed over, with the tries for that lock begun, or nil
// with the lock taken after all, or the error to refuse the directory with.
//
// Two looks in a row have to say it, and the lock is tried again in between: what is
// passed over has it still, and one that lets go and takes it again is met in one of
// the two.
func passOver(d *os.File, how int) (*PassedOver, error) {
	seen := false
	var who LockHolder
	for range passes {
		h, is := holderStands(d)
		if is != nobody {
			who = h
		}
		if is == passable && seen {
			if how == unix.LOCK_SH {
				return nil, nil // Who only asks lets go at once.
			}
			p := &PassedOver{Holder: who}
			p.tries(d)
			return p, nil
		}
		seen = is == passable
		if err := lock(d, how); !errors.Is(err, ErrBusy) {
			return nil, err
		}
	}
	return nil, heldBy(d, who)
}

// heldBy is a HeldDirError in a directory where the lock file decides. who is the
// process the lock table names, and the zero one where it names none.
func heldBy(d *os.File, who LockHolder) error {
	e := &HeldDirError{Dir: d.Name(), PID: who.PID, UID: who.UID, Command: who.Command, decides: true}
	if who.PID == 0 {
		e.UID = -1
	}
	return exitcodes.Wrap(exitcodes.Temporary, e)
}

// tries tries for the lock on the open directory d until it has it, until a 6net that
// knows no lock file has, or until end is called. A holder that cannot be told from
// one is no reason to stop a program that runs: any account can come and go there.
func (p *PassedOver) tries(d *os.File) {
	ended := make(chan error, 1)
	p.Ended, p.stop, p.done = ended, make(chan struct{}), make(chan struct{})
	every := passEvery
	go func() {
		defer close(p.done)
		for wait := time.Duration(0); ; wait = every {
			select {
			case <-p.stop:
				return
			case <-time.After(wait):
			}
			if lock(d, unix.LOCK_EX) == nil {
				ended <- nil
				return
			}
			if who, is := holderStands(d); is == older {
				ended <- heldBy(d, who)
				return
			}
		}
	}()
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
// leads elsewhere, and opens it again (take).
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
		err = unix.Renameat(dir, name, dir, lockFile)
	}
	if err != nil {
		unix.Unlinkat(dir, name, 0)
		f.Close()
		return failed(err)
	}
	s.taken.file.Close()
	s.taken.file = f
	return s.held.Sync()
}
