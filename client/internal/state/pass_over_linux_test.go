//go:build linux

package state

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/exitcodes"
)

// decided is a state directory in which the lock file decides, as it is to root: the
// directory and everything in it are root's, and the lock file is there. Another
// program has the directory's own lock on a handle of its own, other, and the system
// says of it what the test has it say.
type decided struct {
	dir   string
	other *os.File
	proc  string
}

func decidedDir(t *testing.T) *decided {
	t.Helper()
	_, dir := stateDir(t)
	c := &decided{dir: dir, proc: t.TempDir()}
	must(t, os.Chmod(dir, 0o700))
	must(t, os.WriteFile(filepath.Join(dir, lockFile), nil, 0o600))
	t.Cleanup(AsRootOnLinux(func(string, uint32) uint32 { return 0 }))

	wasLocks, wasDir, wasUID, wasEvery := procLocks, procDir, overflowUID, passEvery
	t.Cleanup(func() { procLocks, procDir, overflowUID, passEvery = wasLocks, wasDir, wasUID, wasEvery })
	procLocks, procDir, overflowUID = filepath.Join(c.proc, "locks"), c.proc, filepath.Join(c.proc, "overflowuid")
	passEvery = 10 * time.Millisecond
	must(t, os.WriteFile(overflowUID, []byte("65534\n"), 0o644))

	var err error
	c.other, err = os.Open(dir)
	must(t, err)
	t.Cleanup(func() { c.other.Close() })
	c.takes(t)
	return c
}

func (c *decided) takes(t *testing.T) {
	t.Helper()
	must(t, unix.Flock(int(c.other.Fd()), unix.LOCK_EX|unix.LOCK_NB))
}

func (c *decided) letsGo(t *testing.T) {
	t.Helper()
	must(t, unix.Flock(int(c.other.Fd()), unix.LOCK_UN))
}

// named has the lock table name these processes for the directory.
func (c *decided) named(t *testing.T, pids ...int) {
	t.Helper()
	var lines []string
	for _, pid := range pids {
		lines = append(lines, lineFor(t, "FLOCK", pid, c.dir))
	}
	// Whole at once: the tries read it meanwhile.
	must(t, os.WriteFile(procLocks+".new", []byte(strings.Join(lines, "\n")+"\n"), 0o644))
	must(t, os.Rename(procLocks+".new", procLocks))
}

// process has the system say of a process whose it is, by its four uids, what state
// it is in, and what it has open.
func (c *decided) process(t *testing.T, pid int, uids, state string, open ...string) {
	t.Helper()
	of := filepath.Join(c.proc, strconv.Itoa(pid))
	must(t, os.RemoveAll(of))
	must(t, os.MkdirAll(filepath.Join(of, "fd"), 0o755))
	must(t, os.WriteFile(filepath.Join(of, "comm"), []byte("other\n"), 0o644))
	must(t, os.WriteFile(filepath.Join(of, "status"), []byte("Name:\tother\nState:\t"+state+"\nUid:\t"+uids+"\nThreads:\t1\n"), 0o644))
	for i, at := range open {
		must(t, os.Symlink(at, filepath.Join(of, "fd", strconv.Itoa(i))))
	}
}

// taken is the directory taken as a daemon takes it, until the test ends.
func (c *decided) taken(t *testing.T) (*held, error) {
	t.Helper()
	d, err := os.Open(c.dir)
	must(t, err)
	h, err := take(d, unix.LOCK_EX)
	t.Cleanup(func() { h.release(); d.Close() })
	return h, err
}

func temporary(err error) bool {
	code, ok := exitcodes.Of(err)
	return ok && code == exitcodes.Temporary
}

const roots, sleeping = "0\t0\t0\t0", "S (sleeping)"

