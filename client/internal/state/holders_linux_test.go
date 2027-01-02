//go:build linux

package state

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"golang.org/x/sys/unix"
)

// Holders names every process the table gives for the directory and for its
// lock file, each once and in that order, and follows no link at the lock
// file's name. It is what an install goes by before it stops a service for a
// directory, so a holder left out is a daemon stopped for nothing.
func TestHoldersNamesEveryProcessTheTableGivesForTheDirectoryAndItsLockFile(t *testing.T) {
	_, dir := stateDir(t)
	must(t, os.WriteFile(filepath.Join(dir, lockFile), nil, 0o600))
	place := func(path string) string {
		var st unix.Stat_t
		must(t, unix.Stat(path, &st))
		return fmt.Sprintf("%02x:%02x:%d", unix.Major(uint64(st.Dev)), unix.Minor(uint64(st.Dev)), st.Ino)
	}
	atDir, atFile := place(dir), place(filepath.Join(dir, lockFile))
	other := filepath.Join(t.TempDir(), "another")
	must(t, os.WriteFile(other, nil, 0o600))
	atOther := place(other)

	proc := t.TempDir()
	for pid, name := range map[string]string{"4321": "old6net", "4322": "6net", "4323": "by\x1b[2Jhand"} {
		must(t, os.Mkdir(filepath.Join(proc, pid), 0o755))
		must(t, os.WriteFile(filepath.Join(proc, pid, "comm"), []byte(name+"\n"), 0o644))
	}
	wasLocks, wasDir := procLocks, procDir
	defer func() { procLocks, procDir = wasLocks, wasDir }()
	procDir = proc
	table := func(lines ...string) {
		t.Helper()
		procLocks = filepath.Join(t.TempDir(), "locks")
		must(t, os.WriteFile(procLocks, []byte(strings.Join(lines, "\n")+"\n"), 0o644))
	}
	pids := func(named []LockHolder) []int {
		var all []int
		for _, holder := range named {
			all = append(all, holder.PID)
		}
		return all
	}

	table("1: FLOCK  ADVISORY  READ  4321 "+atDir+" 0 EOF",
		"2: FLOCK  ADVISORY  WRITE 4323 "+atFile+" 0 EOF",
		"3: FLOCK  ADVISORY  READ  4322 "+atDir+" 0 EOF",
		"4: FLOCK  ADVISORY  READ  4322 "+atFile+" 0 EOF",
		"5: FLOCK  ADVISORY  WRITE 4324 "+atOther+" 0 EOF",
		"6: -> FLOCK  ADVISORY  WRITE 4325 "+atDir+" 0 EOF")
	named := Holders(dir)
	if got := pids(named); !slices.Equal(got, []int{4321, 4322, 4323}) {
		t.Fatalf("Holders names processes %v, want 4321 and 4322 for the directory and then 4323 for its lock file, each once", got)
	}
	if named[0].Command != "old6net" || named[1].Command != "6net" {
		t.Errorf("the holders' names are %q and %q", named[0].Command, named[1].Command)
	}
	if strings.ContainsRune(named[2].Command, '\x1b') || !strings.Contains(named[2].Command, "hand") {
		t.Errorf("a holder's name is given as %q, with the terminal's controls in it or without the rest", named[2].Command)
	}

	t.Run("the directory alone, where there is no lock file", func(t *testing.T) {
		_, bare := stateDir(t)
		table("1: FLOCK  ADVISORY  WRITE 4321 "+place(bare)+" 0 EOF", "2: FLOCK  ADVISORY  WRITE 4323 "+atFile+" 0 EOF")
		if got := pids(Holders(bare)); !slices.Equal(got, []int{4321}) {
			t.Errorf("Holders names %v, want 4321", got)
		}
		if _, err := os.Lstat(filepath.Join(bare, lockFile)); !os.IsNotExist(err) {
			t.Errorf("asking who holds a directory left a lock file in it: %v", err)
		}
	})
	t.Run("a link at the lock file's name is not followed", func(t *testing.T) {
		_, linked := stateDir(t)
		must(t, os.Symlink(other, filepath.Join(linked, lockFile)))
		table("1: FLOCK  ADVISORY  WRITE 4324 " + atOther + " 0 EOF")
		if got := Holders(linked); len(got) != 0 {
			t.Errorf("Holders names %v, who hold the file a link in the directory leads to", got)
		}
	})
	t.Run("nobody, for a table that names nobody and a directory that is not there", func(t *testing.T) {
		table("1: FLOCK  ADVISORY  WRITE 4324 " + atOther + " 0 EOF")
		if got := Holders(dir); len(got) != 0 {
			t.Errorf("Holders names %v for a directory the table does not give", got)
		}
		if got := Holders(filepath.Join(dir, "absent")); len(got) != 0 {
			t.Errorf("Holders names %v for a directory that is not there", got)
		}
	})
}

