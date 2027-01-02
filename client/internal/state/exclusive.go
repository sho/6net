package state

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sync"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/exitcodes"
)

// ErrBusy reports that something else holds the state directory: a program
// that is running the device in it (the daemon, a gateway, a relay, an
// application that embeds the client), or a command that is changing the
// identity. One device runs once, and nothing changes an identity that is
// running.
//
// Every lock here answers with it for a directory that is held, and what
// they answer carries the exit code Temporary as well (exitcodes.Of): a
// supervisor that starts the program again finds the directory free once
// whatever held it is gone. It is the one answer on every path. Where this same
// program is what holds the directory the answer is ErrHeldHere too.
var ErrBusy = errors.New("the state directory is in use by another 6net program: one that is running this device, or a command that is changing it. Stop that program, or wait for the command to end")

// ErrHeldHere reports a state directory that this same program holds: for a node that
// it has not closed, for one whose engine has not finished closing, or for a call of its
// own that has not returned. Everything here that answers it answers ErrBusy as well,
// and the daemon (sixnet.Client.Run) answers it alone.
var ErrHeldHere = errors.New("this same program holds the state directory: a node it brought up there has not been closed, or its engine has not finished closing, or a call that changes the directory has not returned")

// ErrNoLocks reports a state directory on a file system that does not take
// the lock (flock): some network file systems, and a sandbox that refuses
// the call. Whether another program is running the device cannot then be
// told, and that is not the same thing as the directory being held, so it is
// not ErrBusy and nothing waits for it.
//
// What a lock answers with it carries the exit code Usage (exitcodes.Of).
// Where the state directory is kept is the operator's, and it is as wrong on
// the next start as on this one: Usage is the code that says so, and one the
// unit `install` writes does not start the daemon again on. Without a code a
// daemon ended with 1 and a gateway with 75, and each was started again
// every two seconds to find the same file system.
var ErrNoLocks = errors.New("the state directory is on a file system that does not take locks (flock), so nothing can tell whether another program is running this device. Keep the state directory on a local file system")

// lock takes one lock (flock) without waiting, on the open state directory d
// or on its lock file, opened under the directory's name: take is what takes
// a state directory's lock, and it takes both through here.
// One that is held is ErrBusy, with the exit code Temporary. Anything
// else the system answers is not busy and is not read as busy: a file system
// with no locks is ErrNoLocks, with the exit code Usage, and the rest is the
// system's own error, with none.
func lock(d *os.File, how int) error {
	for {
		err := flock(int(d.Fd()), how|unix.LOCK_NB)
		switch {
		case err == nil:
			return nil
		case err == unix.EINTR:
			continue
		case err == unix.EWOULDBLOCK:
			return inUse(d)
		case err == unix.ENOLCK, err == unix.ENOTSUP, err == unix.EOPNOTSUPP, err == unix.ENOSYS:
			return exitcodes.Wrap(exitcodes.Usage, fmt.Errorf("%s: %w (the system said: %v)", d.Name(), ErrNoLocks, err))
		default:
			return fmt.Errorf("locking the state directory %s: %w", d.Name(), err)
		}
	}
}

// inUse is the open state directory, or its lock file, held.
func inUse(d *os.File) error {
	return exitcodes.Wrap(exitcodes.Temporary, fmt.Errorf("%s: %w", d.Name(), ErrBusy))
}

// flock is the system's. A test stands in a file system that answers
// something else.
var flock = unix.Flock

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

// Answering makes every lock here answer err in place of asking the system,
// until the function it returns is called. It is for a test of something
// that takes these locks: a file system that takes none (ENOLCK, ENOSYS)
// cannot be made without one, and a test that stands the answer in sees what
// a caller on such a file system sees. No command calls it.
func Answering(err error) (back func()) {
	was := flock
	flock = func(int, int) error { return err }
	return func() { flock = was }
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
		if isLink(dir) {
			return nil, ErrLinkedDir
		}
		return nil, err
	}
	var stat unix.Stat_t
	if err := unix.Fstat(int(d.Fd()), &stat); err != nil {
		d.Close()
		return nil, err
	}
	if uid := int(whose(dir, stat.Uid)); uid != euid() {
		d.Close()
		return nil, &OtherOwnerError{Dir: dir, UID: uid}
	}
	return d, nil
}

