package state

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"math/rand/v2"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"time"

	"golang.org/x/sys/unix"
)

// Hold opens a state directory that Exclusive would take (OpenFit) and
// answers a store on it that reads and deletes through what was opened, and
// not by the directory's name.
//
// It is for a command that looks at an identity, does something that takes
// time, and then withdraws and deletes it: `leave`, which may stop a service
// in between. A store that goes by the name looks each time at whatever
// directory the name leads to by then, so that with the directory renamed
// away and another put in its place, what was read and agreed to is one
// identity and what is withdrawn and emptied is another. A held store's
// reads (LoadNode and the rest), its questions (Unexchanged, HoldsMachine,
// Has) and its deletions (ClearIdentity, ClearEnrollment) are all of the
// directory that was opened, whatever its name leads to. Everything that
// writes by the directory's name is refused (ErrHeldWrites), and the one
// thing that is written through what was opened is an enrollment, by an
// install (StageEnrollment).
//
// Nothing is locked until Lock, and whether the name still leads to the
// directory is Held's to say. Close lets the directory go, and its lock.
func Hold(dir string) (*Store, error) {
	d, err := OpenFit(dir)
	if err != nil {
		return nil, err
	}
	return &Store{Dir: dir, held: d, through: true}, nil
}

// Opened is a store on a directory the caller has open already, which reads
// and deletes through it as Hold's does, and applies none of Hold's rules:
// whose the directory is and who may write in it are the caller's to have
// asked. It is for an install, which as root reads an enrollment out of a
// person's directory and clears it from there a good while later, after a
// daemon has been stopped: cleared by the directory's name, it would be
// cleared from wherever that name led by then. It writes as Hold's does, and
// closing it closes the directory.
func Opened(d *os.File, dir string) *Store {
	return &Store{Dir: dir, held: d, through: true}
}

// ErrHeldWrites is a write by the directory's name asked of a store that Hold
// or Opened made. Such a store is for reading an identity and deleting it,
// through the directory that was opened, and the name may lead to another
// directory by then. StageEnrollment is the write that goes through what was
// opened.
var ErrHeldWrites = errors.New("a held state directory is read and emptied, and nothing is written in it by its name")

// writes is ErrHeldWrites for a held store, with what was asked of it.
func (s *Store) writes(what string) error {
	if s.through {
		return fmt.Errorf("%s: %w", what, ErrHeldWrites)
	}
	return nil
}

// StageEnrollment writes the enrollment material, owner-readable only, in the
// directory the store holds open. Nothing is looked up by the directory's
// name: the file is made in what was opened, takes its name there, and is
// there or nowhere, whatever the name has come to lead to. Like every write
// of the store's it leaves the directory with the mode a state directory has,
// and the file whole or as it was.
//
// It is for an install, which puts an enrollment in the daemon's directory
// once it holds that directory (OccupyNamed). A store that holds none is
// SaveEnrollment's to write.
func (s *Store) StageEnrollment(e Enrollment) error {
	u, err := s.WriteEnrollment(e)
	if err != nil {
		return err
	}
	return u.Stage()
}

// UnstagedEnrollment is an enrollment written in the directory a store holds,
// under the name of an unfinished file (Unfinished), by which no daemon looks for
// one.
type UnstagedEnrollment struct {
	s    *Store
	name string
}

