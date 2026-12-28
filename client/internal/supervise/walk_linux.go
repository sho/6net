package supervise

import (
	"os"

	"golang.org/x/sys/unix"
)

// walkFlags opens a name for looking at and for going into, and for nothing
// else (O_PATH): it needs no leave to read what is opened, only to reach it,
// as looking at it by its path needs, and it opens a link as the link.
const walkFlags = unix.O_PATH

// inProc reports whether the open directory dir is in a proc file system.
// The kernel answers what file system a descriptor is on for one opened
// only to look at, as for any other.
func inProc(dir *os.File) (bool, error) {
	var fs unix.Statfs_t
	for {
		err := unix.Fstatfs(int(dir.Fd()), &fs)
		if err == unix.EINTR {
			continue
		}
		if err != nil {
			return false, err
		}
		return fs.Type == unix.PROC_SUPER_MAGIC, nil
	}
}
