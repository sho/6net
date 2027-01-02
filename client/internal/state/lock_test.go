package state

import (
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/exitcodes"
)

// plainFlock is what a program that knows nothing of this package does to
// say a directory is its own: open the directory and flock it.
func plainFlock(t *testing.T, dir string, how int) *os.File {
	t.Helper()
	f, err := os.Open(dir)
	if err != nil {
		t.Fatal(err)
	}
	if err := unix.Flock(int(f.Fd()), how|unix.LOCK_NB); err != nil {
		t.Fatalf("the program's own flock: %v", err)
	}
	t.Cleanup(func() { f.Close() })
	return f
}

// seen is what Exclusive and Hold with Lock each say of dir.
func seen(t *testing.T, dir string) (exclusive, hold error) {
	t.Helper()
	exclusive = Exclusive(dir, func(*Store) error { return nil })
	store, err := Hold(dir)
	if err != nil {
		t.Fatalf("Hold(%s): %v", dir, err)
	}
	defer store.Close()
	return exclusive, store.Lock()
}

// busy is whether err is the one answer for a directory that is held: the
// error ErrBusy, with the exit code Temporary.
func busy(err error) bool {
	code, typed := exitcodes.Of(err)
	return errors.Is(err, ErrBusy) && typed && code == exitcodes.Temporary
}

