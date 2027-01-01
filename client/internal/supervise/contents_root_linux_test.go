//go:build linux && directories_root

package supervise

import (
	"bytes"
	"encoding/binary"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"testing"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/state"
)

// asUser runs f on a thread that is the service user's, and ends the thread.
func asUser(t *testing.T, f func() error) {
	t.Helper()
	answer := make(chan error)
	go func() {
		runtime.LockOSThread()
		if _, _, errno := unix.RawSyscall(unix.SYS_SETRESGID, serviceGID, serviceGID, serviceGID); errno != 0 {
			answer <- errno
			return
		}
		if _, _, errno := unix.RawSyscall(unix.SYS_SETRESUID, serviceUID, serviceUID, serviceUID); errno != 0 {
			answer <- errno
			return
		}
		answer <- f()
	}()
	must(t, <-answer)
}

// letsIn is an access list, as the system keeps one, by which the service user may
// do anything to what it is on.
func letsIn() []byte {
	list := &bytes.Buffer{}
	binary.Write(list, binary.LittleEndian, uint32(2))
	for _, entry := range []struct {
		tag, perm uint16
		id        uint32
	}{{0x01, 7, ^uint32(0)}, {0x02, 7, serviceUID}, {0x04, 5, ^uint32(0)}, {0x10, 7, ^uint32(0)}, {0x20, 5, ^uint32(0)}} {
		binary.Write(list, binary.LittleEndian, entry)
	}
	return list.Bytes()
}

// What the service user opened, mapped, locked, gave another name or set a list on
// before the install is nothing that root's daemon reads after it, and none of it
// holds the install up.
func TestRootMakesWhatItKeepsAnew(t *testing.T) {
	m := rootsChange(t, changes)
	in := func(name string) string { return filepath.Join(m.opts.StateDir, name) }
	m.lived(t)
	for _, path := range append(strings.Split(everything(t, m.opts.StateDir), "\n"), in(state.LockFile)) {
		must(t, os.Lchown(path, serviceUID, serviceGID))
	}
	// That account's way to it.
	for dir := filepath.Dir(m.opts.StateDir); dir != "/" && dir != os.TempDir(); dir = filepath.Dir(dir) {
		must(t, os.Chmod(dir, 0o755))
	}
	kept := []string{"node.json", "claims.json", "mode.json", "status.json", "tailscale/tailscaled.state"}
	seconds := filepath.Join(filepath.Dir(m.opts.StateDir), "seconds")
	must(t, os.Mkdir(seconds, 0o700))
	must(t, os.Lchown(seconds, serviceUID, serviceGID))
	var files []*os.File
	var maps [][]byte
	was := map[uint64]bool{}
	var engine *os.File
	asUser(t, func() error {
		for i, name := range kept {
			f, err := os.OpenFile(in(name), os.O_RDWR, 0)
			if err != nil {
				return err
			}
			info, err := f.Stat()
			if err != nil {
				return err
			}
			data, err := unix.Mmap(int(f.Fd()), 0, int(info.Size()), unix.PROT_READ|unix.PROT_WRITE, unix.MAP_SHARED)
			if err := errors.Join(err, unix.Flock(int(f.Fd()), unix.LOCK_EX|unix.LOCK_NB), os.Link(in(name), filepath.Join(seconds, fmt.Sprint(i)))); err != nil {
				return err
			}
			files, maps = append(files, f), append(maps, data)
			was[fileAt(in(name)).ino] = true
		}
		var err error
		engine, err = os.Open(in(state.TSNetDir))
		return errors.Join(err, unix.Setxattr(in(state.TSNetDir), defaultList, letsIn(), 0), unix.Setxattr(m.opts.StateDir, defaultList, letsIn(), 0))
	})
	defer engine.Close()

	if err := Install(t.Context(), m.opts, m.runner); err != nil {
		t.Fatalf("Install: %v", err)
	}
	m.finished(t)
	must(t, state.CheckRootsStart(m.opts.StateDir, ""))
	before := map[string]string{}
	for _, name := range kept {
		before[name] = read(t, in(name))
	}
	asUser(t, func() error {
		for i, f := range files {
			for at := range maps[i] {
				maps[i][at] = 'x'
			}
			if err := errors.Join(unix.Msync(maps[i], unix.MS_SYNC), f.Truncate(0), os.WriteFile(filepath.Join(seconds, fmt.Sprint(i)), []byte("theirs"), 0)); err != nil {
				return err
			}
			if fd, err := unix.Open(in(kept[i]), unix.O_WRONLY, 0); err == nil {
				unix.Close(fd)
				t.Errorf("the service user opens %s to write", kept[i])
			}
		}
		if fd, err := unix.Openat(int(engine.Fd()), "late", unix.O_CREAT|unix.O_WRONLY, 0o600); err == nil {
			unix.Close(fd)
			t.Error("the service user makes a file in the engine's directory, by a handle from before")
		}
		return nil
	})
	for _, name := range kept {
		if got := read(t, in(name)); got != before[name] {
			t.Errorf("%s was changed to %q", name, got)
		}
	}
	for _, path := range strings.Split(everything(t, m.opts.StateDir), "\n") {
		if was[fileAt(path).ino] {
			t.Errorf("%s is a file the service user had", path)
		}
		if got := owner(t, path); got != [2]uint32{0, 0} {
			t.Errorf("%s is %v's, want root's", path, got)
		}
	}
	// What is made there from now on is root's alone, whatever mode it asks for.
	for _, dir := range []string{m.opts.StateDir, in(state.TSNetDir)} {
		if n, err := unix.Getxattr(dir, defaultList, nil); !errors.Is(err, unix.ENODATA) {
			t.Errorf("%s has an access list for what is made in it: %d bytes, %v", dir, n, err)
		}
	}
	for i, f := range files {
		unix.Munmap(maps[i])
		f.Close()
	}
	if names := strings.Split(everything(t, in(state.TSNetDir)), "\n"); !slices.Equal(names, []string{in(state.TSNetDir), in("tailscale/tailscaled.state")}) {
		t.Errorf("the engine's directory has %q", names)
	}
}