// The directory's lock is passed over where every process the lock table names is one
// that no 6net that runs here can be, and in no other case.
func TestWhoIsPassedOver(t *testing.T) {
	for name, c := range map[string]struct {
		how    func(t *testing.T, c *decided)
		passed bool
		// says is what the refusal says of who has the lock.
		says string
	}{
		"another account's process": {passed: true, how: func(t *testing.T, c *decided) {
			c.named(t, 7)
			c.process(t, 7, "1000\t1000\t1000\t1000", sleeping, c.dir)
		}},
		"a process with one account that is not root": {passed: true, how: func(t *testing.T, c *decided) {
			c.named(t, 7)
			c.process(t, 7, "1000\t0\t0\t0", sleeping, c.dir)
		}},
		"another account's process, of which the last uid says so": {passed: true, how: func(t *testing.T, c *decided) {
			c.named(t, 7)
			c.process(t, 7, "0\t0\t0\t1000", sleeping, c.dir)
		}},
		"a process that has ended": {passed: true, how: func(t *testing.T, c *decided) {
			c.named(t, 7)
		}},
		"a process of root's that has ended and was not waited for": {passed: true, how: func(t *testing.T, c *decided) {
			c.named(t, 7)
			c.process(t, 7, roots, "Z (zombie)")
		}},
		"a process of root's that does not have the directory open": {passed: true, how: func(t *testing.T, c *decided) {
			c.named(t, 7)
			c.process(t, 7, roots, sleeping, c.proc, filepath.Join(c.dir, lockFile))
		}},
		"two processes, neither a 6net": {passed: true, how: func(t *testing.T, c *decided) {
			c.named(t, 7, 8)
			c.process(t, 7, roots, sleeping)
			c.process(t, 8, "1000\t1000\t1000\t1000", sleeping, c.dir)
		}},
		"an older 6net": {says: "process 7 (other), of uid 0,", how: func(t *testing.T, c *decided) {
			c.named(t, 7)
			c.process(t, 7, roots, sleeping, c.proc, c.dir)
		}},
		"an older 6net beside another account's process": {says: "process 8 (other), of uid 0,", how: func(t *testing.T, c *decided) {
			c.named(t, 7, 8, 9)
			c.process(t, 7, "1000\t1000\t1000\t1000", sleeping, c.dir)
			c.process(t, 8, roots, sleeping, c.dir)
			c.process(t, 9, "1000\t1000\t1000\t1000", sleeping, c.dir)
		}},
		"an account this user namespace has none for": {says: "process 7 (other), of uid 65534,", how: func(t *testing.T, c *decided) {
			c.named(t, 7)
			c.process(t, 7, "65534\t65534\t65534\t65534", sleeping, c.dir)
		}},
		"which number that is, not to be read": {says: "process 7 (other), of uid 1000,", how: func(t *testing.T, c *decided) {
			c.named(t, 7)
			c.process(t, 7, "1000\t1000\t1000\t1000", sleeping, c.dir)
			must(t, os.Remove(overflowUID))
		}},
		"no uids in what the system says of it": {says: "process 7 (other)", how: func(t *testing.T, c *decided) {
			c.named(t, 7)
			c.process(t, 7, "", sleeping)
		}},
		"three uids": {says: "process 7 (other), of uid 1000,", how: func(t *testing.T, c *decided) {
			c.named(t, 7)
			c.process(t, 7, "1000\t1000\t1000", sleeping)
		}},
		"what the system says of it, not to be read": {says: "process 7 (other)", how: func(t *testing.T, c *decided) {
			c.named(t, 7)
			c.process(t, 7, roots, sleeping)
			status := filepath.Join(c.proc, "7", "status")
			must(t, os.Remove(status))
			must(t, os.Mkdir(status, 0o755)) // It answers EISDIR, to root too.
		}},
		"its open files, not to be read": {says: "process 7 (other), of uid 0,", how: func(t *testing.T, c *decided) {
			c.named(t, 7)
			c.process(t, 7, roots, sleeping)
			open := filepath.Join(c.proc, "7", "fd")
			must(t, os.Remove(open))
			must(t, os.WriteFile(open, nil, 0o644)) // ENOTDIR.
		}},
		"one of its open files, not to be read": {says: "process 7 (other), of uid 0,", how: func(t *testing.T, c *decided) {
			c.named(t, 7)
			c.process(t, 7, roots, sleeping, filepath.Join(c.proc, "overflowuid", "not a directory"))
		}},
		"its first thread has ended, and others have not": {says: "process 7 (other), of uid 0,", how: func(t *testing.T, c *decided) {
			c.named(t, 7)
			c.process(t, 7, roots, "Z (zombie)")
			must(t, os.WriteFile(filepath.Join(c.proc, "7", "status"), []byte("State:\tZ (zombie)\nUid:\t"+roots+"\nThreads:\t4\n"), 0o644))
		}},
		"no process named": {says: "names no process for it, so whether it is an older 6net is not known", how: func(t *testing.T, c *decided) {
			c.named(t)
		}},
		"a lock whose process is not said": {says: "names no process for it", how: func(t *testing.T, c *decided) {
			c.named(t, 0)
		}},
		"another account's process, and one that is not said": {says: "names no process for it", how: func(t *testing.T, c *decided) {
			c.named(t, 7, 0)
			c.process(t, 7, "1000\t1000\t1000\t1000", sleeping, c.dir)
		}},
		"a table that is not there": {says: "names no process for it", how: func(*testing.T, *decided) {}},
		"a table that is not read to its end": {says: "names no process for it", how: func(t *testing.T, c *decided) {
			c.process(t, 7, "1000\t1000\t1000\t1000", sleeping, c.dir)
			must(t, os.WriteFile(procLocks, []byte(lineFor(t, "FLOCK", 7, c.dir)+"\n"+strings.Repeat("1", 1<<17)), 0o644))
		}},
	} {
		t.Run(name, func(t *testing.T) {
			d := decidedDir(t)
			c.how(t, d)
			h, err := d.taken(t)
			if c.passed {
				if err != nil || h.over == nil {
					t.Fatalf("take = %+v, %v, want the directory's lock passed over", h, err)
				}
				return
			}
			var is *HeldDirError
			if !errors.As(err, &is) || !errors.Is(err, ErrBusy) || !temporary(err) {
				t.Fatalf("take = %v, want a HeldDirError that is busy and %d", err, exitcodes.Temporary)
			}
			if strings.HasPrefix(c.says, "names no process") && (is.PID != 0 || is.UID != -1) {
				t.Errorf("it names process %d, of uid %d, want nobody", is.PID, is.UID)
			}
			if !strings.Contains(err.Error(), c.says) || !strings.HasSuffix(err.Error(), "Stop whatever holds the directory, and run this again") {
				t.Errorf("it says\n%v\nwant %q", err, c.says)
			}
			// The lock file went with the refusal.
			f, err := os.OpenFile(filepath.Join(d.dir, lockFile), os.O_RDWR, 0)
			must(t, err)
			defer f.Close()
			must(t, unix.Flock(int(f.Fd()), unix.LOCK_EX|unix.LOCK_NB))
		})
	}
}