// WriteEnrollment is StageEnrollment up to where the file takes its name, which
// is left to Stage: for an install that has the directory to give first. Another
// that was left unfinished there is removed, so there is one at most. What the
// file could not be staged over is an error here already.
func (s *Store) WriteEnrollment(e Enrollment) (*UnstagedEnrollment, error) {
	if s.held == nil {
		return nil, errors.New("the state directory is not held")
	}
	data, err := json.Marshal(e)
	if err != nil {
		return nil, fmt.Errorf("encoding %s: %w", enrollmentFile, err)
	}
	if err := s.clearUnfinishedEnrollments(); err != nil {
		return nil, err
	}
	if err := s.held.Chmod(dirPerm); err != nil {
		return nil, fmt.Errorf("securing %s: %w", s.Dir, err)
	}
	// The one thing by the name that a file cannot take the place of.
	var st unix.Stat_t
	if err := fstatat(int(s.held.Fd()), enrollmentFile, &st); err == nil && st.Mode&unix.S_IFMT == unix.S_IFDIR {
		return nil, fmt.Errorf("installing %s: %w", enrollmentFile, unix.EISDIR)
	}
	tmp, name, err := createIn(int(s.held.Fd()), s.Dir, "."+enrollmentFile+".")
	if err != nil {
		return nil, fmt.Errorf("creating a temp file in %s: %w", s.Dir, err)
	}
	u := &UnstagedEnrollment{s: s, name: name}
	if err := fill(tmp, data); err != nil {
		u.Remove()
		return nil, err
	}
	return u, nil
}

// Stage gives the file the name a daemon looks for. One that cannot have it is
// removed here, and not left to Remove: an install that is refused lets the
// directory go, and has the service started, before it returns.
func (u *UnstagedEnrollment) Stage() error {
	dir := int(u.s.held.Fd())
	if err := unix.Renameat(dir, u.name, dir, enrollmentFile); err != nil {
		u.Remove()
		return fmt.Errorf("installing %s: %w", enrollmentFile, err)
	}
	u.name = ""
	return nil
}

// Remove removes the file, where it was not staged.
func (u *UnstagedEnrollment) Remove() {
	if u.name != "" {
		unix.Unlinkat(int(u.s.held.Fd()), u.name, 0)
		u.name = ""
	}
}

// fill writes a new file whole, with the mode of the store's files, and
// closes it.
func fill(f *os.File, data []byte) error {
	// The mode it was made with is less whatever the umask took.
	if err := f.Chmod(filePerm); err != nil {
		f.Close()
		return fmt.Errorf("securing %s: %w", f.Name(), err)
	}
	if _, err := f.Write(data); err != nil {
		f.Close()
		return fmt.Errorf("writing %s: %w", f.Name(), err)
	}
	if err := f.Close(); err != nil {
		return fmt.Errorf("closing %s: %w", f.Name(), err)
	}
	return nil
}

// createIn makes a file in the open directory dir, by a name that begins with
// prefix and that nothing there had, and answers the name. path is what the
// directory is called, for an error to say.
func createIn(dir int, path, prefix string) (f *os.File, name string, err error) {
	for range 100 {
		name = prefix + strconv.FormatUint(uint64(rand.Uint32()), 10)
		fd, err := unix.Openat(dir, name, unix.O_WRONLY|unix.O_CREAT|unix.O_EXCL|unix.O_NOFOLLOW|unix.O_CLOEXEC, uint32(filePerm))
		switch err {
		case nil:
			return os.NewFile(uintptr(fd), filepath.Join(path, name)), name, nil
		case unix.EINTR, unix.EEXIST:
			continue
		}
		return nil, "", &os.PathError{Op: "open", Path: filepath.Join(path, name), Err: err}
	}
	return nil, "", &os.PathError{Op: "open", Path: filepath.Join(path, prefix+"*"), Err: os.ErrExist}
}

// Info is the directory a store holds open, as the system knows it: its
// device and inode, which stay that directory's for as long as it is held,
// whatever becomes of its name. A store that holds none has none to give.
func (s *Store) Info() (os.FileInfo, error) {
	if s.held == nil {
		return nil, errors.New("the state directory is not held")
	}
	return s.held.Stat()
}

// Directory is the directory a store holds open, for a caller that keeps a
// file of its own beside the store's and writes or deletes it by way of what
// was opened (accountscli.AuthStore.SaveIn and ClearIn), as the store reads
// and deletes its own. A store that holds none has none to give.
func (s *Store) Directory() *os.File { return s.held }

