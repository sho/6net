//go:build linux && directories_root

package state

import (
	"bufio"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/state/statetest"
)

// These are about the mark in the lock file, with each daemon a process of its own or
// this one, and whoever has the directory's lock another account's.

const startsAs, startsOn = "STATE_TEST_START", "STATE_TEST_DIR"

// init is the process that started runs.
func init() {
	dir := os.Getenv(startsOn)
	kill := func() { syscall.Kill(os.Getpid(), syscall.SIGKILL) }
	switch os.Getenv(startsAs) {
	default:
		return
	case "killed with the file made":
		n := 0
		flock = func(fd, how int) error {
			if n++; n == 2 { // The directory's.
				kill()
			}
			return unix.Flock(fd, how)
		}
		fmt.Println(oneStart(dir))
	case "killed with the mark half written":
		// The system ends a write that goes past this, and the process or the write's
		// caller is told.
		if err := unix.Setrlimit(unix.RLIMIT_FSIZE, &unix.Rlimit{Cur: 10, Max: 10}); err != nil {
			fmt.Println(err)
			break
		}
		beside(dir, func(*PassedOver) { kill() })
	case "a daemon":
		err := ExclusiveBeside(dir, true, "", func(_ *Store, over *PassedOver) (func(func()), error) {
			fmt.Println("runs")
			if over != nil {
				if err := <-over.Ended; err != nil {
					return nil, err
				}
				fmt.Println("has both")
			}
			time.Sleep(time.Hour)
			return nil, nil
		})
		code, _ := exitcodes.Of(err)
		fmt.Println("ended", code, err)
	case "one start for each byte":
		in := bufio.NewReader(os.Stdin)
		for {
			if _, err := in.ReadByte(); err != nil {
				break
			}
			if err := oneStart(dir); err == nil {
				os.Stdout.WriteString("r")
			} else if errors.Is(err, ErrBusy) {
				os.Stdout.WriteString("b")
			} else {
				os.Stdout.WriteString("?")
			}
		}
	}
	os.Exit(0)
}

func startOf(how, dir string) *exec.Cmd {
	cmd := exec.Command("/proc/self/exe")
	cmd.Env = append(os.Environ(), startsAs+"="+how, startsOn+"="+dir)
	cmd.Stderr = os.Stderr
	return cmd
}

// process is a daemon that is a process of its own.
type process struct {
	cmd  *exec.Cmd
	said chan string
}

func started(t *testing.T, dir string) *process {
	t.Helper()
	p := &process{cmd: startOf("a daemon", dir), said: make(chan string, 4)}
	out, err := p.cmd.StdoutPipe()
	must(t, err)
	must(t, p.cmd.Start())
	t.Cleanup(p.kill)
	go func() {
		for lines := bufio.NewScanner(out); lines.Scan(); {
			p.said <- lines.Text()
		}
		close(p.said)
	}()
	return p
}

func (p *process) kill() {
	if p.cmd.ProcessState == nil {
		p.cmd.Process.Kill()
		p.cmd.Wait()
	}
}

// says waits for what it says next.
func (p *process) says(t *testing.T, want string) {
	t.Helper()
	select {
	case line := <-p.said:
		if !strings.HasPrefix(line, want) {
			t.Fatalf("the daemon said %q, want %q", line, want)
		}
	case <-time.After(20 * time.Second):
		t.Fatalf("the daemon did not say %q", want)
	}
}

// silent fails where it says anything in that time.
func (p *process) silent(t *testing.T, in time.Duration) {
	t.Helper()
	select {
	case line := <-p.said:
		t.Errorf("the daemon said %q, want it to run on", line)
	case <-time.After(in):
	}
}

// outsiders is another account's process that has the directory's lock on that handle.
func outsiders(t *testing.T, handle *os.File, by statetest.Way) *statetest.Running {
	t.Helper()
	other := statetest.Start(t, statetest.Other{UID: outsider, Files: []*os.File{handle}, By: by})
	other.Has(t, 0)
	return other
}

// runsBeside fails where a start runs on a directory that a daemon runs on already, or
// is refused for anything else than a lock file that does not say that it decides. The
// start stands for another program's, and is made by what does not count this one's.
func runsBeside(t *testing.T, dir string) {
	t.Helper()
	var is *HeldDirError
	if err := ofAnother(t, dir, unix.LOCK_EX); !errors.As(err, &is) || is.of != unmarked {
		t.Errorf("the next start = %v, want it busy for a lock file that is not marked", err)
	}
}

// ofAnother takes the directory and lets it go, as a daemon of another program does, or
// one that only asks.
func ofAnother(t *testing.T, dir string, how int) error {
	t.Helper()
	d, err := os.Open(dir)
	must(t, err)
	defer d.Close()
	h, err := takeBoth(d, how, how == unix.LOCK_EX)
	h.release()
	return err
}

