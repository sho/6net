package state

import (
	"errors"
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
	t.Run("more than one name", func(t *testing.T) {
		dir := plant(t, stranger, 0o700, "chmod 600 ../target && ln ../target .lock")
		ask(t, dir, "another name")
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
}

// Root, taking the lock on a directory that is the service account's, makes
// a lock file that account can open: a daemon that is not root then takes
// the lock itself, and is refused it while root holds it.
func TestTheServiceAccountTakesALockFileRootMade(t *testing.T) {
	if dir := os.Getenv("SIXNET_TEST_LOCK_AS_STRANGER"); dir != "" {
		// The daemon's part, run as the stranger.
		release, err := Occupy(dir)
		if err != nil {
			os.Stdout.WriteString("refused: " + err.Error() + "\n")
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

	// This test binary, where the stranger can run it.
	self, err := os.ReadFile(os.Args[0])
	must(t, err)
	program := filepath.Join(base, "t.test")
	must(t, os.WriteFile(program, self, 0o755))
	must(t, os.Chmod(program, 0o755))

	daemon := func() string {
		t.Helper()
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

	release, err := Occupy(dir)
	must(t, err)
	var st unix.Stat_t
	must(t, unix.Lstat(filepath.Join(dir, lockFile), &st))
	if st.Uid != stranger || st.Mode&0o7777 != 0o600 {
		t.Errorf("the lock file root made is uid %d, mode %04o, want the directory's owner, %d, and 0600", st.Uid, st.Mode&0o7777, stranger)
	}
	if out := daemon(); !strings.Contains(out, "refused: ") || !strings.Contains(out, ErrBusy.Error()) || strings.Contains(out, "not a current 6net") {
		t.Errorf("with root holding the directory the service account's daemon said:\n%s\nwant a plain busy", out)
	}
	release()
	if out := daemon(); !strings.Contains(out, "taken\n") {
		t.Errorf("with the directory free the service account's daemon said:\n%s", out)
	}
}
