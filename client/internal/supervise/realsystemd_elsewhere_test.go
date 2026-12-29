//go:build linux

package supervise

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"testing"

	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/state"
)

// linked is a machine whose service names its state directory through a
// link, with its daemon running on the directory the link leads to, and a
// second directory, holding another device, that the link is then made to
// lead to, under otherTop. It answers the install's machine, the directory
// the daemon is on, and the one the name leads to now.
func linked(t *testing.T, otherTop string) (m *realInstall, daemonOn, namedNow string) {
	t.Helper()
	const link = "/srv/sixnet-test-install-link"
	for _, path := range []string{link, otherTop} {
		if _, err := os.Lstat(path); err == nil {
			t.Fatalf("%s is there already", path)
		}
	}
	m = machine(t)
	if err := os.Symlink(installTop, link); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.Remove(link) })
	m.opts.StateDir = link + "/6net"
	m.c = commandsOf(t, m.opts)
	m.served(t, false)

	fresh(t, otherTop+"/6net")
	other := state.Node{NodeID: "node_other", Hostname: "another-device"}
	if err := (&state.Store{Dir: otherTop + "/6net"}).SaveNode(other); err != nil {
		t.Fatal(err)
	}
	// The name is made to lead to the other directory, under the daemon.
	if err := os.Remove(link); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(otherTop, link); err != nil {
		t.Fatal(err)
	}
	return m, installDir, otherTop + "/6net"
}

// A link in the unit's `--state-dir`, made to lead to another directory
// after the daemon started. The unit and the daemon's command line both name
// the link, and the daemon is on the directory it led to before. An install
// went through on what the link leads to now: it stopped the daemon,
// discarded the identity in the other directory and staged there, and
// started a daemon there, and the device the daemon had been running was
// left held by nothing, with nothing said of it. Nothing holds the directory
// the name leads to now, and that is the refusal.
func TestRealSystemdInstallRefusesADaemonOnTheDirectoryItsLinkLedTo(t *testing.T) {
	m, daemonOn, namedNow := linked(t, "/srv/sixnet-test-install-other")
	before, beforeNamed, daemon := everything(t, daemonOn), everything(t, namedNow), mainPID(t)

	runner := &between{}
	err := m.install(t, runner)
	plainFailure(t, err)
	if !errors.Is(err, ErrDaemonElsewhere) {
		t.Fatalf("an install over a link that leads elsewhere than its daemon's directory = %v, want ErrDaemonElsewhere", err)
	}
	says(t, err, realUnit+" is running (process "+daemon+")", "its unit names "+m.opts.StateDir,
		"its daemon is on another, which that name led to when it started",
		"Nothing of the installation was written, and nothing was stopped", "`systemctl restart 6net-connector`")
	if len(runner.lines) != 0 {
		t.Errorf("the refused install ran %q", runner.lines)
	}
	if state := is(t, "active"); state != "active" {
		t.Errorf("the service is %s, and its daemon was running: %s", state, systemdSays(t))
	}
	if got := mainPID(t); got != daemon {
		t.Errorf("the daemon is process %s, and was %s before the refused install", got, daemon)
	}
	if everything(t, daemonOn) != before {
		t.Error("the state directory the daemon runs on changed")
	}
	whole(t, daemonOn, m.node)
	if everything(t, namedNow) != beforeNamed {
		t.Error("the directory the name leads to now changed")
	}
	if _, err := (&state.Store{Dir: namedNow}).LoadEnrollment(); !state.IsNoEnrollment(err) {
		t.Errorf("an enrollment was staged in the directory the name leads to now: %v", err)
	}
	m.recorded(t, "start [] "+identity)
}

