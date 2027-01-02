package state

import (
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"

	"golang.org/x/sys/unix"
)

// overflowUID is where the system says which number stands for an account that this
// user namespace has none for. A test stands in another.
var overflowUID = "/proc/sys/kernel/overflowuid"

// ownFiles is where the system says what this process has open. A test stands in another.
var ownFiles = "/proc/self/fdinfo"

// showsItsLock says whether the system shows the lock that this process has on the open
// file f among what it keeps of that file, which is where processStands looks for
// another's. What is kept there is f's own, so the file it names is not compared: on an
// overlay a file can have another device there than stat gives.
func showsItsLock(f *os.File) bool {
	info, _ := os.ReadFile(filepath.Join(ownFiles, strconv.Itoa(int(f.Fd()))))
	return len(locksIn(info)) > 0
}

// locksIn are the locks (flock) in info, which the system keeps of an open file.
func locksIn(info []byte) (all []flockHeld) {
	for _, line := range strings.Split(string(info), "\n") {
		// lock:	1: FLOCK  ADVISORY  WRITE 1234 fd:01:5678 0 EOF
		if has, ok := strings.CutPrefix(line, "lock:"); ok {
			if lock, ok := flockLine(has); ok && !lock.waits {
				all = append(all, lock)
			}
		}
	}
	return all
}

// holderStands says what the processes are that the system's lock table names for the
// lock on the open directory d, and answers the one that decides it.
func holderStands(d *os.File) (LockHolder, standing) {
	var st unix.Stat_t
	if unix.Fstat(int(d.Fd()), &st) != nil {
		return LockHolder{}, nobody
	}
	lines, err := readFlocks()
	if err != nil {
		return LockHolder{}, nobody
	}
	var who LockHolder
	is := nobody
	for _, line := range lines {
		if !line.on(&st) {
			continue
		}
		if line.pid == 0 {
			return LockHolder{}, nobody
		}
		if one := processStands(line.pid, &st); one > is {
			who, is = taker(line.pid), one
		}
	}
	return who, is
}

// processStands says whether the process pid, which took the lock on the directory dir,
// can be a 6net that runs the device there. One takes that lock in the process that
// runs the device, as root, and keeps what it took it by for as long as it runs: nobody
// else can write in a directory of root's.
//
//   - Any of its accounts (the real, the effective, the saved, the file system's) is
//     neither root nor one that is not known here: it is not.
//   - It has ended, or none of its open files has the lock: it is not. Something else
//     has what it opened, or its number is another process's by now.
//   - It is wholly root's, and one of its open files has the lock, or the system refuses
//     to say what they have: it may be.
//   - Otherwise it cannot be told.
//
// What its open files have is read from what the system keeps of them, and nothing is
// asked of the file systems they are on, which may not answer.
func processStands(pid int, dir *unix.Stat_t) standing {
	of := filepath.Join(procDir, strconv.Itoa(pid))
	status, err := os.ReadFile(filepath.Join(of, "status"))
	if hasEnded(pid, err) {
		return passable
	}
	unknown, err := os.ReadFile(overflowUID)
	if err != nil {
		return unsure
	}
	// What was not read of it is missing below.
	said := map[string][]string{}
	for _, line := range strings.Split(string(status), "\n") {
		if name, is, ok := strings.Cut(line, ":"); ok {
			said[name] = strings.Fields(is)
		}
	}
	if len(said["Uid"]) != 4 {
		return unsure
	}
	is := older
	for _, uid := range said["Uid"] {
		if n, err := strconv.ParseUint(uid, 10, 32); err != nil {
			return unsure
		} else if uid == strings.TrimSpace(string(unknown)) {
			is = unsure
		} else if n != 0 {
			return passable
		}
	}
	if is == unsure {
		return unsure
	}
	// One that has ended and was not waited for is there still, with no open files
	// listed. So is one whose first thread alone has ended, and that may have them.
	if state := said["State"]; len(state) == 0 {
		return unsure
	} else if state[0] == "Z" {
		if threads := said["Threads"]; len(threads) == 1 && threads[0] == "1" {
			return passable
		}
		return unsure
	}
	open, err := os.ReadDir(filepath.Join(of, "fdinfo"))
	if gone(err) {
		return passable
	}
	if err != nil {
		return unread(err)
	}
	for _, entry := range open {
		info, err := os.ReadFile(filepath.Join(of, "fdinfo", entry.Name()))
		if err != nil && !gone(err) {
			return unread(err)
		}
		if slices.ContainsFunc(locksIn(info), func(l flockHeld) bool { return l.on(dir) }) {
			return older
		}
	}
	return passable
}

// unread is what a process of root's is whose open files could not be read for err.
func unread(err error) standing {
	if errors.Is(err, fs.ErrPermission) {
		return older
	}
	return unsure
}

// hasEnded says whether the process pid is there no more, where reading what the system
// says of it answered err. A /proc that hides processes (hidepid) answers as if one had
// ended, to root too where it may not look into every process (CAP_SYS_PTRACE). So the
// process itself is asked for as well.
func hasEnded(pid int, err error) bool {
	return gone(err) && errors.Is(askFor(pid), unix.ESRCH)
}

// askFor is ESRCH for a process that is not there. A test stands in another.
var askFor = func(pid int) error { return unix.Kill(pid, 0) }

// gone says whether err is a process, or an open file of one, that is there no more.
func gone(err error) bool {
	return errors.Is(err, fs.ErrNotExist) || errors.Is(err, unix.ESRCH)
}
