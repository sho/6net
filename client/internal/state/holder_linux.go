package state

import (
	"bufio"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/terminal"
)

// procLocks is the system's table of locks, and procDir where it keeps what
// it says of each process. A test stands in others.
var (
	procLocks = "/proc/locks"
	procDir   = "/proc"
)

// holderOf is the process the system's lock table says holds a lock (flock)
// on the open directory d, and the zero one with no account when the table names none.
//
// It names none for a holder in another process namespace, which the table
// leaves out for a reader outside it; for a lock held from another machine
// on a shared file system; on a file system that reports another device for
// a file than the one it is locked by (an overlay); and when the table
// cannot be read. None of those is an error here: what is said is said
// without a name. The name is read from what any account may read of a
// process, so being root is not needed for it.
//
// What is named is who the table says took the lock. A program that took it
// and handed the open directory to another, and ended, is still the one
// named. So the name is said as the table's, and nothing is done to it.
func holderOf(d *os.File) LockHolder {
	if all := holdersOf(d); len(all) > 0 {
		return all[0]
	}
	return LockHolder{UID: -1}
}

// LockTable has the file at path stand in for the system's lock table until the function
// it returns is called. It is for a test of a package that reads the table: a lock that
// it names no process for cannot be made. No command calls it.
func LockTable(path string) (back func()) {
	was := procLocks
	procLocks = path
	return func() { procLocks = was }
}

// flockHeld is one line of the system's lock table that says a lock (flock)
// is held, or waited for: by which process, and on which file, by its device
// and inode.
type flockHeld struct {
	pid          int
	major, minor uint64
	inode        uint64
	shared       bool
	waits        bool
}

// flocksHeld are the locks (flock) the system's lock table says are held, in
// the table's order, and those that were read where it cannot be read to its end.
func flocksHeld() []flockHeld {
	all, _ := readFlocks()
	return slices.DeleteFunc(all, func(l flockHeld) bool { return l.pid == 0 })
}

// readFlocks is flocksHeld with the error of a table that was not read whole, and
// with the locks of which it does not say who took them, as process 0.
func readFlocks() ([]flockHeld, error) {
	all, err := readWaiting()
	return slices.DeleteFunc(all, func(l flockHeld) bool { return l.waits }), err
}

// readWaiting is readFlocks with the locks that are waited for, which nobody holds.
func readWaiting() ([]flockHeld, error) {
	f, err := os.Open(procLocks)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	var all []flockHeld
	lines := bufio.NewScanner(f)
	for lines.Scan() {
		if line, ok := flockLine(lines.Text()); ok {
			all = append(all, line)
		}
	}
	return all, lines.Err()
}

// flockLine is a line of the system's lock table, where it says that a lock (flock) is
// held or waited for.
func flockLine(text string) (flockHeld, bool) {
	// 1: FLOCK  ADVISORY  WRITE 1234 fd:01:5678 0 EOF
	// A line with `->` after the number is one that waits, not one that
	// holds.
	fields := strings.Fields(text)
	waits := len(fields) > 1 && fields[1] == "->"
	if waits {
		fields = slices.Delete(fields, 1, 2)
	}
	if len(fields) < 6 || fields[1] != "FLOCK" {
		return flockHeld{}, false
	}
	at := strings.Split(fields[5], ":")
	if len(at) != 3 {
		return flockHeld{}, false
	}
	// The device is written in hexadecimal with leading zeros.
	major, err1 := strconv.ParseUint(at[0], 16, 64)
	minor, err2 := strconv.ParseUint(at[1], 16, 64)
	inode, err3 := strconv.ParseUint(at[2], 10, 64)
	if err1 != nil || err2 != nil || err3 != nil {
		return flockHeld{}, false
	}
	n, err := strconv.Atoi(fields[4])
	if err != nil || n < 0 {
		n = 0
	}
	return flockHeld{pid: n, major: major, minor: minor, inode: inode, shared: fields[3] == "READ", waits: waits}, true
}

