package state

import (
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"syscall"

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

// readRegular reads name as a regular file in the store's directory itself,
// for a reader that is not the account the directory belongs to: an install,
// which runs as root and reads in the directory of the account the daemon
// runs as.
//
// That account can put anything by the name: a link to any file on the
// machine, which a reader that followed it would read as root and take for
// the store's; a second name of another file, wherever the system lets it
// make one, which is that file's contents with no link to follow; a pipe,
// which a reader would wait on; a file with no end. So no link is followed,
// nothing is waited on, what is there has to be a regular file with the one
// name, and no more than max bytes of it are read.
//
// A name that is not there is os.ErrNotExist, what is no regular file is a
// *notRegularError, and a file with more than max bytes is errTooLarge.
func (s *Store) readRegular(name string, max int) ([]byte, error) {
	path := filepath.Join(s.Dir, name)
	const flags = unix.O_RDONLY | unix.O_NOFOLLOW | unix.O_NONBLOCK
	var fd int
	var err error
	if dir, ok := s.at(); ok {
		fd, err = openat(dir, name, flags)
	} else {
		fd, err = openat(unix.AT_FDCWD, path, flags)
	}
	switch {
	case err == unix.ELOOP || err == unix.EMLINK:
		// What an open that follows no link answers for a link.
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
	// A file with a second name is another file's contents under this name:
	// the account whose directory it is can link any file it may link here,
	// and root would read it as the store's.
	if names, counted := linksTo(info); counted && names > 1 {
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

// kindOf says what a thing that is no regular file is.
func kindOf(mode os.FileMode) string {
	switch {
	case mode.IsDir():
		return "a directory"
	case mode&os.ModeNamedPipe != 0:
		return "a pipe"
	case mode&os.ModeDevice != 0:
		return "a device"
	}
	return "not a regular file"
}