// Where the lock file does not decide, whoever has the directory's lock is busy, as
// it is on every other system and to every other account.
func TestTheDirectorysLockIsPassedOverOnlyWhereTheLockFileDecides(t *testing.T) {
	not := func(name string, uid uint32) func(string, uint32) uint32 {
		return func(at string, _ uint32) uint32 {
			if filepath.Base(at) == name {
				return uid
			}
			return 0
		}
	}
	for name, how := range map[string]func(t *testing.T, c *decided){
		"as another account":  func(t *testing.T, c *decided) { t.Cleanup(As(4242)) },
		"on another system":   func(t *testing.T, c *decided) { onLinux = false },
		"another's directory": func(t *testing.T, c *decided) { whose = not(filepath.Base(c.dir), 4242) },
		"another's lock file": func(t *testing.T, c *decided) { whose = not(lockFile, 4242) },
		"its group may write": func(t *testing.T, c *decided) { must(t, os.Chmod(c.dir, 0o720)) },
		"everybody may write": func(t *testing.T, c *decided) { must(t, os.Chmod(c.dir, 0o702)) },
		"its group may open the lock file by then": func(t *testing.T, c *decided) {
			file, n := filepath.Join(c.dir, lockFile), 0
			t.Cleanup(func() { flock = unix.Flock })
			flock = func(fd, how int) error {
				if n++; n == 2 { // The file is opened and locked, and the directory is next.
					must(t, os.Chmod(file, 0o640))
				}
				return unix.Flock(fd, how)
			}
		},
		"and where it does, none": nil,
	} {
		t.Run(name, func(t *testing.T) {
			c := decidedDir(t)
			c.named(t, 7)
			c.process(t, 7, "1000\t1000\t1000\t1000", sleeping, c.dir)
			if how == nil {
				if h, err := c.taken(t); err != nil || h.over == nil {
					t.Fatalf("take = %v: the test set up something else", err)
				}
				return
			}
			how(t, c)
			opens := c.opened(t)
			_, err := c.taken(t)
			if !errors.Is(err, ErrBusy) {
				t.Fatalf("take = %v, want busy", err)
			}
			if strings.Contains(err.Error(), "so whether it is an older 6net") {
				t.Errorf("it says what the lock file decides: %v", err)
			}
			// What names the process in the error is all that is read there.
			if got := opens(); strings.Contains(got, "fd") || strings.Contains(got, "overflowuid") {
				t.Errorf("it opened %s", got)
			}
		})
	}
}

