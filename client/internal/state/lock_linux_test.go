//go:build linux

package state

import (
	"os"
	"path/filepath"
	"testing"

	"golang.org/x/sys/unix"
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
