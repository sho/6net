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
// directory and everything in it are root's, and the lock file says so. Another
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
	t.Cleanup(AsRootOnLinux(func(string, uint32) uint32 { return 0 }))
	must(t, Exclusive(dir, func(*Store) error { return nil }))

	wasLocks, wasDir, wasUID, wasEvery, wasAsk := procLocks, procDir, overflowUID, passEvery, askFor
	t.Cleanup(func() {
		procLocks, procDir, overflowUID, passEvery, askFor = wasLocks, wasDir, wasUID, wasEvery, wasAsk
	})
	askFor = func(int) error { return unix.ESRCH }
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
// it is in, and what it has open: what is c.dir there has the lock on it.
func (c *decided) process(t *testing.T, pid int, uids, state string, open ...string) {
	t.Helper()
	of := filepath.Join(c.proc, strconv.Itoa(pid))
	must(t, os.RemoveAll(of))
	must(t, os.MkdirAll(filepath.Join(of, "fdinfo"), 0o755))
	must(t, os.WriteFile(filepath.Join(of, "comm"), []byte("other\n"), 0o644))
	must(t, os.WriteFile(filepath.Join(of, "status"), []byte("Name:\tother\nState:\t"+state+"\nUid:\t"+uids+"\nThreads:\t1\n"), 0o644))
	for i, at := range open {
		info := "pos:\t0\nflags:\t0100000\nmnt_id:\t29\n"
		if at == c.dir {
			info += "lock:\t" + lineFor(t, "FLOCK", pid, at) + "\n"
		}
		must(t, os.WriteFile(filepath.Join(of, "fdinfo", strconv.Itoa(i)), []byte(info), 0o644))
	}
}

// has has one of the files the process has open have this lock.
func (c *decided) has(t *testing.T, pid int, line string) {
	t.Helper()
	must(t, os.WriteFile(filepath.Join(c.proc, strconv.Itoa(pid), "fdinfo", "9"), []byte("pos:\t0\n"+line+"\n"), 0o644))
}

// taken is the directory taken as a daemon takes it, until the test ends. Each stands for
// a program of its own, and is taken by what does not count this one's.
func (c *decided) taken(t *testing.T) (*held, error) {
	t.Helper()
	d, err := os.Open(c.dir)
	must(t, err)
	h, err := takeBoth(d, unix.LOCK_EX, true)
	t.Cleanup(func() { h.release(); d.Close() })
	return h, err
}

// stepping is a daemon that runs beside another's lock, and looks when it is told to.
type stepping struct {
	*held
	step chan time.Time
	back chan struct{}
}

func (c *decided) stepping(t *testing.T) *stepping {
	t.Helper()
	s := &stepping{step: make(chan time.Time), back: make(chan struct{}, 1)}
	passAfter = func(time.Duration) <-chan time.Time { s.back <- struct{}{}; return s.step }
	var err error
	s.held, err = c.taken(t)
	passAfter = time.After // The next daemon's own.
	if err != nil || s.over == nil {
		t.Fatalf("take = %v: the test set up something else", err)
	}
	<-s.back
	return s
}

