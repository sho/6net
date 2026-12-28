package supervise

import (
	"errors"
	"os"
	"path/filepath"
	"testing"

	"golang.org/x/sys/unix"
)

// What a walk opens it opens only to look at and to go on from (O_PATH):
// nothing can be read through what it answers, and it needs no leave to
// read what it passes or ends on, only to reach it, as looking at a thing
// by its path needs. Opened for reading, a directory that may be searched
// and not read would stop the walk, and a device or a pipe on the way
// would be opened as one.
func TestAWalkOpensWhatItFindsOnlyToLookAtIt(t *testing.T) {
	root := t.TempDir()
	madeTree(t, root, "srv/a/6net/node.json")
	in, err := os.Open(root)
	if err != nil {
		t.Fatal(err)
	}
	defer in.Close()
	for _, name := range []string{"/srv/a/6net/node.json", "/srv/a/6net"} {
		at, led, err := followUnder(in, name)
		if err != nil {
			t.Fatalf("followUnder(%q) = %q, %v", name, at, err)
		}
		buf := make([]byte, 64)
		if _, err := unix.Read(int(led.Fd()), buf); !errors.Is(err, unix.EBADF) {
			t.Errorf("%s: what the walk answers can be read through (%v), so it was opened for more than looking at", name, err)
		}
		if _, err := led.Stat(); err != nil {
			t.Errorf("%s: what the walk answers cannot be looked at: %v", name, err)
		}
		led.Close()
	}

	if os.Geteuid() == 0 {
		// Root is let read anything, and the rest shows nothing.
		return
	}
	// A directory that may be searched and not read, and a file nobody may
	// read: the walk goes through the one and ends on the other.
	if err := os.Chmod(filepath.Join(root, "srv/a/6net/node.json"), 0); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(filepath.Join(root, "srv/a"), 0o111); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.Chmod(filepath.Join(root, "srv/a"), 0o755) })
	at, led, err := followUnder(in, "/srv/a/6net/node.json")
	if err != nil {
		t.Fatalf("through a directory that may only be searched, to a file that may not be read: %q, %v", at, err)
	}
	led.Close()
}