func stateDir(t *testing.T) (base, dir string) {
	t.Helper()
	base, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	dir = filepath.Join(base, "real", "state")
	if err := os.MkdirAll(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	return base, dir
}

func TestADirectoryLockedUnderAnyNameIsBusyUnderEveryOther(t *testing.T) {
	for name, how := range map[string]int{"exclusive": unix.LOCK_EX, "shared": unix.LOCK_SH} {
		t.Run(name+", by the same name", func(t *testing.T) {
			_, dir := stateDir(t)
			f := plainFlock(t, dir, how)
			if ex, hold := seen(t, dir); !busy(ex) || !busy(hold) {
				t.Errorf("Exclusive = %v, Hold and Lock = %v, want busy for both", ex, hold)
			}
			f.Close()
			if ex, hold := seen(t, dir); ex != nil || hold != nil {
				t.Errorf("after the program let go: Exclusive = %v, Hold and Lock = %v", ex, hold)
			}
		})
		t.Run(name+", the program through a link earlier in the path", func(t *testing.T) {
			base, dir := stateDir(t)
			if err := os.Symlink(filepath.Join(base, "real"), filepath.Join(base, "link")); err != nil {
				t.Fatal(err)
			}
			plainFlock(t, filepath.Join(base, "link", "state"), how)
			if ex, hold := seen(t, dir); !busy(ex) || !busy(hold) {
				t.Errorf("Exclusive = %v, Hold and Lock = %v, want busy for both", ex, hold)
			}
		})
		t.Run(name+", this package through the link", func(t *testing.T) {
			base, dir := stateDir(t)
			if err := os.Symlink(filepath.Join(base, "real"), filepath.Join(base, "link")); err != nil {
				t.Fatal(err)
			}
			plainFlock(t, dir, how)
			if ex, hold := seen(t, filepath.Join(base, "link", "state")); !busy(ex) || !busy(hold) {
				t.Errorf("Exclusive = %v, Hold and Lock = %v, want busy for both", ex, hold)
			}
		})
		t.Run(name+", the program through a link that is the directory", func(t *testing.T) {
			base, dir := stateDir(t)
			if err := os.Symlink(dir, filepath.Join(base, "state-link")); err != nil {
				t.Fatal(err)
			}
			plainFlock(t, filepath.Join(base, "state-link"), how) // os.Open follows it
			if ex, hold := seen(t, dir); !busy(ex) || !busy(hold) {
				t.Errorf("Exclusive = %v, Hold and Lock = %v, want busy for both", ex, hold)
			}
		})
	}
}

// Occupy is the lock with none of Exclusive's rules: a program that embeds
// the client starts on the directory it always started on, and a command
// that names the same directory by a plain path finds it held.
func TestOccupyTakesADirectoryExclusiveWouldRefuseAndACommandFindsItHeld(t *testing.T) {
	inside := func(t *testing.T, base string) {
		t.Helper()
		was, err := os.Getwd()
		if err != nil {
			t.Fatal(err)
		}
		if err := os.Chdir(base); err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = os.Chdir(was) })
	}
	for _, tc := range []struct {
		name string
		// given is the name the program gives Occupy, and refused whether
		// Exclusive refuses that name before it looks at any lock.
		given   func(t *testing.T, base, dir string) string
		refused bool
	}{
		{name: "the plain path", given: func(_ *testing.T, _, dir string) string { return dir }},
		{name: "a relative path", refused: true, given: func(t *testing.T, base, _ string) string {
			inside(t, base)
			return filepath.Join("real", "state")
		}},
		{name: "a path with .. in it", refused: true, given: func(_ *testing.T, base, _ string) string {
			return base + "/real/../real/state"
		}},
		{name: "a path with a slash at its end", refused: true, given: func(_ *testing.T, _, dir string) string { return dir + "/" }},
		{name: "a link that is the directory", refused: true, given: func(t *testing.T, base, dir string) string {
			link := filepath.Join(base, "state-link")
			if err := os.Symlink(dir, link); err != nil {
				t.Fatal(err)
			}
			return link
		}},
		{name: "a link earlier in the path", given: func(t *testing.T, base, _ string) string {
			if err := os.Symlink(filepath.Join(base, "real"), filepath.Join(base, "link")); err != nil {
				t.Fatal(err)
			}
			return filepath.Join(base, "link", "state")
		}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			base, dir := stateDir(t)
			given := tc.given(t, base, dir)

			err := Exclusive(given, func(*Store) error { return nil })
			if tc.refused == (err == nil) {
				t.Fatalf("Exclusive(%q) = %v, and the case says refused is %v", given, err, tc.refused)
			}
			release, err := Occupy(given)
			if err != nil {
				t.Fatalf("Occupy(%q) = %v, and a program started there before there was a lock", given, err)
			}
			if ex, hold := seen(t, dir); !busy(ex) || !busy(hold) {
				t.Errorf("with %q occupied, a command on %s: Exclusive = %v, Hold and Lock = %v, want busy for both", given, dir, ex, hold)
			}
			if _, err := Occupy(given); !busy(err) {
				t.Errorf("a second Occupy(%q) = %v, want busy: one device runs once", given, err)
			}
			if _, err := Occupy(dir); !busy(err) {
				t.Errorf("Occupy(%q) with %q occupied = %v, want busy", dir, given, err)
			}
			release()
			if ex, hold := seen(t, dir); ex != nil || hold != nil {
				t.Errorf("after release: Exclusive = %v, Hold and Lock = %v", ex, hold)
			}
		})
	}

	t.Run("a directory its group and everybody may write in", func(t *testing.T) {
		_, dir := stateDir(t)
		if err := os.Chmod(dir, 0o777); err != nil {
			t.Fatal(err)
		}
		if err := Exclusive(dir, func(*Store) error { return nil }); !errors.Is(err, ErrOpenDir) {
			t.Fatalf("Exclusive = %v, want ErrOpenDir", err)
		}
		release, err := Occupy(dir)
		if err != nil {
			t.Fatalf("Occupy = %v, and a program started there before there was a lock", err)
		}
		defer release()
		if _, err := Occupy(dir); !busy(err) {
			t.Errorf("a second Occupy = %v, want busy", err)
		}
		// A command refuses this directory for what it is, whoever holds it,
		// and so changes nothing in it either way.
		info, err := os.Stat(dir)
		if err != nil || info.Mode().Perm() != 0o777 {
			t.Errorf("the directory is %v, %v, and Occupy changes nothing about it", info.Mode().Perm(), err)
		}
	})

	t.Run("a directory that is not there is made, for its owner alone", func(t *testing.T) {
		base, _ := stateDir(t)
		dir := filepath.Join(base, "new", "state")
		release, err := Occupy(dir)
		if err != nil {
			t.Fatal(err)
		}
		defer release()
		info, err := os.Stat(dir)
		if err != nil || info.Mode().Perm() != 0o700 {
			t.Fatalf("the directory is %v, %v, want one made 0700", info, err)
		}
		if ex, hold := seen(t, dir); !busy(ex) || !busy(hold) {
			t.Errorf("Exclusive = %v, Hold and Lock = %v, want busy for both", ex, hold)
		}
	})

	t.Run("no directory named", func(t *testing.T) {
		if _, err := Occupy(""); err == nil || errors.Is(err, ErrBusy) {
			t.Errorf("Occupy of no directory = %v, want a refusal that is not busy", err)
		}
	})

	t.Run("a file", func(t *testing.T) {
		base, _ := stateDir(t)
		file := filepath.Join(base, "file")
		if err := os.WriteFile(file, nil, 0o600); err != nil {
			t.Fatal(err)
		}
		if _, err := Occupy(file); err == nil || errors.Is(err, ErrBusy) {
			t.Errorf("Occupy of a file = %v, want a refusal that is not busy", err)
		}
	})
}