// The same, with the directory the name leads to now held by another
// program: a daemon started by hand on it. Held, under a service that runs,
// was taken for the service's own daemon: the install stopped the daemon,
// which was on the other directory, found this one still held, and started
// the service on a directory it could not take. The system's lock table
// names who took the lock, and it is busy before anything is stopped.
//
// The other directory is under /run, which is a file system of its own on a
// machine with systemd: on a container's layered root the table reports
// another device for a file than the file is locked by, and names nobody.
func TestRealSystemdInstallIsBusyOnADirectoryAnotherProcessHoldsUnderARunningService(t *testing.T) {
	m, daemonOn, namedNow := linked(t, "/run/sixnet-test-install-other")
	release, err := state.Occupy(namedNow)
	if err != nil {
		t.Fatal(err)
	}
	defer release()
	named := state.Holders(namedNow)
	t.Logf("the system's lock table names %v for %s", named, namedNow)
	if len(named) == 0 {
		t.Skip("the system's lock table names nobody for a directory here (it reports another device for it than it is locked by), and the install goes by the lock alone")
	}
	before, beforeNamed, daemon := everything(t, daemonOn), everything(t, namedNow), mainPID(t)

	runner := &between{}
	err = m.install(t, runner)
	if !errors.Is(err, state.ErrBusy) {
		t.Fatalf("Install = %v, want the busy error", err)
	}
	if code, _ := exitcodes.Of(err); code != exitcodes.Temporary {
		t.Errorf("exit code %d, want %d", code, exitcodes.Temporary)
	}
	says(t, err, fmt.Sprintf("The system's lock table names process %d (", os.Getpid()), "the installed service's daemon is process "+daemon,
		"Nothing of the installation was written, and nothing was stopped", "Stop what holds the directory")
	if len(runner.lines) != 0 {
		t.Errorf("the refused install ran %q", runner.lines)
	}
	if got := mainPID(t); got != daemon {
		t.Errorf("the daemon is process %s, and was %s before the refused install", got, daemon)
	}
	if everything(t, daemonOn) != before || everything(t, namedNow) != beforeNamed {
		t.Error("a state directory changed")
	}
	whole(t, daemonOn, m.node)
	m.recorded(t, "start [] "+identity)
}

// A drop-in that sets ExecStart, under a service that is stopped: systemd
// starts the drop-in's command, on another directory, whatever the unit
// says, and there is no process to show it. An install that replaces went
// through, discarded the identity, and said the service was supervised. It
// is refused before anything is written, and goes through once the drop-in
// is gone.
func TestRealSystemdInstallRefusesADropInThatSetsExecStartUnderAStoppedService(t *testing.T) {
	m := machine(t).served(t, false)
	if out, err := exec.Command("systemctl", "stop", realUnit).CombinedOutput(); err != nil {
		t.Fatalf("systemctl stop: %v: %s", err, out)
	}
	if state := is(t, "inactive"); state != "inactive" {
		t.Fatalf("the service is %s: %s", state, systemdSays(t))
	}
	other := installTop + "/other"
	dropIn := m.unitPath + ".d/override.conf"
	write(t, dropIn, "[Service]\nExecStart=\nExecStart=/usr/local/bin/6net serve --state-dir "+other+"\n")
	t.Cleanup(func() { os.RemoveAll(filepath.Dir(dropIn)) })
	reload(t)
	unit, err := os.ReadFile(m.unitPath)
	if err != nil {
		t.Fatal(err)
	}
	before := everything(t, m.dir)

	runner := &between{}
	err = m.install(t, runner)
	plainFailure(t, err)
	if !errors.Is(err, ErrUnitDropIn) {
		t.Fatalf("an install over a drop-in that sets ExecStart = %v, want ErrUnitDropIn", err)
	}
	says(t, err, "its drop-in "+dropIn+" sets ExecStart", "Nothing was written, and nothing was stopped", "`systemctl daemon-reload`")
	if len(runner.lines) != 0 {
		t.Errorf("the refused install ran %q", runner.lines)
	}
	if got, _ := os.ReadFile(m.unitPath); string(got) != string(unit) {
		t.Error("the unit was written")
	}
	if everything(t, m.dir) != before {
		t.Error("the state directory changed")
	}
	whole(t, m.dir, m.node)
	if _, err := os.Lstat(other); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("%s was made: %v", other, err)
	}
	if state := is(t, "inactive"); state != "inactive" {
		t.Errorf("the service is %s: %s", state, systemdSays(t))
	}

	if err := os.RemoveAll(filepath.Dir(dropIn)); err != nil {
		t.Fatal(err)
	}
	reload(t)
	if err := m.install(t, &between{}); err != nil {
		t.Fatalf("the same command, with the drop-in gone: %v", err)
	}
	m.recorded(t, "start [] "+identity, "stop [] "+identityRunOn, "start [] "+enrolmentAlone)
}
