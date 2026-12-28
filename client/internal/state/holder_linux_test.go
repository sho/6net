package state

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"golang.org/x/sys/unix"
)

// The sentence for a directory held with its lock file free names the
// process the system's lock table says holds the directory, and is said
// without a name wherever the table names nobody. Nothing fails for it.
func TestTheHolderOfAHeldDirectoryIsNamedFromTheLockTable(t *testing.T) {
	_, dir := stateDir(t)
	d := before(t, dir, unix.LOCK_EX)
	var st unix.Stat_t
	must(t, unix.Fstat(int(d.Fd()), &st))
	at := fmt.Sprintf("%02x:%02x:%d", unix.Major(uint64(st.Dev)), unix.Minor(uint64(st.Dev)), st.Ino)
	elsewhere := fmt.Sprintf("%02x:%02x:%d", unix.Major(uint64(st.Dev)), unix.Minor(uint64(st.Dev)), st.Ino+1)
	// The same file number on two other devices.
	otherMajor := fmt.Sprintf("%02x:%02x:%d", unix.Major(uint64(st.Dev))+1, unix.Minor(uint64(st.Dev)), st.Ino)
	otherMinor := fmt.Sprintf("%02x:%02x:%d", unix.Major(uint64(st.Dev)), unix.Minor(uint64(st.Dev))+1, st.Ino)

	proc := t.TempDir()
	must(t, os.Mkdir(filepath.Join(proc, "4321"), 0o755))
	must(t, os.WriteFile(filepath.Join(proc, "4321", "comm"), []byte("old6net\n"), 0o644))
	wasLocks, wasDir := procLocks, procDir
	defer func() { procLocks, procDir = wasLocks, wasDir }()
	procDir = proc

	cases := []struct {
		name    string
		table   []string
		missing bool
		pid     int
		command string
		says    string
	}{
		{name: "named, with the process's name", pid: 4321, command: "old6net", says: "names process 4321 (old6net) as a holder",
			table: []string{"1: POSIX  ADVISORY  WRITE 99 00:01:7 0 EOF", "2: FLOCK  ADVISORY  WRITE 4321 " + at + " 0 EOF"}},
		{name: "a shared holder is a holder", pid: 4321, command: "old6net", says: "names process 4321 (old6net)",
			table: []string{"1: FLOCK  ADVISORY  READ  4321 " + at + " 0 EOF"}},
		{name: "a process whose name cannot be read", pid: 4322, says: "names process 4322 as a holder",
			table: []string{"1: FLOCK  ADVISORY  WRITE 4322 " + at + " 0 EOF"}},
		{name: "a holder the table leaves out: another process namespace, another machine",
			table: []string{"1: FLOCK  ADVISORY  WRITE 4321 " + elsewhere + " 0 EOF"}},
		{name: "a file by the same number on another device",
			table: []string{"1: FLOCK  ADVISORY  WRITE 4321 " + otherMajor + " 0 EOF", "2: FLOCK  ADVISORY  WRITE 4321 " + otherMinor + " 0 EOF"}},
		{name: "lines with no process before the holder's", pid: 4321, command: "old6net", says: "names process 4321 (old6net)",
			table: []string{"1: FLOCK  ADVISORY  WRITE 0 " + at + " 0 EOF", "2: FLOCK  ADVISORY  WRITE x " + at + " 0 EOF", "3: FLOCK  ADVISORY  WRITE 4321 " + at + " 0 EOF"}},
		{name: "a lock of another kind on the directory", table: []string{"1: POSIX  ADVISORY  WRITE 4321 " + at + " 0 EOF"}},
		{name: "a program that waits for the lock holds nothing", table: []string{"1: -> FLOCK  ADVISORY  WRITE 4321 " + at + " 0 EOF"}},
		{name: "a line with no process", table: []string{"1: FLOCK  ADVISORY  WRITE 0 " + at + " 0 EOF", "2: FLOCK  ADVISORY  WRITE -1 " + at + " 0 EOF"}},
		{name: "a table that is not what is expected", table: []string{"", "FLOCK", "1: FLOCK  ADVISORY  WRITE 4321 nonsense 0 EOF", "1: FLOCK  ADVISORY  WRITE x " + at}},
		{name: "an empty table"},
		{name: "a table that cannot be read", missing: true},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			procLocks = filepath.Join(t.TempDir(), "locks")
			if !c.missing {
				must(t, os.WriteFile(procLocks, []byte(strings.Join(c.table, "\n")+"\n"), 0o644))
			}
			err := Exclusive(dir, func(*Store) error { return nil })
			typed := heldDir(err)
			if typed == nil || !busy(err) {
				t.Fatalf("Exclusive = %v, want the typed case, busy", err)
			}
			if typed.PID != c.pid || typed.Command != c.command {
				t.Errorf("the holder is named as process %d (%q), want %d (%q)", typed.PID, typed.Command, c.pid, c.command)
			}
			said := err.Error()
			if c.says != "" && !strings.Contains(said, c.says) {
				t.Errorf("the sentence does not say %q:\n%s", c.says, said)
			}
			if c.says == "" && (strings.Contains(said, "process") || strings.Contains(said, "lock table")) {
				t.Errorf("the sentence names a holder the table did not:\n%s", said)
			}
			if !strings.Contains(said, "not a current 6net") {
				t.Errorf("the sentence is not the one for a directory held with its lock file free:\n%s", said)
			}
		})
	}
}

// Against the system's own table: this process holds the directory, so where
// the table names anybody it names this process. On a file system that
// reports one device for a file and locks it by another, it names nobody,
// and that is said.
func TestTheSystemsLockTableNamesThisProcess(t *testing.T) {
	_, dir := stateDir(t)
	before(t, dir, unix.LOCK_EX)
	err := Exclusive(dir, func(*Store) error { return nil })
	typed := heldDir(err)
	if typed == nil {
		t.Fatalf("Exclusive = %v, want the typed case", err)
	}
	var fs unix.Statfs_t
	must(t, unix.Statfs(dir, &fs))
	const tmpfs, ext, xfs = 0x01021994, 0xEF53, 0x58465342
	plain := fs.Type == tmpfs || fs.Type == ext || fs.Type == xfs
	switch {
	case typed.PID == os.Getpid():
		name, _ := os.ReadFile(fmt.Sprintf("/proc/%d/comm", os.Getpid()))
		if typed.Command != strings.TrimSpace(string(name)) || typed.Command == "" {
			t.Errorf("the holder's name is %q, want this process's, %q", typed.Command, strings.TrimSpace(string(name)))
		}
	case typed.PID == 0 && !plain:
		t.Logf("the lock table named nobody for a directory on a file system of type %#x", fs.Type)
	default:
		t.Errorf("the lock table names process %d (%q) as the holder of a directory this process, %d, holds (file system type %#x)", typed.PID, typed.Command, os.Getpid(), fs.Type)
	}
}
