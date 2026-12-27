package state

import (
	"errors"
	"os"
	"path/filepath"

	"golang.org/x/sys/unix"
)

// ErrBusy reports that another process holds the state directory: a running
// daemon, or a command that is changing the identity.
var ErrBusy = errors.New("device state busy, stop the running daemon first")

// euid is the account this process acts as. A test stands in another.
var euid = os.Geteuid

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

// OwnedByAnother reports, with an OtherOwnerError, a state directory that
// exists and is another account's. A directory that is not there, or that
// cannot be looked at, is nil: whatever comes next says what is wrong with it.
func OwnedByAnother(dir string) error {
	var stat unix.Stat_t
	if err := unix.Lstat(dir, &stat); err != nil {
		return nil
	}
	if int(stat.Uid) != euid() {
		return &OtherOwnerError{Dir: dir, UID: int(stat.Uid)}
	}
	return nil
}

// Exclusive runs fn holding the state directory, and refuses with ErrBusy when
// something else holds it.
//
// Ownership covers staging, the whole of a session and leaving. The lock is on
// the directory itself, so unlinking a file in it never lets a second writer
// slip in. The directory must be this account's and writable by nobody else,
// which is also what makes a file found in it this account's word.
func Exclusive(dir string, fn func(*Store) error) error {
	if !filepath.IsAbs(dir) || filepath.Clean(dir) == "/" {
		return errors.New("use an absolute, dedicated state directory")
	}
	if err := os.MkdirAll(dir, dirPerm); err != nil {
		return err
	}
	d, err := os.OpenFile(dir, os.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW, 0)
	if err != nil {
		return err
	}
	defer d.Close()

	var stat unix.Stat_t
	if err := unix.Fstat(int(d.Fd()), &stat); err != nil {
		return err
	}
	if int(stat.Uid) != euid() {
		return &OtherOwnerError{Dir: dir, UID: int(stat.Uid)}
	}
	if stat.Mode&0o022 != 0 {
		return errors.New("state directory must be owned by the running account and writable only by it")
	}
	if err := unix.Flock(int(d.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != nil {
		return ErrBusy
	}
	return fn(&Store{Dir: dir})
}
