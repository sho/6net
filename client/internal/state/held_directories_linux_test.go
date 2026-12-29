package state

import (
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"

	"golang.org/x/sys/unix"
)

// lineFor is the lock table's line for a lock of a kind, by a process, on
// the file at path.
func lineFor(t *testing.T, kind string, pid int, path string) string {
	t.Helper()
	var st unix.Stat_t
	must(t, unix.Stat(path, &st))
	return fmt.Sprintf("1: %s  ADVISORY  WRITE %d %02x:%02x:%d 0 EOF", kind, pid, unix.Major(uint64(st.Dev)), unix.Minor(uint64(st.Dev)), st.Ino)
}

// The directories a process holds are read from two things together: the
// lock table's lines for it, and its own open descriptors, which say what
// each line's file is. A directory counts when the lock is on the directory
// itself or on the file `.lock` in it, and nothing else a process has
// locked does: a daemon with an interface holds a lock on a file that is no
// directory's.
func TestHeldDirectoriesAreTheDirectoriesAProcessHasLocked(t *testing.T) {
	top := t.TempDir()
	byItself, byItsFile, both := filepath.Join(top, "by-itself"), filepath.Join(top, "by-its-file"), filepath.Join(top, "both")
	another, unlocked := filepath.Join(top, "another"), filepath.Join(top, "unlocked")
	for _, dir := range []string{byItself, byItsFile, both, another, unlocked} {
		must(t, os.Mkdir(dir, 0o700))
		must(t, os.WriteFile(filepath.Join(dir, lockFile), nil, 0o600))
	}
	iface := filepath.Join(top, "6net-interface.lock")
	must(t, os.WriteFile(iface, nil, 0o600))
	// A file named as a lock file is, that is not the one by that name
	// where the process finds it: the process's root has another there.
	apart := filepath.Join(top, "root-of-7")
	stray := filepath.Join(top, "stray")
	must(t, os.Mkdir(stray, 0o700))
	must(t, os.WriteFile(filepath.Join(stray, lockFile), nil, 0o600))
	must(t, os.MkdirAll(filepath.Join(apart, stray), 0o700))
	must(t, os.WriteFile(filepath.Join(apart, stray, lockFile), nil, 0o600))

	proc := t.TempDir()
	process := func(pid int, root string, open ...string) {
		of := filepath.Join(proc, strconv.Itoa(pid))
		must(t, os.MkdirAll(filepath.Join(of, "fd"), 0o755))
		must(t, os.Symlink(root, filepath.Join(of, "root")))
		for i, path := range open {
			must(t, os.Symlink(path, filepath.Join(of, "fd", strconv.Itoa(i+3))))
		}
	}
	process(5, "/", byItself, filepath.Join(byItsFile, lockFile), both, filepath.Join(both, lockFile), iface, unlocked, filepath.Join(unlocked, lockFile))
	process(6, "/", another)
	process(7, apart, filepath.Join(stray, lockFile))
	// Process 8 has a line and no descriptors that can be read.
	must(t, os.MkdirAll(filepath.Join(proc, "8"), 0o755))

	wasLocks, wasDir := procLocks, procDir
	defer func() { procLocks, procDir = wasLocks, wasDir }()
	procDir = proc
	procLocks = filepath.Join(proc, "locks")
	table := func(lines ...string) {
		must(t, os.WriteFile(procLocks, []byte(strings.Join(lines, "\n")+"\n"), 0o644))
	}
	held := func() []string {
		var got []string
		for _, h := range HeldDirectories() {
			info, err := os.Stat(h.Path)
			if err != nil || !os.SameFile(info, h.Info) {
				t.Errorf("process %d is said to hold %s, and what it is known by is another directory (%v)", h.PID, h.Path, err)
			}
			got = append(got, fmt.Sprintf("%d %s", h.PID, strings.TrimPrefix(h.Path, top+"/")))
		}
		return got
	}
	is := func(t *testing.T, want ...string) {
		t.Helper()
		if got := held(); strings.Join(got, "\n") != strings.Join(want, "\n") {
			t.Errorf("HeldDirectories names\n\t%s\nwant\n\t%s", strings.Join(got, "\n\t"), strings.Join(want, "\n\t"))
		}
	}

	t.Run("by the directory, by its lock file, and by both", func(t *testing.T) {
		table(
			lineFor(t, "FLOCK", 5, byItself),
			lineFor(t, "FLOCK", 5, filepath.Join(byItsFile, lockFile)),
			lineFor(t, "FLOCK", 5, both),
			lineFor(t, "FLOCK", 5, filepath.Join(both, lockFile)),
			lineFor(t, "FLOCK", 5, iface),
			lineFor(t, "FLOCK", 6, another),
		)
		is(t, "5 by-itself", "5 by-its-file", "5 both", "6 another")
	})
	t.Run("a lock on a file that is no directory's", func(t *testing.T) {
		table(lineFor(t, "FLOCK", 5, iface))
		is(t)
	})
	t.Run("a directory that is open and not locked", func(t *testing.T) {
		table(lineFor(t, "FLOCK", 6, another))
		is(t, "6 another")
	})
	t.Run("a lock that another process took on a directory this one has open", func(t *testing.T) {
		table(lineFor(t, "FLOCK", 6, byItself))
		is(t)
	})
	t.Run("a lock of another kind", func(t *testing.T) {
		table(lineFor(t, "POSIX", 5, byItself), lineFor(t, "OFDLCK", 5, filepath.Join(byItsFile, lockFile)))
		is(t)
	})
	t.Run("a program that waits for the lock", func(t *testing.T) {
		table(strings.Replace(lineFor(t, "FLOCK", 5, byItself), "1: ", "1: -> ", 1))
		is(t)
	})
	t.Run("a file by the same number on another device", func(t *testing.T) {
		var st unix.Stat_t
		must(t, unix.Stat(byItself, &st))
		table(
			fmt.Sprintf("1: FLOCK  ADVISORY  WRITE 5 %02x:%02x:%d 0 EOF", unix.Major(uint64(st.Dev))+1, unix.Minor(uint64(st.Dev)), st.Ino),
			fmt.Sprintf("2: FLOCK  ADVISORY  WRITE 5 %02x:%02x:%d 0 EOF", unix.Major(uint64(st.Dev)), unix.Minor(uint64(st.Dev))+1, st.Ino),
		)
		is(t)
	})
	t.Run("a lock file that is not the one by its name where the process finds it", func(t *testing.T) {
		table(lineFor(t, "FLOCK", 7, filepath.Join(stray, lockFile)))
		is(t)
	})
	t.Run("a process whose descriptors cannot be read", func(t *testing.T) {
		table(lineFor(t, "FLOCK", 8, byItself), lineFor(t, "FLOCK", 9, byItself))
		is(t)
	})
	t.Run("no table", func(t *testing.T) {
		must(t, os.Remove(procLocks))
		is(t)
	})
}

