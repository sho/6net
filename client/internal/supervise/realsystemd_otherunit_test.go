//go:build linux

package supervise

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"
)

// What an uninstall does with what is at the unit's path, against the machine's own
// systemd. Each row goes by what is left: what runs and what is enabled, whether the
// ExecStopPost of a service that was stopped has run, and that what a link led to is as
// it was. None goes by what systemd calls the service, which differs between versions.
func TestRealSystemdUninstallOfEachKindOfPath(t *testing.T) {
	const otherName = "6net-test-another.service"
	// reloaded is whether systemd reads its units between the change and the uninstall.
	type row struct {
		change   func(t *testing.T, path, kept string)
		reloaded bool
		// hooked: the ExecStopPost runs. systemd has none for a unit whose text is gone.
		hooked bool
		// unit: the uninstall ends with an OtherUnitError. still: the daemon runs on.
		unit, still bool
		silent      bool
		// byID: systemd may have the name as the other unit's or as the service's, by its
		// version, and the three above go by which it says before the uninstall.
		byID bool
		// gone: the other unit's file is, so that it cannot be enabled.
		gone bool
	}
	keep := func(name string) func(t *testing.T, path, kept string) {
		return func(t *testing.T, path, kept string) {
			// Written and not renamed: the two may be on different file systems.
			write(t, filepath.Join(kept, name), read(t, path))
			replace(t, path, filepath.Join(kept, name))
		}
	}
	lead := func(to string) func(t *testing.T, path, kept string) {
		return func(t *testing.T, path, _ string) { replace(t, path, to) }
	}
	// linked is another unit that is itself a link to a file kept elsewhere.
	linked := func(t *testing.T, path, kept string) {
		keep(otherName)(t, filepath.Join(filepath.Dir(path), otherName), kept)
		replace(t, path, otherName)
	}
	// read has systemd read the service's name as the other unit's, and then changes the path.
	read := func(then func(t *testing.T, path, kept string)) func(t *testing.T, path, kept string) {
		return func(t *testing.T, path, kept string) {
			text := read(t, path)
			replace(t, path, otherName)
			reload(t)
			must(t, os.Remove(path))
			write(t, path, text)
			then(t, path, kept)
		}
	}
	for what, c := range map[string]row{
		"a file":                                                  {change: func(*testing.T, string, string) {}, hooked: true},
		"a link to a file of the same name":                       {change: keep(realUnit), reloaded: true, hooked: true},
		"a link to a file of another name":                        {change: keep("kept.service"), reloaded: true, hooked: true},
		"a link that leads nowhere":                               {change: lead("/srv/6net-test-nothing/" + realUnit), reloaded: true},
		"a mask":                                                  {change: lead(os.DevNull), reloaded: true},
		"another unit, before systemd reads it":                   {change: lead(otherName), hooked: true},
		"another unit, and a daemon left":                         {change: lead(otherName), reloaded: true, unit: true, still: true},
		"another unit that is a link":                             {change: linked, reloaded: true, unit: true, still: true},
		"another that is a link, before":                          {change: linked, hooked: true},
		"a file, read as another unit's":                          {change: read(func(*testing.T, string, string) {}), unit: true, still: true},
		"a link to a file kept elsewhere, read as another unit's": {change: read(keep("kept.service")), unit: true, still: true},
		"another unit that is gone, read before": {change: read(func(t *testing.T, path, _ string) {
			replace(t, path, otherName)
			must(t, os.Remove(filepath.Join(filepath.Dir(path), otherName)))
		}), unit: true, still: true, gone: true},
		"a link to a file by an installed unit's name": {change: keep(otherName), reloaded: true, byID: true},
		"one that systemd has not read":                {change: keep(otherName), hooked: true},
		"another unit, and no answer":                  {change: lead(otherName), reloaded: true, unit: true, still: true, silent: true},
	} {
		t.Run(what, func(t *testing.T) {
			// Under /run the lock table names who has the directory (machineAt).
			m := machineAt(t, "/run/sixnet-test-install")
			beside := filepath.Dir(m.unitPath)
			otherPath, otherWants := filepath.Join(beside, otherName), filepath.Join(beside, "multi-user.target.wants", otherName)
			ran := func(name string) string { return filepath.Join("/run", "6net-test-ran-"+name) }
			t.Cleanup(func() {
				exec.Command("systemctl", "stop", otherName).Run()
				for _, path := range []string{otherPath, otherWants, ran("ours"), ran("other")} {
					os.Remove(path)
				}
				reload(t)
			})
			if _, err := os.Lstat(otherPath); err == nil {
				t.Fatalf("%s is there already", otherPath)
			}
			text := func(name, program string) string {
				return fmt.Sprintf("[Service]\nExecStart=%s\nExecStopPost=/bin/touch %s\n[Install]\nWantedBy=multi-user.target\n", program, ran(name))
			}
			write(t, m.unitPath, text("ours", "/usr/bin/flock "+m.opts.StateDir+" /bin/sleep 1000"))
			write(t, otherPath, text("other", "/bin/sleep 1000"))
			reload(t)
			if out, err := exec.Command("systemctl", "enable", "--now", realUnit, otherName).CombinedOutput(); err != nil {
				t.Fatalf("systemctl enable --now: %v: %s", err, out)
			}
			pid, err := strconv.Atoi(mainPID(t))
			must(t, err)
			if pid == 0 {
				t.Fatal("the service has no process")
			}
			started, err := os.ReadFile(fmt.Sprintf("/proc/%d/stat", pid))
			must(t, err)
			runs := func() bool {
				now, err := os.ReadFile(fmt.Sprintf("/proc/%d/stat", pid))
				return err == nil && statStart(string(now)) == statStart(string(started)) && !strings.Contains(string(now), ") Z ")
			}
			t.Cleanup(func() {
				// The daemon systemd knows no longer, and the program it runs.
				if runs() {
					children, _ := os.ReadFile(fmt.Sprintf("/proc/%d/task/%d/children", pid, pid))
					for _, child := range strings.Fields(string(children)) {
						if n, err := strconv.Atoi(child); err == nil {
							syscall.Kill(n, syscall.SIGKILL)
						}
					}
					syscall.Kill(pid, syscall.SIGKILL)
				}
			})
			time.Sleep(100 * time.Millisecond) // flock has the directory.

			kept := t.TempDir()
			c.change(t, m.unitPath, kept)
			led, _ := filepath.EvalSymlinks(m.unitPath)
			before, _ := os.ReadFile(led)
			if c.reloaded {
				reload(t)
			}
			if c.byID {
				out, err := exec.Command("systemctl", "show", "--property=Id", realUnit).Output()
				must(t, err)
				switch strings.TrimSpace(string(out)) {
				case "Id=" + realUnit:
					c.hooked = true
				case "Id=" + otherName:
					c.unit, c.still = true, true
				default:
					t.Fatalf("systemd has the service as %q", out)
				}
			}
			if c.silent {
				m.opts.Show = func(_ string, properties []string) (string, error) {
					return strings.Join(properties, "=\n") + "=\n", nil
				}
			}
			runner := &between{}
			err = Uninstall(t.Context(), m.opts, runner)
			t.Logf("%q: %v", runner.lines, err)

			var other *OtherUnitError
			if c.unit {
				if !errors.As(err, &other) || other.Unit != otherName || other.Unconfirmed != c.silent {
					t.Errorf("Uninstall = %#v, want an OtherUnitError for %s, unconfirmed: %t", err, otherName, c.silent)
				} else {
					says(t, err, fmt.Sprint(pid), m.opts.StateDir)
				}
			} else if err != nil {
				t.Errorf("Uninstall = %v", err)
			}
			if runs() != c.still {
				t.Errorf("the service's process runs: %t, want %t", !c.still, c.still)
			}
			if _, err := os.Lstat(ran("ours")); (err == nil) != c.hooked {
				t.Errorf("the ExecStopPost has run: %t, want %t", err == nil, c.hooked)
			}
			for _, path := range []string{m.unitPath, filepath.Join(beside, "multi-user.target.wants", realUnit)} {
				if _, err := os.Lstat(path); !errors.Is(err, os.ErrNotExist) {
					t.Errorf("%s: %v", path, err)
				}
			}
			if now, err := os.ReadFile(led); led != m.unitPath && led != "" && led != os.DevNull && (err != nil || string(now) != string(before)) {
				t.Errorf("what the link led to was changed: %v", err)
			}
			// The other unit is as it was on every row.
			for question, want := range map[string]string{"is-active": "active", "is-enabled": "enabled"} {
				if c.gone && question == "is-enabled" {
					continue
				}
				if out, _ := exec.Command("systemctl", question, otherName).Output(); strings.TrimSpace(string(out)) != want {
					t.Errorf("the other unit: %s: %s", question, out)
				}
			}
			if _, err := os.Lstat(ran("other")); err == nil {
				t.Error("the other unit was stopped")
			}
			if strings.Contains(systemdSays(t), "ActiveState=active") {
				t.Errorf("systemd still runs the service: %s", systemdSays(t))
			}
		})
	}
}

