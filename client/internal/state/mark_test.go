package state

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

// says is what the lock file in dir holds, and the mark it holds where it decides.
func says(t *testing.T, dir string) (is, mark string) {
	t.Helper()
	at := filepath.Join(dir, lockFile)
	has, err := os.ReadFile(at)
	must(t, err)
	var st unix.Stat_t
	must(t, unix.Lstat(at, &st))
	return string(has), fmt.Sprintf("6net lock file 1 %d %d\n", st.Dev, st.Ino)
}

// rootsTest is a state directory that is root's alone, to root on Linux.
func rootsTest(t *testing.T) string {
	t.Helper()
	_, dir := stateDir(t)
	must(t, os.Chmod(dir, 0o700))
	t.Cleanup(AsRootOnLinux(func(string, uint32) uint32 { return 0 }))
	return dir
}

// Whoever has both locks of root's directory, exclusive, has the lock file say that it
// decides, and who only asks does not.
func TestWhoHasBothLocksMarksTheLockFile(t *testing.T) {
	nothing := func(*Store) error { return nil }
	for name, c := range map[string]struct {
		how   func(dir string) error
		marks bool
	}{
		"Exclusive": {marks: true, how: func(dir string) error { return Exclusive(dir, nothing) }},
		"ExclusiveBeside": {marks: true, how: func(dir string) error {
			return ExclusiveBeside(dir, true, "", func(*Store, *PassedOver) (func(func()), error) { return nil, nil })
		}},
		"Occupy": {marks: true, how: func(dir string) error {
			release, err := Occupy(dir)
			if err == nil {
				release()
			}
			return err
		}},
		"Lock": {marks: true, how: func(dir string) error {
			s, err := Hold(dir)
			if err != nil {
				return err
			}
			defer s.Close()
			return s.Lock()
		}},
		"Unoccupied": {how: func(dir string) error { _, err := Unoccupied(dir); return err }},
		"Free": {how: func(dir string) error {
			s, err := Hold(dir)
			if err != nil {
				return err
			}
			defer s.Close()
			_, err = s.Free()
			return err
		}},
	} {
		t.Run(name, func(t *testing.T) {
			dir := rootsTest(t)
			must(t, c.how(dir))
			is, want := says(t, dir)
			if !c.marks {
				want = ""
			}
			if is != want {
				t.Errorf("the lock file holds %q, want %q", is, want)
			}
		})
	}
}

// A lock file says that it decides where nobody but root can write in the directory or
// open the file, and by nobody but root on Linux.
func TestTheLockFileIsMarkedInRootsDirectoryAlone(t *testing.T) {
	another := func(name string) func(string, uint32) uint32 {
		return func(at string, _ uint32) uint32 {
			if filepath.Base(at) == name {
				return 4242
			}
			return 0
		}
	}
	for name, how := range map[string]func(t *testing.T, dir string){
		"as another account":  func(t *testing.T, dir string) { t.Cleanup(As(4242)) },
		"on another system":   func(t *testing.T, dir string) { onLinux = false },
		"another's directory": func(t *testing.T, dir string) { whose = another(filepath.Base(dir)) },
		"another's lock file": func(t *testing.T, dir string) { whose = another(lockFile) },
		"its group may write": func(t *testing.T, dir string) { must(t, os.Chmod(dir, 0o720)) },
		"its group may open the lock file by then": func(t *testing.T, dir string) {
			n := 0
			t.Cleanup(func() { flock = unix.Flock })
			flock = func(fd, how int) error {
				if n++; n == 2 {
					must(t, os.Chmod(filepath.Join(dir, lockFile), 0o640))
				}
				return unix.Flock(fd, how)
			}
		},
	} {
		t.Run(name, func(t *testing.T) {
			dir := rootsTest(t)
			how(t, dir)
			release, err := Occupy(dir)
			must(t, err)
			release()
			if is, _ := says(t, dir); is != "" {
				t.Errorf("the lock file holds %q, want nothing", is)
			}
		})
	}
}

// What a lock file held before goes with the mark, and one that is marked is not
// written again.
func TestTheLockFileHoldsTheMarkAlone(t *testing.T) {
	dir := rootsTest(t)
	at := filepath.Join(dir, lockFile)
	must(t, os.WriteFile(at, []byte(strings.Repeat("x", 4096)), 0o600))
	for range 2 {
		release, err := Occupy(dir)
		must(t, err)
		release()
		if is, want := says(t, dir); is != want {
			t.Fatalf("the lock file holds %q, want %q", is, want)
		}
		then := time.Unix(1e9, 0)
		if info, err := os.Stat(at); err != nil {
			t.Fatal(err)
		} else if now := info.ModTime(); now.Equal(then) {
			return
		}
		must(t, os.Chtimes(at, then, then))
	}
	t.Error("a lock file that is marked was written again")
}

