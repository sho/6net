package state

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"testing"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/exitcodes"
)

// stranger is an account that is neither root nor anything this suite runs
// as: nobody.
const stranger = 65534

// asStranger runs a shell command as the stranger, in dir.
func asStranger(t *testing.T, dir, script string) {
	t.Helper()
	cmd := exec.Command("/bin/sh", "-c", script)
	cmd.Dir = dir
	cmd.SysProcAttr = &syscall.SysProcAttr{Credential: &syscall.Credential{Uid: stranger, Gid: stranger}}
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("as uid %d, `%s`: %v: %s", stranger, script, err, out)
	}
}

// The refusals of a lock file that is not what this makes, with the file put
// there by an account that is not root, in a directory that account can
// write in, and root coming for the lock: as an install does, as root, on a
// directory the service's account owns (Occupy), and as a command that asks
// whether anything holds it (Free).
func TestALockFilePlantedByAnotherAccountIsRefusedToRoot(t *testing.T) {
	if os.Geteuid() != 0 {
		t.Skip("needs root, to be another account than the one that plants the file")
	}
	// A directory under /tmp is one any account can reach.
	plant := func(t *testing.T, owner int, mode os.FileMode, script string) string {
		t.Helper()
		base, err := os.MkdirTemp("", "planted")
		must(t, err)
		t.Cleanup(func() { os.RemoveAll(base) })
		must(t, os.Chmod(base, 0o755))
		dir := filepath.Join(base, "state")
		must(t, os.Mkdir(dir, 0o700))
		must(t, os.Chown(dir, owner, owner))
		must(t, os.Chmod(dir, mode))
		must(t, os.WriteFile(filepath.Join(base, "target"), nil, 0o666))
		must(t, os.Chmod(filepath.Join(base, "target"), 0o666))
		must(t, os.Chown(filepath.Join(base, "target"), stranger, stranger))
		asStranger(t, dir, script)
		return dir
	}
	ask := func(t *testing.T, dir, why string) {
		t.Helper()
		_, occupy := Occupy(dir)
		d, err := os.OpenFile(dir, os.O_RDONLY|unix.O_DIRECTORY, 0)
		must(t, err)
		defer d.Close()
		free, freeErr := (&Store{Dir: dir, held: d, through: true}).Free()
		for name, err := range map[string]error{"Occupy": occupy, "Free": freeErr} {
			var typed *LockFileError
			if !errors.As(err, &typed) || !strings.Contains(typed.Why, why) {
				t.Errorf("%s = %v, want the lock file refused because it %q", name, err, why)
			}
			if code, ok := exitcodes.Of(err); !ok || code != exitcodes.Usage {
				t.Errorf("%s = %v has the exit code %d (typed %v), want %d", name, err, code, ok, exitcodes.Usage)
			}
		}
		if free {
			t.Error("Free said the directory is free")
		}
	}

	t.Run("a link", func(t *testing.T) {
		dir := plant(t, stranger, 0o700, "ln -s ../target .lock")
		ask(t, dir, "symbolic link")
		// Root locked nothing through it, and changed nothing where it leads.
		target := filepath.Join(filepath.Dir(dir), "target")
		var st unix.Stat_t
		must(t, unix.Stat(target, &st))
		if st.Uid != stranger || st.Mode&0o777 != 0o666 {
			t.Errorf("the file the link leads to is uid %d, mode %o after root came for the lock", st.Uid, st.Mode&0o777)
		}
	})
	t.Run("group and other bits", func(t *testing.T) {
		dir := plant(t, stranger, 0o700, "umask 0 && : > .lock && chmod 666 .lock")
		ask(t, dir, "more than its owner")
	})
	t.Run("the wrong owner", func(t *testing.T) {
		// A directory that is root's, and that everybody may write in.
		dir := plant(t, 0, 0o777, "umask 077 && : > .lock")
		ask(t, dir, "belongs to uid 65534")
	})
	// What is not refused: the directory's own owner made the file as this
	// would have. It is that account's directory, and its lock to hold.
	t.Run("the directory owner's own file is taken", func(t *testing.T) {
		dir := plant(t, stranger, 0o700, "umask 077 && : > .lock")
		release, err := Occupy(dir)
		must(t, err)
		release()
	})
	// Nor is that file with a second name: who may open it is decided by
	// its owner and mode, which are as this would have made them.
	t.Run("the directory owner's own file with a second name is taken", func(t *testing.T) {
		dir := plant(t, stranger, 0o700, "umask 077 && : > .lock && ln .lock ../second")
		var st unix.Stat_t
		must(t, unix.Lstat(filepath.Join(dir, lockFile), &st))
		if st.Nlink != 2 {
			t.Fatalf("the lock file has %d names, want 2", st.Nlink)
		}
		release, err := Occupy(dir)
		must(t, err)
		release()
	})
}