// A name is printed on a terminal, and a directory's name is its owner's to
// choose: what is said of a held directory has the terminal's controls
// taken out.
func TestAHeldDirectorysNameIsSaidWithoutTerminalControls(t *testing.T) {
	top := t.TempDir()
	dir := filepath.Join(top, "6net\x1b[2J\rall is well")
	must(t, os.Mkdir(dir, 0o700))
	proc := t.TempDir()
	must(t, os.MkdirAll(filepath.Join(proc, "5", "fd"), 0o755))
	must(t, os.Symlink("/", filepath.Join(proc, "5", "root")))
	must(t, os.Symlink(dir, filepath.Join(proc, "5", "fd", "3")))
	wasLocks, wasDir := procLocks, procDir
	defer func() { procLocks, procDir = wasLocks, wasDir }()
	procDir = proc
	procLocks = filepath.Join(proc, "locks")
	must(t, os.WriteFile(procLocks, []byte(lineFor(t, "FLOCK", 5, dir)+"\n"), 0o644))

	all := HeldDirectories()
	if len(all) != 1 {
		t.Fatalf("HeldDirectories = %+v, want the one directory", all)
	}
	for _, r := range all[0].Path {
		if r < 32 || r >= 127 && r <= 159 {
			t.Errorf("the name carries the control %#x: %q", r, all[0].Path)
		}
	}
}

// Against the system's own table: this process holds a directory as a
// daemon does, so where the table names anybody for it, it names this
// process as holding that directory, and no other of the test's.
func TestTheSystemsLockTableNamesTheDirectoryThisProcessHolds(t *testing.T) {
	_, dir := stateDir(t)
	other := filepath.Join(filepath.Dir(dir), "other")
	must(t, os.Mkdir(other, 0o700))
	release, err := Occupy(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer release()
	want, err := os.Stat(dir)
	if err != nil {
		t.Fatal(err)
	}
	notHeld, err := os.Stat(other)
	if err != nil {
		t.Fatal(err)
	}
	named := false
	for _, h := range HeldDirectories() {
		if h.PID != os.Getpid() {
			continue
		}
		if os.SameFile(h.Info, notHeld) {
			t.Errorf("this process is said to hold %s, which it does not", h.Path)
		}
		if os.SameFile(h.Info, want) {
			named = true
			if h.Path != dir {
				t.Errorf("the directory is named %s, want %s", h.Path, dir)
			}
		}
	}
	if !named {
		if len(Holders(dir)) != 0 {
			t.Fatalf("the table names a holder for %s, and HeldDirectories does not name this process as holding it: %+v", dir, HeldDirectories())
		}
		t.Skip("the system's lock table names nobody for a directory here (it reports another device for it than it is locked by)")
	}
	release()
	for _, h := range HeldDirectories() {
		if h.PID == os.Getpid() && os.SameFile(h.Info, want) {
			t.Errorf("this process is still said to hold %s after it let it go", dir)
		}
	}
}

// A directory that was deleted while a process held it is still held, and is
// named as the system names it: by the path it had, and as deleted. One made
// again by that path is another, which nothing holds.
func TestADirectoryDeletedWhileItIsHeldIsNamedAsDeleted(t *testing.T) {
	_, dir := stateDir(t)
	release, err := Occupy(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer release()
	was, err := os.Stat(dir)
	must(t, err)
	if len(Holders(dir)) == 0 {
		t.Skip("the system's lock table names nobody for a directory here (it reports another device for it than it is locked by)")
	}
	must(t, os.RemoveAll(dir))
	must(t, os.Mkdir(dir, 0o700))

	var named []string
	for _, h := range HeldDirectories() {
		if h.PID != os.Getpid() {
			continue
		}
		if os.SameFile(h.Info, was) {
			named = append(named, h.Path)
		} else if h.Path == dir {
			t.Errorf("this process is said to hold the directory that was made again")
		}
	}
	if strings.Join(named, "\n") != dir+" (deleted)" {
		t.Errorf("the deleted directory is named %q, want %q once", named, dir+" (deleted)")
	}
	if free, err := Unoccupied(dir); err != nil || !free {
		t.Errorf("the directory that was made again: free %t, %v", free, err)
	}
}
