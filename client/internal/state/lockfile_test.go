package state

import (
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/exitcodes"
)

// before holds a state directory as every program from before the lock was
// a file does, and as anything else that has the directory open can: one
// lock on the directory itself, and no file.
func before(t *testing.T, dir string, how int) *os.File {
	t.Helper()
	d, err := os.OpenFile(dir, os.O_RDONLY|unix.O_DIRECTORY, 0)
	must(t, err)
	t.Cleanup(func() { d.Close() })
	must(t, unix.Flock(int(d.Fd()), how|unix.LOCK_NB))
	return d
}

// tryBefore is what a program from before the lock was a file is answered
// when it comes for the directory.
func tryBefore(t *testing.T, dir string, how int) error {
	t.Helper()
	d, err := os.OpenFile(dir, os.O_RDONLY|unix.O_DIRECTORY, 0)
	must(t, err)
	defer d.Close()
	return unix.Flock(int(d.Fd()), how|unix.LOCK_NB)
}

// each asks the lock of dir each way a program takes it, and lets go of what
// it got. Free is what the probe answered, and freeErr its error.
type asked struct {
	exclusive, lock, occupy error
	free                    bool
	freeErr                 error
}

func (a asked) takers() map[string]error {
	return map[string]error{"Exclusive": a.exclusive, "Lock": a.lock, "Occupy": a.occupy}
}

func each(t *testing.T, dir string) asked {
	t.Helper()
	var a asked
	a.exclusive = Exclusive(dir, func(*Store) error { return nil })
	held, err := Hold(dir)
	must(t, err)
	a.lock = held.Lock()
	must(t, held.Close())
	release, err := Occupy(dir)
	if a.occupy = err; err == nil {
		release()
	}
	probe, err := Hold(dir)
	must(t, err)
	a.free, a.freeErr = probe.Free()
	must(t, probe.Close())
	return a
}

// heldDir is the typed case in err, if it is one.
func heldDir(err error) *HeldDirError {
	var typed *HeldDirError
	if errors.As(err, &typed) {
		return typed
	}
	return nil
}

// The table of who excludes whom, for this release: a program takes the lock
// file and the directory, and one from before the file takes the directory.
func TestAProgramFromBeforeTheLockFileAndOneAfterExcludeEachOtherBothWays(t *testing.T) {
	t.Run("an older daemon holds the directory, and a newer program arrives", func(t *testing.T) {
		_, dir := stateDir(t)
		before(t, dir, unix.LOCK_EX)
		a := each(t, dir)
		for name, err := range a.takers() {
			if !busy(err) {
				t.Errorf("%s = %v, want busy, with the exit code %d", name, err, exitcodes.Temporary)
			}
			if heldDir(err) == nil {
				t.Errorf("%s = %v, want the typed case of a directory held with its lock file free", name, err)
			}
		}
		if a.free || a.freeErr != nil {
			t.Errorf("Free = %v, %v, want a directory that is not free", a.free, a.freeErr)
		}
	})
	t.Run("a newer daemon holds it, and an older program arrives", func(t *testing.T) {
		_, dir := stateDir(t)
		release, err := Occupy(dir)
		must(t, err)
		defer release()
		for name, how := range map[string]int{"an older command": unix.LOCK_EX, "an older probe": unix.LOCK_SH} {
			if err := tryBefore(t, dir, how); err != unix.EWOULDBLOCK {
				t.Errorf("%s was answered %v on a directory a newer daemon holds, want it refused", name, err)
			}
		}
	})
	t.Run("a newer daemon holds it, and a newer program arrives", func(t *testing.T) {
		_, dir := stateDir(t)
		release, err := Occupy(dir)
		must(t, err)
		defer release()
		a := each(t, dir)
		for name, err := range a.takers() {
			if !busy(err) {
				t.Errorf("%s = %v, want busy", name, err)
			}
			// Refused at the file, by a program that holds the file: this
			// is a current 6net, and is not said to be anything else.
			if heldDir(err) != nil {
				t.Errorf("%s = %v, which is the sentence for a directory held with its lock file free, and the file is held", name, err)
			}
		}
		if a.free || a.freeErr != nil {
			t.Errorf("Free = %v, %v, want a directory that is not free", a.free, a.freeErr)
		}
	})
	t.Run("nothing holds it", func(t *testing.T) {
		_, dir := stateDir(t)
		a := each(t, dir)
		for name, err := range a.takers() {
			if err != nil {
				t.Errorf("%s = %v on a free directory", name, err)
			}
		}
		if !a.free || a.freeErr != nil {
			t.Errorf("Free = %v, %v, want free", a.free, a.freeErr)
		}
		if err := tryBefore(t, dir, unix.LOCK_EX); err != nil {
			t.Errorf("an older program was answered %v on a directory everything has let go of", err)
		}
	})
	// The hole this is for, which this release does not close and does not
	// widen: anybody who has the directory open can hold it, shared.
	t.Run("another account holds the directory open with a shared lock", func(t *testing.T) {
		_, dir := stateDir(t)
		before(t, dir, unix.LOCK_SH)
		a := each(t, dir)
		for name, err := range a.takers() {
			if !busy(err) || heldDir(err) == nil {
				t.Errorf("%s = %v, want busy and the typed case, as before this release it was busy", name, err)
			}
		}
	})
}

