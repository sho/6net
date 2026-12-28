package state

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"

	"golang.org/x/sys/unix"
)

// ErrBusy reports that another process holds the state directory: a running
// daemon, or a command that is changing the identity.
var ErrBusy = errors.New("device state busy, stop the running daemon first")

// euid is the account this process acts as. A test stands in another.
var euid = os.Geteuid

// As makes every check here take uid for the account this process runs as,
// until the function it returns is called. It is for a test, of this package
// or of a command that asks these checks: a directory that is another
// account's cannot be made without being root, and a test that is another
// account to the directory it made sees the same thing. No command calls it.
func As(uid int) (back func()) {
	was := euid
	euid = func() int { return uid }
	return func() { euid = was }
}

// OtherOwnerError reports a state directory that belongs to another account
// than the one this process runs as. Nothing in it is this process's to write.
type OtherOwnerError struct {
	Dir string
	// UID is the account the directory belongs to.
	UID int
}

func (e *OtherOwnerError) Error() string {
	return "state directory must be owned by the running account and writable only by it"
}

// ErrLinkedDir reports a state directory that is named by a symbolic link.
// Whose the link is says nothing about whose the directory is, so nothing is
// written through one.
var ErrLinkedDir = errors.New("the state directory is a symbolic link; name the directory it leads to, as the account that owns it")

// ErrUncleanDir reports a state directory named by a path that has something
// in it to work out: `.` or `..`, a doubled slash, or a slash at its end.
//
// A state directory is one thing everywhere, the path as it is written. Every
// file in it is reached by joining a name to that path (Store), which strikes
// `x/..` from it as text, while the system reads `..` as the directory above
// the one a link leads to, and follows a link in the last place when a slash
// comes after it. A path with any of those could have its lock in one
// directory and its files in another, so it is no state directory. A command
// makes the path plain (filepath.Clean) where it takes it, once, and nothing
// here does it again.
var ErrUncleanDir = errors.New("the state directory must be named by a plain path: no `.` or `..` in it, no doubled slash and no slash at its end")

// plain is the error for a path that cannot name a state directory at all.
func plain(dir string) error {
	if !filepath.IsAbs(dir) || filepath.Clean(dir) == "/" {
		return errors.New("use an absolute, dedicated state directory")
	}
	if filepath.Clean(dir) != dir {
		return ErrUncleanDir
	}
	return nil
}

// OwnedByAnother reports, with an OtherOwnerError, a state directory that
// exists and is another account's, and with ErrLinkedDir one that is a
// symbolic link. A directory that is not there is nil: whatever comes next
// says what is wrong with it. A path that is not plain is ErrUncleanDir,
// there or not.
func OwnedByAnother(dir string) error {
	if err := plain(dir); errors.Is(err, ErrUncleanDir) {
		return err
	}
	d, err := openOwned(dir)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	return d.Close()
}

// openOwned opens a state directory that is this account's. The directory is
// opened without following a link in its last place, and its owner is read
// from what was opened: so what the caller goes on to write, it writes in the
// directory that was checked, by way of the open directory and not by name.
func openOwned(dir string) (*os.File, error) {
	d, err := os.OpenFile(dir, os.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW, 0)
	if err != nil {
		// What a link in the last place answers differs from one system to
		// the next, so it is looked at and not read off the error.
		var stat unix.Stat_t
		if unix.Lstat(dir, &stat) == nil && stat.Mode&unix.S_IFMT == unix.S_IFLNK {
			return nil, ErrLinkedDir
		}
		return nil, err
	}
	var stat unix.Stat_t
	if err := unix.Fstat(int(d.Fd()), &stat); err != nil {
		d.Close()
		return nil, err
	}
	if int(stat.Uid) != euid() {
		d.Close()
		return nil, &OtherOwnerError{Dir: dir, UID: int(stat.Uid)}
	}
	return d, nil
}

// ErrOpenDir reports a state directory that its group, or everybody, may
// write in.
var ErrOpenDir = errors.New("state directory must be owned by the running account and writable only by it")

