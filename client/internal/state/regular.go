package state

import (
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"syscall"
	"time"

	"golang.org/x/sys/unix"
)

// notRegularError is a name in a state directory that is not a regular file
// in the directory itself.
type notRegularError struct {
	path string
	// kind is what is there, as a sentence says it: "a symbolic link".
	kind string
}

func (e *notRegularError) Error() string { return e.path + " is " + e.kind }

// errTooLarge is a file with more in it than its reader was told to take.
var errTooLarge = errors.New("the file is larger than it can be")

// leasePatience is how long a file that is leased is waited for by an install that
// writes it anew, and leaseAsked how often it is asked for. Linux takes a lease back
// after 45 seconds (/proc/sys/fs/lease-break-time).
var (
	leasePatience = 50 * time.Second
	leaseAsked    = 50 * time.Millisecond
)

// readRegular reads name as a regular file in the store's directory itself,
// for a reader that is not the account the directory belongs to: an install,
// which runs as root and reads in the directory of the account the daemon
// runs as.
//
// It is read in place: no link by the name is followed, nothing is waited on,
// what is there has to be a regular file with the one name, and no more than
// max bytes of it are read. Anything else is refused. Of a store that is read
// to be written anew (ToRewrite) the file may have other names.
//
// A name that is not there is os.ErrNotExist, what is no regular file is a
// *notRegularError, and a file with more than max bytes is errTooLarge.
func (s *Store) readRegular(name string, max int) ([]byte, error) {
	path := filepath.Join(s.Dir, name)
	const flags = unix.O_RDONLY | unix.O_NOFOLLOW | unix.O_NONBLOCK
	var fd int
	var err error
	dir, held := s.at()
	open := func() {
		if held {
			fd, err = openat(dir, name, flags)
		} else {
			fd, err = openat(unix.AT_FDCWD, path, flags)
		}
	}
	open()
	// Who has a lease on the file (fcntl(2), F_SETLEASE) is told of the first open
	// and has to let go of it. The system takes it after its lease-break-time.
	for until := time.Now().Add(leasePatience); err == unix.EAGAIN && s.rewrites && time.Now().Before(until); open() {
		time.Sleep(leaseAsked)
	}
	switch {
	case err == unix.EAGAIN:
		return nil, fmt.Errorf("%s is leased by a program that has it open, and was not let go: %w", path, err)
	case err == unix.ELOOP || err == unix.EMLINK:
		// What an open that follows no link answers for a link, and what any
		// open answers for a directory whose own path is a loop of links.
		// Looking at the name without opening it fails only for the second,
		// which a store that is held is not asked: its directory was opened
		// already, and the file is looked for in that.
		if _, looked := os.Lstat(path); !held && errors.Is(looked, unix.ELOOP) {
			return nil, fmt.Errorf("the state directory %s cannot be opened: its own path is a loop of symbolic links, or goes through too many of them: %w", s.Dir, err)
		}
		return nil, &notRegularError{path: path, kind: "a symbolic link"}
	case err == unix.ENXIO || err == unix.EOPNOTSUPP:
		// What an open answers for a socket: the first on Linux, the second
		// on macOS.
		return nil, &notRegularError{path: path, kind: "a socket"}
	case err != nil:
		return nil, &os.PathError{Op: "open", Path: path, Err: err}
	}
	f := os.NewFile(uintptr(fd), path)
	defer f.Close()
	info, err := f.Stat()
	if err != nil {
		return nil, err
	}
	if !info.Mode().IsRegular() {
		return nil, &notRegularError{path: path, kind: kindOf(info.Mode())}
	}
	// A file with a second name is not the store's alone.
	if names, counted := linksTo(info); counted && names > 1 && !s.rewrites {
		return nil, &notRegularError{path: path, kind: fmt.Sprintf("a file with %d names", names)}
	}
	data, err := io.ReadAll(io.LimitReader(f, int64(max)+1))
	if err != nil {
		return nil, fmt.Errorf("reading %s: %w", path, err)
	}
	if len(data) > max {
		return nil, errTooLarge
	}
	return data, nil
}

// linksTo is how many names a file has, where the system says.
func linksTo(info os.FileInfo) (names uint64, counted bool) {
	st, ok := info.Sys().(*syscall.Stat_t)
	if !ok {
		return 0, false
	}
	return uint64(st.Nlink), true
}

// kindOf says what a thing in the directory is.
func kindOf(mode os.FileMode) string {
	switch {
	case mode.IsRegular():
		return "a plain file"
	case mode.IsDir():
		return "a directory"
	case mode&os.ModeSymlink != 0:
		return "a symbolic link"
	case mode&os.ModeSocket != 0:
		return "a socket"
	case mode&os.ModeNamedPipe != 0:
		return "a pipe"
	case mode&os.ModeDevice != 0:
		return "a device"
	}
	return "not a regular file"
}