// Lock takes the directory a held store is on, as Exclusive takes one, and
// is ErrBusy when something else has it. It is kept until Close.
func (s *Store) Lock() error {
	if s.held == nil {
		return errors.New("the state directory is not held")
	}
	if s.taken != nil {
		return nil
	}
	taken, err := take(s.held, unix.LOCK_EX, false)
	if err != nil {
		return err
	}
	s.taken = taken
	return nil
}

// Free reports whether nothing holds the lock on the directory a held store
// is on, and keeps nothing: the lock is tried, shared, and let go at once.
// A directory with no lock file yet is left with one (take), but for one that
// this same program has exclusively: that is held, and no lock is tried.
// A program that is running the device there holds it for as long as it
// runs, so a directory that is free is one no such program is on, whatever
// else says one is. It is for a command that is about to stop a service on
// the strength of names, and wants the one thing a name cannot fake.
//
// The try is shared so that two commands asking at once do not each find
// the other. For the moment it lasts, a program that is starting on the
// directory finds it held and ends busy, as it would beside the command's
// own lock a moment later.
func (s *Store) Free() (bool, error) {
	if s.held == nil {
		return false, errors.New("the state directory is not held")
	}
	// A descriptor of its own: a lock belongs to the open file, and letting
	// a shared one go on the store's own would let go of a lock the store
	// took (Lock).
	d, err := openat(int(s.held.Fd()), ".", unix.O_RDONLY|unix.O_DIRECTORY)
	if err != nil {
		return false, err
	}
	f := os.NewFile(uintptr(d), s.held.Name())
	defer f.Close()
	switch taken, err := take(f, unix.LOCK_SH, false); {
	case err == nil:
		taken.release()
		return true, nil
	case errors.Is(err, ErrBusy):
		return false, nil
	default:
		return false, err
	}
}

// Close lets go of the directory a held store is on. A store that holds
// none has nothing to let go of.
func (s *Store) Close() error {
	if s.held == nil || !s.through {
		return nil
	}
	s.taken.release()
	s.taken = nil
	return s.held.Close()
}

// at is the directory a held store's files are reached through, and false
// for a store that goes by its path.
func (s *Store) at() (fd int, ok bool) {
	if s.through && s.held != nil {
		return int(s.held.Fd()), true
	}
	return 0, false
}

// readFile is the whole of a file of the store's.
func (s *Store) readFile(name string) ([]byte, error) {
	if s.rewrites {
		return s.readRegular(name, maxStatus)
	}
	dir, ok := s.at()
	if !ok {
		return os.ReadFile(filepath.Join(s.Dir, name))
	}
	fd, err := openat(dir, name, unix.O_RDONLY)
	if err != nil {
		return nil, &os.PathError{Op: "open", Path: filepath.Join(s.Dir, name), Err: err}
	}
	f := os.NewFile(uintptr(fd), filepath.Join(s.Dir, name))
	defer f.Close()
	return io.ReadAll(f)
}

// lstat is nil when the store has something by that name, a link that leads
// nowhere included, and os.ErrNotExist when it has nothing.
func (s *Store) lstat(name string) error {
	dir, ok := s.at()
	if !ok {
		_, err := os.Lstat(filepath.Join(s.Dir, name))
		return err
	}
	return s.statAt(dir, name, unix.AT_SYMLINK_NOFOLLOW)
}

// stat is lstat with a link followed.
func (s *Store) stat(name string) error {
	dir, ok := s.at()
	if !ok {
		_, err := os.Stat(filepath.Join(s.Dir, name))
		return err
	}
	return s.statAt(dir, name, 0)
}

func (s *Store) statAt(dir int, name string, flags int) error {
	var st unix.Stat_t
	for {
		err := unix.Fstatat(dir, name, &st, flags)
		if err == unix.EINTR {
			continue
		}
		if err != nil {
			return &os.PathError{Op: "stat", Path: filepath.Join(s.Dir, name), Err: err}
		}
		return nil
	}
}

