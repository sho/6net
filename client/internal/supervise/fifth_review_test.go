package supervise

import (
	"context"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
	"testing"
)

// A path is followed inside a process's root, link by link. A link whose
// target is absolute leads to that path under the root, and not to the one
// by that name on the machine of whoever asks, which is where the system
// takes it when it is handed the root and the path together.
func TestAPathIsFollowedInsideTheProcesssRoot(t *testing.T) {
	base := t.TempDir()
	root, outside := filepath.Join(base, "root"), filepath.Join(base, "outside")
	mk := func(dir string) {
		t.Helper()
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	link := func(target, at string) {
		t.Helper()
		if err := os.Symlink(target, at); err != nil {
			t.Fatal(err)
		}
	}
	// Under the root: /srv/a/6net and /srv/b/6net, and links to them.
	mk(filepath.Join(root, "srv/a/6net"))
	mk(filepath.Join(root, "srv/b/6net"))
	mk(filepath.Join(root, "etc"))
	// The same names on the asker's machine lead somewhere else: base
	// itself is where an absolute target lands when it is not kept inside.
	mk(filepath.Join(outside, "srv/a/6net"))
	link("/srv/a", filepath.Join(root, "srv/absolute"))
	link("a", filepath.Join(root, "srv/relative"))
	link("../srv/b", filepath.Join(root, "srv/up-and-down"))
	link("../../../../srv/b", filepath.Join(root, "srv/above-the-root"))
	link("/srv/absolute", filepath.Join(root, "srv/twice"))
	link("/srv/nowhere", filepath.Join(root, "srv/dangling"))
	link("/srv/loop", filepath.Join(root, "srv/loop"))
	link(outside, filepath.Join(root, "srv/out")) // absolute, and a real path here
	if err := os.WriteFile(filepath.Join(root, "srv/file"), nil, 0o644); err != nil {
		t.Fatal(err)
	}

	for name, want := range map[string]string{
		"/":                          "/",
		"/srv/a/6net":                "/srv/a/6net",
		"/srv/absolute/6net":         "/srv/a/6net",
		"/srv/relative/6net":         "/srv/a/6net",
		"/srv/up-and-down/6net":      "/srv/b/6net",
		"/srv/above-the-root/6net":   "/srv/b/6net",
		"/srv/twice/6net":            "/srv/a/6net",
		"/srv/./a//6net/":            "/srv/a/6net",
		"/srv/a/../b/6net":           "/srv/b/6net",
		"/../../srv/a":               "/srv/a",
		"/srv/absolute":              "/srv/a",
		"/srv/absolute/../b/6net/..": "/srv/b",
	} {
		got, err := resolveUnder(root, name)
		if err != nil || got != want {
			t.Errorf("resolveUnder(%q) = %q, %v, want %q", name, got, err, want)
		}
	}
	for name, want := range map[string]error{
		"/srv/nowhere/6net":  fs.ErrNotExist,
		"/srv/dangling/6net": fs.ErrNotExist,
		"/srv/a/6net/absent": fs.ErrNotExist,
		// The real path leads outside the root, and under the root there
		// is nothing by that name.
		"/srv/out/srv/a/6net": fs.ErrNotExist,
		"/srv/loop/6net":      syscall.ELOOP,
		"/srv/file/6net":      syscall.ENOTDIR,
	} {
		if got, err := resolveUnder(root, name); !errors.Is(err, want) {
			t.Errorf("resolveUnder(%q) = %q, %v, want %v", name, got, err, want)
		}
	}
	// A loop is not "nothing there": where the path leads is not known.
	if _, err := resolveUnder(root, "/srv/loop/6net"); errors.Is(err, fs.ErrNotExist) {
		t.Error("a loop reads as a path that leads to nothing")
	}
	// As many links in one path as the kernel follows, and no more: forty.
	mk(filepath.Join(root, "chain"))
	link("/srv/a", filepath.Join(root, "chain/1"))
	for i := 2; i <= 41; i++ {
		link(fmt.Sprint(i-1), filepath.Join(root, "chain", fmt.Sprint(i)))
	}
	if got, err := resolveUnder(root, "/chain/40/6net"); err != nil || got != "/srv/a/6net" {
		t.Errorf("forty links = %q, %v, want them followed", got, err)
	}
	if got, err := resolveUnder(root, "/chain/41/6net"); !errors.Is(err, syscall.ELOOP) {
		t.Errorf("forty-one links = %q, %v, want it given up as a loop", got, err)
	}
}

// The places something is mounted are read from the kernel's own list, with
// its escapes put back, and those inside a directory are picked out.
func TestMountPointsAreReadFromTheKernelsList(t *testing.T) {
	const text = `22 28 0:21 / /proc rw,nosuid shared:5 - proc proc rw
28 1 259:2 / / rw,relatime shared:1 - ext4 /dev/root rw
310 28 259:2 /srv/b/6net/node.json /srv/a/6net/node.json rw,relatime shared:1 - ext4 /dev/root rw
311 28 259:2 /srv/b/6net/tailscale /srv/a/6net/tailscale rw shared:1 - ext4 /dev/root rw
312 28 259:2 /srv/a/6net /srv/a/6net rw - ext4 /dev/root rw
313 28 0:40 / /srv/a/6net\040two/with\011tab\134and\012newline rw - tmpfs tmpfs rw
314 28 0:41 / /srv/a/6netx/inside rw - tmpfs tmpfs rw
`
	points, err := mountPoints(text)
	if err != nil {
		t.Fatal(err)
	}
	want := []string{"/proc", "/", "/srv/a/6net/node.json", "/srv/a/6net/tailscale", "/srv/a/6net", "/srv/a/6net two/with\ttab\\and\nnewline", "/srv/a/6netx/inside"}
	if !slices.Equal(points, want) {
		t.Fatalf("mount points = %q, want %q", points, want)
	}
	// Inside the directory, and not the directory itself, nor a
	// neighbour whose name begins the same.
	if got := under(points, "/srv/a/6net"); !slices.Equal(got, []string{"node.json", "tailscale"}) {
		t.Errorf("inside /srv/a/6net: %q", got)
	}
	if got := under(points, "/srv/a/6net/"); !slices.Equal(got, []string{"node.json", "tailscale"}) {
		t.Errorf("inside /srv/a/6net/: %q", got)
	}
	if got := under(points, "/srv/a/6net two"); !slices.Equal(got, []string{"with\ttab\\and\nnewline"}) {
		t.Errorf("inside the directory with a space: %q", got)
	}
	if got := under(points, "/nowhere"); got != nil {
		t.Errorf("inside a directory with nothing mounted in it: %q", got)
	}
	for _, bad := range []string{"1 2 3:4 /\n", "1 2 3:4 / relative rw - ext4 x rw\n", `1 2 3:4 / /a\04 rw - ext4 x rw` + "\n", `1 2 3:4 / /a\9zz rw - ext4 x rw` + "\n"} {
		if got, err := mountPoints(bad); err == nil {
			t.Errorf("mountPoints(%q) = %q, want an error", bad, got)
		}
	}
}

// Where a process has something mounted inside the state directory, it and
// this command must find one thing there. A mount is stood in for by a name
// that leads to another file for the process than it does here.
func TestWhatIsMountedInsideTheDirectoryMustBeTheSameForBoth(t *testing.T) {
	base := t.TempDir()
	// The process's file system, and this command's. The state directory
	// is at /srv/a/6net for the process and at ours here.
	theirRoot, ours := filepath.Join(base, "root"), filepath.Join(base, "ours")
	theirs := filepath.Join(theirRoot, "srv/a/6net")
	for _, dir := range []string{filepath.Join(theirs, "tailscale"), filepath.Join(ours, "tailscale")} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	// node.json is one file for both (a hard link), as a file in one
	// directory is. other.json is a file of each side's own, as a file
	// with a mount over it is.
	if err := os.WriteFile(filepath.Join(ours, "node.json"), []byte("a"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Link(filepath.Join(ours, "node.json"), filepath.Join(theirs, "node.json")); err != nil {
		t.Fatal(err)
	}
	for _, dir := range []string{theirs, ours} {
		if err := os.WriteFile(filepath.Join(dir, "other.json"), []byte(dir), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.WriteFile(filepath.Join(theirs, "only-theirs"), nil, 0o600); err != nil {
		t.Fatal(err)
	}

	for name, c := range map[string]struct {
		theirMounts, ourMounts []string
		want                   string
	}{
		"nothing mounted inside":                    {[]string{"/", "/srv/a/6net", "/srv/a/6netx/y"}, []string{"/", ours}, ""},
		"a mount of the same file":                  {[]string{"/srv/a/6net/node.json"}, nil, ""},
		"a mount of another file, for the process":  {[]string{"/srv/a/6net/other.json"}, nil, "other.json"},
		"a mount of another file, here":             {nil, []string{ours + "/other.json"}, "other.json"},
		"a mount of another directory":              {[]string{"/srv/a/6net/tailscale"}, nil, "tailscale"},
		"a mount over a name only the process has":  {[]string{"/srv/a/6net/only-theirs"}, nil, "only-theirs"},
		"a mount recorded where neither has a name": {[]string{"/srv/a/6net/gone"}, nil, ""},
	} {
		in, err := os.Open(theirRoot)
		if err != nil {
			t.Fatal(err)
		}
		got, err := apart(in, "/srv/a/6net", c.theirMounts, ours, c.ourMounts)
		in.Close()
		if err != nil || got != c.want {
			t.Errorf("%s: apart = %q, %v, want %q", name, got, err, c.want)
		}
	}
}

// What is mounted for the daemon inside the directory is asked about once
// the directory itself is found to be one for both, and a difference is a
// refusal for every directory, with what to do.
func TestADaemonWithSomethingElseMountedInTheDirectoryIsARefusal(t *testing.T) {
	here, other := t.TempDir(), t.TempDir()
	const running = "MainPID=77\nActiveState=active\n"
	root, ordinary := func() int { return 0 }, func() int { return 1000 }
	for name, c := range map[string]struct {
		euid    func() int
		apart   func(int, string) (string, error)
		refusal []string
	}{
		"nothing apart":                       {root, func(int, string) (string, error) { return "", nil }, nil},
		"node.json is another's":              {root, func(int, string) (string, error) { return "node.json", nil }, []string{"process 77", "has something else at " + filepath.Join(here, "node.json"), "BindPaths", "was not restarted", "`systemctl restart 6net-connector`"}},
		"another's, for an ordinary account":  {ordinary, func(int, string) (string, error) { return "tailscale", nil }, []string{"has something else at " + filepath.Join(here, "tailscale")}},
		"root cannot read the mounts":         {root, func(int, string) (string, error) { return "", fs.ErrPermission }, []string{"what is mounted in the state directory", "cannot be read", "cannot be told", "systemctl restart 6net-connector"}},
		"the mounts cannot be read at all":    {ordinary, func(int, string) (string, error) { return "", syscall.EIO }, []string{"cannot be read", "input/output error"}},
		"an ordinary account is not let read": {ordinary, func(int, string) (string, error) { return "", fs.ErrPermission }, nil},
	} {
		t.Run(name, func(t *testing.T) {
			o := Options{GOOS: "linux", Root: t.TempDir(), StateDir: here, Interface: true, BinaryPath: "/usr/local/bin/6net", Euid: c.euid}
			unitPath := installUnit(t, o)
			var asked []string
			o.Seen = func(_ int, dir string) (os.FileInfo, error) { return os.Stat(dir) }
			o.Apart = func(pid int, dir string) (string, error) {
				asked = append(asked, dir)
				if pid != 77 {
					t.Errorf("asked about process %d", pid)
				}
				return c.apart(pid, dir)
			}
			asUnit := []string{"/usr/local/bin/6net", "serve", "--state-dir", here, "--interface"}
			o = asRunning(o, func() (string, error) { return running, nil }, func(int) ([]string, error) { return asUnit, nil })

			got, err := UnitStateDir(o)
			if !slices.Equal(asked, []string{here}) {
				t.Errorf("asked about %q, want the unit's directory once", asked)
			}
			runs, runsErr := RunsStateDir(o)
			if c.refusal == nil {
				if err != nil || got != here || runsErr != nil || !runs {
					t.Fatalf("UnitStateDir = %q, %v; RunsStateDir = %t, %v", got, err, runs, runsErr)
				}
				return
			}
			if err == nil || runsErr == nil || runs {
				t.Fatalf("read as %q (%v), runs %t (%v), want a refusal", got, err, runs, runsErr)
			}
			for _, piece := range append(c.refusal, unitPath, here) {
				if !strings.Contains(err.Error(), piece) {
					t.Errorf("the refusal has no %q:\n%v", piece, err)
				}
			}
			elsewhere := o
			elsewhere.StateDir = other
			if runs, err := RunsStateDir(elsewhere); err == nil || runs {
				t.Errorf("for another directory: RunsStateDir = %t, %v", runs, err)
			}
		})
	}

	// With the directory another for the daemon, the mounts are not asked
	// about: that is refused already.
	o := Options{GOOS: "linux", Root: t.TempDir(), StateDir: here, Interface: true, BinaryPath: "/usr/local/bin/6net"}
	installUnit(t, o)
	o.Seen = func(int, string) (os.FileInfo, error) { return os.Stat(other) }
	o.Apart = func(int, string) (string, error) {
		t.Error("asked what is mounted in a directory that is not the one")
		return "", nil
	}
	asUnit := []string{"/usr/local/bin/6net", "serve", "--state-dir", here, "--interface"}
	if _, err := UnitStateDir(asRunning(o, func() (string, error) { return running, nil }, func(int) ([]string, error) { return asUnit, nil })); err == nil {
		t.Error("a daemon on another directory was read as the unit's")
	}
}

// A command that holds the directory it was asked about has the unit's
// directory compared with what it holds, and not with what the name leads
// to by the time it asks.
func TestTheUnitsDirectoryIsComparedWithTheOneThatIsHeld(t *testing.T) {
	base := t.TempDir()
	a, b := filepath.Join(base, "a", "6net"), filepath.Join(base, "b", "6net")
	for _, dir := range []string{a, b} {
		if err := os.MkdirAll(dir, 0o700); err != nil {
			t.Fatal(err)
		}
	}
	info := func(dir string) os.FileInfo {
		t.Helper()
		i, err := os.Stat(dir)
		if err != nil {
			t.Fatal(err)
		}
		return i
	}
	heldA, heldB := info(a), info(b)
	// The service runs a, and its daemon is on a.
	o := Options{GOOS: "linux", Root: t.TempDir(), StateDir: a, Interface: true, BinaryPath: "/usr/local/bin/6net", Euid: func() int { return 0 }}
	installUnit(t, o)
	daemonOn := a
	o.Seen = func(int, string) (os.FileInfo, error) { return os.Stat(daemonOn) }
	asUnit := []string{"/usr/local/bin/6net", "serve", "--state-dir", a, "--interface"}
	o = asRunning(o, func() (string, error) { return "MainPID=77\nActiveState=active\n", nil }, func(int) ([]string, error) { return asUnit, nil })
	ask := func(dir string, held os.FileInfo, absent bool) (bool, error) {
		asked := o
		asked.StateDir, asked.Held, asked.Absent = dir, held, absent
		return RunsStateDir(asked)
	}

	if runs, err := ask(a, heldA, false); err != nil || !runs {
		t.Fatalf("holding the service's directory: %t, %v", runs, err)
	}
	if runs, err := ask(b, heldB, false); err != nil || runs {
		t.Fatalf("holding another directory: %t, %v", runs, err)
	}

	// The directory that is held is b. Its name is made to lead to a, the
	// service's: by the name the service is b's, and by what is held it is
	// not.
	if err := os.Rename(filepath.Join(base, "b"), filepath.Join(base, "moved")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Join(base, "a"), filepath.Join(base, "b")); err != nil {
		t.Fatal(err)
	}
	if runs, err := ask(b, nil, false); err != nil || !runs {
		t.Fatalf("by the name, which now leads to the service's directory: %t, %v (the test set up nothing)", runs, err)
	}
	if runs, err := ask(b, heldB, false); err != nil || runs {
		t.Fatalf("holding b, with its name made to lead to the service's directory: %t, %v", runs, err)
	}
	// And the name the unit itself is written with says nothing when a
	// directory is held: the unit names a, and what is held is b.
	if runs, err := ask(a, heldB, false); err != nil || runs {
		t.Fatalf("holding b and asking by the unit's own name: %t, %v", runs, err)
	}

	// A directory that was not there has only its name, letter for letter:
	// a name that has since come to lead to the service's directory is not
	// the service's.
	if runs, err := ask(b, nil, true); err != nil || runs {
		t.Fatalf("a directory that was not there, whose name now leads to the service's: %t, %v", runs, err)
	}
	if runs, err := ask(a, nil, true); err != nil || !runs {
		t.Fatalf("a directory that was not there, named as the unit names it: %t, %v", runs, err)
	}

	// The unit's name leads to what is held, and the daemon is on another
	// directory all the same: the name was made to lead there between the
	// two looks. Nothing is stopped for it.
	other := filepath.Join(base, "moved", "6net")
	if runs, err := ask(a, info(a), false); err != nil || !runs {
		t.Fatal(runs, err)
	}
	first := true
	o.Seen = func(int, string) (os.FileInfo, error) {
		// Once for the look UnitStateDir takes, by the name; and then
		// for the look at the daemon itself.
		if first {
			first = false
			return os.Stat(a)
		}
		return os.Stat(other)
	}
	runs, err := ask(a, heldA, false)
	if err == nil || runs {
		t.Fatalf("a daemon on another directory than the one held: %t, %v", runs, err)
	}
	for _, piece := range []string{"process 77", "no longer the state directory this command was given", "Nothing was stopped", "Run this again"} {
		if !strings.Contains(err.Error(), piece) {
			t.Errorf("the refusal has no %q:\n%v", piece, err)
		}
	}
	// With no daemon running there is no directory of a daemon's to look
	// at, and the unit's is enough.
	o = asRunning(o, func() (string, error) { return "MainPID=0\nActiveState=inactive\n", nil }, func(int) ([]string, error) { return nil, nil })
	o.Seen = func(int, string) (os.FileInfo, error) {
		t.Error("looked for a daemon that is not running")
		return nil, nil
	}
	if runs, err := ask(a, heldA, false); err != nil || !runs {
		t.Fatalf("stopped, holding the unit's directory: %t, %v", runs, err)
	}
}

// An uninstall removes the unit and what an install left beside it. Nothing
// in the state directory is its to remove, with a unit or without one.
func TestUninstallRemovesNothingInTheStateDirectory(t *testing.T) {
	for _, goos := range []string{"linux", "darwin"} {
		for _, installed := range []bool{true, false} {
			o := options(t, goos)
			if installed {
				seedEnrollment(t, o.SourceStateDir)
				if err := Install(context.Background(), o, &fakeRunner{}); err != nil {
					t.Fatal(err)
				}
			}
			if err := os.MkdirAll(o.StateDir, 0o700); err != nil {
				t.Fatal(err)
			}
			for _, name := range []string{"discovery.json", "node.json", "anything-else"} {
				if err := os.WriteFile(filepath.Join(o.StateDir, name), []byte("{}"), 0o600); err != nil {
					t.Fatal(err)
				}
			}
			before := tree(t, o.StateDir)
			o.Show = func(string, []string) (string, error) { return "MainPID=0\nActiveState=inactive\n", nil }
			if err := Uninstall(context.Background(), o, &fakeRunner{}); err != nil {
				t.Fatalf("%s, installed %t: Uninstall = %v", goos, installed, err)
			}
			if after := tree(t, o.StateDir); !slices.Equal(before, after) {
				t.Errorf("%s, installed %t: the state directory was changed:\nbefore %q\nafter  %q", goos, installed, before, after)
			}
		}
	}
}