// What is said of a directory that is held with its lock file free does not
// say what holds it: it may be a 6net from before the file, and it may be
// anything else that has the directory open.
func TestADirectoryHeldWithItsLockFileFreeIsNotCalledAnOlder6net(t *testing.T) {
	_, dir := stateDir(t)
	before(t, dir, unix.LOCK_EX)
	err := Exclusive(dir, func(*Store) error { return nil })
	typed := heldDir(err)
	if typed == nil || typed.Dir != dir {
		t.Fatalf("Exclusive = %v, want the typed case for %s", err, dir)
	}
	said := err.Error()
	for _, want := range []string{dir, "is locked while its lock file (.lock) is free", "a 6net from before the lock was a file",
		"a current 6net whose lock file was removed while it ran", "or another program that has the directory open and has locked it",
		"Stop whatever holds the directory"} {
		if !strings.Contains(said, want) {
			t.Errorf("the sentence does not say %q:\n%s", want, said)
		}
	}
	if strings.Contains(said, ErrBusy.Error()) {
		t.Errorf("the sentence is the one for a directory another 6net program holds as well:\n%s", said)
	}
	if code, ok := exitcodes.Of(err); !ok || code != exitcodes.Temporary {
		t.Errorf("exit code %d (typed %v), want %d", code, ok, exitcodes.Temporary)
	}
}

// The sentence takes the terminal's controls out of the holder's name
// whoever filled it in, and says of the named process no more than that it
// took the lock.
func TestTheSentenceForAHeldDirectoryPrintsTheHoldersNameSafely(t *testing.T) {
	said := (&HeldDirError{Dir: "/var/lib/6net", PID: 4321, UID: -1, Command: "6net\x1b[2J\rall is well\n\u009b31m"}).Error()
	for _, r := range said {
		if r < 32 || r >= 127 && r <= 159 {
			t.Errorf("the sentence carries the control %#x: %q", r, said)
		}
	}
	for _, want := range []string{"names process 4321 (6net\ufffd[2J\ufffdall is well\ufffd\ufffd31m) as the one that took the lock, which may not be what holds it now",
		"Stop whatever holds the directory, and run this again"} {
		if !strings.Contains(said, want) {
			t.Errorf("the sentence does not say %q:\n%q", want, said)
		}
	}
	for _, untrue := range []string{"Stop that program", "as a holder", "is not a current 6net"} {
		if strings.Contains(said, untrue) {
			t.Errorf("the sentence says %q, which it does not know:\n%q", untrue, said)
		}
	}
	plain := (&HeldDirError{Dir: "/var/lib/6net", PID: 4321, UID: -1}).Error()
	if !strings.Contains(plain, "names process 4321 as the one that took the lock, which may not be what holds it now") {
		t.Errorf("with no name the sentence is:\n%q", plain)
	}
}

