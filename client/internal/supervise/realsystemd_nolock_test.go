//go:build linux

package supervise

import (
	"errors"
	"path/filepath"
	"strconv"
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/state"
)

// beside puts a file beside the stand-in's record, which says what kind of
// daemon the stand-in is (daemonStandIn).
func beside(t *testing.T, name, text string) {
	t.Helper()
	write(t, filepath.Join(filepath.Dir(standInRecord), name), text)
}

// A daemon that takes no lock, started by systemd under the service's unit:
// what sixnet/join, the egress modes, sixnet/embedded and 6net-gateway were
// at client/v0.3.3, and a unit by the service's name runs those. An install
// with an enrollment over it waited three seconds for a lock that is never
// taken, refused, and refused again on every run; `leave`, `logout` and
// `uninstall` asked the same of the same service and refused it as running
// on another directory. Nothing holds the directory, nothing shows the
// daemon on another, and each goes on: the service is the directory's by
// its names, and the install stops it, stages, and starts it, command for
// command as over a daemon that holds its directory.
func TestRealSystemdGoesOnOverADaemonThatHoldsNoLock(t *testing.T) {
	m := machineAt(t, "/run/sixnet-test-install")
	beside(t, "nolock", "")
	m.served(t, false)
	daemon := mainPID(t)
	pid, err := strconv.Atoi(daemon)
	if err != nil || pid == 0 {
		t.Fatalf("the service has no daemon: %s", systemdSays(t))
	}

	// The daemon runs, and holds nothing.
	if free, err := state.Unoccupied(m.dir); err != nil || !free {
		t.Fatalf("Unoccupied = %t, %v, and the daemon was told to take no lock", free, err)
	}
	if named := state.Holders(m.dir); len(named) != 0 {
		t.Fatalf("the system's lock table names %v for %s", named, m.dir)
	}
	for _, held := range state.HeldDirectories() {
		if held.PID == pid {
			t.Fatalf("the system's lock table names the daemon as holding %s", held.Path)
		}
	}

	// What `leave`, `logout` and `uninstall` ask before they stop the
	// service: whether it is this directory's, with the lock on the
	// directory they hold open to ask about.
	held, err := state.Hold(m.dir)
	if err != nil {
		t.Fatal(err)
	}
	info, err := held.Info()
	if err != nil {
		t.Fatal(err)
	}
	asked := Options{GOOS: "linux", StateDir: m.dir, Interface: true, BinaryPath: "/usr/local/bin/6net", Held: info, Free: held.Free}
	runs, err := RunsStateDir(asked)
	held.Close()
	t.Logf("RunsStateDir, with the lock asked about: %t, %v", runs, err)
	if err != nil || !runs {
		t.Fatalf("RunsStateDir = %t, %v, want the directory's service: its daemon holds no lock, and nothing shows it on another", runs, err)
	}
	if got := mainPID(t); got != daemon {
		t.Fatalf("the daemon is process %s, and was %s before the service was asked about", got, daemon)
	}

	// The install, with an enrollment to stage and an identity to discard.
	runner := &between{}
	said := &strings.Builder{}
	m.opts.Out = said
	err = m.install(t, runner)
	if err != nil {
		if errors.Is(err, ErrDaemonElsewhere) || strings.Contains(err.Error(), "another directory") || strings.Contains(err.Error(), "another state directory") {
			t.Errorf("the install says the daemon is on another directory, and nothing shows that")
		}
		t.Fatalf("Install over a daemon that holds no lock: %v", err)
	}
	if strings.Contains(said.String(), "another directory") {
		t.Errorf("the install printed that something is on another directory:\n%s", said)
	}
	logs := filepath.Dir(m.dir) + "/log"
	want := []string{"chown -R root:root " + m.dir + " " + logs, "systemctl daemon-reload", m.c.stop,
		"chown -R root:root " + m.dir + " " + logs, m.c.start}
	if strings.Join(runner.lines, "\n") != strings.Join(want, "\n") {
		t.Errorf("install ran\n\t%s\nwant, as over a daemon that holds its directory,\n\t%s", strings.Join(runner.lines, "\n\t"), strings.Join(want, "\n\t"))
	}
	m.recorded(t, "start [] "+identity, "stop [] "+identityRunOn, "start [] "+enrolmentAlone)
	if state := is(t, "active"); state != "active" {
		t.Errorf("the service is %s: %s", state, systemdSays(t))
	}
	if got := mainPID(t); got == daemon || got == "0" {
		t.Errorf("the daemon is process %s after the install, and was %s before it", got, daemon)
	}
	if _, err := (&state.Store{Dir: m.dir}).LoadNode(); !state.IsNotEnrolled(err) {
		t.Errorf("the old identity: %v", err)
	}
	got := loadEnrollment(t, m.dir)
	got.ExpiresAt = mintedEnrollment().ExpiresAt
	if got != mintedEnrollment() {
		t.Errorf("staged %+v", got)
	}
}