// OpenFit opens a state directory that Exclusive would take, and takes
// nothing: no lock, and nothing made or written. It applies every check
// Exclusive makes of a directory. The path is absolute, not the root, and
// plain (ErrUncleanDir), so that the directory opened is the one every file
// of a Store on that path is in; the directory is not named by a symbolic
// link (ErrLinkedDir), is this account's
// (OtherOwnerError), and is writable by nobody else (ErrOpenDir). One that is
// not there is os.ErrNotExist.
//
// What it returns is the directory that was checked, open. A caller that
// goes on to write, after anything that takes time, writes by way of it and
// not by the name, which may lead somewhere else by then (SameDir).
func OpenFit(dir string) (*os.File, error) {
	if err := plain(dir); err != nil {
		return nil, err
	}
	d, err := openOwned(dir)
	if err != nil {
		return nil, err
	}
	var stat unix.Stat_t
	if err := unix.Fstat(int(d.Fd()), &stat); err != nil {
		d.Close()
		return nil, err
	}
	if stat.Mode&0o022 != 0 {
		d.Close()
		return nil, ErrOpenDir
	}
	return d, nil
}

// Fit is the error Exclusive would refuse a state directory with, lock
// aside, found without writing anything. A command that must undo something
// else before it takes the directory asks first. A directory that is not
// there is nil: Exclusive makes it.
func Fit(dir string) error {
	d, err := OpenFit(dir)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	return d.Close()
}

// SameDir reports whether dir still names the directory that was opened as
// d: a directory, by no link in its last place, with d's device and inode.
func SameDir(d *os.File, dir string) bool {
	var opened, named unix.Stat_t
	if unix.Fstat(int(d.Fd()), &opened) != nil || unix.Lstat(dir, &named) != nil {
		return false
	}
	return named.Mode&unix.S_IFMT == unix.S_IFDIR && named.Dev == opened.Dev && named.Ino == opened.Ino
}

// Exclusive runs fn holding the state directory, and refuses with ErrBusy when
// something else holds it.
//
// The store fn is given is on dir as written, and the lock is on the
// directory the system finds by that path. They are the same directory
// because dir is plain, which is why one that is not is refused
// (ErrUncleanDir) and not made plain here: the caller's other uses of the
// path would still be of the one it gave. They stay the same directory for
// as long as nobody renames it away, which the store can be asked (Held).
//
// Ownership covers staging, the whole of a session and leaving. The lock is on
// the directory itself, so unlinking a file in it never lets a second writer
// slip in. The directory must be this account's and writable by nobody else,
// which is also what makes a file found in it this account's word. What it
// refuses a directory for, OpenFit refuses it for.
func Exclusive(dir string, fn func(*Store) error) error {
	// Before anything is made: a path that is not plain may lead somewhere
	// other than where the store's files would go.
	if err := plain(dir); err != nil {
		return err
	}
	if err := os.MkdirAll(dir, dirPerm); err != nil {
		return err
	}
	d, err := OpenFit(dir)
	if err != nil {
		return err
	}
	defer d.Close()
	if err := unix.Flock(int(d.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != nil {
		return ErrBusy
	}
	return fn(&Store{Dir: dir, held: d})
}

// ErrReplaced is a state directory whose path has come to name another
// directory than the one that is held.
var ErrReplaced = errors.New("was replaced by another directory while it was held")

// Held is nil while the store's path still names the directory Exclusive
// locked for it, and ErrReplaced, with the path, once it names another.
//
// The lock is on the directory and the store's files are reached by its
// path. A path that is renamed away, with another directory put in its
// place, leaves the lock on the first and every read and write going to the
// second. Whatever cannot be taken back (a device withdrawn, an identity
// deleted) asks this first, and does nothing to a directory it does not
// hold. A store that Exclusive did not make holds nothing, and is nil.
func (s *Store) Held() error {
	if s.held == nil || SameDir(s.held, s.Dir) {
		return nil
	}
	return fmt.Errorf("the state directory, %s, %w", s.Dir, ErrReplaced)
}