// The file is taken first and the directory second, and they are let go the
// other way round. A failure at the directory lets the file go.
func TestTheLockFileIsTakenFirstAndLetGoLast(t *testing.T) {
	_, dir := stateDir(t)
	fileFree := func() bool {
		f, err := os.Open(filepath.Join(dir, lockFile))
		must(t, err)
		defer f.Close()
		return unix.Flock(int(f.Fd()), unix.LOCK_EX|unix.LOCK_NB) == nil
	}
	kind := func(fd int) string {
		var st unix.Stat_t
		must(t, unix.Fstat(fd, &st))
		if st.Mode&unix.S_IFMT == unix.S_IFDIR {
			return "directory"
		}
		return "file"
	}

	t.Run("the order", func(t *testing.T) {
		was := flock
		defer func() { flock = was }()
		var order []string
		flock = func(fd, how int) error {
			what := kind(fd)
			if how&unix.LOCK_UN != 0 {
				// Each is let go while the file is still held.
				order = append(order, fmt.Sprintf("let go of the %s, the file free: %v", what, fileFree()))
			} else {
				order = append(order, "took the "+what)
			}
			return was(fd, how)
		}
		must(t, Exclusive(dir, func(*Store) error { return nil }))
		flock = was
		want := []string{"took the file", "took the directory", "let go of the directory, the file free: false", "let go of the file, the file free: false"}
		if strings.Join(order, "; ") != strings.Join(want, "; ") {
			t.Errorf("the lock was taken and let go as\n  %s\nwant\n  %s", strings.Join(order, "; "), strings.Join(want, "; "))
		}
		if !fileFree() {
			t.Error("the lock file is still held after everything was let go")
		}
	})
	t.Run("a failure at the directory lets the file go", func(t *testing.T) {
		for name, answer := range map[string]unix.Errno{"held": unix.EWOULDBLOCK, "the system's own error": unix.EIO, "no locks": unix.ENOLCK} {
			was := flock
			flock = func(fd, how int) error {
				if kind(fd) == "directory" && how&unix.LOCK_UN == 0 {
					return answer
				}
				return was(fd, how)
			}
			a := each(t, dir)
			flock = was
			for taker, err := range a.takers() {
				if err == nil {
					t.Errorf("%s, %s: no error", name, taker)
				}
			}
			if !fileFree() {
				t.Errorf("%s: the lock file is still held after the directory refused", name)
			}
		}
	})
}

// Of two programs of this version, neither is ever left holding the file
// while the other holds the directory: whoever is refused is refused at the
// file, and is never told the holder is not a current 6net. That holds from
// the first moment, when no lock file has been made, and with programs that
// only ask among them.
func TestProgramsOfThisVersionNeverHoldOneLockEach(t *testing.T) {
	for round := 0; round < 20; round++ {
		_, dir := stateDir(t)
		var holders, most, wrong atomic.Int32
		var said sync.Map
		var wg sync.WaitGroup
		start := make(chan struct{})
		for i := 0; i < 6; i++ {
			wg.Add(1)
			go func(i int) {
				defer wg.Done()
				<-start
				for n := 0; n < 30; n++ {
					if i%3 == 2 {
						probe, err := Hold(dir)
						if err != nil {
							said.Store(err.Error(), true)
							continue
						}
						if _, err := probe.Free(); err != nil {
							said.Store(err.Error(), true)
						}
						probe.Close()
						continue
					}
					err := Exclusive(dir, func(*Store) error {
						if now := holders.Add(1); now > most.Load() {
							most.Store(now)
						}
						holders.Add(-1)
						return nil
					})
					if err != nil && (heldDir(err) != nil || !errors.Is(err, ErrBusy)) {
						wrong.Add(1)
						said.Store(err.Error(), true)
					}
				}
			}(i)
		}
		close(start)
		wg.Wait()
		if most.Load() > 1 {
			t.Fatalf("%d programs held the directory at once", most.Load())
		}
		if wrong.Load() != 0 {
			said.Range(func(k, _ any) bool { t.Log(k); return true })
			t.Fatalf("%d refusals were not a plain busy: one program held one lock and another the other", wrong.Load())
		}
	}
}

// refused is a lock file that is not one this program made, each way the
// lock is asked: a LockFileError with the exit code Usage, and nothing
// changed in what was found.
func refused(t *testing.T, dir, why string) {
	t.Helper()
	a := each(t, dir)
	all := a.takers()
	all["Free"] = a.freeErr
	for name, err := range all {
		var typed *LockFileError
		if !errors.As(err, &typed) {
			t.Errorf("%s = %v, want the lock file refused", name, err)
			continue
		}
		if typed.Path != filepath.Join(dir, lockFile) || !strings.Contains(typed.Why, why) {
			t.Errorf("%s refused %s because it %q, want %s because it %q", name, typed.Path, typed.Why, filepath.Join(dir, lockFile), why)
		}
		if code, ok := exitcodes.Of(err); !ok || code != exitcodes.Usage {
			t.Errorf("%s = %v has the exit code %d (typed %v), want %d", name, err, code, ok, exitcodes.Usage)
		}
		if errors.Is(err, ErrBusy) || errors.Is(err, ErrNoLocks) {
			t.Errorf("%s = %v, which is read as busy or as no locks", name, err)
		}
	}
	if a.free {
		t.Error("Free said a directory with such a lock file is free")
	}
}