// isLink reports whether the last name of dir is a symbolic link. What an open
// that follows none answers for one differs from one system to the next, so it
// is looked at and not read off the error.
func isLink(dir string) bool {
	var stat unix.Stat_t
	return unix.Lstat(dir, &stat) == nil && stat.Mode&unix.S_IFMT == unix.S_IFLNK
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
// Ownership covers staging, the whole of a session and leaving. The lock is
// the directory's lock file and the directory itself (take). No program here
// unlinks the lock file, and only an install of root's that holds both locks puts
// a new one in its place, which it has locked before (LockAnew). So no second
// writer slips in by either. The directory must be this account's and writable by nobody else,
// which is also what makes a file found in it this account's word. What it
// refuses a directory for, OpenFit refuses it for.
func Exclusive(dir string, fn func(*Store) error) error {
	return ExclusiveUntil(dir, func(store *Store) (func(func()), error) { return nil, fn(store) })
}

// ExclusiveUntil is Exclusive for an fn that brings a node up, whose engine may
// still be running in the directory when fn returns. What fn answers beside its
// error is given what lets the directory go, to call once the engine is down
// (tsnode.Node.AfterClose, and tsnode.AfterFailed for a join that failed). With nil
// the directory is let go as fn returns. An fn that does not return, because it
// panicked, has said it to the store as soon as it had the node (Store.LetGoAfter).
// Until it has the node there is nothing to say it with: where the join itself is what
// panics, the directory is let go as the panic passes, once the engine is down or the
// join has waited for it as long as it does (tsnode.CloseLimit).
//
// Whoever wants the directory after fn has returned and before that finds it
// held, and in this same program is told so (ErrHeldHere).
func ExclusiveUntil(dir string, fn func(*Store) (after func(letGo func()), err error)) error {
	return exclusiveUntil(dir, OpenFit, false, func(store *Store, _ *PassedOver) (func(func()), error) { return fn(store) })
}

// LetGoAfter says what the directory is let go with where the fn that ExclusiveUntil
// gave the store to does not return. One that returns answers it.
func (s *Store) LetGoAfter(after func(letGo func())) { s.after = after }

// ExclusiveBeside is ExclusiveUntil for the daemon, which passes over a lock on
// root's directory itself where the lock file decides and what has that lock is no
// 6net (passOver). fn is given what was passed over, or nil, and has to end as its
// Ended says. Nothing else that takes a directory passes anything over.
//
// With an interface, root on Linux also refuses, with ErrStateNotRoots, a directory
// in which something the client keeps is not as that says, before the lock file is
// made and before anything there is written. remedy is the sentence that says what to
// do about a thing of another account's.
func ExclusiveBeside(dir string, iface bool, remedy string, fn func(*Store, *PassedOver) (after func(letGo func()), err error)) error {
	open := OpenFit
	if iface {
		open = func(dir string) (*os.File, error) { return openForRoot(dir, remedy) }
	}
	return exclusiveUntil(dir, open, true, fn)
}

// exclusiveUntil is both, with the directory opened by open, which says what is
// refused of it: OpenFit, or what asks for more. beside says that a lock may be passed
// over (take).
func exclusiveUntil(dir string, open func(string) (*os.File, error), beside bool, fn func(*Store, *PassedOver) (after func(letGo func()), err error)) error {
	// Before anything is made: a path that is not plain may lead somewhere
	// other than where the store's files would go.
	if err := plain(dir); err != nil {
		return err
	}
	if err := os.MkdirAll(dir, dirPerm); err != nil {
		if isLink(dir) {
			return ErrLinkedDir
		}
		return err
	}
	d, err := open(dir)
	if err != nil {
		return err
	}
	taken, err := take(d, unix.LOCK_EX, beside)
	if err != nil {
		d.Close()
		return err
	}
	letGo := sync.OnceFunc(func() {
		taken.release()
		d.Close()
	})
	// The store is told what it holds, so that a lock asked of it (Lock)
	// is the one it has and not a second try for the same file.
	store := &Store{Dir: dir, held: d, taken: taken}
	var after func(func())
	returned := false
	defer func() {
		if !returned {
			after = store.after
		}
		if after == nil {
			letGo()
			return
		}
		after(letGo)
	}()
	after, err = fn(store, taken.over)
	returned = true
	return err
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

// Occupy takes the lock on a state directory for a program that runs the
// device in it, and applies none of Exclusive's rules about the directory.
// It is the lock alone.
//
// Exclusive is for the daemon and the commands, which keep a machine's
// identity where only its owner may write: it refuses a path that is not
// plain, a link, another account's directory and one others may write in.
// A program that embeds the client keeps its state where it likes, by a
// relative path, through a link, in a directory its group may write in, and
// has always started there. It still starts there. What it must not do is
// run the device a second time, or under a command that is changing it, and
// what a command must not do is change an identity that such a program is
// running: so it takes the same lock, on the same directory, whatever name
// it reached it by. The lock is on the directory the system finds, links
// followed, so a command that names the directory another way finds it held
// (ErrBusy).
//
// A directory that is not there is made, as the node would make it when it
// first wrote its key. The caller keeps the lock for as long as the node is
// up, and calls release when it is down.
//
// A directory this same program holds is busy like any other (ErrBusy,
// Temporary), and the error says that it is this program (ErrHeldHere): an
// application that brings a node up again without having closed the one it
// had would otherwise be told to stop a program, and it is that program.
func Occupy(dir string) (release func(), err error) {
	_, release, err = occupy(dir, 0, nil)
	return release, err
}

// OccupyNamed is Occupy for an install, which starts a daemon on the
// directory's name. The daemon takes its directory by no link, and neither
// does this: one named by a link is ErrLinkedDir, and nothing is made or
// written where it leads.
//
// The store it answers is on the directory that is held, and reads, deletes
// and stages an enrollment through it (Opened, StageEnrollment). Its Held is
// ErrReplaced once the name leads anywhere else. It is of no use after the
// release, which closes the directory.
func OccupyNamed(dir string) (held *Store, release func(), err error) {
	taken, release, err := occupy(dir, unix.O_NOFOLLOW, nil)
	if err != nil {
		return nil, nil, err
	}
	store := Opened(taken.dir, dir)
	store.taken = taken
	return store, release, nil
}

// occupy is both. flags are O_NOFOLLOW, or none to follow a link. fit, where
// there is one, refuses the open directory before its lock is taken.
func occupy(dir string, flags int, fit func(*os.File) error) (taken *held, release func(), err error) {
	if dir == "" {
		return nil, nil, errors.New("no state directory was given")
	}
	if err := os.MkdirAll(dir, 0o700); err != nil {
		if flags&unix.O_NOFOLLOW != 0 && isLink(dir) {
			return nil, nil, ErrLinkedDir
		}
		return nil, nil, err
	}
	d, err := os.OpenFile(dir, os.O_RDONLY|unix.O_DIRECTORY|flags, 0)
	if err != nil {
		if flags&unix.O_NOFOLLOW != 0 && isLink(dir) {
			return nil, nil, ErrLinkedDir
		}
		return nil, nil, err
	}
	if fit != nil {
		if err := fit(d); err != nil {
			d.Close()
			return nil, nil, err
		}
	}
	taken, err = take(d, unix.LOCK_EX, false)
	if err != nil {
		d.Close()
		return nil, nil, err
	}
	return taken, sync.OnceFunc(func() {
		taken.release()
		d.Close()
	}), nil
}

// Unoccupied reports whether nothing holds the lock on a state directory, and
// keeps nothing: the lock is tried, shared, and let go at once, as every
// program takes it (take), so a directory with no lock file yet is left with
// one, but for a directory that this same program has exclusively: that is
// held, and no lock is tried. Like Occupy it applies none of Exclusive's rules
// about the directory and follows links. It makes no directory: one that is
// not there is held by nobody.
//
// It is for a caller that is about to stop a service and write beside the
// directory before it takes the lock (an install that stages an enrollment),
// and wants to know first what the lock would answer: a file system that
// takes no locks is ErrNoLocks here as it would be there, with nothing
// stopped for it, and a directory that is held is false. The try is shared so
// that two asking at once do not each find the other (Store.Free).
func Unoccupied(dir string) (bool, error) {
	if dir == "" {
		return false, errors.New("no state directory was given")
	}
	d, err := os.OpenFile(dir, os.O_RDONLY|unix.O_DIRECTORY, 0)
	if errors.Is(err, os.ErrNotExist) {
		return true, nil
	}
	if err != nil {
		return false, err
	}
	defer d.Close()
	switch taken, err := take(d, unix.LOCK_SH, false); {
	case err == nil:
		taken.release()
		return true, nil
	case errors.Is(err, ErrBusy):
		return false, nil
	default:
		return false, err
	}
}