// look has the daemon look once. It answers whether the daemon ended, and with what.
func (s *stepping) look(t *testing.T) (ended bool, with error) {
	t.Helper()
	late := time.After(10 * time.Second)
	select {
	case s.step <- time.Time{}:
	case <-late:
		t.Fatal("the daemon does not look")
	}
	select {
	case <-s.back:
	case with = <-s.over.Ended:
		return true, with
	case <-late:
		go func() {
			for range s.over.Untold { // So that the daemon can be stopped.
			}
		}()
		t.Fatal("the look does not end")
	}
	return false, nil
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
		"a process that is there, and that /proc does not show": {says: "The system's lock table names process 7 as the one", how: func(t *testing.T, c *decided) {
			c.named(t, 7)
			askFor = func(int) error { return nil }
		}},
		"a process that is there and may not be asked for, and that /proc does not show": {says: "The system's lock table names process 7 as the one", how: func(t *testing.T, c *decided) {
			c.named(t, 7)
			askFor = func(int) error { return unix.EPERM }
		}},
		"a process of root's that has ended and was not waited for": {passed: true, how: func(t *testing.T, c *decided) {
			c.named(t, 7)
			c.process(t, 7, roots, "Z (zombie)")
		}},
		"a process of root's that has no lock on it": {passed: true, how: func(t *testing.T, c *decided) {
			c.named(t, 7)
			c.process(t, 7, roots, sleeping, c.proc, filepath.Join(c.dir, lockFile))
		}},
		"a process of root's with a lock of another kind": {passed: true, how: func(t *testing.T, c *decided) {
			c.named(t, 7)
			c.process(t, 7, roots, sleeping)
			c.has(t, 7, "lock:\t"+lineFor(t, "POSIX", 7, c.dir))
		}},
		"a process of root's with a lock on the same inode of another device": {passed: true, how: func(t *testing.T, c *decided) {
			c.named(t, 7)
			c.process(t, 7, roots, sleeping)
			line := strings.Fields(lineFor(t, "FLOCK", 7, c.dir))
			line[5] = "fff:ff" + line[5][strings.LastIndex(line[5], ":"):]
			c.has(t, 7, "lock:\t"+strings.Join(line, " "))
		}},
		"a process of root's that ends as its open files are read": {passed: true, how: func(t *testing.T, c *decided) {
			c.named(t, 7)
			c.process(t, 7, roots, sleeping)
			must(t, os.Remove(filepath.Join(c.proc, "7", "fdinfo")))
		}},
		"a process of root's that closes a file as its open files are read": {passed: true, how: func(t *testing.T, c *decided) {
			c.named(t, 7)
			c.process(t, 7, roots, sleeping)
			must(t, os.Symlink("closed", filepath.Join(c.proc, "7", "fdinfo", "3"))) // ENOENT, of a name that is listed.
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
		"a uid that is no number": {says: "process 7 (other)", how: func(t *testing.T, c *decided) {
			c.named(t, 7)
			c.process(t, 7, "x\t1000\t1000\t1000", sleeping)
		}},
		"no state in what the system says of it": {says: "process 7 (other), of uid 0,", how: func(t *testing.T, c *decided) {
			c.named(t, 7)
			c.process(t, 7, roots, sleeping)
			must(t, os.WriteFile(filepath.Join(c.proc, "7", "status"), []byte("Uid:\t"+roots+"\nThreads:\t1\n"), 0o644))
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
			open := filepath.Join(c.proc, "7", "fdinfo")
			must(t, os.Remove(open))
			must(t, os.WriteFile(open, nil, 0o644)) // ENOTDIR.
		}},
		"one of its open files, not to be read": {says: "process 7 (other), of uid 0,", how: func(t *testing.T, c *decided) {
			c.named(t, 7)
			c.process(t, 7, roots, sleeping)
			must(t, os.Mkdir(filepath.Join(c.proc, "7", "fdinfo", "3"), 0o755)) // EISDIR.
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
		"a lock whose process has a negative number": {says: "names no process for it", how: func(t *testing.T, c *decided) {
			c.named(t, -7)
		}},
		"a lock whose process is no number": {says: "names no process for it", how: func(t *testing.T, c *decided) {
			c.named(t, 7)
			c.process(t, 7, "1000\t1000\t1000\t1000", sleeping)
			must(t, os.WriteFile(procLocks, []byte(strings.Replace(lineFor(t, "FLOCK", 7, c.dir), " 7 ", " x ", 1)+"\n"), 0o644))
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
			if is := new(HeldDirError); !errors.As(err, &is) || is.of != notAsked || is.PID != 7 {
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
	for _, name := range []string{"locks", "overflowuid", "7/status", "7/comm", "7/fdinfo"} {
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
	select {
	case err := <-h.over.Ended:
		if err != nil {
			t.Fatalf("Ended = %v, want the directory's lock", err)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("the lock was not taken")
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

// What was passed over is tried for until the daemon has it, which it keeps: an older
// 6net that is started then is refused, as it is beside a daemon that passed nothing
// over.
func TestThePassedOverLockIsTakenOnceItIsFree(t *testing.T) {
	c := decidedDir(t)
	c.named(t, 7)
	c.process(t, 7, "1000\t1000\t1000\t1000", sleeping, c.dir)
	d, err := os.Open(c.dir)
	must(t, err)
	defer d.Close()
	// As this program's own: what it has of the directory does not keep it from the rest.
	h, err := take(d, unix.LOCK_EX, true)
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
	over := h.over
	h.release()
	c.letsGo(t)
	select {
	case err := <-over.Ended:
		t.Errorf("Ended = %v, of a daemon that let the directory go", err)
	case <-time.After(10 * passEvery):
	}
	c.takes(t)
}

// Who lets the directory go waits for the try that is being made, and lets go of what it
// got.
func TestTheDirectoryIsLetGoAfterTheLastTry(t *testing.T) {
	c := decidedDir(t)
	c.named(t, 7)
	c.process(t, 7, "1000\t1000\t1000\t1000", sleeping, c.dir)
	d, err := os.Open(c.dir)
	must(t, err)
	defer d.Close()
	tries, trying, goOn := 0, make(chan struct{}), make(chan struct{})
	t.Cleanup(func() { flock = unix.Flock })
	flock = func(fd, how int) error {
		if fd == int(d.Fd()) && how&unix.LOCK_NB != 0 {
			if tries++; tries == 3 { // The first after it was passed over.
				close(trying)
				<-goOn
			}
		}
		return unix.Flock(fd, how)
	}
	h, err := take(d, unix.LOCK_EX, true)
	must(t, err)
	select {
	case <-trying:
	case <-time.After(10 * time.Second):
		t.Fatal("the lock was not tried for")
	}
	c.letsGo(t)
	released := make(chan struct{})
	go func() { h.release(); close(released) }()
	select {
	case <-released:
		t.Error("the directory was let go while it was tried for")
	case <-time.After(100 * time.Millisecond):
	}
	close(goOn)
	<-released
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
	if _, err := take(d, unix.LOCK_EX, true); !errors.As(err, &is) || is.PID != 8 {
		t.Errorf("take, with an older 6net there by the second look = %v, want it to name process 8", err)
	}

	c.named(t, 7)
	open()
	between(func(try int) {
		if try == 2 {
			c.letsGo(t)
		}
	})
	h, err := take(d, unix.LOCK_EX, true)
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
	if h, err := take(d, unix.LOCK_EX, true); !errors.As(err, &is) || tries != 1+passes {
		t.Errorf("take = %+v, %v after %d tries, want it refused after %d", h, err, tries, 1+passes)
		h.release()
	}

	// Named in the second look and the third.
	open()
	between(func(try int) {
		if try == 1 {
			c.named(t)
		} else {
			c.named(t, 7)
		}
	})
	if h, err = take(d, unix.LOCK_EX, true); err != nil || h.over == nil || tries != 3 {
		t.Errorf("take = %+v, %v after %d tries, want the lock passed over after 3", h, err, tries)
	}
	h.release()
}

// The process the refusal names is the last that the table named, also where it names
// none any more.
func TestTheRefusalNamesWhoWasNamedLast(t *testing.T) {
	c := decidedDir(t)
	c.named(t, 7)
	c.process(t, 7, roots, sleeping, c.dir)
	tries := 0
	t.Cleanup(func() { flock = unix.Flock })
	flock = func(fd, how int) error {
		if how&unix.LOCK_UN != 0 {
			return unix.Flock(fd, how)
		}
		if tries++; tries == 3 { // The file, the directory, and the directory after the first look.
			c.named(t)
		}
		return unix.Flock(fd, how)
	}
	var is *HeldDirError
	if _, err := c.taken(t); !errors.As(err, &is) || is.PID != 7 || tries != 2+passes {
		t.Errorf("take = %v after %d tries, want it to name process 7", err, tries)
	}
}

// Where the lock file does not decide and the table names nobody, no account is named.
func TestNobodyIsOfNoAccount(t *testing.T) {
	c := decidedDir(t)
	c.named(t)
	t.Cleanup(As(4242))
	var is *HeldDirError
	if _, err := c.taken(t); !errors.As(err, &is) || is.PID != 0 || is.UID != -1 {
		t.Errorf("take = %+v, %v, want a HeldDirError that names nobody", is, err)
	}
}

// What says that a process is there no more, and what does not.
func TestWhatSaysThatAProcessIsGone(t *testing.T) {
	for err, want := range map[error]bool{unix.ENOENT: true, unix.ESRCH: true, unix.EACCES: false, nil: false} {
		if got := gone(err); got != want {
			t.Errorf("gone(%v) = %t", err, got)
		}
	}
}

// A lock file that does not say that it decides, whole and of itself, decides nothing:
// whoever has the directory's lock is busy. The start that has both writes it.
func TestALockFileThatIsNotMarkedDecidesNothing(t *testing.T) {
	for name, holds := range map[string]func(mark string, st *unix.Stat_t) string{
		"nothing":            func(string, *unix.Stat_t) string { return "" },
		"a part of the mark": func(mark string, _ *unix.Stat_t) string { return mark[:len(mark)-1] },
		"the mark and more":  func(mark string, _ *unix.Stat_t) string { return mark + "\n" },
		"another version's":  func(mark string, _ *unix.Stat_t) string { return strings.Replace(mark, "file 1 ", "file 2 ", 1) },
		"that of another inode": func(_ string, st *unix.Stat_t) string {
			return fmt.Sprintf("6net lock file 1 %d %d\n", st.Dev, st.Ino+1)
		},
		"that of another device": func(_ string, st *unix.Stat_t) string {
			return fmt.Sprintf("6net lock file 1 %d %d\n", st.Dev+1, st.Ino)
		},
	} {
		t.Run(name, func(t *testing.T) {
			c := decidedDir(t)
			c.named(t, 7)
			c.process(t, 7, "1000\t1000\t1000\t1000", sleeping, c.dir)
			_, mark := says(t, c.dir)
			at := filepath.Join(c.dir, lockFile)
			var st unix.Stat_t
			must(t, unix.Stat(at, &st))
			held := holds(mark, &st)
			must(t, os.WriteFile(at, []byte(held), 0o600))
			var is *HeldDirError
			_, err := c.taken(t)
			if !errors.As(err, &is) || is.PID != 7 || is.of != unmarked || !errors.Is(err, ErrBusy) || !temporary(err) {
				t.Fatalf("take = %v, want it busy for a lock file that is not marked", err)
			}
			if !strings.Contains(err.Error(), "The lock file does not say that it alone decides") || !strings.HasSuffix(err.Error(), "Stop whatever holds the directory, and run this again") {
				t.Errorf("it says %v", err)
			}
			if is, _ := says(t, c.dir); is != held {
				t.Errorf("one that was refused wrote %q", is)
			}
			c.letsGo(t)
			h, err := c.taken(t)
			must(t, err)
			h.release()
			c.takes(t)
			if h, err := c.taken(t); err != nil || h.over == nil {
				t.Errorf("take, after a start that had both locks = %v, want the directory's passed over", err)
			}
		})
	}
}

// The daemon alone passes a lock over, and is given what it passed over. To everything
// else that takes the directory, or asks for it, the directory is held, and nothing is
// read of a process but who it is.
func TestOnlyTheDaemonPassesOver(t *testing.T) {
	c := decidedDir(t)
	c.named(t, 7)
	c.process(t, 7, "1000\t1000\t1000\t1000", sleeping, c.dir)
	for _, iface := range []bool{false, true} {
		ran := false
		must(t, ExclusiveBeside(c.dir, iface, "", func(s *Store, over *PassedOver) (func(func()), error) {
			ran = true
			if want := "process 7 (other), of uid 1000,"; over == nil || over.Holder.String() != want {
				t.Errorf("with an interface %t what was passed over is %+v, want %s", iface, over, want)
			}
			return nil, s.Held()
		}))
		if !ran {
			t.Error("the daemon did not run")
		}
	}
	nothing := func(*Store) error { return nil }
	held, err := Hold(c.dir)
	must(t, err)
	defer held.Close()
	opens := c.opened(t)
	for name, how := range map[string]func() error{
		"Exclusive":      func() error { return Exclusive(c.dir, nothing) },
		"ExclusiveUntil": func() error { return ExclusiveUntil(c.dir, func(*Store) (func(func()), error) { return nil, nil }) },
		"Occupy":         func() error { _, err := Occupy(c.dir); return err },
		"OccupyForRoot":  func() error { _, err := OccupyForRoot(c.dir, ""); return err },
		"OccupyNamed":    func() error { _, _, err := OccupyNamed(c.dir); return err },
		"Lock":           held.Lock,
		"Free": func() error {
			if free, err := held.Free(); free || err != nil {
				return err
			}
			return ErrBusy
		},
		"Unoccupied": func() error {
			if free, err := Unoccupied(c.dir); free || err != nil {
				return err
			}
			return ErrBusy
		},
	} {
		if err := how(); !errors.Is(err, ErrBusy) {
			t.Errorf("%s = %v, want busy", name, err)
		}
		if got := opens(); strings.Contains(got, "fdinfo") || strings.Contains(got, "overflowuid") {
			t.Errorf("%s opened %s", name, got)
		}
	}
	c.letsGo(t)
	must(t, ExclusiveBeside(c.dir, false, "", func(_ *Store, over *PassedOver) (func(func()), error) {
		if over != nil {
			t.Errorf("with the directory free %+v was passed over", over)
		}
		return nil, nil
	}))
}

// A daemon that passed the directory's lock over ends where the lock file is not the one
// it has any more, whether or not the directory is free by then.
func TestADaemonWhoseFileWasRemovedEnds(t *testing.T) {
	for name, then := range map[string]func(t *testing.T, c *decided, file string){
		"removed": func(t *testing.T, c *decided, file string) { must(t, os.Remove(file)) },
		"replaced by a copy": func(t *testing.T, c *decided, file string) {
			has, err := os.ReadFile(file)
			must(t, err)
			must(t, os.WriteFile(file+".x", has, 0o600))
			must(t, os.Rename(file+".x", file))
		},
		"removed, and the other has let go": func(t *testing.T, c *decided, file string) {
			must(t, os.Remove(file))
			c.letsGo(t)
		},
		// The second daemon says in its own file that it decides, and the first was in
		// no lock's way. The third passes the other over by that file.
		"removed, with a second daemon come and gone in between": func(t *testing.T, c *decided, file string) {
			must(t, os.Remove(file))
			c.letsGo(t)
			h, err := c.taken(t)
			must(t, err)
			h.release()
			c.takes(t)
			if h, err := c.taken(t); err != nil || h.over == nil {
				t.Fatalf("the third = %v: the test set up something else", err)
			}
		},
	} {
		t.Run(name, func(t *testing.T) {
			c := decidedDir(t)
			passEvery = time.Hour // The others' looks.
			c.named(t, 7)
			c.process(t, 7, "1000\t1000\t1000\t1000", sleeping, c.dir)
			first := c.stepping(t)
			then(t, c, filepath.Join(c.dir, lockFile))
			ended, err := first.look(t)
			if !ended {
				t.Fatal("the daemon runs on")
			}
			var is *HeldDirError
			if !errors.As(err, &is) || is.of != replaced || is.PID != 7 || !errors.Is(err, ErrBusy) || !temporary(err) {
				t.Errorf("Ended = %v, want a HeldDirError for the lock file", err)
			} else if s := err.Error(); !strings.Contains(s, "is not the one that this daemon holds") || !strings.Contains(s, "process 7 (other)") || !strings.HasSuffix(s, "the next start puts this right") {
				t.Errorf("it says %v", s)
			}
		})
	}
}

// A daemon that passed the directory's lock over has the directory until its engine is
// down, and nothing else in its program gets it before: its lock file was removed, and the
// other has let go, so that no lock of the system's says so.
func TestADaemonWhoseFileWasRemovedHasTheDirectoryUntilItLetsGo(t *testing.T) {
	c := decidedDir(t)
	c.named(t, 7)
	c.process(t, 7, "1000\t1000\t1000\t1000", sleeping, c.dir)
	var letGo func()
	must(t, ExclusiveBeside(c.dir, false, "", func(_ *Store, over *PassedOver) (func(func()), error) {
		if over == nil {
			t.Fatal("nothing was passed over: the test set up something else")
		}
		must(t, os.Remove(filepath.Join(c.dir, lockFile)))
		select {
		case err := <-over.Ended:
			if !errors.Is(err, ErrBusy) {
				t.Errorf("Ended = %v, want busy", err)
			}
		case <-time.After(10 * time.Second):
			t.Fatal("the daemon runs on")
		}
		return func(release func()) { letGo = release }, nil
	}))
	c.letsGo(t)
	heldByThis(t, c.dir)
	letGo()
	must(t, Exclusive(c.dir, func(*Store) error { return nil }))
}

// A lock file that cannot be looked at is not known to be another one, and that ends no
// daemon that runs.
func TestALockFileThatCannotBeLookedAtEndsNoDaemon(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root looks at what a mode forbids")
	}
	c := decidedDir(t)
	c.named(t, 7)
	c.process(t, 7, "1000\t1000\t1000\t1000", sleeping, c.dir)
	h, err := c.taken(t)
	must(t, err)
	must(t, os.Chmod(c.dir, 0o600))
	select {
	case err := <-h.over.Ended:
		t.Errorf("Ended = %v", err)
	case <-time.After(10 * passEvery):
	}
	must(t, os.Chmod(c.dir, 0o700))
	must(t, os.Remove(filepath.Join(c.dir, lockFile)))
	select {
	case err := <-h.over.Ended:
		if is := new(HeldDirError); !errors.As(err, &is) || is.of != replaced {
			t.Errorf("Ended = %v, want a HeldDirError for the lock file", err)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("the daemon was not told")
	}
}

// A process that is wholly root's and whose open files the system refuses to show may be
// an older 6net: no daemon starts beside it, and one that runs ends. Any other error says
// nothing of it, and ends none.
func TestOneWhoseOpenFilesAreRefusedEndsTheDaemon(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root reads what a mode forbids")
	}
	files := func(c *decided) string { return filepath.Join(c.proc, "8", "fdinfo") }
	for name, row := range map[string]struct {
		uids string
		how  func(t *testing.T, c *decided)
		ends bool
	}{
		"all of them": {uids: roots, ends: true, how: func(t *testing.T, c *decided) {
			must(t, os.Chmod(files(c), 0))
			t.Cleanup(func() { os.Chmod(files(c), 0o700) })
		}},
		"one of them": {uids: roots, ends: true, how: func(t *testing.T, c *decided) {
			must(t, os.WriteFile(filepath.Join(files(c), "3"), nil, 0))
		}},
		"all of an account's that is not known here": {uids: "0\t65534\t0\t0", how: func(t *testing.T, c *decided) {
			must(t, os.Chmod(files(c), 0))
			t.Cleanup(func() { os.Chmod(files(c), 0o700) })
		}},
		"none, and they cannot be read": {uids: roots, how: func(t *testing.T, c *decided) {
			must(t, os.Remove(files(c)))
			must(t, os.WriteFile(files(c), nil, 0o600)) // ENOTDIR.
		}},
	} {
		t.Run(name, func(t *testing.T) {
			c := decidedDir(t)
			passEvery = time.Hour
			c.named(t, 7)
			c.process(t, 7, "1000\t1000\t1000\t1000", sleeping, c.dir)
			daemon := c.stepping(t)
			c.process(t, 8, row.uids, sleeping)
			row.how(t, c)
			c.named(t, 8)
			ended, err := daemon.look(t)
			if ended != row.ends {
				t.Fatalf("the daemon ended: %t, with %v", ended, err)
			}
			if is := new(HeldDirError); ended && (!errors.As(err, &is) || is.PID != 8 || is.of != notPassable || !temporary(err)) {
				t.Errorf("Ended = %v, want a HeldDirError that names process 8", err)
			}
			daemon.release()
			if h, err := c.taken(t); !errors.Is(err, ErrBusy) {
				t.Errorf("a start beside it = %v, %v, want busy", h, err)
			}
		})
	}
}

// Who has the lock, where that cannot be told, is said once, as the second look in a row
// cannot tell it, and again only once a look could. Nobody has to read it.
func TestWhatCannotBeToldIsSaidOnce(t *testing.T) {
	c := decidedDir(t)
	c.process(t, 7, "1000\t1000\t1000\t1000", sleeping, c.dir)
	c.process(t, 9, "65534\t65534\t65534\t65534", sleeping, c.dir)
	c.named(t, 7)
	daemon := c.stepping(t)
	told := func() { c.named(t, 7) }
	nobody := func() { c.named(t) }
	for n, step := range []struct {
		look func()
		says int // the process that is said, and -1 where nothing is
	}{
		{told, -1},
		{nobody, -1}, {told, -1}, {nobody, -1}, // One look in between says nothing.
		{nobody, 0}, {nobody, -1}, {func() { c.named(t, 9) }, -1}, {func() { must(t, os.Remove(procLocks)) }, -1},
		{told, -1}, {func() { c.named(t, 9) }, -1}, {func() { c.named(t, 9) }, 9}, {nobody, -1},
	} {
		step.look()
		if ended, err := daemon.look(t); ended {
			t.Fatalf("look %d: Ended = %v", n, err)
		}
		says := -1
		select {
		case who := <-daemon.over.Untold:
			says = who.PID
		default:
		}
		if says != step.says {
			t.Errorf("look %d says %d, want %d", n, says, step.says)
		}
	}
	for range 3 {
		for _, look := range []func(){told, nobody, nobody} {
			look()
			if ended, err := daemon.look(t); ended {
				t.Fatalf("with nobody to read it: Ended = %v", err)
			}
		}
	}
}

// Nothing is passed over where the system does not show this daemon's own lock on its
// lock file, since it would not show another's either.
func TestNothingIsPassedOverWhereTheSystemShowsNoLocks(t *testing.T) {
	was := ownFiles
	defer func() { ownFiles = was }()
	for name, line := range map[string]func(c *decided) string{
		"no lock": func(*decided) string { return "" },
		"another kind of one": func(c *decided) string {
			return "lock:\t" + lineFor(t, "POSIX", 1, filepath.Join(c.dir, lockFile)) + "\n"
		},
		"no such file": nil,
		"its lock": func(c *decided) string {
			return "lock:\t" + lineFor(t, "FLOCK", 1, filepath.Join(c.dir, lockFile)) + "\n"
		},
		"its lock, by another device than stat gives": func(*decided) string {
			return "lock:\t1: FLOCK  ADVISORY  WRITE 1 fff:fffff:1 0 EOF\n"
		},
	} {
		t.Run(name, func(t *testing.T) {
			c := decidedDir(t)
			c.named(t, 7)
			c.process(t, 7, "1000\t1000\t1000\t1000", sleeping, c.dir)
			ownFiles = t.TempDir()
			if line != nil {
				for n := range 64 { // Whatever number the file has.
					must(t, os.WriteFile(filepath.Join(ownFiles, strconv.Itoa(n)), []byte("pos:\t0\n"+line(c)), 0o600))
				}
			}
			h, err := c.taken(t)
			if strings.HasPrefix(name, "its lock") {
				if err != nil || h.over == nil {
					t.Errorf("take = %v, want the other passed over", err)
				}
				return
			}
			if is := new(HeldDirError); !errors.As(err, &is) || is.PID != 7 || is.of != notAsked || !temporary(err) {
				t.Errorf("take = %v, want busy, as where the lock file decides nothing", err)
			}
		})
	}
}