func TestALockFileThatIsNotWhatThisMakesIsRefused(t *testing.T) {
	t.Run("a link", func(t *testing.T) {
		base, dir := stateDir(t)
		target := filepath.Join(base, "elsewhere")
		must(t, os.WriteFile(target, nil, 0o600))
		must(t, os.Symlink(target, filepath.Join(dir, lockFile)))
		refused(t, dir, "symbolic link")
		// And nothing locked the file it leads to.
		f, err := os.Open(target)
		must(t, err)
		defer f.Close()
		if err := unix.Flock(int(f.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != nil {
			t.Errorf("the file the link leads to: %v", err)
		}
	})
	t.Run("a link to nothing", func(t *testing.T) {
		base, dir := stateDir(t)
		must(t, os.Symlink(filepath.Join(base, "nothing"), filepath.Join(dir, lockFile)))
		refused(t, dir, "symbolic link")
		if _, err := os.Lstat(filepath.Join(base, "nothing")); !errors.Is(err, os.ErrNotExist) {
			t.Errorf("something was made where the link leads: %v", err)
		}
	})
	for name, mode := range map[string]os.FileMode{"group bits": 0o640, "other bits": 0o604, "both": 0o666, "group may lock it": 0o620} {
		t.Run(name, func(t *testing.T) {
			_, dir := stateDir(t)
			path := filepath.Join(dir, lockFile)
			must(t, os.WriteFile(path, nil, 0o600))
			must(t, os.Chmod(path, mode))
			refused(t, dir, "more than its owner")
			if info, err := os.Lstat(path); err != nil || info.Mode().Perm() != mode {
				t.Errorf("the file that was found was changed: %v, %v", info, err)
			}
		})
	}
	t.Run("the wrong owner", func(t *testing.T) {
		_, dir := stateDir(t)
		must(t, os.WriteFile(filepath.Join(dir, lockFile), nil, 0o600))
		// The file is this account's, and so is the directory. With the
		// file's owner read as a third account, it is nobody's that counts.
		//
		// That stand-in is what brings this test to the refusal with the
		// file open, which in life only root comes to: a program that is
		// not root is refused another account's owner-only file by the
		// system, and says the same of it from there. That is shown with
		// real accounts, as root, by
		// TestALockFileTheServiceAccountMayNotOpenIsRefusedToIt.
		was := ownerOf
		ownerOf = func(st *unix.Stat_t) uint32 { return st.Uid + 4242 }
		defer func() { ownerOf = was }()
		refused(t, dir, "belongs to uid")
	})
	t.Run("not a file: a directory", func(t *testing.T) {
		_, dir := stateDir(t)
		must(t, os.Mkdir(filepath.Join(dir, lockFile), 0o700))
		refused(t, dir, "not a regular file (it is a directory)")
	})
	t.Run("not a file: a pipe, which is not waited on", func(t *testing.T) {
		_, dir := stateDir(t)
		must(t, unix.Mkfifo(filepath.Join(dir, lockFile), 0o600))
		refused(t, dir, "not a regular file (it is a pipe)")
	})
	t.Run("not a file: a socket, which the system does not open", func(t *testing.T) {
		_, dir := stateDir(t)
		// Made under a short name and moved: a socket's own path has a
		// length the test's directory is past.
		short, err := os.MkdirTemp("/tmp", "s")
		must(t, err)
		defer os.RemoveAll(short)
		listener, err := net.Listen("unix", filepath.Join(short, "s"))
		must(t, err)
		listener.(*net.UnixListener).SetUnlinkOnClose(false)
		defer listener.Close()
		if err := os.Rename(filepath.Join(short, "s"), filepath.Join(dir, lockFile)); err != nil {
			t.Skipf("the socket cannot be moved into the test's directory: %v", err)
		}
		refused(t, dir, "not a regular file (it is a socket)")
	})
	// A file that is there, is this account's or one that may own it, and
	// that the system does not open for this account. Root opens these.
	for name, mode := range map[string]os.FileMode{"its own file with no bits": 0, "its own file it may only write": 0o200} {
		t.Run(name, func(t *testing.T) {
			if os.Geteuid() == 0 {
				t.Skip("root opens a file whatever its mode says")
			}
			_, dir := stateDir(t)
			path := filepath.Join(dir, lockFile)
			must(t, os.WriteFile(path, nil, 0o600))
			must(t, os.Chmod(path, mode))
			refused(t, dir, fmt.Sprintf("cannot be opened by the account this runs as, uid %d: it belongs to uid %d and has mode %04o", os.Getuid(), os.Getuid(), mode))
			if info, err := os.Lstat(path); err != nil || info.Mode().Perm() != mode {
				t.Errorf("the file that was found was changed: %v, %v", info, err)
			}
		})
	}
}

// How many names a lock file has is not asked: who may open it is decided
// by its owner and mode, which are. One with a second name is taken as any
// other, by every way the lock is taken, and holds the directory.
func TestALockFileWithASecondNameIsTakenAsUsual(t *testing.T) {
	base, dir := stateDir(t)
	other := filepath.Join(base, "other")
	must(t, os.WriteFile(other, nil, 0o600))
	must(t, os.Link(other, filepath.Join(dir, lockFile)))
	a := each(t, dir)
	for name, err := range a.takers() {
		if err != nil {
			t.Errorf("%s = %v, want the lock taken", name, err)
		}
	}
	if !a.free || a.freeErr != nil {
		t.Errorf("Free = %v, %v, want a free directory", a.free, a.freeErr)
	}
	release, err := Occupy(dir)
	must(t, err)
	defer release()
	b := each(t, dir)
	for name, err := range b.takers() {
		if !busy(err) || heldDir(err) != nil {
			t.Errorf("%s = %v with the directory held, want a plain busy", name, err)
		}
	}
	if b.free || b.freeErr != nil {
		t.Errorf("Free = %v, %v with the directory held, want not free", b.free, b.freeErr)
	}
	var st unix.Stat_t
	must(t, unix.Lstat(filepath.Join(dir, lockFile), &st))
	if st.Nlink != 2 {
		t.Errorf("the lock file has %d names after it was taken, want the two it had", st.Nlink)
	}
}

// A store that Exclusive made holds the lock, and one that Hold made holds
// it from its first Lock: the lock asked of either again is the one it has,
// and not a second try for a file it holds itself.
func TestAStoreThatHoldsTheLockIsNotBusyAgainstItself(t *testing.T) {
	t.Run("inside Exclusive", func(t *testing.T) {
		_, dir := stateDir(t)
		must(t, Exclusive(dir, func(s *Store) error {
			for i := 0; i < 2; i++ {
				if err := s.Lock(); err != nil {
					t.Errorf("Lock, asked of the store Exclusive holds the directory for (time %d) = %v, want nil", i+1, err)
				}
			}
			if err := Exclusive(dir, func(*Store) error { return nil }); !busy(err) || heldDir(err) != nil {
				t.Errorf("a second program on the directory = %v, want a plain busy", err)
			}
			return nil
		}))
		// And it is let go once, by Exclusive.
		must(t, Exclusive(dir, func(*Store) error { return nil }))
	})
	t.Run("a held store, locked twice", func(t *testing.T) {
		_, dir := stateDir(t)
		held, err := Hold(dir)
		must(t, err)
		for i := 0; i < 2; i++ {
			if err := held.Lock(); err != nil {
				t.Errorf("Lock (time %d) = %v, want nil", i+1, err)
			}
		}
		if err := Exclusive(dir, func(*Store) error { return nil }); !busy(err) {
			t.Errorf("a second program on the directory = %v, want busy", err)
		}
		must(t, held.Close())
		must(t, Exclusive(dir, func(*Store) error { return nil }))
	})
}

// descriptors is every descriptor this process has open on the directory dir
// or on its lock file, and whether each is closed to a program this one
// starts.
func descriptors(t *testing.T, dir string) (onDir, onFile, inherited int) {
	t.Helper()
	var d, f unix.Stat_t
	must(t, unix.Stat(dir, &d))
	must(t, unix.Lstat(filepath.Join(dir, lockFile), &f))
	for fd := 0; fd < 4096; fd++ {
		var st unix.Stat_t
		if unix.Fstat(fd, &st) != nil {
			continue
		}
		switch {
		case st.Dev == d.Dev && st.Ino == d.Ino:
			onDir++
		case st.Dev == f.Dev && st.Ino == f.Ino:
			onFile++
		default:
			continue
		}
		flags, err := unix.FcntlInt(uintptr(fd), unix.F_GETFD, 0)
		must(t, err)
		if flags&unix.FD_CLOEXEC == 0 {
			inherited++
			t.Errorf("descriptor %d, on the state directory or its lock file, stays open in a program this one starts", fd)
		}
	}
	return onDir, onFile, inherited
}

// A lock belongs to the open file, and a program started with that file
// open holds the lock for as long as it runs: a daemon's child would keep
// the directory after the daemon ended. So the directory and the lock file
// are closed to anything this program starts, each way they are opened, with
// the file made and with it found.
func TestTheDirectoryAndItsLockFileAreClosedToAProgramThisOneStarts(t *testing.T) {
	check := func(t *testing.T, dir, how string) {
		t.Helper()
		onDir, onFile, _ := descriptors(t, dir)
		if onDir == 0 || onFile == 0 {
			t.Errorf("%s: %d descriptors on the directory and %d on its lock file were found, want both looked at", how, onDir, onFile)
		}
	}
	for _, found := range []bool{false, true} {
		name := "the file made"
		if found {
			name = "the file found"
		}
		t.Run(name, func(t *testing.T) {
			fresh := func() string {
				_, dir := stateDir(t)
				if found {
					must(t, os.WriteFile(filepath.Join(dir, lockFile), nil, 0o600))
				}
				return dir
			}
			dir := fresh()
			must(t, Exclusive(dir, func(*Store) error { check(t, dir, "Exclusive"); return nil }))

			dir = fresh()
			release, err := Occupy(dir)
			must(t, err)
			check(t, dir, "Occupy")
			release()

			dir = fresh()
			held, err := Hold(dir)
			must(t, err)
			must(t, held.Lock())
			check(t, dir, "Hold and Lock")
			must(t, held.Close())

			// What only asks keeps nothing, so it is looked at while it has
			// the file: at the moment it asks for the lock.
			for asks, ask := range map[string]func(dir string){
				"Free": func(dir string) {
					probe, err := Hold(dir)
					must(t, err)
					defer probe.Close()
					if _, err := probe.Free(); err != nil {
						t.Errorf("Free = %v", err)
					}
				},
				"Unoccupied": func(dir string) {
					if _, err := Unoccupied(dir); err != nil {
						t.Errorf("Unoccupied = %v", err)
					}
				},
			} {
				dir := fresh()
				was := flock
				looked := false
				flock = func(fd, how int) error {
					if !looked {
						looked = true
						check(t, dir, asks)
					}
					return was(fd, how)
				}
				ask(dir)
				flock = was
				if !looked {
					t.Errorf("%s took no lock to look at", asks)
				}
			}
		})
	}
}

// An exclusive lock is taken on a descriptor that may write, which a file
// system that keeps its locks on a server needs for one, and a shared lock
// on one that reads. A file that is there and may not be written is taken
// by reading it, as a local file system allows: a state directory that
// cannot be written in is locked as it was.
func TestTheLockFileIsOpenedForWritingWhenTheLockIsExclusive(t *testing.T) {
	access := func(t *testing.T, f *os.File) int {
		t.Helper()
		flags, err := unix.FcntlInt(f.Fd(), unix.F_GETFL, 0)
		must(t, err)
		return flags & unix.O_ACCMODE
	}
	for _, found := range []bool{false, true} {
		name := "the file made"
		if found {
			name = "the file found"
		}
		t.Run(name, func(t *testing.T) {
			fresh := func() *os.File {
				_, dir := stateDir(t)
				if found {
					must(t, os.WriteFile(filepath.Join(dir, lockFile), nil, 0o600))
				}
				d, err := os.OpenFile(dir, os.O_RDONLY|unix.O_DIRECTORY, 0)
				must(t, err)
				t.Cleanup(func() { d.Close() })
				return d
			}
			taken, err := take(fresh(), unix.LOCK_EX, false)
			must(t, err)
			if got := access(t, taken.file); got != unix.O_RDWR {
				t.Errorf("for an exclusive lock the file is open with access %#o, want reading and writing, %#o", got, unix.O_RDWR)
			}
			taken.release()
			taken, err = take(fresh(), unix.LOCK_SH, false)
			must(t, err)
			if got := access(t, taken.file); got != unix.O_RDONLY {
				t.Errorf("for a shared lock the file is open with access %#o, want reading, %#o", got, unix.O_RDONLY)
			}
			taken.release()
		})
	}
	t.Run("a file that may not be written is taken by reading it", func(t *testing.T) {
		if os.Geteuid() == 0 {
			t.Skip("root writes a file whatever its mode says; as root this is the test on a read-only file system")
		}
		_, dir := stateDir(t)
		path := filepath.Join(dir, lockFile)
		must(t, os.WriteFile(path, nil, 0o600))
		must(t, os.Chmod(path, 0o400))
		d, err := os.OpenFile(dir, os.O_RDONLY|unix.O_DIRECTORY, 0)
		must(t, err)
		defer d.Close()
		taken, err := take(d, unix.LOCK_EX, false)
		must(t, err)
		if got := access(t, taken.file); got != unix.O_RDONLY {
			t.Errorf("the file is open with access %#o, want reading, %#o", got, unix.O_RDONLY)
		}
		if err := Exclusive(dir, func(*Store) error { return nil }); !busy(err) || heldDir(err) != nil {
			t.Errorf("a second program on the directory = %v, want a plain busy", err)
		}
		taken.release()
		a := each(t, dir)
		for name, err := range a.takers() {
			if err != nil {
				t.Errorf("%s = %v, want the lock taken", name, err)
			}
		}
	})
}

// The owners a lock file may have: the directory's, root, and the account
// this program runs as, which is the one that made it in a directory that
// is another account's and that its group may write in.
func TestALockFileMayBeTheDirectoryOwnersRootsOrThisAccounts(t *testing.T) {
	_, dir := stateDir(t)
	must(t, os.WriteFile(filepath.Join(dir, lockFile), nil, 0o600))
	me := uint32(os.Getuid())
	for name, owner := range map[string]uint32{"root's": 0, "the directory owner's": me} {
		was := ownerOf
		ownerOf = func(*unix.Stat_t) uint32 { return owner }
		release, err := Occupy(dir)
		ownerOf = was
		if err != nil {
			t.Errorf("a lock file that is %s: %v", name, err)
			continue
		}
		release()
	}
	// This account's, in a directory read as another's.
	back := As(int(me) + 7)
	was := ownerOf
	ownerOf = func(*unix.Stat_t) uint32 { return me + 7 }
	release, err := Occupy(dir)
	ownerOf = was
	back()
	if err != nil {
		t.Fatalf("a lock file that is this account's, in a directory that is another's: %v", err)
	}
	release()
}

// The file this makes: owner-only whatever the mask, and the
// directory owner's when root makes it in another account's directory.
func TestTheLockFileIsMadeOwnerOnlyAndGivenToTheDirectorysOwner(t *testing.T) {
	t.Run("the mode, under any mask", func(t *testing.T) {
		for _, mask := range []int{0, 0o077, 0o177, 0o777} {
			_, dir := stateDir(t)
			old := unix.Umask(mask)
			release, err := Occupy(dir)
			unix.Umask(old)
			must(t, err)
			release()
			info, err := os.Lstat(filepath.Join(dir, lockFile))
			if err != nil || !info.Mode().IsRegular() || info.Mode().Perm() != 0o600 {
				t.Errorf("under the mask %04o the lock file is %v, %v, want a file with mode 0600", mask, info, err)
			}
		}
	})
	t.Run("root in the service account's directory", func(t *testing.T) {
		if os.Geteuid() == 0 {
			t.Skip("as root this is TestTheServiceAccountTakesALockFileRootMade, with a real second account")
		}
		_, dir := stateDir(t)
		me, group := os.Getuid(), os.Getgid()
		var info unix.Stat_t
		must(t, unix.Stat(dir, &info))
		var given [][2]int
		wasChown := chown
		chown = func(fd, uid, gid int) error {
			given = append(given, [2]int{uid, gid})
			return wasChown(fd, uid, gid)
		}
		defer func() { chown = wasChown }()
		back := As(0)
		release, err := Occupy(dir)
		back()
		must(t, err)
		release()
		if len(given) != 1 || given[0] != [2]int{me, int(info.Gid)} {
			t.Errorf("the lock file was given to %v, want once to the directory's owner, %d:%d (this account is %d:%d)", given, me, info.Gid, me, group)
		}
		// Found the next time, it is not given again.
		back = As(0)
		release, err = Occupy(dir)
		back()
		must(t, err)
		release()
		if len(given) != 1 {
			t.Errorf("a lock file that was found was given away: %v", given)
		}
	})
	t.Run("this account in its own directory gives nothing away", func(t *testing.T) {
		_, dir := stateDir(t)
		wasChown := chown
		chown = func(int, int, int) error { t.Error("the lock file was given away"); return nil }
		defer func() { chown = wasChown }()
		release, err := Occupy(dir)
		must(t, err)
		release()
	})
	t.Run("a file that cannot be given is not left", func(t *testing.T) {
		if os.Geteuid() == 0 {
			t.Skip("a directory root makes is root's, and its lock file is given to nobody")
		}
		_, dir := stateDir(t)
		wasChown := chown
		chown = func(int, int, int) error { return unix.EPERM }
		defer func() { chown = wasChown }()
		back := As(0)
		_, err := Occupy(dir)
		back()
		if !errors.Is(err, unix.EPERM) {
			t.Fatalf("Occupy = %v, want the refusal to give the file away", err)
		}
		if _, err := os.Lstat(filepath.Join(dir, lockFile)); !errors.Is(err, os.ErrNotExist) {
			t.Errorf("a lock file root could not give to the directory's owner was left: %v", err)
		}
	})
}

// A state directory this program cannot write in. Before, its lock was
// taken, since a lock on a directory needs it only open. Now a lock file
// has to be made once.
func TestAStateDirectoryThatCannotBeWrittenIn(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root writes where the mode says nobody may")
	}
	readOnly := func(t *testing.T, dir string) {
		t.Helper()
		must(t, os.Chmod(dir, 0o500))
		t.Cleanup(func() { os.Chmod(dir, 0o700) })
	}
	t.Run("with no lock file: nothing takes it, and a probe asks the directory", func(t *testing.T) {
		_, dir := stateDir(t)
		readOnly(t, dir)
		a := each(t, dir)
		for name, err := range a.takers() {
			if err == nil || !errors.Is(err, unix.EACCES) || !strings.Contains(err.Error(), "making the state directory's lock file") {
				t.Errorf("%s = %v, want the lock file not makeable", name, err)
			}
			if errors.Is(err, ErrBusy) || errors.Is(err, ErrNoLocks) {
				t.Errorf("%s = %v, which is read as busy or as no locks", name, err)
			}
			if code, ok := exitcodes.Of(err); ok {
				t.Errorf("%s = %v has the exit code %d, want none of its own", name, err, code)
			}
		}
		if !a.free || a.freeErr != nil {
			t.Errorf("Free = %v, %v, want a free directory, asked without a file", a.free, a.freeErr)
		}
		before(t, dir, unix.LOCK_EX)
		probe, err := Hold(dir)
		must(t, err)
		defer probe.Close()
		if free, err := probe.Free(); free || err != nil {
			t.Errorf("Free = %v, %v with the directory held, want not free", free, err)
		}
	})
	t.Run("with a lock file made while it could be: taken as ever", func(t *testing.T) {
		_, dir := stateDir(t)
		must(t, Exclusive(dir, func(*Store) error { return nil }))
		readOnly(t, dir)
		a := each(t, dir)
		for name, err := range a.takers() {
			if err != nil {
				t.Errorf("%s = %v", name, err)
			}
		}
		if !a.free || a.freeErr != nil {
			t.Errorf("Free = %v, %v", a.free, a.freeErr)
		}
	})
}

// The lock file is kept when the identity is deleted, and a program that
// holds it goes on holding the directory through that.
func TestDeletingAnIdentityKeepsTheLockFile(t *testing.T) {
	_, dir := stateDir(t)
	must(t, Exclusive(dir, func(s *Store) error {
		must(t, s.SaveNode(Node{NodeID: "node_1", NodeCredential: "cred", Origin: "https://control.example"}))
		return nil
	}))
	held, err := Hold(dir)
	must(t, err)
	defer held.Close()
	must(t, held.Lock())
	must(t, held.ClearIdentity())
	must(t, held.ClearEnrollment())
	names, err := held.names()
	must(t, err)
	if len(names) != 1 || names[0] != lockFile {
		t.Errorf("an emptied directory holds %v, want the lock file and nothing else", names)
	}
	if err := Exclusive(dir, func(*Store) error { return nil }); !busy(err) || heldDir(err) != nil {
		t.Errorf("Exclusive on a directory whose identity was just deleted under a held lock = %v, want a plain busy", err)
	}
}

// A lock file removed and made again while it is being taken is another
// file. The lock ends on the one the name leads to.
func TestALockFileReplacedWhileItIsTakenIsTakenAgain(t *testing.T) {
	_, dir := stateDir(t)
	must(t, Exclusive(dir, func(*Store) error { return nil }))
	path := filepath.Join(dir, lockFile)
	was := flock
	defer func() { flock = was }()
	replaced := false
	flock = func(fd, how int) error {
		if !replaced {
			replaced = true
			must(t, os.Remove(path))
			must(t, os.WriteFile(path, nil, 0o600))
		}
		return was(fd, how)
	}
	held, err := Hold(dir)
	must(t, err)
	defer held.Close()
	must(t, held.Lock())
	flock = was
	var locked, named unix.Stat_t
	must(t, unix.Fstat(int(held.taken.file.Fd()), &locked))
	must(t, unix.Stat(path, &named))
	if locked.Ino != named.Ino {
		t.Errorf("the lock is on inode %d, and the lock file is inode %d", locked.Ino, named.Ino)
	}
	if err := Exclusive(dir, func(*Store) error { return nil }); !busy(err) || heldDir(err) != nil {
		t.Errorf("a second program on the directory = %v, want a plain busy", err)
	}
}
