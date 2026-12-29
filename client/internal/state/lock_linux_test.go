//go:build linux

package state

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/exitcodes"
)

// A limit, pinned: an overlay file system shows its upper directory again
// in the merged view, and to the kernel the two are different directories.
// A program that takes the lock on a state directory in the upper layer is
// not seen by one that names it through the merged view, and the other way
// about. Both through the same view see each other.
//
// It mounts, so it runs where the tests against systemd run: as root, on a
// machine that is nobody's, with SIXNET_TEST_REAL_SYSTEMD=throwaway.
func TestALockOnAnOverlaysUpperDirectoryIsNotSeenThroughTheMergedView(t *testing.T) {
	if os.Getenv("SIXNET_TEST_REAL_SYSTEMD") != "throwaway" {
		t.Skip("set SIXNET_TEST_REAL_SYSTEMD=throwaway, on a machine that is nobody's, to run this: it mounts")
	}
	if os.Geteuid() != 0 {
		t.Fatal("mounting needs root")
	}
	base, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	lower, upper, work, merged := filepath.Join(base, "lower"), filepath.Join(base, "upper"), filepath.Join(base, "work"), filepath.Join(base, "merged")
	for _, dir := range []string{lower, filepath.Join(upper, "state"), work, merged} {
		if err := os.MkdirAll(dir, 0o700); err != nil {
			t.Fatal(err)
		}
	}
	if err := unix.Mount("overlay", merged, "overlay", 0, "lowerdir="+lower+",upperdir="+upper+",workdir="+work); err != nil {
		t.Skipf("no overlay can be mounted here: %v", err)
	}
	t.Cleanup(func() { _ = unix.Unmount(merged, unix.MNT_DETACH) })
	inUpper, inMerged := filepath.Join(upper, "state"), filepath.Join(merged, "state")

	release, err := Occupy(inUpper)
	if err != nil {
		t.Fatal(err)
	}
	if ex, hold := seen(t, inUpper); !busy(ex) || !busy(hold) {
		t.Errorf("the upper directory, held, asked by its own name: Exclusive = %v, Hold and Lock = %v, want busy", ex, hold)
	}
	if ex, hold := seen(t, inMerged); ex != nil || hold != nil {
		t.Errorf("Exclusive = %v, Hold and Lock = %v: a lock on the upper directory is now seen through the merged view, and the README's limit is out of date", ex, hold)
	}
	release()

	release, err = Occupy(inMerged)
	if err != nil {
		t.Fatal(err)
	}
	defer release()
	if ex, hold := seen(t, inMerged); !busy(ex) || !busy(hold) {
		t.Errorf("both through the merged view: Exclusive = %v, Hold and Lock = %v, want busy", ex, hold)
	}
	if ex, hold := seen(t, inUpper); ex != nil || hold != nil {
		t.Errorf("Exclusive = %v, Hold and Lock = %v: a lock taken through the merged view is now seen on the upper directory, and the README's limit is out of date", ex, hold)
	}
}

// A state directory on a file system that is read-only. The lock file an
// earlier run made cannot be opened for writing there, and is taken by
// reading it, so the directory is locked as it was before the file was
// opened for writing. With no file, nothing can make one: what would run the
// device ends with the system's error for the file, and what only asks asks
// the directory alone. That is what a directory the program may not write in
// does (TestAStateDirectoryThatCannotBeWrittenIn), and nothing new.
//
// It mounts, so it runs where the tests against systemd run.
func TestAStateDirectoryOnAReadOnlyFileSystem(t *testing.T) {
	if os.Getenv("SIXNET_TEST_REAL_SYSTEMD") != "throwaway" {
		t.Skip("set SIXNET_TEST_REAL_SYSTEMD=throwaway, on a machine that is nobody's, to run this: it mounts")
	}
	if os.Geteuid() != 0 {
		t.Fatal("mounting needs root")
	}
	mounted := func(t *testing.T, withFile bool) string {
		t.Helper()
		base, err := filepath.EvalSymlinks(t.TempDir())
		must(t, err)
		// The test's own directory, mounted on itself, so that the mount can
		// be made read-only and nothing else is.
		if err := unix.Mount(base, base, "", unix.MS_BIND, ""); err != nil {
			t.Skipf("nothing can be mounted here: %v", err)
		}
		t.Cleanup(func() { _ = unix.Unmount(base, unix.MNT_DETACH) })
		dir := filepath.Join(base, "state")
		must(t, os.Mkdir(dir, 0o700))
		if withFile {
			must(t, Exclusive(dir, func(*Store) error { return nil }))
		}
		// The mount is made read-only, and not the file system under it:
		// that is all a program in the directory can tell, and a container
		// may do it where it may not do the other. The flags the mount has
		// are kept, since a container may not take them off.
		var fs unix.Statfs_t
		must(t, unix.Statfs(base, &fs))
		flags := uintptr(unix.MS_REMOUNT | unix.MS_BIND | unix.MS_RDONLY)
		for has, keep := range map[int64]uintptr{unix.ST_NOSUID: unix.MS_NOSUID, unix.ST_NODEV: unix.MS_NODEV, unix.ST_NOEXEC: unix.MS_NOEXEC,
			unix.ST_NOATIME: unix.MS_NOATIME, unix.ST_NODIRATIME: unix.MS_NODIRATIME, unix.ST_RELATIME: unix.MS_RELATIME} {
			if int64(fs.Flags)&has != 0 {
				flags |= keep
			}
		}
		if err := unix.Mount("", base, "", flags, ""); err != nil {
			t.Skipf("the mount cannot be made read-only here: %v", err)
		}
		if err := os.WriteFile(filepath.Join(dir, "probe"), nil, 0o600); !errors.Is(err, unix.EROFS) {
			t.Fatalf("a write on the file system that was mounted read-only = %v, want it refused as read-only", err)
		}
		return dir
	}
	t.Run("with a lock file made while it could be: taken as ever", func(t *testing.T) {
		dir := mounted(t, true)
		a := each(t, dir)
		for name, err := range a.takers() {
			if err != nil {
				t.Errorf("%s = %v, want the lock taken", name, err)
			}
		}
		if !a.free || a.freeErr != nil {
			t.Errorf("Free = %v, %v, want a free directory", a.free, a.freeErr)
		}
		if free, err := Unoccupied(dir); !free || err != nil {
			t.Errorf("Unoccupied = %v, %v, want a free directory", free, err)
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
		if free, err := Unoccupied(dir); free || err != nil {
			t.Errorf("Unoccupied = %v, %v with the directory held, want not free", free, err)
		}
	})
	t.Run("with no lock file: nothing takes it, and a probe asks the directory", func(t *testing.T) {
		dir := mounted(t, false)
		a := each(t, dir)
		for name, err := range a.takers() {
			if err == nil || !errors.Is(err, unix.EROFS) || !strings.Contains(err.Error(), "making the state directory's lock file") {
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
		if free, err := Unoccupied(dir); !free || err != nil {
			t.Errorf("Unoccupied = %v, %v, want a free directory, asked without a file", free, err)
		}
		before(t, dir, unix.LOCK_EX)
		if free, err := Unoccupied(dir); free || err != nil {
			t.Errorf("Unoccupied = %v, %v with the directory held, want not free", free, err)
		}
	})
}