// The table itself, and this process: it holds a directory by its lock file
// and by the directory, and is named once.
func TestHoldersNamesThisProcessOnceForADirectoryItHolds(t *testing.T) {
	_, dir := stateDir(t)
	release, err := Occupy(dir)
	must(t, err)
	defer release()
	named := Holders(dir)
	if len(named) == 0 {
		var fs unix.Statfs_t
		must(t, unix.Statfs(dir, &fs))
		t.Skipf("the lock table named nobody for a directory on a file system of type %#x", fs.Type)
	}
	if len(named) != 1 || named[0].PID != os.Getpid() {
		t.Fatalf("Holders = %v, want this process, %d, once", named, os.Getpid())
	}
}

// LockedBy tells nobody from not knowing, and says of each process who runs it,
// whether it has ended, whether it has the directory itself, and whether it has what it
// has for itself alone.
func TestLockedBySaysWhatIsKnownOfEach(t *testing.T) {
	_, dir := stateDir(t)
	file := filepath.Join(dir, lockFile)
	must(t, os.WriteFile(file, nil, 0o600))
	place := func(path string) string {
		var st unix.Stat_t
		must(t, unix.Lstat(path, &st))
		return fmt.Sprintf("%02x:%02x:%d", unix.Major(uint64(st.Dev)), unix.Minor(uint64(st.Dev)), st.Ino)
	}
	wasLocks, wasDir, wasAsk := procLocks, procDir, askFor
	defer func() { procLocks, procDir, askFor = wasLocks, wasDir, wasAsk }()
	procDir, askFor = t.TempDir(), func(int) error { return unix.ESRCH }
	for pid, uids := range map[string]string{"21": "998\t0\t0\t0", "22": "0\t0\t0\t0"} {
		must(t, os.Mkdir(filepath.Join(procDir, pid), 0o755))
		must(t, os.WriteFile(filepath.Join(procDir, pid, "comm"), []byte("a\x1bb\u202e\n"), 0o644))
		must(t, os.WriteFile(filepath.Join(procDir, pid, "status"), []byte("Name:\ta\nUid:\t"+uids+"\nGid:\t5\t5\t5\t5\n"), 0o644))
	}
	procLocks = filepath.Join(t.TempDir(), "locks")
	must(t, os.WriteFile(procLocks, []byte(strings.Join([]string{
		"1: FLOCK  ADVISORY  WRITE 21 " + place(file) + " 0 EOF",
		"2: FLOCK  ADVISORY  WRITE 21 " + place(dir) + " 0 EOF",
		"3: FLOCK  ADVISORY  WRITE 22 " + place(file) + " 0 EOF",
		"4: POSIX  ADVISORY  WRITE 24 " + place(file) + " 0 EOF",
		"5: FLOCK  ADVISORY  READ 23 " + place(dir) + " 0 EOF",
		"6: FLOCK  ADVISORY  READ 0 " + place(dir) + " 0 EOF",
		"5: -> FLOCK  ADVISORY  WRITE 25 " + place(dir) + " 0 EOF",
		"7: FLOCK  ADVISORY  READ 26 " + place(file) + " 0 EOF",
		"8: FLOCK  ADVISORY  WRITE 26 " + place(dir) + " 0 EOF",
	}, "\n")+"\n"), 0o644))
	want := []LockHolder{
		{PID: 21, Command: "a\uFFFDb\uFFFD", UID: 998, Directory: true},
		{PID: 22, Command: "a\uFFFDb\uFFFD"},
		{PID: 23, UID: -1, Ended: true, Directory: true, Shared: true},
		// 25 waits, and is not here.
		{PID: 26, UID: -1, Ended: true, Directory: true},
	}
	if got, err := LockedBy(dir); err != nil || !slices.Equal(got, want) {
		t.Errorf("LockedBy = %+v, %v, want %+v", got, err, want)
	}

	// LocksOn has the one that the table names nobody for as well, and the one that waits.
	unnamed := LockHolder{UID: -1, Directory: true, Shared: true}
	waits := LockHolder{PID: 25, UID: -1, Ended: true, Directory: true, Waits: true}
	if got, err := LocksOn(dir); err != nil || !slices.Equal(got, slices.Insert(slices.Clone(want), 3, unnamed, waits)) {
		t.Errorf("LocksOn = %+v, %v", got, err)
	}

	// A file by a link's name is not the directory's.
	elsewhere := filepath.Join(t.TempDir(), "elsewhere")
	must(t, os.Rename(file, elsewhere))
	must(t, os.Symlink(elsewhere, file))
	if got, err := LockedBy(dir); err != nil || len(got) != 3 || !got[0].Directory || !got[1].Directory || !got[2].Directory {
		t.Errorf("with a link for the lock file, LockedBy = %+v, %v", got, err)
	}
	link := filepath.Join(t.TempDir(), "link")
	must(t, os.Symlink(dir, link))
	for name, at := range map[string]string{"a link": link, "nothing": dir + "-not"} {
		if got, err := LockedBy(at); err == nil || errors.Is(err, ErrNoLockTable) {
			t.Errorf("for %s, LockedBy = %+v", name, got)
		}
	}
	procLocks += "-not"
	if got, err := LockedBy(dir); !errors.Is(err, ErrNoLockTable) || errors.Is(err, os.ErrNotExist) {
		t.Errorf("with no table, LockedBy = %+v", got)
	}
}
