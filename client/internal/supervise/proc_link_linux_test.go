package supervise

import (
	"errors"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
)

// procOfOurs skips a test on a machine where this process may not read its
// own links in /proc.
func procOfOurs(t *testing.T) {
	t.Helper()
	if _, err := os.Readlink("/proc/self/root"); err != nil {
		t.Skipf("this process's own /proc cannot be read: %v", err)
	}
}

// A link in a proc file system leads whoever follows it to something of
// their own, and what is read from one is the reader's: `self` is this
// process, and `cwd` this process's working directory. The walk, which
// reads a link's text and takes it up in another process's root, follows
// none of them but a root: `self` with `root` after it, which is that
// process's own root, and `root` in a process's directory.
func TestALinkInProcIsNotFollowedAsText(t *testing.T) {
	procOfOurs(t)
	root, err := os.Open("/")
	if err != nil {
		t.Fatal(err)
	}
	defer root.Close()
	pid := strconv.Itoa(os.Getpid())
	open, err := os.Open("/proc/self/status")
	if err != nil {
		t.Fatal(err)
	}
	defer open.Close()
	fd := strconv.Itoa(int(open.Fd()))

	for _, name := range []string{
		"/proc/self",
		"/proc/self/cwd",
		"/proc/self/cwd/node.json",
		"/proc/self/exe",
		"/proc/self/status",
		"/proc/self/fd/" + fd,
		"/proc/self/rootx",
		"/proc/self/roo",
		"/proc/thread-self",
		"/proc/thread-self/root",
		"/proc/mounts",
		"/proc/" + pid + "/cwd",
		"/proc/" + pid + "/exe",
		"/proc/" + pid + "/fd/" + fd,
		"/proc/" + pid + "/task/" + pid + "/cwd",
		"/proc/self/root/proc/self/cwd",
	} {
		at, led, err := followUnder(root, name)
		if err == nil {
			led.Close()
		}
		if !errors.Is(err, errProcLink) {
			t.Errorf("followUnder(%q) = %q, %v, want the refusal of a link in /proc", name, at, err)
		}
	}
	for name, want := range map[string]string{
		"/proc/self/root":                         "/",
		"/proc/self/root/proc":                    "/proc",
		"/proc/self//root/./proc":                 "/proc",
		"/proc/self/root/proc/self/root/proc":     "/proc",
		"/proc/" + pid + "/root/proc":             "/proc",
		"/proc/" + pid + "/root/proc/self/root":   "/",
		"/proc/" + pid + "/task/" + pid + "/root": "/",
		"/proc/" + pid + "/status":                "/proc/" + pid + "/status",
	} {
		at, led, err := followUnder(root, name)
		if err != nil || at != want {
			t.Errorf("followUnder(%q) = %q, %v, want %q", name, at, err, want)
			continue
		}
		led.Close()
	}

	// A link that is not in /proc and leads into it is followed to there,
	// and ends as one in it does.
	dir := t.TempDir()
	if err := os.Symlink("/proc/self/cwd/node.json", filepath.Join(dir, "node.json")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("/proc/self/root"+dir, filepath.Join(dir, "back")); err != nil {
		t.Fatal(err)
	}
	if at, _, err := followUnder(root, filepath.Join(dir, "node.json")); !errors.Is(err, errProcLink) {
		t.Errorf("a link into /proc/self/cwd: %q, %v", at, err)
	}
	real, err := filepath.EvalSymlinks(dir)
	if err != nil {
		t.Fatal(err)
	}
	at, led, err := followUnder(root, filepath.Join(dir, "back"))
	if err != nil || at != real {
		t.Fatalf("a link through /proc/self/root: %q, %v, want %q", at, err, real)
	}
	led.Close()
}

// With node.json in the state directory a link to /proc/self/cwd/node.json,
// the daemon runs the identity in its own working directory, and a command
// that read the link's text would find the one in the command's: this
// process is both here, and the walk must not call what this process is
// led to the daemon's. The link is refused, by a message that names it and
// says what clears it, which a restart does not.
func TestALinkThroughProcInTheStateDirectoryIsRefusedAndNamed(t *testing.T) {
	procOfOurs(t)
	dir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	// Where this command stands: a directory with a node.json in it, which
	// is what the link leads this command to.
	stands := t.TempDir()
	if err := os.WriteFile(filepath.Join(stands, "node.json"), []byte("{}\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	t.Chdir(stands)
	link := filepath.Join(dir, "node.json")
	if err := os.Symlink("/proc/self/cwd/node.json", link); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(link); err != nil {
		t.Fatalf("the link leads this command nowhere: %v", err)
	}

	list, err := os.ReadFile("/proc/self/mountinfo")
	if err != nil {
		t.Fatal(err)
	}
	found, err := apartAt("/proc/self/root", dir, dir, string(list), string(list))
	var named *linkError
	if !errors.Is(err, errProcLink) || !errors.As(err, &named) || named.link != link {
		t.Fatalf("apartAt = %+v, %v, want the refusal of a link in /proc that names %s", found, err, link)
	}

	err = Options{GOOS: "linux"}.sameInside(os.Getpid(), dir, "6net-connector")
	if err == nil {
		t.Fatal("a link through /proc/self/cwd was read as leading the daemon where it leads this command")
	}
	for _, piece := range []string{strconv.Quote(link), "has a link in it", "a link in /proc", "A restart does not change that", "in place of the link", "`systemctl stop 6net-connector`"} {
		if !strings.Contains(err.Error(), piece) {
			t.Errorf("the refusal has no %q:\n%v", piece, err)
		}
	}
	for _, piece := range []string{"was not restarted", "systemctl restart"} {
		if strings.Contains(err.Error(), piece) {
			t.Errorf("the refusal says %q, which does not clear it:\n%v", piece, err)
		}
	}

	// The file itself in place of the link, as the refusal says, passes.
	if err := os.Remove(link); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(link, []byte("{}\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := (Options{GOOS: "linux"}).sameInside(os.Getpid(), dir, "6net-connector"); err != nil {
		t.Fatalf("with the file itself there: %v", err)
	}
}

// A unit that names its state directory through a link in /proc is the same
// case one level up: the name leads the daemon to something of its own. It
// is refused without advice to restart, and through the daemon's own root
// (/proc/self/root) it is followed, as it was.
func TestAStateDirectoryNamedThroughProcIsRefusedButForARoot(t *testing.T) {
	procOfOurs(t)
	base, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(filepath.Join(base, "6net"), 0o700); err != nil {
		t.Fatal(err)
	}
	t.Chdir(base)
	links := t.TempDir()
	if err := os.Symlink("/proc/self/cwd", filepath.Join(links, "cwd")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("/proc/self/root"+base, filepath.Join(links, "root")); err != nil {
		t.Fatal(err)
	}
	o := Options{GOOS: "linux"}

	err = o.seesAsNamed(os.Getpid(), filepath.Join(links, "cwd", "6net"), "6net-connector")
	if !errors.Is(err, errProcLink) {
		t.Fatalf("a directory named through /proc/self/cwd: %v", err)
	}
	for _, piece := range []string{"A restart does not change that", "`systemctl stop 6net-connector`", "nothing in /proc"} {
		if !strings.Contains(err.Error(), piece) {
			t.Errorf("the refusal has no %q:\n%v", piece, err)
		}
	}
	if strings.Contains(err.Error(), "systemctl restart") {
		t.Errorf("the refusal says to restart, which does not clear it:\n%v", err)
	}
	if err := o.seesAsNamed(os.Getpid(), filepath.Join(links, "root", "6net"), "6net-connector"); err != nil {
		t.Fatalf("a directory named through /proc/self/root: %v", err)
	}
}

// A link in the state directory that cannot be followed for either is a
// refusal that names the link, whatever stops the walk: a path through a
// file is one, and is not a link that leads nowhere.
func TestALinkThatCannotBeFollowedIsNamedInTheRefusal(t *testing.T) {
	procOfOurs(t)
	for name, c := range map[string]struct {
		target string
		says   string
	}{
		"through a file":  {"FILE/node.json", "not a directory"},
		"a loop":          {"node.json", "too many"},
		"nowhere at all":  {"ABSENT/node.json", ""},
		"an ordinary one": {"FILE", ""},
	} {
		t.Run(name, func(t *testing.T) {
			dir, err := filepath.EvalSymlinks(t.TempDir())
			if err != nil {
				t.Fatal(err)
			}
			other := t.TempDir()
			if err := os.WriteFile(filepath.Join(other, "file"), nil, 0o600); err != nil {
				t.Fatal(err)
			}
			target := strings.NewReplacer("FILE", filepath.Join(other, "file"), "ABSENT", filepath.Join(other, "absent")).Replace(c.target)
			link := filepath.Join(dir, "node.json")
			if err := os.Symlink(target, link); err != nil {
				t.Fatal(err)
			}
			err = Options{GOOS: "linux"}.sameInside(os.Getpid(), dir, "6net-connector")
			if c.says == "" {
				if err != nil {
					t.Fatalf("refused: %v", err)
				}
				return
			}
			if err == nil {
				t.Fatal("not refused")
			}
			for _, piece := range []string{strconv.Quote(link), c.says, "A restart does not change that", "`systemctl stop 6net-connector`"} {
				if !strings.Contains(err.Error(), piece) {
					t.Errorf("the refusal has no %q:\n%v", piece, err)
				}
			}
			if strings.Contains(err.Error(), "systemctl restart") {
				t.Errorf("the refusal says to restart, which does not clear it:\n%v", err)
			}
		})
	}
}