// Nothing of what the system says of processes is opened where the directory's lock
// is not refused, whoever takes the directory or asks for it.
func TestNothingIsAskedOfProcessesWhereTheDirectoryIsFree(t *testing.T) {
	c := decidedDir(t)
	c.letsGo(t)
	c.named(t, 7)
	c.process(t, 7, "1000\t1000\t1000\t1000", sleeping, c.dir)
	opens := c.opened(t)
	h, err := c.taken(t)
	if err != nil || h.over != nil {
		t.Fatalf("take = %+v, %v, want the directory with nothing passed over", h, err)
	}
	h.release()
	s, err := Hold(c.dir)
	must(t, err)
	defer s.Close()
	if free, err := s.Free(); !free || err != nil {
		t.Errorf("Free = %t, %v", free, err)
	}
	must(t, s.Lock())
	if s.PassedOver() != nil {
		t.Error("something was passed over")
	}
	// And where the lock file is another's, which decides it before.
	if _, err := c.taken(t); !errors.Is(err, ErrBusy) {
		t.Errorf("take beside it = %v, want busy", err)
	}
	if got := opens(); got != "" {
		t.Errorf("it opened %s", got)
	}
	if _, err := os.ReadFile(procLocks); err != nil || opens() != "locks" {
		t.Error("the test does not see what is opened")
	}
}

// opened watches for what is opened of what the system says of processes, and
// answers it, each name once, and forgets it.
func (c *decided) opened(t *testing.T) func() string {
	t.Helper()
	fd, err := unix.InotifyInit1(unix.IN_NONBLOCK | unix.IN_CLOEXEC)
	must(t, err)
	t.Cleanup(func() { unix.Close(fd) })
	at := map[int32]string{}
	for _, name := range []string{"locks", "overflowuid", "7/status", "7/comm", "7/fd"} {
		wd, err := unix.InotifyAddWatch(fd, filepath.Join(c.proc, name), unix.IN_OPEN)
		must(t, err)
		at[int32(wd)] = name
	}
	return func() string {
		var all []string
		buf := make([]byte, 1<<16)
		n, _ := unix.Read(fd, buf)
		for n >= unix.SizeofInotifyEvent {
			wd := int32(uint32(buf[0]) | uint32(buf[1])<<8 | uint32(buf[2])<<16 | uint32(buf[3])<<24)
			if name := at[wd]; !strings.Contains(strings.Join(all, " "), name) {
				all = append(all, name)
			}
			buf, n = buf[unix.SizeofInotifyEvent:], n-unix.SizeofInotifyEvent
		}
		return strings.Join(all, " ")
	}
}

