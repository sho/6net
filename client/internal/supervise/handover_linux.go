package supervise

import (
	"os"
	"path"

	"golang.org/x/sys/unix"
)

// openToGive opens what is by name in the open directory in so that its owner
// can be changed and for nothing else: a link is opened itself and not what it
// leads to, a pipe does not wait for its other end, and a file somebody has
// open or has locked is left to them.
func openToGive(in *os.File, name string) (*os.File, error) {
	at := path.Join(in.Name(), name)
	for {
		fd, err := unix.Openat(int(in.Fd()), name, unix.O_PATH|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
		switch err {
		case nil:
			return os.NewFile(uintptr(fd), at), nil
		case unix.EINTR:
		default:
			return nil, &os.PathError{Op: "open", Path: at, Err: err}
		}
	}
}

// giveOpen changes the owner of what is open as f, whatever its name has come
// to lead to.
func giveOpen(f *os.File, uid, gid int) error {
	for {
		switch err := unix.Fchownat(int(f.Fd()), "", uid, gid, unix.AT_EMPTY_PATH); err {
		case nil:
			return nil
		case unix.EINTR:
		default:
			return &os.PathError{Op: "chown", Path: f.Name(), Err: err}
		}
	}
}
