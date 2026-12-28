package supervise

import (
	"errors"
	"os"
	"path/filepath"
	"slices"
	"syscall"
	"testing"
)

// The kernel's list of mounts has one space between two fields, and writes
// a space, a tab, a line feed and a backslash inside a field as octal. Every
// other character is part of a name: the other spaces Unicode has, a
// carriage return, a vertical tab. A list cut at those reads a place with
// one in its name as ending there, so that a mount inside such a directory
// is not found; and reads a line whose fourth field has one as having no
// fifth, so that the mounts of the whole machine cannot be read.
func TestAMountsLineIsCutAtTheSpaceAndNothingElse(t *testing.T) {
	for name, odd := range map[string]string{
		"an ideographic space, U+3000": "\u3000",
		"a no-break space, U+00A0":     "\u00a0",
		"an en space, U+2002":          "\u2002",
		"a next line, U+0085":          "\u0085",
		"a vertical tab":               "\v",
		"a form feed":                  "\f",
		"a carriage return":            "\r",
	} {
		dir := "/srv/a" + odd + "b/6net"
		text := "28 1 259:2 / / rw,relatime shared:1 - ext4 /dev/root rw\n" +
			// The place has the character in it.
			"310 28 259:2 /srv/b/6net/node.json " + dir + "/node.json rw,relatime shared:1 - ext4 /dev/root rw\n" +
			"311 28 259:2 /srv/b/6net/tailscale " + dir + "/tailscale rw shared:1 - ext4 /dev/root rw\n" +
			// What is mounted has it, and the place does not.
			"312 28 259:2 /srv/x" + odd + "y/src /mnt/u rw shared:1 - ext4 /dev/root rw\n" +
			// Both, and the kernel's own escape for a real space beside it.
			"313 28 259:2 /srv/x" + odd + `y\040z ` + dir + `/with\040space rw - ext4 /dev/root rw` + "\n"
		points, err := mountPoints(text)
		if err != nil {
			t.Errorf("%s: the list cannot be read: %v", name, err)
			continue
		}
		want := []string{"/", dir + "/node.json", dir + "/tailscale", "/mnt/u", dir + "/with space"}
		if !slices.Equal(points, want) {
			t.Errorf("%s: mount points = %q, want %q", name, points, want)
		}
		if got := under(points, dir); !slices.Equal(got, []string{"node.json", "tailscale", "with space"}) {
			t.Errorf("%s: inside the directory: %q", name, got)
		}
		// And nothing is inside the directory the name would be cut down to.
		if got := under(points, "/srv/a"); got != nil {
			t.Errorf("%s: inside /srv/a: %q", name, got)
		}
	}
	// A line feed ends a line, and nothing else does: the kernel writes one
	// in a name as \012.
	points, err := mountPoints("28 1 259:2 / /srv/a\\012b rw - ext4 /dev/root rw\n29 1 259:2 / /srv/c rw - ext4 /dev/root rw\n")
	if err != nil || !slices.Equal(points, []string{"/srv/a\nb", "/srv/c"}) {
		t.Errorf("a place with a line feed in its name: %q, %v", points, err)
	}
}