// A unit that something is mounted on is refused with the daemon running on, and its file
// and what enables it left.
func TestRealSystemdUninstallOfAUnitThatIsAMountPointStopsNothing(t *testing.T) {
	m := machine(t).served(t, false)
	pid, text := mainPID(t), read(t, m.unitPath)
	over := filepath.Join(t.TempDir(), "over.service")
	write(t, over, text)
	if out, err := exec.Command("mount", "--bind", over, m.unitPath).CombinedOutput(); err != nil {
		t.Fatalf("mount --bind: %v: %s", err, out)
	}
	t.Cleanup(func() { exec.Command("umount", m.unitPath).Run() })
	runner := &between{}
	err := Uninstall(t.Context(), m.opts, runner)
	if !errors.Is(err, syscall.EBUSY) {
		t.Fatalf("Uninstall = %v, want EBUSY", err)
	}
	says(t, err, m.unitPath, "is itself a mount point", "Nothing was stopped, and nothing was removed")
	if now := mainPID(t); now != pid || is(t, "active") != "active" || len(runner.lines) != 0 {
		t.Errorf("the daemon was %s and is %s, and %q were run", pid, now, runner.lines)
	}
	if out, _ := exec.Command("systemctl", "is-enabled", realUnit).Output(); strings.TrimSpace(string(out)) != "enabled" {
		t.Errorf("the service is %s", out)
	}
}

// statStart is when the process of a /proc/<pid>/stat started.
func statStart(stat string) string {
	fields := strings.Fields(stat[strings.LastIndex(stat, ")")+1:])
	if len(fields) < 20 {
		return ""
	}
	return fields[19]
}
