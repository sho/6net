package supervise

import "golang.org/x/sys/unix"

// keepInode holds what is at path until the tests are over, so that nothing made
// later gets its inode: a file is told from the one it replaced by that alone.
// A handle of this kind opens nothing, so a pipe or a lock knows nothing of it.
func keepInode(path string) {
	unix.Open(path, unix.O_PATH|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
}