// A mount is listed at the path it is at with no link left in it. So the
// name a unit gives its directory is followed to such a path before any
// mount is looked for under it: inside the daemon's root for the daemon, and
// by the system for this command. A unit that names its directory through a
// link has no mount under that name on either list, and what the daemon has
// mounted inside the directory would pass unseen.
func TestMountsAreLookedForUnderWhereTheNameLeads(t *testing.T) {
	base, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	// This command's: the directory is real/6net, and the unit names it
	// link/6net.
	real, named := filepath.Join(base, "real", "6net"), filepath.Join(base, "link", "6net")
	// The daemon's file system, in which the same names lead to the same
	// places, written from its own root.
	theirRoot := filepath.Join(base, "root")
	theirs := theirRoot + real
	for _, dir := range []string{real, theirs} {
		if err := os.MkdirAll(dir, 0o700); err != nil {
			t.Fatal(err)
		}
	}
	// An absolute target, as the reviewer's unit had: it leads the daemon
	// to that path in the daemon's root.
	for _, at := range []string{filepath.Join(base, "link"), theirRoot + filepath.Join(base, "link")} {
		if err := os.Symlink(filepath.Join(base, "real"), at); err != nil {
			t.Fatal(err)
		}
	}
	// node.json is one file for both, as a file in one directory is, and
	// other.json a file of each side's own, as one with a mount over it is.
	if err := os.WriteFile(filepath.Join(real, "node.json"), []byte("a"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Link(filepath.Join(real, "node.json"), filepath.Join(theirs, "node.json")); err != nil {
		t.Fatal(err)
	}
	for _, dir := range []string{real, theirs} {
		if err := os.WriteFile(filepath.Join(dir, "other.json"), []byte(dir), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	line := func(point string) string { return "310 28 259:2 /x " + point + " rw - ext4 /dev/root rw\n" }
	const plain = "28 1 259:2 / / rw - ext4 /dev/root rw\n"

	for name, c := range map[string]struct {
		theirList, ourList, want string
	}{
		"nothing mounted inside":                         {plain, plain, ""},
		"the daemon has another file mounted inside":     {plain + line(real+"/other.json"), plain, "other.json"},
		"this command has another file mounted inside":   {plain, plain + line(real+"/other.json"), "other.json"},
		"the daemon has the same file mounted inside":    {plain + line(real+"/node.json"), plain, ""},
		"a mount listed under the name with the link in": {plain + line(named+"/other.json"), plain + line(named+"/other.json"), ""},
	} {
		got, err := placeUnder(theirRoot, named, c.theirList, c.ourList)
		if err != nil || got != c.want {
			t.Errorf("%s: apartUnder = %q, %v, want %q", name, got, err, c.want)
		}
	}

	// A list that cannot be read is an error, and so is a name that cannot
	// be followed on either side: neither is "nothing is apart".
	if got, err := placeUnder(theirRoot, named, "not a list\n", plain); err == nil {
		t.Errorf("the daemon's list unreadable: %q, want an error", got)
	}
	if got, err := placeUnder(theirRoot, named, plain, "not a list\n"); err == nil {
		t.Errorf("this command's list unreadable: %q, want an error", got)
	}
	if err := os.Symlink("loop", theirRoot+filepath.Join(base, "loop")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Join(base, "real"), filepath.Join(base, "loop")); err != nil {
		t.Fatal(err)
	}
	if got, err := placeUnder(theirRoot, filepath.Join(base, "loop", "6net"), plain, plain); !errors.Is(err, syscall.ELOOP) {
		t.Errorf("a name that loops for the daemon: %q, %v", got, err)
	}
	if got, err := placeUnder(theirRoot, filepath.Join(base, "absent", "6net"), plain, plain); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("a name that leads nowhere: %q, %v", got, err)
	}
}

// The directory a daemon is on is the one its name leads to inside the
// daemon's root. Handed the root and the name together, the system follows
// a link with an absolute target out of that root and into this command's
// own file system, and answers with the directory by that name here.
func TestTheDaemonsDirectoryIsFoundInsideItsRoot(t *testing.T) {
	base, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	// Here: real/6net. For the daemon, under its root, a directory by the
	// same name, which is another one.
	root := filepath.Join(base, "root")
	here, theirs := filepath.Join(base, "real", "6net"), root+filepath.Join(base, "real", "6net")
	for _, dir := range []string{here, theirs, filepath.Join(root, "srv")} {
		if err := os.MkdirAll(dir, 0o700); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Symlink(filepath.Join(base, "real"), filepath.Join(root, "srv", "link")); err != nil {
		t.Fatal(err)
	}
	info := func(dir string) os.FileInfo {
		t.Helper()
		i, err := os.Stat(dir)
		if err != nil {
			t.Fatal(err)
		}
		return i
	}
	seen, err := seenUnder(root, "/srv/link/6net")
	if err != nil {
		t.Fatal(err)
	}
	if !os.SameFile(seen, info(theirs)) {
		t.Error("the daemon's directory is not the one under its root")
	}
	if os.SameFile(seen, info(here)) {
		t.Error("the link was followed out of the daemon's root, to the directory by that name here")
	}
	// A file where a directory is needed is not walked through.
	if err := os.WriteFile(filepath.Join(root, "srv", "file"), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := seenUnder(root, "/srv/file/6net"); !errors.Is(err, syscall.ENOTDIR) {
		t.Errorf("a path through a file: %v", err)
	}
	if got, err := resolveUnder(root, "/srv/file/../link/6net"); !errors.Is(err, syscall.ENOTDIR) {
		t.Errorf("a path that goes into a file and back out: %q, %v, want it refused as the system refuses it", got, err)
	}
}

// A unit whose directory is not there is not the unit of the directory that
// is held: the one that is held is there.
func TestAUnitWhoseDirectoryIsNotThereIsNotTheHeldOnes(t *testing.T) {
	base := t.TempDir()
	held, gone := filepath.Join(base, "held"), filepath.Join(base, "gone")
	if err := os.MkdirAll(held, 0o700); err != nil {
		t.Fatal(err)
	}
	info, err := os.Stat(held)
	if err != nil {
		t.Fatal(err)
	}
	for _, goos := range []string{"linux", "darwin"} {
		o := Options{GOOS: goos, Root: t.TempDir(), StateDir: gone, Interface: true, BinaryPath: "/usr/local/bin/6net", Euid: func() int { return 0 }}
		installUnit(t, o)
		if goos == "linux" {
			o = asRunning(o, func() (string, error) { return "MainPID=0\nActiveState=inactive\n", nil }, func(int) ([]string, error) { return nil, nil })
		}
		// By the name alone it is the unit's, there or not.
		if runs, err := RunsStateDir(o); err != nil || !runs {
			t.Fatalf("%s: by the name: %t, %v (the test set up nothing)", goos, runs, err)
		}
		o.StateDir, o.Held = held, info
		if runs, err := RunsStateDir(o); err != nil || runs {
			t.Errorf("%s: holding a directory, with the unit's own not there: %t, %v", goos, runs, err)
		}
	}
}