// asTheServiceAccount takes the lock on dir as the stranger does, in a
// process of its own, and answers what that process said: `taken`, or
// `refused: ` with the error and `code: ` with its exit code.
func asTheServiceAccount(t *testing.T, base, dir string) string {
	t.Helper()
	// This test binary, where the stranger can run it.
	program := filepath.Join(base, "t.test")
	if _, err := os.Lstat(program); err != nil {
		self, err := os.ReadFile(os.Args[0])
		must(t, err)
		must(t, os.WriteFile(program, self, 0o755))
		must(t, os.Chmod(program, 0o755))
	}
	cmd := exec.Command(program, "-test.run", "^TestTheServiceAccountTakesALockFileRootMade$", "-test.v")
	cmd.Dir = base
	cmd.Env = append(os.Environ(), "SIXNET_TEST_LOCK_AS_STRANGER="+dir)
	cmd.SysProcAttr = &syscall.SysProcAttr{Credential: &syscall.Credential{Uid: stranger, Gid: stranger}}
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("the daemon's part: %v: %s", err, out)
	}
	return string(out)
}

// A lock file that is there and that the service's account may not open,
// with a daemon that is not root coming for the lock: the system refuses it
// the file, and it says what the file is and ends with the exit code Usage,
// which nothing starts it again on. Answered with the system's error alone
// it ended with 1, and was started again every two seconds to find the same
// file. Root, who opens any file, comes to the same sentence for another
// account's file with the file open.
func TestALockFileTheServiceAccountMayNotOpenIsRefusedToIt(t *testing.T) {
	if os.Geteuid() != 0 {
		t.Skip("needs root, to make a file that is another account's than the one that comes for the lock")
	}
	for name, c := range map[string]struct {
		owner int
		why   string
	}{
		"root's own file, made by hand": {owner: 0,
			why: "cannot be opened by the account this runs as, uid 65534: it belongs to uid 0 and has mode 0600"},
		"a third account's file": {owner: 4242,
			why: "belongs to uid 4242, which is not the directory's owner (uid 65534), root, or the account this runs as"},
	} {
		t.Run(name, func(t *testing.T) {
			base, err := os.MkdirTemp("", "unopened")
			must(t, err)
			t.Cleanup(func() { os.RemoveAll(base) })
			must(t, os.Chmod(base, 0o755))
			dir := filepath.Join(base, "state")
			must(t, os.Mkdir(dir, 0o700))
			must(t, os.Chown(dir, stranger, stranger))
			path := filepath.Join(dir, lockFile)
			must(t, os.WriteFile(path, nil, 0o600))
			must(t, os.Chown(path, c.owner, c.owner))

			out := asTheServiceAccount(t, base, dir)
			for _, want := range []string{"refused: ", c.why, "code: 2\n", "Look at what is there, remove it, and run this again"} {
				if !strings.Contains(out, want) {
					t.Errorf("the service account's daemon did not say %q:\n%s", want, out)
				}
			}
			var st unix.Stat_t
			must(t, unix.Lstat(path, &st))
			if int(st.Uid) != c.owner || st.Mode&0o7777 != 0o600 {
				t.Errorf("the file that was found is uid %d, mode %04o after the daemon came for it, want it unchanged", st.Uid, st.Mode&0o7777)
			}
		})
	}
}

// Root, taking the lock on a directory that is the service account's, makes
// a lock file that account can open: a daemon that is not root then takes
// the lock itself, and is refused it while root holds it.
func TestTheServiceAccountTakesALockFileRootMade(t *testing.T) {
	if dir := os.Getenv("SIXNET_TEST_LOCK_AS_STRANGER"); dir != "" {
		// The daemon's part, run as the stranger.
		release, err := Occupy(dir)
		if err != nil {
			code, typed := exitcodes.Of(err)
			if !typed {
				code = 1
			}
			os.Stdout.WriteString(fmt.Sprintf("refused: %v\ncode: %d\n", err, code))
			return
		}
		release()
		os.Stdout.WriteString("taken\n")
		return
	}
	if os.Geteuid() != 0 {
		t.Skip("needs root, to make the file for another account")
	}
	base, err := os.MkdirTemp("", "handed")
	must(t, err)
	t.Cleanup(func() { os.RemoveAll(base) })
	must(t, os.Chmod(base, 0o755))
	dir := filepath.Join(base, "state")
	must(t, os.Mkdir(dir, 0o700))
	must(t, os.Chown(dir, stranger, stranger))

	daemon := func() string {
		t.Helper()
		return asTheServiceAccount(t, base, dir)
	}

	release, err := Occupy(dir)
	must(t, err)
	var st unix.Stat_t
	must(t, unix.Lstat(filepath.Join(dir, lockFile), &st))
	if st.Uid != stranger || st.Mode&0o7777 != 0o600 {
		t.Errorf("the lock file root made is uid %d, mode %04o, want the directory's owner, %d, and 0600", st.Uid, st.Mode&0o7777, stranger)
	}
	if out := daemon(); !strings.Contains(out, "refused: ") || !strings.Contains(out, ErrBusy.Error()) || !strings.Contains(out, "code: 75\n") || strings.Contains(out, "is locked while its lock file") {
		t.Errorf("with root holding the directory the service account's daemon said:\n%s\nwant a plain busy", out)
	}
	release()
	if out := daemon(); !strings.Contains(out, "taken\n") {
		t.Errorf("with the directory free the service account's daemon said:\n%s", out)
	}
}