// Root's daemon starts on the directory an install to root leaves, and on none of
// the service user's: a login that account had is not root's after.
func TestRootsDaemonStartsOnWhatTheInstallLeaves(t *testing.T) {
	m := rootsChange(t, changes)
	m.runner.letGo()
	asked := 0
	m.opts.Show = saysRunning("inactive", "0", &asked)
	must(t, os.MkdirAll(filepath.Join(m.opts.StateDir, state.LoginDir, "42"), 0o700))
	must(t, os.Lchown(filepath.Join(m.opts.StateDir, state.LoginDir, "42"), serviceUID, serviceGID))
	if err := takes(t, 0, m.opts.StateDir); !errors.Is(err, state.ErrStateNotRoots) {
		t.Fatalf("root's daemon gets %v before: the test set up something else", err)
	}
	must(t, Install(t.Context(), m.opts, m.runner))
	if err := takes(t, 0, m.opts.StateDir); err != nil {
		t.Errorf("root's daemon is refused the directory: %v", err)
	}
	if _, err := os.Lstat(filepath.Join(m.opts.StateDir, state.LoginDir)); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("the login: %v, want it gone", err)
	}
}

// An install that was killed once root had the directory leaves the service user's
// files in root's directory, an enrollment that has run out among them. The next
// one, by `6net install`, which has nowhere else to look for one, goes on with it.
func TestRootFinishesAKilledInstallBesideAnOldEnrollment(t *testing.T) {
	m := rootsChange(t, changes)
	m.opts.SourceStateDir = m.opts.StateDir
	old := mintedEnrollment()
	old.ExpiresAt = "2026-01-01T00:00:00Z"
	save(t, m.opts.StateDir, old)
	must(t, os.Lchown(filepath.Join(m.opts.StateDir, "enrollment.json"), serviceUID, serviceGID))
	must(t, os.Lchown(m.opts.StateDir, 0, 0))
	m.next(t)
	whole(t, m.opts.StateDir, m.node)
	if _, err := os.Lstat(filepath.Join(m.opts.StateDir, "enrollment.json")); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("the enrollment: %v, want it gone", err)
	}
}
