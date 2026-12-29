package state

import (
	"os"

	"golang.org/x/sys/unix"
)

// LockHolder is a process the system's lock table names as holding a lock:
// its number, and its own name for itself with the terminal's controls taken
// out.
type LockHolder struct {
	PID     int
	Command string
}

// Holders are the processes the system's lock table names as holding the
// lock on the state directory at dir: on the directory, which every 6net
// locks, and on its lock file, which a current one locks first. Each process
// is named once. It follows links, as Unoccupied does, and takes nothing.
//
// It is for a caller that knows the directory is held (Unoccupied) and has
// to know by whom before it stops a service for it: a lock says that
// something holds a directory, and only the table says what. It names nobody
// where the table names nobody (holderOf): for a holder in another process
// namespace, on a file system that reports another device for a file than
// the one it is locked by, on a system that keeps no such table, and for a
// lock file this account may not open. So an empty answer is not knowing,
// and never that the directory is free.
//
// What is named is who took each lock. A program that took one and handed
// the open directory to another, and ended, is still the one named.
func Holders(dir string) []LockHolder {
	d, err := os.OpenFile(dir, os.O_RDONLY|unix.O_DIRECTORY, 0)
	if err != nil {
		return nil
	}
	defer d.Close()
	all := holdersOf(d)
	fd, err := openat(int(d.Fd()), lockFile, unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK)
	if err != nil {
		return all
	}
	f := os.NewFile(uintptr(fd), lockFile)
	defer f.Close()
	for _, holder := range holdersOf(f) {
		named := false
		for _, have := range all {
			named = named || have.PID == holder.PID
		}
		if !named {
			all = append(all, holder)
		}
	}
	return all
}