// Has reports whether the store has anything by that name: a file, a
// directory, or a link wherever it leads. An error is not knowing.
func (s *Store) Has(name string) (bool, error) {
	err := s.lstat(name)
	if errors.Is(err, os.ErrNotExist) {
		return false, nil
	}
	return err == nil, err
}

// remove deletes a file of the store's. One that is not there is
// os.ErrNotExist.
//
// Of a store that is read to be written anew (ToRewrite) it may be a directory.
func (s *Store) remove(name string) error {
	if s.rewrites {
		return s.removeAll(name)
	}
	dir, ok := s.at()
	if !ok {
		return os.Remove(filepath.Join(s.Dir, name))
	}
	if err := unix.Unlinkat(dir, name, 0); err != nil {
		return &os.PathError{Op: "remove", Path: filepath.Join(s.Dir, name), Err: err}
	}
	return nil
}

// unlink deletes what is by name where that is no directory. One that is a
// directory, or is not there, is no error.
func (s *Store) unlink(name string) error {
	dir, ok := s.at()
	if !ok {
		dir, name = unix.AT_FDCWD, filepath.Join(s.Dir, name)
	}
	err := unix.Unlinkat(dir, name, 0)
	if err == nil || err == unix.ENOENT {
		return nil
	}
	// Of a directory one system says EPERM and another EISDIR.
	var st unix.Stat_t
	if fstatat(dir, name, &st) == nil && st.Mode&unix.S_IFMT == unix.S_IFDIR {
		return nil
	}
	return err
}

// removeAll deletes a directory of the store's and everything in it. One
// that is not there is no error.
func (s *Store) removeAll(name string) error {
	dir, ok := s.at()
	if !ok {
		return os.RemoveAll(filepath.Join(s.Dir, name))
	}
	if err := removeAllAt(dir, name); err != nil {
		return fmt.Errorf("removing %s: %w", filepath.Join(s.Dir, name), err)
	}
	return nil
}

// names is every name in the store's directory, read from the directory
// that is held when there is one.
func (s *Store) names() ([]string, error) {
	dir, ok := s.at()
	if !ok {
		entries, err := os.ReadDir(s.Dir)
		if errors.Is(err, os.ErrNotExist) {
			return nil, nil
		}
		names := make([]string, 0, len(entries))
		for _, entry := range entries {
			names = append(names, entry.Name())
		}
		return names, err
	}
	// Opened again, so that reading it does not move where the held
	// descriptor stands.
	fd, err := openat(dir, ".", unix.O_RDONLY|unix.O_DIRECTORY)
	if err != nil {
		return nil, &os.PathError{Op: "open", Path: s.Dir, Err: err}
	}
	again := os.NewFile(uintptr(fd), s.Dir)
	defer again.Close()
	return again.Readdirnames(-1)
}

// Under is every name the daemon's state has under a store's directory, those
// in the directories in it included, as paths from it and in one order: the
// store's own (Names), what it had not finished writing (Unfinished) and the
// engine's directory. Any other name in the directory is another program's or
// the command's, and is not answered, looked at or gone into.
//
// A link is a name, and what it leads to is not looked at. In a held store it
// is read as removeAllAt deletes: each directory is opened in the one above it,
// so every name is of the directory that is held.
func Under(s *Store) ([]string, error) {
	var all []string
	dir, ok := s.at()
	if !ok {
		err := filepath.WalkDir(s.Dir, func(path string, entry fs.DirEntry, err error) error {
			if err != nil || path == s.Dir {
				return err
			}
			name, err := filepath.Rel(s.Dir, path)
			if filepath.Dir(path) == s.Dir && !daemons(name) {
				if entry.IsDir() {
					return fs.SkipDir
				}
				return nil
			}
			all = append(all, name)
			return err
		})
		slices.Sort(all)
		return all, err
	}
	err := namesUnder(dir, ".", "", &all)
	slices.Sort(all)
	return all, err
}

// daemons reports whether name, in a state directory, is one of the daemon's
// state.
func daemons(name string) bool {
	return name == TSNetDir || slices.Contains(Names(), name) || Unfinished(name)
}