// locksOn is LocksOn on Linux.
func locksOn(dir string) ([]LockHolder, error) {
	fd, err := openat(unix.AT_FDCWD, dir, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW)
	if err != nil {
		return nil, fmt.Errorf("opening %s: %w", dir, err)
	}
	defer unix.Close(fd)
	var d, file unix.Stat_t
	if err := unix.Fstat(fd, &d); err != nil {
		return nil, fmt.Errorf("looking at %s: %w", dir, err)
	}
	hasFile := true
	if err := unix.Fstatat(fd, lockFile, &file, unix.AT_SYMLINK_NOFOLLOW); err == unix.ENOENT {
		hasFile = false
	} else if err != nil {
		return nil, fmt.Errorf("looking at %s in %s: %w", lockFile, dir, err)
	}
	lines, err := readWaiting()
	if err != nil {
		return nil, fmt.Errorf("%w: %v", ErrNoLockTable, err)
	}
	var all []LockHolder
	for _, line := range lines {
		onDir := line.on(&d)
		if !onDir && !(hasFile && line.on(&file)) {
			continue
		}
		if i := slices.IndexFunc(all, func(h LockHolder) bool { return h.PID == line.pid && h.Waits == line.waits }); i >= 0 {
			all[i].Directory = all[i].Directory || onDir
			all[i].Shared = all[i].Shared && line.shared
			continue
		}
		h := LockHolder{UID: -1}
		if line.pid != 0 {
			h = taker(line.pid)
		}
		h.Directory, h.Shared, h.Waits = onDir, line.shared, line.waits
		all = append(all, h)
	}
	return all, nil
}

// taker is what any account may read of the process pid, which took a lock.
func taker(pid int) LockHolder {
	h := LockHolder{PID: pid, UID: -1}
	of := filepath.Join(procDir, strconv.Itoa(pid))
	status, err := os.ReadFile(filepath.Join(of, "status"))
	h.Ended = hasEnded(pid, err)
	for _, said := range strings.Split(string(status), "\n") {
		// Uid: the real one, the effective, the saved and the file system's.
		if fields := strings.Fields(said); len(fields) > 1 && fields[0] == "Uid:" {
			if uid, err := strconv.Atoi(fields[1]); err == nil {
				h.UID = uid
			}
		}
	}
	// The name is the process's own word for itself, and any account can give a
	// process any name: what would change the text around it is taken out of it here,
	// before it is anybody's to print.
	name, _ := os.ReadFile(filepath.Join(of, "comm"))
	h.Command = terminal.Name(strings.TrimSpace(string(name)))
	return h
}

// on reports whether the line is about the file st is.
func (l flockHeld) on(st *unix.Stat_t) bool {
	return l.inode == st.Ino && l.major == uint64(unix.Major(uint64(st.Dev))) && l.minor == uint64(unix.Minor(uint64(st.Dev)))
}

// holdersOf is every process the table names as holding a lock on d, in the
// table's order: one for a lock that is exclusive, and as many as there are
// for one that is shared.
func holdersOf(d *os.File) []LockHolder {
	var st unix.Stat_t
	if unix.Fstat(int(d.Fd()), &st) != nil {
		return nil
	}
	var all []LockHolder
	for _, line := range flocksHeld() {
		if !line.on(&st) {
			continue
		}
		all = append(all, taker(line.pid))
	}
	return all
}

// heldDirectories is HeldDirectories on Linux: the table's lines, each found
// among the open descriptors of the process it names.
func heldDirectories() []HeldDirectory {
	byProcess := map[int][]flockHeld{}
	var order []int
	for _, line := range flocksHeld() {
		if _, seen := byProcess[line.pid]; !seen {
			order = append(order, line.pid)
		}
		byProcess[line.pid] = append(byProcess[line.pid], line)
	}
	var all []HeldDirectory
	for _, pid := range order {
		of := filepath.Join(procDir, strconv.Itoa(pid))
		open, err := os.ReadDir(filepath.Join(of, "fd"))
		if err != nil {
			continue
		}
		for _, entry := range open {
			descriptor := filepath.Join(of, "fd", entry.Name())
			var st unix.Stat_t
			if unix.Stat(descriptor, &st) != nil {
				continue
			}
			locked := false
			for _, line := range byProcess[pid] {
				locked = locked || line.on(&st)
			}
			if !locked {
				continue
			}
			// What the descriptor is open on, as the process names it.
			name, err := os.Readlink(descriptor)
			if err != nil {
				continue
			}
			var dir string
			switch st.Mode & unix.S_IFMT {
			case unix.S_IFDIR:
				dir = name
			case unix.S_IFREG:
				// A lock file is its directory's only by its name there:
				// the file by that name in that directory, as the process
				// finds it, is the one that is locked.
				var named unix.Stat_t
				if filepath.Base(name) != lockFile || unix.Lstat(filepath.Join(of, "root", name), &named) != nil ||
					named.Dev != st.Dev || named.Ino != st.Ino {
					continue
				}
				dir = filepath.Dir(name)
			default:
				continue
			}
			var info os.FileInfo
			if dir == name {
				info, err = os.Stat(descriptor)
			} else {
				info, err = os.Stat(filepath.Join(of, "root", dir))
			}
			if err != nil || !info.IsDir() {
				continue
			}
			known := false
			for _, have := range all {
				known = known || have.PID == pid && os.SameFile(have.Info, info)
			}
			if !known {
				all = append(all, HeldDirectory{PID: pid, Path: terminal.Text(dir), Info: info})
			}
		}
	}
	return all
}