// Two current daemons: both need the lock file, and one that passed the directory
// over has it.
func TestTwoCurrentDaemonsNeverRunOnOneDirectory(t *testing.T) {
	c := decidedDir(t)
	c.named(t, 7)
	c.process(t, 7, "1000\t1000\t1000\t1000", sleeping, c.dir)
	h, err := c.taken(t)
	if err != nil || h.over == nil {
		t.Fatalf("take = %v: the test set up something else", err)
	}
	for range 3 {
		if _, err := c.taken(t); !errors.Is(err, ErrBusy) {
			t.Fatalf("take beside a daemon that passed the directory over = %v, want busy", err)
		}
	}
	c.letsGo(t)
	if err := <-h.over.Ended; err != nil {
		t.Fatalf("Ended = %v, want the directory's lock", err)
	}
	if _, err := c.taken(t); !errors.Is(err, ErrBusy) {
		t.Fatalf("take beside a daemon that has both = %v, want busy", err)
	}
	h.release()
	c.takes(t) // Nothing of it is left on the directory.
	if h, err := c.taken(t); err != nil || h.over == nil {
		t.Errorf("take once it is gone = %v", err)
	}
}

// A lock file that is removed from under a daemon that passed the directory over does
// not let a second one in: one that a take has made itself decides nothing for it,
// and is removed again.
func TestALockFileThatWasJustMadeDecidesNothing(t *testing.T) {
	c := decidedDir(t)
	c.named(t, 7)
	c.process(t, 7, "1000\t1000\t1000\t1000", sleeping, c.dir)
	h, err := c.taken(t)
	if err != nil || h.over == nil {
		t.Fatalf("take = %v: the test set up something else", err)
	}
	file := filepath.Join(c.dir, lockFile)
	must(t, os.Remove(file))
	for n := range 3 {
		var is *HeldDirError
		if _, err := c.taken(t); !errors.As(err, &is) || is.PID != 7 {
			t.Errorf("start %d beside it = %v, want a HeldDirError that names process 7", n, err)
		}
		if _, err := os.Lstat(file); !errors.Is(err, os.ErrNotExist) {
			t.Errorf("after start %d the lock file: %v, want none", n, err)
		}
	}
	// Who only asks is told the same, and leaves none either.
	s, err := Hold(c.dir)
	must(t, err)
	defer s.Close()
	if free, err := s.Free(); free || err != nil {
		t.Errorf("Free = %t, %v, want it held", free, err)
	}
	if _, err := os.Lstat(file); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("after who only asks the lock file: %v, want none", err)
	}
}

// What is removed is the file this take has made, and not another by its name.
func TestALockFileThatTookTheNameIsLeft(t *testing.T) {
	c := decidedDir(t)
	c.named(t, 7)
	c.process(t, 7, "1000\t1000\t1000\t1000", sleeping, c.dir)
	file, n := filepath.Join(c.dir, lockFile), 0
	must(t, os.Remove(file))
	t.Cleanup(func() { flock = unix.Flock })
	flock = func(fd, how int) error {
		if n++; n == 2 { // The directory's, with the file made and locked.
			must(t, os.Rename(file, file+".old"))
			must(t, os.WriteFile(file, nil, 0o600))
		}
		return unix.Flock(fd, how)
	}
	if _, err := c.taken(t); !errors.Is(err, ErrBusy) {
		t.Errorf("take = %v, want busy", err)
	}
	if _, err := os.Lstat(file); err != nil {
		t.Errorf("another's lock file: %v, want it left", err)
	}
}