// namesUnder adds to all what is under the directory name in the open
// directory dir, each with within before it. A name that is gone by the time
// it is looked at is an error: the listing is of a directory that changed as
// it was read. At the top, where within is "", it is of the daemon's state alone.
func namesUnder(dir int, name, within string, all *[]string) error {
	fd, err := openat(dir, name, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW)
	if err != nil {
		return &os.PathError{Op: "open", Path: filepath.Join(within, name), Err: err}
	}
	inside := os.NewFile(uintptr(fd), filepath.Join(within, name))
	defer inside.Close()
	names, err := inside.Readdirnames(-1)
	if err != nil {
		return err
	}
	for _, entry := range names {
		if within == "" && !daemons(entry) {
			continue
		}
		path := filepath.Join(within, entry)
		*all = append(*all, path)
		var st unix.Stat_t
		if err := fstatat(fd, entry, &st); err != nil {
			return &os.PathError{Op: "stat", Path: path, Err: err}
		}
		if st.Mode&unix.S_IFMT != unix.S_IFDIR {
			continue
		}
		if err := namesUnder(fd, entry, path, all); err != nil {
			return err
		}
	}
	return nil
}

// fstatat is what name is in the open directory dir, a link not followed.
func fstatat(dir int, name string, st *unix.Stat_t) error {
	for {
		if err := unix.Fstatat(dir, name, st, unix.AT_SYMLINK_NOFOLLOW); err != unix.EINTR {
			return err
		}
	}
}

// modTime is when a file of the store's was last written, a link not
// followed.
func (s *Store) modTime(name string) (time.Time, error) {
	dir, ok := s.at()
	if !ok {
		info, err := os.Lstat(filepath.Join(s.Dir, name))
		if err != nil {
			return time.Time{}, err
		}
		return info.ModTime(), nil
	}
	var st unix.Stat_t
	if err := unix.Fstatat(dir, name, &st, unix.AT_SYMLINK_NOFOLLOW); err != nil {
		return time.Time{}, &os.PathError{Op: "stat", Path: filepath.Join(s.Dir, name), Err: err}
	}
	return time.Unix(st.Mtim.Unix()), nil
}

func openat(dir int, name string, flags int) (int, error) {
	for {
		fd, err := unix.Openat(dir, name, flags|unix.O_CLOEXEC, 0)
		if err != unix.EINTR {
			return fd, err
		}
	}
}

// removeAllAt deletes name in the open directory dir, and when it is a
// directory, everything in it first. Nothing is reached by a path: each
// directory is opened in the one above it, without following a link, so
// what is deleted is in the directory that is held and nowhere a link or a
// rename could lead.
func removeAllAt(dir int, name string) error {
	err := unix.Unlinkat(dir, name, 0)
	if err == nil || err == unix.ENOENT {
		return nil
	}
	// Not a file, or not one that could be unlinked: a directory says EPERM
	// on one system and EISDIR on another, so it is opened to find out. It is
	// opened without following a link (O_NOFOLLOW). The unlink above has
	// just said this name is no link, so the flag matters only when a link
	// is put there between the two calls: without it, that link's directory
	// would be emptied, and with it the open fails and nothing is.
	fd, openErr := openat(dir, name, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW)
	if openErr == unix.ENOENT {
		return nil
	}
	if openErr == unix.ENOTDIR || openErr == unix.ELOOP {
		return err
	}
	if openErr != nil {
		return openErr
	}
	inside := os.NewFile(uintptr(fd), name)
	names, readErr := inside.Readdirnames(-1)
	for _, entry := range names {
		if err := removeAllAt(fd, entry); err != nil {
			inside.Close()
			return err
		}
	}
	inside.Close()
	if readErr != nil {
		return readErr
	}
	if err := unix.Unlinkat(dir, name, unix.AT_REMOVEDIR); err != nil && err != unix.ENOENT {
		return err
	}
	return nil
}