// A daemon from before the lock was a file, of the account whose the directory was, is
// not passed over once the directory is root's: the lock file there was made by one that
// asked whether it was free.
func TestRootIsBusyBesideADaemonFromBeforeTheDirectoryWasRoots(t *testing.T) {
	dir, handle := rootsDir(t)
	must(t, os.Remove(filepath.Join(dir, lockFile)))
	must(t, os.Lchown(dir, outsider, outsider))
	outsiders(t, handle, statetest.Once)
	if free, err := Unoccupied(dir); free || err != nil {
		t.Fatalf("Unoccupied = %t, %v, want it held", free, err)
	}
	for _, path := range []string{dir, filepath.Join(dir, lockFile)} {
		must(t, os.Lchown(path, 0, 0))
	}
	runsBeside(t, dir)
}

// Two daemons of this version: the second is busy while the first passes the
// directory's lock over, and once it has both.
func TestRootTwoCurrentDaemons(t *testing.T) {
	dir, handle := rootsDir(t)
	other := outsiders(t, handle, statetest.Once)
	first := started(t, dir)
	first.says(t, "runs")
	started(t, dir).says(t, "ended 75")
	other.Kill()
	handle.Close()
	first.says(t, "has both")
	started(t, dir).says(t, "ended 75")
	first.silent(t, 0)
}

// The daemon whose lock file is removed from under it does not look here, so that it is
// the file alone that keeps the next one out: two that start at once are both busy,
// whichever of them makes the file.
func TestRootTwoStartsAtOnceBesideOneWhoseFileWasRemoved(t *testing.T) {
	dir, handle := rootsDir(t)
	outsiders(t, handle, statetest.Once)
	was := passEvery
	passEvery = time.Hour
	defer func() { passEvery = was }()
	must(t, beside(dir, func(over *PassedOver) {
		if over == nil {
			t.Fatal("nothing was passed over: the test set up something else")
		}
		var in [2]io.Writer
		var out [2]io.Reader
		for i := range in {
			cmd := startOf("one start for each byte", dir)
			w, err := cmd.StdinPipe()
			must(t, err)
			r, err := cmd.StdoutPipe()
			must(t, err)
			must(t, cmd.Start())
			defer cmd.Wait()
			defer w.Close()
			in[i], out[i] = w, r
		}
		rounds, ran := 0, 0
		for begun := time.Now(); rounds < 10000 && time.Since(begun) < 20*time.Second; rounds++ {
			if err := os.Remove(filepath.Join(dir, lockFile)); err != nil && !errors.Is(err, os.ErrNotExist) {
				t.Fatal(err)
			}
			for _, w := range in {
				_, err := w.Write([]byte{'\n'})
				must(t, err)
			}
			for _, r := range out {
				var is [1]byte
				_, err := io.ReadFull(r, is[:])
				must(t, err)
				switch is[0] {
				case 'r':
					ran++
				case '?':
					t.Fatal("a start was refused for something else")
				}
			}
		}
		t.Logf("%d pairs of starts, %d ran", rounds, ran)
		if ran > 0 {
			t.Errorf("%d starts ran beside a daemon", ran)
		}
	}))
}

// One that only asks leaves a lock file that says nothing, also where it is answered
// that the directory is free, as it is beside another's shared lock.
func TestRootWhoAsksMarksNothing(t *testing.T) {
	dir, handle := rootsDir(t)
	outsiders(t, handle, statetest.Shares)
	must(t, beside(dir, func(over *PassedOver) {
		if over == nil {
			t.Fatal("nothing was passed over: the test set up something else")
		}
		must(t, os.Remove(filepath.Join(dir, lockFile)))
		must(t, ofAnother(t, dir, unix.LOCK_SH))
		if _, err := os.Lstat(filepath.Join(dir, lockFile)); err != nil {
			t.Fatalf("who asked made no lock file: %v", err)
		}
		runsBeside(t, dir)
	}))
}

// A start that is killed leaves no lock file that decides: with the file made and the
// directory another's, and with the directory its own and the mark half written.
func TestRootAStartThatIsKilledMarksNothing(t *testing.T) {
	for how, free := range map[string]bool{"killed with the file made": false, "killed with the mark half written": true} {
		t.Run(how, func(t *testing.T) {
			dir, handle := rootsDir(t)
			again, err := os.Open(dir)
			must(t, err)
			defer again.Close()
			other := outsiders(t, handle, statetest.Once)
			handle.Close()
			was := passEvery
			passEvery = time.Hour
			defer func() { passEvery = was }()
			must(t, beside(dir, func(over *PassedOver) {
				if over == nil {
					t.Fatal("nothing was passed over: the test set up something else")
				}
				must(t, os.Remove(filepath.Join(dir, lockFile)))
				if free {
					other.Kill()
				}
				out, err := startOf(how, dir).Output()
				var ended *exec.ExitError
				if !errors.As(err, &ended) || !ended.Sys().(syscall.WaitStatus).Signaled() {
					t.Fatalf("the start was not killed: %v, %s", err, out)
				}
				is, mark := says(t, dir)
				t.Logf("it left %q", is)
				if is == mark {
					t.Error("it left the whole mark")
				}
				if free {
					outsiders(t, again, statetest.Once)
				}
				runsBeside(t, dir)
			}))
		})
	}
}

