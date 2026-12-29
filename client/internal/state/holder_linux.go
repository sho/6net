package state

import (
	"bufio"
	"os"
	"path/filepath"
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
// on the open directory d, and its name; 0 and "" when the table names none.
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
func holderOf(d *os.File) (pid int, command string) {
	if all := holdersOf(d); len(all) > 0 {
		return all[0].PID, all[0].Command
	}
	return 0, ""
}

// holdersOf is every process the table names as holding a lock on d, in the
// table's order: one for a lock that is exclusive, and as many as there are
// for one that is shared.
func holdersOf(d *os.File) []LockHolder {
	var st unix.Stat_t
	if unix.Fstat(int(d.Fd()), &st) != nil {
		return nil
	}
	f, err := os.Open(procLocks)
	if err != nil {
		return nil
	}
	defer f.Close()
	want := []string{
		strconv.FormatUint(uint64(unix.Major(uint64(st.Dev))), 16),
		strconv.FormatUint(uint64(unix.Minor(uint64(st.Dev))), 16),
		strconv.FormatUint(st.Ino, 10),
	}
	var all []LockHolder
	lines := bufio.NewScanner(f)
	for lines.Scan() {
		// 1: FLOCK  ADVISORY  WRITE 1234 fd:01:5678 0 EOF
		// A line with `->` after the number is one that waits, not one that
		// holds.
		fields := strings.Fields(lines.Text())
		if len(fields) < 6 || fields[1] != "FLOCK" {
			continue
		}
		at := strings.Split(fields[5], ":")
		if len(at) != 3 {
			continue
		}
		// The device is written in hexadecimal with leading zeros.
		major, err1 := strconv.ParseUint(at[0], 16, 64)
		minor, err2 := strconv.ParseUint(at[1], 16, 64)
		if err1 != nil || err2 != nil || at[2] != want[2] ||
			strconv.FormatUint(major, 16) != want[0] || strconv.FormatUint(minor, 16) != want[1] {
			continue
		}
		n, err := strconv.Atoi(fields[4])
		if err != nil || n <= 0 {
			continue
		}
		// The name is the process's own word for itself, and any account
		// can give a process any name: the terminal's controls are taken
		// out of it here, before it is anybody's to print.
		name, _ := os.ReadFile(filepath.Join(procDir, strconv.Itoa(n), "comm"))
		all = append(all, LockHolder{PID: n, Command: terminal.Text(strings.TrimSpace(string(name)))})
	}
	return all
}