// A directory nothing holds keeps the lock file that was made for it.
func TestALockFileThatWasJustMadeStaysWhereTheDirectoryIsFree(t *testing.T) {
	c := decidedDir(t)
	c.letsGo(t)
	must(t, os.Remove(filepath.Join(c.dir, lockFile)))
	h, err := c.taken(t)
	if err != nil || h.over != nil {
		t.Fatalf("take = %v", err)
	}
	if !sameFileAt(h.dir, h.file) {
		t.Error("the lock file is not the one that is held")
	}
}

// What was passed over is tried for until the daemon has it, which it keeps: an older
// 6net that is started then is refused, as it is beside a daemon that passed nothing
// over.
func TestThePassedOverLockIsTakenOnceItIsFree(t *testing.T) {
	c := decidedDir(t)
	c.named(t, 7)
	c.process(t, 7, "1000\t1000\t1000\t1000", sleeping, c.dir)
	h, err := c.taken(t)
	must(t, err)
	select {
	case err := <-h.over.Ended:
		t.Fatalf("Ended = %v while the other has the lock", err)
	case <-time.After(10 * passEvery):
	}
	c.letsGo(t)
	select {
	case err := <-h.over.Ended:
		must(t, err)
	case <-time.After(10 * time.Second):
		t.Fatal("the lock was not taken")
	}
	if err := unix.Flock(int(c.other.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != unix.EWOULDBLOCK {
		t.Errorf("an older 6net beside it = %v, want it refused", err)
	}
	h.release()
	c.takes(t)
}

// One that let the directory go tries for nothing after, though it has it open still.
func TestNothingIsTriedForOnceTheDirectoryIsLetGo(t *testing.T) {
	c := decidedDir(t)
	c.named(t, 7)
	c.process(t, 7, "1000\t1000\t1000\t1000", sleeping, c.dir)
	h, err := c.taken(t)
	must(t, err)
	h.release()
	c.letsGo(t)
	time.Sleep(10 * passEvery)
	c.takes(t)
}

// An older 6net that is started in the moment after the other let go, and before the
// next try, is met by that try, and the daemon is told. One that cannot be told from
// an older 6net is no reason to end a daemon that runs.
func TestAnOlderThatComesBetweenTwoTriesEndsTheDaemon(t *testing.T) {
	c := decidedDir(t)
	c.named(t, 7)
	c.process(t, 7, "1000\t1000\t1000\t1000", sleeping, c.dir)
	h, err := c.taken(t)
	must(t, err)
	for name, unsure := range map[string]func(){
		"no process named": func() { c.named(t) },
		"an account this user namespace has none for": func() {
			c.process(t, 9, "65534\t65534\t65534\t65534", sleeping, c.dir)
			c.named(t, 9)
		},
	} {
		unsure()
		select {
		case err := <-h.over.Ended:
			t.Fatalf("%s: Ended = %v", name, err)
		case <-time.After(10 * passEvery):
		}
	}
	c.process(t, 8, roots, sleeping, c.dir)
	c.named(t, 8)
	select {
	case err := <-h.over.Ended:
		var is *HeldDirError
		if !errors.As(err, &is) || is.PID != 8 || is.UID != 0 || !temporary(err) {
			t.Errorf("Ended = %v, want a HeldDirError that names process 8", err)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("the daemon was not told")
	}
}

// One that lets go and takes the lock again is not passed over by half a look: two in
// a row have to say it. And the lock is taken where it is free in between.
func TestTwoLooksInARowSayWhoIsPassedOver(t *testing.T) {
	c := decidedDir(t)
	c.named(t, 7)
	c.process(t, 7, "1000\t1000\t1000\t1000", sleeping, c.dir)
	tries := 0
	t.Cleanup(func() { flock = unix.Flock })
	var d *os.File
	between := func(then func(try int)) {
		tries = 0
		flock = func(fd, how int) error {
			if fd == int(d.Fd()) && how&unix.LOCK_NB != 0 {
				tries++
				then(tries)
			}
			return unix.Flock(fd, how)
		}
	}
	open := func() {
		var err error
		d, err = os.Open(c.dir)
		must(t, err)
		t.Cleanup(func() { d.Close() })
	}

	open()
	between(func(try int) {
		if try == 2 { // Between the first look and the second.
			c.process(t, 8, roots, sleeping, c.dir)
			c.named(t, 8)
		}
	})
	var is *HeldDirError
	if _, err := take(d, unix.LOCK_EX); !errors.As(err, &is) || is.PID != 8 {
		t.Errorf("take, with an older 6net there by the second look = %v, want it to name process 8", err)
	}

	c.named(t, 7)
	open()
	between(func(try int) {
		if try == 2 {
			c.letsGo(t)
		}
	})
	h, err := take(d, unix.LOCK_EX)
	if err != nil || h.over != nil || tries != 2 {
		t.Errorf("take, with the lock let go by the second try = %+v, %v after %d tries", h, err, tries)
	}
	h.release()
	c.takes(t)

	// Named in the first look and the third alone.
	open()
	between(func(try int) {
		if try == 2 {
			c.named(t)
		} else {
			c.named(t, 7)
		}
	})
	if h, err := take(d, unix.LOCK_EX); !errors.As(err, &is) || tries != 1+passes {
		t.Errorf("take = %+v, %v after %d tries, want it refused after %d", h, err, tries, 1+passes)
		h.release()
	}
}

// Who only asks whether the directory is in use is not told that it is by what a
// daemon would pass over, and begins no tries.
func TestWhatIsPassedOverIsNoUseOfTheDirectory(t *testing.T) {
	c := decidedDir(t)
	c.named(t, 7)
	c.process(t, 7, "1000\t1000\t1000\t1000", sleeping, c.dir)
	s, err := Hold(c.dir)
	must(t, err)
	defer s.Close()
	if free, err := s.Free(); !free || err != nil {
		t.Errorf("Free = %t, %v, want it free", free, err)
	}
	d, err := os.Open(c.dir)
	must(t, err)
	defer d.Close()
	h, err := take(d, unix.LOCK_SH)
	if err != nil || h.over != nil {
		t.Errorf("take, by who only asks = %+v, %v, want no tries begun", h, err)
	}
	h.release()
	c.process(t, 7, roots, sleeping, c.dir)
	if free, err := s.Free(); free || err != nil {
		t.Errorf("Free beside an older 6net = %t, %v, want it held", free, err)
	}
}

// A store says what it passed over, by every way a daemon takes its directory, and
// its end ends the tries.
func TestAStoreSaysWhatItPassedOver(t *testing.T) {
	c := decidedDir(t)
	c.named(t, 7)
	c.process(t, 7, "1000\t1000\t1000\t1000", sleeping, c.dir)
	want := "process 7 (other), of uid 1000,"
	says := func(s *Store) error {
		if over := s.PassedOver(); over == nil || over.Holder.String() != want {
			return fmt.Errorf("PassedOver = %+v, want %s", over, want)
		}
		return nil
	}
	must(t, Exclusive(c.dir, says))
	must(t, ExclusiveForRoot(c.dir, "", func(s *Store) (func(func()), error) { return nil, says(s) }))
	s, err := Hold(c.dir)
	must(t, err)
	if s.PassedOver() != nil {
		t.Error("a store that is not locked passed something over")
	}
	must(t, s.Lock())
	must(t, says(s))
	must(t, s.Close())
	named, release, err := OccupyNamed(c.dir)
	must(t, err)
	must(t, says(named))
	release()
	c.letsGo(t)
	c.takes(t)
}