// A copy that is put in the lock file's place says nothing of itself.
func TestRootACopyOfTheLockFileIsNotMarked(t *testing.T) {
	dir, handle := rootsDir(t)
	outsiders(t, handle, statetest.Once)
	must(t, beside(dir, func(over *PassedOver) {
		if over == nil {
			t.Fatal("nothing was passed over: the test set up something else")
		}
		at, copied := filepath.Join(dir, lockFile), filepath.Join(dir, ".x")
		for _, args := range [][]string{{"cp", "-a", at, copied}, {"mv", copied, at}} {
			if out, err := exec.Command(args[0], args[1:]...).CombinedOutput(); err != nil {
				t.Fatalf("%q: %v: %s", args, err, out)
			}
		}
		runsBeside(t, dir)
	}))
}

// Everything else that takes root's directory is busy beside another's lock.
func TestRootOnlyTheDaemonPassesOver(t *testing.T) {
	dir, handle := rootsDir(t)
	other := outsiders(t, handle, statetest.Once)
	released := func(release func(), err error) error {
		if err == nil {
			release()
		}
		return err
	}
	for name, how := range map[string]func() error{
		"Exclusive":     func() error { return Exclusive(dir, func(*Store) error { return nil }) },
		"Occupy":        func() error { return released(Occupy(dir)) },
		"OccupyForRoot": func() error { return released(OccupyForRoot(dir, "")) },
		"OccupyNamed": func() error {
			_, release, err := OccupyNamed(dir)
			return released(release, err)
		},
		"Lock": func() error {
			s, err := Hold(dir)
			must(t, err)
			defer s.Close()
			return s.Lock()
		},
	} {
		var is *HeldDirError
		if err := how(); !errors.As(err, &is) || is.PID != other.PID || is.UID != outsider {
			t.Errorf("%s = %v, want a HeldDirError that names process %d, of uid %d", name, err, other.PID, outsider)
		}
	}
	must(t, oneStart(dir)) // And the daemon does run.
}

// A daemon that runs beside another's lock ends with 75 once the lock file is removed,
// whatever has come and gone by then.
func TestRootADaemonWhoseFileWasRemovedEnds(t *testing.T) {
	for name, then := range map[string]func(t *testing.T, dir string, other *statetest.Running, handle *os.File) *process{
		"and nothing more": func(*testing.T, string, *statetest.Running, *os.File) *process { return nil },
		"and the other lets go, and a second starts": func(t *testing.T, dir string, other *statetest.Running, _ *os.File) *process {
			other.Kill()
			return started(t, dir)
		},
		"and a second comes and goes, and a third starts beside another": func(t *testing.T, dir string, other *statetest.Running, handle *os.File) *process {
			other.Kill()
			must(t, oneStart(dir)) // It had both locks, and its file says so.
			outsiders(t, handle, statetest.Once)
			return started(t, dir)
		},
	} {
		t.Run(name, func(t *testing.T) {
			dir, handle := rootsDir(t)
			again, err := os.Open(dir)
			must(t, err)
			defer again.Close()
			other := outsiders(t, handle, statetest.Once)
			handle.Close()
			first := started(t, dir)
			first.says(t, "runs")
			must(t, os.Remove(filepath.Join(dir, lockFile)))
			removed := time.Now()
			next := then(t, dir, other, again)
			first.says(t, "ended 75")
			t.Logf("it ended %v after the lock file was removed", time.Since(removed).Round(time.Millisecond))
			if next != nil {
				next.says(t, "runs")
				next.silent(t, 2*time.Second)
			}
		})
	}
}

// Who has the lock is told without waiting for a file system that does not answer,
// whatever that process has open.
func TestRootWaitsForNoFileOfAnother(t *testing.T) {
	fuse, err := os.OpenFile("/dev/fuse", os.O_RDWR, 0)
	must(t, err)
	at := t.TempDir()
	must(t, unix.Mount("nobody answers", at, "fuse", 0, fmt.Sprintf("fd=%d,rootmode=40000,user_id=0,group_id=0", fuse.Fd())))
	gone := func() {
		fuse.Close() // Whoever waits for it is told.
		unix.Unmount(at, unix.MNT_DETACH)
	}
	defer gone()
	// This process is the one that has the lock, and has that open before it, by enough
	// numbers that one comes first in any order.
	for range 20 {
		there, err := unix.Open(at, unix.O_PATH|unix.O_CLOEXEC, 0)
		must(t, err)
		defer unix.Close(there)
	}
	dir, handle := rootsDir(t)
	must(t, unix.Flock(int(handle.Fd()), unix.LOCK_EX|unix.LOCK_NB))
	said := make(chan error, 1)
	go func() { said <- oneStart(dir) }()
	select {
	case err := <-said:
		var is *HeldDirError
		if !errors.As(err, &is) || is.PID != os.Getpid() {
			t.Errorf("the daemon = %v, want it to name process %d", err, os.Getpid())
		}
	case <-time.After(10 * time.Second):
		t.Error("the daemon waits for another's file system")
		gone()
		<-said
	}
}
