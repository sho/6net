//go:build !linux

package supervise

// keepInode has nothing to do where a file system gives no inode out twice.
func keepInode(string) {}
