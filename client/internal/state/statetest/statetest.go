//go:build linux

// Package statetest is another program that has a state directory, or its lock file,
// open and locks it, for tests. It is the test's own binary, run again: importing the
// package is what has it do so.
package statetest

import (
	"bufio"
	"fmt"
	"os"
	"os/exec"
	"runtime"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

// Way is how the other program tries for a lock.
type Way string

const (
	// Once tries once, and ends where it does not have the lock.
	Once Way = "once"
	// Again tries again as fast as it can until it has it.
	Again Way = "again"
	// Waits has the system give it the lock as soon as it is free.
	Waits Way = "waits"
	// Flaps takes the lock and lets it go, over and over.
	Flaps Way = "flaps"
	// Shares takes a shared lock, once.
	Shares Way = "shares"
)

// Other is the program to run. It keeps every lock it gets until it is killed.
type Other struct {
	// UID is the account it is from its start, and Then the one it is from when it
	// has its locks. Zero is root.
	UID, Then int
	// Own has it be root in a user namespace of its own, as the account UID.
	Own bool
	// Files are what it locks, opened by the test: a handle from before whatever the
	// test does after.
	Files []*os.File
	// Path, where there are no Files, is opened by the program itself, by whoever it
	// is then.
	Path string
	By   Way
	// HandsOn has it give its open files to a program of its own, once it has its
	// locks, and end.
	HandsOn bool
}

// Running is the other program, running.
type Running struct {
	PID  int
	said chan string
	cmd  *exec.Cmd
}

const told = "a program that has a state directory locked"

// Start runs it. It is killed as the test ends.
func Start(t testing.TB, o Other) *Running {
	t.Helper()
	// By a name that needs no directory to be open to the account.
	cmd := exec.Command("/proc/self/exe", told, string(o.By), strconv.Itoa(o.UID), strconv.Itoa(o.Then),
		strconv.FormatBool(o.Own), strconv.FormatBool(o.HandsOn), strconv.Itoa(len(o.Files)), o.Path)
	cmd.ExtraFiles, cmd.Stderr = o.Files, os.Stderr
	if o.Own {
		cmd.SysProcAttr = Namespace(o.UID)
	}
	out, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	r := &Running{PID: cmd.Process.Pid, said: make(chan string, 16), cmd: cmd}
	go func() {
		for lines := bufio.NewScanner(out); lines.Scan(); {
			r.said <- lines.Text()
		}
		close(r.said)
	}()
	t.Cleanup(r.Kill)
	return r
}

// Namespace has a command be root in a user namespace of its own, and the account uid
// outside it.
func Namespace(uid int) *syscall.SysProcAttr {
	of := []syscall.SysProcIDMap{{ContainerID: 0, HostID: uid, Size: 1}}
	return &syscall.SysProcAttr{
		Cloneflags: syscall.CLONE_NEWUSER, UidMappings: of, GidMappings: of,
		Credential: &syscall.Credential{NoSetGroups: true},
	}
}

// Kill ends it, and waits until it is gone.
func (r *Running) Kill() {
	if r.cmd.ProcessState == nil {
		r.cmd.Process.Kill()
		r.cmd.Wait()
	}
}

// Has waits until the program has the lock on the nth of its files, and has done what
// it does then.
func (r *Running) Has(t testing.TB, n int) {
	t.Helper()
	if !r.Gets(t, n, 20*time.Second) {
		t.Fatalf("the other program did not get lock %d", n)
	}
}

// Gets says whether it gets that lock in that time.
func (r *Running) Gets(t testing.TB, n int, in time.Duration) bool {
	t.Helper()
	after := time.After(in)
	for {
		select {
		case line, ok := <-r.said:
			if line == "has "+strconv.Itoa(n) {
				return true
			}
			if !ok || !strings.HasPrefix(line, "has ") {
				t.Fatalf("the other program ended, or said %q", line)
			}
		case <-after:
			return false
		}
	}
}

func init() {
	if len(os.Args) != 9 || os.Args[1] != told {
		return
	}
	// The test reads what it says, and its end.
	fail := func(err error) {
		if err != nil {
			fmt.Println(err)
			panic(err)
		}
	}
	number := func(arg string) int {
		n, err := strconv.Atoi(arg)
		fail(err)
		return n
	}
	by, uid, then, own, handsOn, handed, path := Way(os.Args[2]), number(os.Args[3]), number(os.Args[4]), os.Args[5] == "true", os.Args[6] == "true", number(os.Args[7]), os.Args[8]
	become := func(uid int) {
		if uid != 0 {
			fail(syscall.Setgroups(nil))
			fail(syscall.Setresgid(uid, uid, uid))
			fail(syscall.Setresuid(uid, uid, uid))
		}
	}
	if !own {
		become(uid)
	}
	var files []*os.File
	for n := range handed {
		// After the three that every program has.
		files = append(files, os.NewFile(uintptr(3+n), fmt.Sprintf("the test's %d", n)))
	}
	if path != "" {
		f, err := os.Open(path)
		fail(err)
		files = append(files, f)
	}
	has := make(chan int)
	for n, f := range files {
		go func() {
			fd := int(f.Fd())
			for said := false; ; {
				how := unix.LOCK_EX
				if by == Shares {
					how = unix.LOCK_SH
				}
				if by != Waits {
					how |= unix.LOCK_NB
				}
				err := unix.Flock(fd, how)
				switch {
				case err == nil && by == Flaps:
					if !said {
						has <- n
						said = true
					}
					time.Sleep(50 * time.Microsecond)
					unix.Flock(fd, unix.LOCK_UN)
				case err == nil:
					has <- n
					return
				case err == unix.EINTR || by != Once && by != Shares && err == unix.EWOULDBLOCK:
				default:
					fail(err)
				}
			}
		}()
	}
	for had := 1; had <= len(files); had++ {
		n := <-has
		if had == len(files) {
			become(then)
			if handsOn {
				next := exec.Command("/bin/sleep", "20")
				next.ExtraFiles = files
				fail(next.Start())
				fmt.Println("has", n)
				syscall.Kill(os.Getpid(), syscall.SIGKILL)
			}
		}
		fmt.Println("has", n)
	}
	time.Sleep(time.Hour)
	runtime.KeepAlive(files) // Or they are closed, and the locks gone.
}