// Every lock here gives one answer for a directory that is held: ErrBusy,
// with the exit code Temporary. And one that is free has no code at all.
func TestEveryLockAnswersAHeldDirectoryWithBusyAndTheCodeTemporary(t *testing.T) {
	_, dir := stateDir(t)
	plainFlock(t, dir, unix.LOCK_EX)

	held, err := Hold(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer held.Close()
	for name, err := range map[string]error{
		"Exclusive": Exclusive(dir, func(*Store) error { t.Error("Exclusive ran its function in a held directory"); return nil }),
		"Lock":      held.Lock(),
		"Occupy":    func() error { _, err := Occupy(dir); return err }(),
	} {
		code, typed := exitcodes.Of(err)
		if !errors.Is(err, ErrBusy) || !typed || code != exitcodes.Temporary {
			t.Errorf("%s = %v with code %d (typed %v), want ErrBusy with code %d", name, err, code, typed, exitcodes.Temporary)
		}
		if errors.Is(err, ErrNoLocks) {
			t.Errorf("%s = %v, and a held directory is not one without locks", name, err)
		}
	}
	if free, err := held.Free(); free || err != nil {
		t.Errorf("Free = %v, %v, want false for a held directory, and no error", free, err)
	}
}

// A directory this same program holds is busy like any other, and the error says who
// holds it (ErrHeldHere), whatever it is held for and by whatever name it is asked for:
// an application that brings a node up again without closing the one it had is told to
// close its own node, and not to stop another program. Held by anything else, the error
// does not say that.
func TestADirectoryThisProgramHoldsSaysSo(t *testing.T) {
	const own = "The holder is this same program"
	_, dir := stateDir(t)
	link := filepath.Join(filepath.Dir(dir), "link")
	if err := os.Symlink(dir, link); err != nil {
		t.Fatal(err)
	}
	asks := func(t *testing.T, here bool) {
		t.Helper()
		store, err := Hold(dir)
		if err != nil {
			t.Fatal(err)
		}
		defer store.Close()
		_, byName := Occupy(dir)
		_, byLink := Occupy(link)
		for name, err := range map[string]error{
			"Occupy": byName, "Occupy through a link": byLink,
			"Exclusive": Exclusive(dir, func(*Store) error { return nil }), "Lock": store.Lock(),
		} {
			if !busy(err) || errors.Is(err, ErrHeldHere) != here || strings.Contains(err.Error(), own) != here {
				t.Errorf("%s = %v, want busy, and that this program holds it: %t", name, err, here)
			}
		}
	}
	another := func(name string) func(*testing.T) func() {
		return func(t *testing.T) func() {
			f, err := os.OpenFile(filepath.Join(dir, name), os.O_RDONLY|os.O_CREATE, 0o600)
			if name == "." {
				f, err = os.Open(dir)
			}
			if err != nil {
				t.Fatal(err)
			}
			if err := unix.Flock(int(f.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != nil {
				t.Fatal(err)
			}
			return func() { f.Close() }
		}
	}
	for _, c := range []struct {
		name string
		hold func(*testing.T) (letGo func())
		here bool
	}{
		{"for a node", func(t *testing.T) func() {
			release, err := Occupy(dir)
			if err != nil {
				t.Fatal(err)
			}
			// Let go twice, as a node closed twice does: the second does nothing.
			return func() { release(); release() }
		}, true},
		{"by a store", func(t *testing.T) func() {
			store, err := Hold(dir)
			if err == nil {
				err = store.Lock()
			}
			if err != nil {
				t.Fatal(err)
			}
			return func() { store.Close() }
		}, true},
		{"by a call that has not returned", func(t *testing.T) func() {
			in, end, done := make(chan struct{}), make(chan struct{}), make(chan error, 1)
			go func() { done <- Exclusive(dir, func(*Store) error { close(in); <-end; return nil }) }()
			select {
			case <-in:
			case err := <-done:
				t.Fatal(err)
			}
			return func() { close(end); <-done }
		}, true},
		// Last: what was let go above is this program's no longer.
		{"the lock file, by another", another(lockFile), false},
		{"the directory, by another", another("."), false},
	} {
		t.Run(c.name, func(t *testing.T) {
			letGo := c.hold(t)
			asks(t, c.here)
			letGo()
			release, err := Occupy(dir)
			if err != nil {
				t.Fatalf("Occupy on a directory that was let go = %v", err)
			}
			release()
		})
	}
}

// Of two calls in this program that arrive together one has the directory, and the other
// is told that this program does: there is no moment at which it is not known whose the
// lock is.
func TestTwoCallsOfThisProgramThatArriveTogetherSayWhoHoldsIt(t *testing.T) {
	_, dir := stateDir(t)
	for range 200 {
		var all sync.WaitGroup
		for range 8 {
			all.Go(func() {
				release, err := Occupy(dir)
				if err == nil {
					release()
				} else if !errors.Is(err, ErrHeldHere) {
					t.Errorf("Occupy = %v, want ErrHeldHere: nothing else asks for the directory", err)
				}
			})
		}
		all.Wait()
	}
}

// What this program let go is free also while it starts a command, which has the files
// this program had open until it runs: so after a hold, and after a try that had the lock
// file and was refused the directory.
func TestWhatWasLetGoIsFreeWhileACommandIsStarted(t *testing.T) {
	_, dir := stateDir(t)
	flock = func(fd, how int) error {
		err := unix.Flock(fd, how)
		if err == nil && how&unix.LOCK_UN == 0 {
			// The same open file again, as a command has it.
			if again, err := unix.Dup(fd); err != nil {
				t.Error(err)
			} else {
				t.Cleanup(func() { unix.Close(again) })
			}
		}
		return err
	}
	t.Cleanup(func() { flock = unix.Flock })
	free := func(after string) {
		t.Helper()
		release, err := Occupy(dir)
		if err != nil {
			t.Fatalf("Occupy after %s = %v", after, err)
		}
		release()
	}
	free("nothing")
	free("a hold that was let go")
	another, err := os.Open(dir)
	must(t, err)
	must(t, unix.Flock(int(another.Fd()), unix.LOCK_EX|unix.LOCK_NB))
	if _, err := Occupy(dir); !busy(err) {
		t.Errorf("Occupy on a directory another has = %v, want busy", err)
	}
	another.Close()
	free("a try that was refused")
}

// What the system answers a lock with is read as busy only when it says the
// lock is held. A file system that takes no locks is its own error, and
// anything else is the system's, so that nothing waits on, or retries, a
// directory nobody holds.
func TestOnlyAHeldLockIsReadAsBusy(t *testing.T) {
	answers := func(t *testing.T, errno unix.Errno) (exclusive, lockErr, occupy, free error) {
		t.Helper()
		_, dir := stateDir(t)
		was := flock
		flock = func(int, int) error { return errno }
		defer func() { flock = was }()
		held, err := Hold(dir)
		if err != nil {
			t.Fatal(err)
		}
		defer held.Close()
		exclusive = Exclusive(dir, func(*Store) error { t.Error("Exclusive ran its function without the lock"); return nil })
		lockErr = held.Lock()
		release, occupy := Occupy(dir)
		if occupy == nil {
			release()
		}
		isFree, free := held.Free()
		if free != nil && isFree {
			t.Errorf("Free = true with the error %v", free)
		}
		return exclusive, lockErr, occupy, free
	}
	each := func(exclusive, lockErr, occupy, free error) map[string]error {
		return map[string]error{"Exclusive": exclusive, "Lock": lockErr, "Occupy": occupy, "Free": free}
	}

	for _, errno := range []unix.Errno{unix.ENOLCK, unix.ENOTSUP, unix.EOPNOTSUPP, unix.ENOSYS} {
		t.Run("a file system with no locks: "+errno.Error(), func(t *testing.T) {
			for name, err := range each(answers(t, errno)) {
				if !errors.Is(err, ErrNoLocks) || errors.Is(err, ErrBusy) {
					t.Errorf("%s = %v, want ErrNoLocks and not ErrBusy", name, err)
				}
				// Usage: one of the codes the unit does not start the daemon
				// again on. The file system is the same one the next time.
				if code, typed := exitcodes.Of(err); !typed || code != exitcodes.Usage {
					t.Errorf("%s = %v has the exit code %d (typed %v), want %d, which nothing is started again for", name, err, code, typed, exitcodes.Usage)
				}
			}
		})
	}
	for _, errno := range []unix.Errno{unix.EIO, unix.EBADF, unix.EACCES, unix.EINVAL} {
		t.Run("the system's own error: "+errno.Error(), func(t *testing.T) {
			for name, err := range each(answers(t, errno)) {
				if !errors.Is(err, errno) || errors.Is(err, ErrBusy) || errors.Is(err, ErrNoLocks) {
					t.Errorf("%s = %v, want the system's %v, and neither ErrBusy nor ErrNoLocks", name, err, errno)
				}
				if code, typed := exitcodes.Of(err); typed {
					t.Errorf("%s = %v has the exit code %d", name, err, code)
				}
			}
		})
	}
	t.Run("held: "+unix.EWOULDBLOCK.Error(), func(t *testing.T) {
		exclusive, lockErr, occupy, free := answers(t, unix.EWOULDBLOCK)
		for name, err := range map[string]error{"Exclusive": exclusive, "Lock": lockErr, "Occupy": occupy} {
			if !busy(err) {
				t.Errorf("%s = %v, want busy", name, err)
			}
		}
		if free != nil {
			t.Errorf("Free = %v, and a held directory is an answer and no error", free)
		}
	})
	t.Run("interrupted, and asked again", func(t *testing.T) {
		_, dir := stateDir(t)
		was := flock
		asked := 0
		flock = func(fd, how int) error {
			if how&unix.LOCK_UN != 0 {
				return was(fd, how)
			}
			if asked++; asked == 1 {
				return unix.EINTR
			}
			return was(fd, how)
		}
		defer func() { flock = was }()
		// The lock file twice, the second time taken, and then the directory.
		if err := Exclusive(dir, func(*Store) error { return nil }); err != nil || asked != 3 {
			t.Errorf("Exclusive = %v after %d askings, want the lock file on the second and the directory on the third", err, asked)
		}
	})
}

func TestFreeSaysWhetherAnythingHoldsTheDirectoryAndTakesNothing(t *testing.T) {
	_, dir := stateDir(t)
	held, err := Hold(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer held.Close()

	if free, err := held.Free(); !free || err != nil {
		t.Fatalf("Free = %v, %v for a directory nothing holds", free, err)
	}
	// It took nothing: the directory can still be taken, and by the store
	// itself.
	if err := Exclusive(dir, func(*Store) error { return nil }); err != nil {
		t.Fatalf("Exclusive after Free = %v", err)
	}

	release, err := Occupy(dir)
	if err != nil {
		t.Fatal(err)
	}
	if free, err := held.Free(); free || err != nil {
		t.Errorf("Free = %v, %v with the directory occupied, want false", free, err)
	}
	release()

	// Two commands asking at once do not each find the other.
	other := plainFlock(t, dir, unix.LOCK_SH)
	if free, err := held.Free(); !free || err != nil {
		t.Errorf("Free = %v, %v beside another command's look, want true", free, err)
	}
	other.Close()

	// Asking does not let go of a lock the store took.
	if err := held.Lock(); err != nil {
		t.Fatal(err)
	}
	if _, err := held.Free(); err != nil {
		t.Fatal(err)
	}
	if err := Exclusive(dir, func(*Store) error { return nil }); !busy(err) {
		t.Errorf("Exclusive after the store's Lock and a Free = %v, want busy: Free let the store's lock go", err)
	}

	if _, err := (&Store{Dir: dir}).Free(); err == nil {
		t.Error("Free on a store that holds no directory gave no error")
	}
}

// otherProcess runs this test binary again as a process that takes a lock
// on dir, of the kind named, and holds it until it is killed.
func otherProcess(t *testing.T, kind, dir string) (kill func()) {
	t.Helper()
	child := exec.Command(os.Args[0], "-test.run", "^TestHelperHoldsALock$")
	child.Env = append(os.Environ(), "STATE_LOCK_KIND="+kind, "STATE_LOCK_DIR="+dir)
	out, err := child.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := child.Start(); err != nil {
		t.Fatal(err)
	}
	kill = func() { _ = child.Process.Kill(); _ = child.Wait() }
	t.Cleanup(kill)
	said := make([]byte, 64)
	n, _ := out.Read(said)
	if string(said[:n]) != "locked\n" {
		t.Fatalf("the other process did not take its %s lock: %q", kind, said[:n])
	}
	return kill
}

func TestHelperHoldsALock(t *testing.T) {
	dir := os.Getenv("STATE_LOCK_DIR")
	if dir == "" {
		t.Skip("a helper for the tests beside it")
	}
	f, err := os.Open(dir)
	if err != nil {
		os.Stdout.WriteString("open: " + err.Error() + "\n")
		os.Exit(3)
	}
	switch os.Getenv("STATE_LOCK_KIND") {
	case "flock":
		err = unix.Flock(int(f.Fd()), unix.LOCK_EX|unix.LOCK_NB)
	case "fcntl":
		err = unix.FcntlFlock(f.Fd(), unix.F_SETLK, &unix.Flock_t{Type: unix.F_RDLCK})
	case "occupy":
		_, err = Occupy(dir)
	}
	if err != nil {
		os.Stdout.WriteString("lock: " + err.Error() + "\n")
		os.Exit(4)
	}
	os.Stdout.WriteString("locked\n")
	time.Sleep(time.Minute)
}

// Another process, which is what a program that embeds the client is, and
// one that dies lets go without being asked.
func TestADirectoryAnotherProcessHoldsIsBusyUntilThatProcessIsGone(t *testing.T) {
	for _, kind := range []string{"flock", "occupy"} {
		t.Run(kind, func(t *testing.T) {
			_, dir := stateDir(t)
			kill := otherProcess(t, kind, dir)
			if ex, hold := seen(t, dir); !busy(ex) || !busy(hold) {
				t.Errorf("Exclusive = %v, Hold and Lock = %v, want busy for both", ex, hold)
			}
			if _, err := Occupy(dir); !busy(err) {
				t.Errorf("Occupy = %v, want busy", err)
			}
			kill()
			if ex, hold := seen(t, dir); ex != nil || hold != nil {
				t.Errorf("after the other process was killed: Exclusive = %v, Hold and Lock = %v", ex, hold)
			}
		})
	}
}

// A limit, pinned: a lock taken with fcntl (what lockf, Java's FileLock and
// Python's fcntl.lockf take) is another kind of lock. Linux keeps the two
// apart, so a program that says a directory is its own that way is not seen
// there, and the directory is taken beside it. The systems that keep the
// two together (macOS and the BSDs) see it.
func TestALockTakenWithFcntlIsNotSeenOnLinux(t *testing.T) {
	_, dir := stateDir(t)
	otherProcess(t, "fcntl", dir)
	ex, hold := seen(t, dir)
	if runtime.GOOS == "linux" {
		if ex != nil || hold != nil {
			t.Errorf("Exclusive = %v, Hold and Lock = %v: Linux now shows an fcntl lock to flock, and the README's limit is out of date", ex, hold)
		}
		return
	}
	if !busy(ex) || !busy(hold) {
		t.Errorf("%s: Exclusive = %v, Hold and Lock = %v with an fcntl lock held, want busy for both", runtime.GOOS, ex, hold)
	}
}