// A lock file that cannot be written is no reason to refuse who has both locks.
func TestALockFileThatCannotBeMarkedKeepsNobodyOut(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root writes what a mode forbids")
	}
	dir := rootsTest(t)
	must(t, os.WriteFile(filepath.Join(dir, lockFile), nil, 0o400))
	release, err := Occupy(dir)
	must(t, err)
	release()
	if is, _ := says(t, dir); is != "" {
		t.Errorf("the lock file holds %q: the test set up something else", is)
	}
}

// Unmark takes the mark out, follows no link, waits for nobody, and leaves what has
// nothing to take out.
func TestUnmark(t *testing.T) {
	_, dir := stateDir(t)
	at, aside := filepath.Join(dir, lockFile), filepath.Join(dir, "aside")
	d, err := os.Open(dir)
	must(t, err)
	defer d.Close()
	must(t, Unmark(d))
	if _, err := os.Lstat(at); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("the lock file: %v, want none", err)
	}
	must(t, os.WriteFile(at, []byte("6net"), 0o600))
	must(t, Unmark(d))
	if is, _ := says(t, dir); is != "" {
		t.Errorf("the lock file holds %q", is)
	}
	must(t, os.Chmod(at, 0o400)) // To be read alone, and empty.
	must(t, Unmark(d))
	must(t, os.Remove(at))

	must(t, os.WriteFile(aside, []byte("another's"), 0o600))
	must(t, os.Symlink(aside, at))
	must(t, Unmark(d))
	must(t, os.Remove(at))
	must(t, os.Link(aside, at))
	must(t, Unmark(d))
	if has, err := os.ReadFile(aside); err != nil || string(has) != "another's" {
		t.Errorf("another file, by a link, holds %q, %v", has, err)
	}
	must(t, os.Remove(at))
	must(t, unix.Mkfifo(at, 0o600))
	must(t, Unmark(d))
	must(t, os.Remove(at))

	if os.Geteuid() != 0 {
		must(t, os.WriteFile(at, []byte("6net"), 0o400))
		if err := Unmark(d); !errors.Is(err, os.ErrPermission) || !strings.Contains(err.Error(), at) {
			t.Errorf("Unmark of a file that cannot be written = %v", err)
		}
	}
}

// So does one of which the name leads elsewhere as it is opened: another file is not
// emptied, and a pipe is not waited for.
func TestUnmarkOpensWhatItLookedAt(t *testing.T) {
	t.Cleanup(func() { openToEmpty = openat })
	for name, put := range map[string]func(aside, at string) error{
		"a link":           os.Symlink,
		"a pipe":           func(_, at string) error { return unix.Mkfifo(at, 0o600) },
		"nothing any more": func(string, string) error { return nil },
	} {
		t.Run(name, func(t *testing.T) {
			_, dir := stateDir(t)
			at, aside := filepath.Join(dir, lockFile), filepath.Join(dir, "aside")
			must(t, os.WriteFile(aside, []byte("another's"), 0o600))
			must(t, os.WriteFile(at, []byte("6net"), 0o600))
			d, err := os.Open(dir)
			must(t, err)
			defer d.Close()
			openToEmpty = func(in int, name string, flags int) (int, error) {
				if err := errors.Join(os.Remove(at), put(aside, at)); err != nil {
					t.Error(err)
				}
				return openat(in, name, flags)
			}
			done := make(chan error, 1)
			go func() { done <- Unmark(d) }()
			select {
			case err := <-done:
				if err == nil {
					t.Error("Unmark has no error, and nothing was emptied")
				}
			case <-time.After(10 * time.Second):
				// One that reads lets it go on.
				if fd, err := unix.Open(at, unix.O_RDONLY|unix.O_NONBLOCK, 0); err == nil {
					defer unix.Close(fd)
				}
				t.Fatal("it waits")
			}
			if has, err := os.ReadFile(aside); err != nil || string(has) != "another's" {
				t.Errorf("another file holds %q, %v", has, err)
			}
		})
	}
}
