//go:build linux

package supervise

import (
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

// A unit that is still being written is one systemd neither lists nor loads, and a mask
// made while a first install writes its unit stays one. The next install is refused by
// it, and the one after `systemctl unmask` goes through.
func TestRealSystemdAMaskMadeWhileTheUnitIsWrittenStays(t *testing.T) {
	m := machine(t)
	systemctl := func(args ...string) string {
		t.Helper()
		out, err := exec.Command("systemctl", args...).CombinedOutput()
		if err != nil {
			t.Fatalf("systemctl %v: %v: %s", args, err, out)
		}
		return string(out)
	}
	write, name := writeUnitText, ""
	writer(t, func(f *os.File, text []byte) error {
		name = filepath.Base(f.Name())
		must(t, write(f, text))
		reload(t)
		if listed := systemctl("list-unit-files", "--all", "--no-pager"); strings.Contains(listed, realUnit) {
			t.Errorf("systemd lists the unit before it has its name: %s", listed)
		}
		if listed := systemctl("list-units", "--all", "--no-pager"); strings.Contains(listed, name) {
			t.Errorf("systemd has loaded %s: %s", name, listed)
		}
		systemctl("mask", realUnit)
		return nil
	})
	err := m.install(t, &between{})
	if name == "" || !errors.Is(err, ErrUnitMasked) {
		t.Fatalf("Install = %v (written as %q), want ErrUnitMasked", err, name)
	}
	says(t, err, m.unitPath+" is a link to /dev/null", "`systemctl unmask "+realUnit+"`")
	if to, err := os.Readlink(m.unitPath); err != nil || to != os.DevNull {
		t.Errorf("the mask is a link to %q, %v", to, err)
	}
	writeUnitText = write
	if err := m.install(t, &between{}); !errors.Is(err, ErrUnitMasked) {
		t.Fatalf("the next install = %v, want ErrUnitMasked", err)
	}
	systemctl("unmask", realUnit)
	if err := m.install(t, &between{}); err != nil {
		t.Fatalf("the install after unmask: %v", err)
	}
	if state := is(t, "active"); state != "active" {
		t.Errorf("the service is %s: %s", state, systemdSays(t))
	}
}

// Over a service that runs, a link or a pipe at the unit's path is refused with the
// daemon running on.
func TestRealSystemdAnInstallOverWhatIsNotTheUnitsFileStopsNothing(t *testing.T) {
	m := machine(t).served(t, false)
	was := is(t, "active")
	pid := mainPID(t)
	// Not renamed: /tmp may be another file system.
	text, kept := read(t, m.unitPath), filepath.Join(t.TempDir(), "kept.service")
	write(t, kept, text)
	must(t, os.Remove(m.unitPath))
	t.Cleanup(func() {
		os.Remove(m.unitPath)
		write(t, m.unitPath, text)
		reload(t)
	})
	for what, put := range map[string]func(){
		"a link to the unit": func() { must(t, os.Symlink(kept, m.unitPath)) },
		"a pipe":             func() { must(t, unix.Mkfifo(m.unitPath, 0o644)) },
	} {
		put()
		began := time.Now()
		runner := &between{}
		err := m.install(t, runner)
		if !errors.Is(err, ErrUnitNotAFile) || time.Since(began) > 10*time.Second {
			t.Errorf("%s: Install = %v after %v, want ErrUnitNotAFile at once", what, err, time.Since(began))
		}
		if now := mainPID(t); is(t, "active") != was || now != pid || len(runner.lines) != 0 {
			t.Errorf("%s: the daemon was %s and is %s, and %q were run", what, pid, now, runner.lines)
		}
		must(t, os.Remove(m.unitPath))
	}
	if read(t, kept) != text {
		t.Error("the file the link led to was written")
	}
}

// Over a service that runs, a unit that something is mounted on is refused by the install
// and by its plan, with the daemon running on. No file can be given its name.
func TestRealSystemdAnInstallOverAUnitThatIsAMountPointStopsNothing(t *testing.T) {
	m := machine(t).served(t, false)
	was, pid, text := is(t, "active"), mainPID(t), read(t, m.unitPath)
	over := filepath.Join(t.TempDir(), "over.service")
	write(t, over, text)
	if out, err := exec.Command("mount", "--bind", over, m.unitPath).CombinedOutput(); err != nil {
		t.Fatalf("mount --bind: %v: %s", err, out)
	}
	t.Cleanup(func() { exec.Command("umount", m.unitPath).Run() })
	if err := placeUnit(m.unitPath, []byte(text), 0o644, true); !errors.Is(err, unix.EBUSY) {
		t.Errorf("a file was given the name of a mount point: %v", err)
	}
	runner := &between{}
	_, planned := PlanInstall(t.Context(), m.opts, runner)
	for name, err := range map[string]error{"Install": m.install(t, runner), "PlanInstall": planned} {
		if !errors.Is(err, unix.EBUSY) {
			t.Errorf("%s = %v, want EBUSY", name, err)
			continue
		}
		says(t, err, m.unitPath, "is itself a mount point", "Nothing was written, and nothing was stopped")
	}
	if now := mainPID(t); is(t, "active") != was || now != pid || len(runner.lines) != 0 {
		t.Errorf("the daemon was %s and is %s, and %q were run", pid, now, runner.lines)
	}
}

// An uninstall of a unit that is a link takes the link away, and leaves the file it led to
// as it was.
func TestRealSystemdUninstallRemovesALinkAndNotWhatItLeadsTo(t *testing.T) {
	m := machine(t).served(t, false)
	text, kept := read(t, m.unitPath), filepath.Join(t.TempDir(), "kept.service")
	write(t, kept, text)
	must(t, os.Remove(m.unitPath))
	must(t, os.Symlink(kept, m.unitPath))
	t.Cleanup(func() {
		// A systemd may know a daemon that is left by the other name alone.
		exec.Command("systemctl", "stop", filepath.Base(kept)).Run()
		os.Remove(m.unitPath)
		reload(t)
	})
	reload(t)
	if !UnitInstalled("linux", "/", m.opts.withDefaults().Label) {
		t.Error("UnitInstalled is false for a link to the unit")
	}
	said := &strings.Builder{}
	m.opts.Out = said
	err := Uninstall(t.Context(), m.opts, &between{})
	t.Logf("%v\n%s", err, said)
	// What a stop that is refused means is the caller's to judge.
	if stop := (*StopError)(nil); err != nil && !errors.As(err, &stop) {
		t.Errorf("Uninstall = %v", err)
	}
	// Where none was refused the daemon is gone.
	if err == nil {
		if state := is(t, "inactive"); state != "inactive" {
			t.Errorf("the service is %s", state)
		}
	}
	for _, path := range []string{m.unitPath, filepath.Join(filepath.Dir(m.unitPath), "multi-user.target.wants", realUnit)} {
		if _, err := os.Lstat(path); !errors.Is(err, os.ErrNotExist) {
			t.Errorf("%s is still there: %v", path, err)
		}
	}
	if read(t, kept) != text {
		t.Error("the file the link led to was changed")
	}
}