// A unit whose command stays as a wrapper: the service's main process is
// the wrapper, and the daemon that holds the directory is a process under
// it, or one left in the unit's control group with no parent of the
// service's. The lock table names the daemon, systemd names the wrapper,
// and an install that held the two to be one number refused the service as
// busy on every run, with the device up, and said its daemon was on another
// directory. The holder is the service's by its parents or by its group,
// and the install goes on.
func TestRealSystemdInstallGoesOnOverAWrapperWhoseDaemonHoldsTheDirectory(t *testing.T) {
	for name, how := range map[string]string{
		"the daemon is a process under the wrapper":                   "child",
		"the daemon is left in the unit's group with no parent of it": "orphan",
	} {
		t.Run(name, func(t *testing.T) {
			m := machineAt(t, "/run/sixnet-test-install")
			beside(t, "wrapper", how+"\n")
			m.served(t, false)
			wrapper := mainPID(t)
			main, err := strconv.Atoi(wrapper)
			if err != nil || main == 0 {
				t.Fatalf("the service has no main process: %s", systemdSays(t))
			}
			named := state.Holders(m.dir)
			t.Logf("systemd has process %s as the service's, and the system's lock table names %v for %s", wrapper, named, m.dir)
			if len(named) == 0 {
				t.Skip("the system's lock table names nobody for a directory here, and the install goes by the lock alone")
			}
			if len(named) != 1 || named[0].PID == main {
				t.Fatalf("the table names %v, and the test wants the one daemon under the wrapper (process %d) to hold the directory", named, main)
			}
			parent, group, err := kinOf("/proc", named[0].PID)
			t.Logf("the holder's parent is process %d, and its control group %s (%v)", parent, group, err)
			if err != nil {
				t.Fatal(err)
			}
			if how == "orphan" && parent == main {
				t.Fatalf("the daemon's parent is the wrapper, and the test wants it left with no parent of the service's")
			}
			if how == "child" && parent != main {
				t.Fatalf("the daemon's parent is process %d, and the test wants it under the wrapper", parent)
			}
			if got := (Options{}).belongs(realUnit, main, named[0].PID); got != theServices {
				t.Errorf("the holder is said to be %d, want the service's", got)
			}

			runner := &between{}
			if err := m.install(t, runner); err != nil {
				t.Fatalf("Install over a wrapper whose daemon holds the directory: %v", err)
			}
			m.recorded(t, "start [] "+identity, "stop [] "+identityRunOn, "start [] "+enrolmentAlone)
			if !strings.Contains(strings.Join(runner.lines, "\n"), m.c.stop) {
				t.Errorf("the service was not stopped:\n\t%s", strings.Join(runner.lines, "\n\t"))
			}
			got := loadEnrollment(t, m.dir)
			got.ExpiresAt = mintedEnrollment().ExpiresAt
			if got != mintedEnrollment() {
				t.Errorf("staged %+v", got)
			}
		})
	}
}
