//go:build linux

package supervise

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/state"
)

// linked is a machine whose service names its state directory through a
// link, with its daemon running on the directory the link leads to, and a
// second directory, holding another device, that the link is then made to
// lead to, under otherTop. It answers the install's machine, the directory
// the daemon is on, and the one the name leads to now.
//
// Both are under /run, a file system of its own on a machine with systemd:
// on a container's layered root the system's lock table may report another
// device for a file than the one it is locked by, and then names nobody.
func linked(t *testing.T, otherTop string) (m *realInstall, daemonOn, namedNow string) {
	t.Helper()
	const (
		link = "/srv/sixnet-test-install-link"
		top  = "/run/sixnet-test-install"
	)
	for _, path := range []string{link, otherTop} {
		if _, err := os.Lstat(path); err == nil {
			t.Fatalf("%s is there already", path)
		}
	}
	m = machineAt(t, top)
	if err := os.Symlink(top, link); err != nil {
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
	return m, top + "/6net", otherTop + "/6net"
}

// A link in the unit's `--state-dir`, made to lead to another directory
// after the daemon started. The unit and the daemon's command line both name
// the link, and the daemon is on the directory it led to before. An install
// went through on what the link leads to now: it stopped the daemon,
// discarded the identity in the other directory and staged there, and
// started a daemon there, and the device the daemon had been running was
// left held by nothing, with nothing said of it. Nothing holds the directory
// the name leads to now, the system's lock table names the daemon as holding
// the other, and that is the refusal.
func TestRealSystemdInstallRefusesADaemonOnTheDirectoryItsLinkLedTo(t *testing.T) {
	m, daemonOn, namedNow := linked(t, "/run/sixnet-test-install-other")
	before, beforeNamed, daemon := everything(t, daemonOn), everything(t, namedNow), mainPID(t)
	if !tableNames(t, daemon, daemonOn) {
		t.Skipf("the system's lock table does not name the daemon (process %s) as holding %s here, and an install goes by the names", daemon, daemonOn)
	}

	runner := &between{}
	err := m.install(t, runner)
	plainFailure(t, err)
	if !errors.Is(err, ErrDaemonElsewhere) {
		t.Fatalf("an install over a link that leads elsewhere than its daemon's directory = %v, want ErrDaemonElsewhere", err)
	}
	says(t, err, realUnit+" is running (process "+daemon+")", "nothing holds "+m.opts.StateDir,
		"the system's lock table names process "+daemon+", which is that service's, as holding "+daemonOn,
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
// The process that holds it is this test, which systemd did not start for
// the service and keeps in no group of it: that is read from what the
// system says of the two processes, and is what makes it busy.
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
	says(t, err, fmt.Sprintf("The system's lock table names process %d (", os.Getpid()), "that is no process of the installed service",
		"the service's main process is "+daemon,
		"Nothing of the installation was written, and nothing was stopped",
		"Stop what holds the directory, or the service if it is the service that runs it, and run install again")
	// Where the service's daemon is, is said when the table shows it, and
	// only then.
	if shown, said := tableNames(t, daemon, daemonOn), strings.Contains(err.Error(), "The service's own daemon holds "+daemonOn+" (process "+daemon+")"); shown != said {
		t.Errorf("the table names the daemon as holding %s: %t, and the refusal says so: %t:\n%v", daemonOn, shown, said, err)
	}
	if strings.Contains(err.Error(), "on another directory") {
		t.Errorf("the refusal says the daemon is on another directory, which it was not asked:\n%v", err)
	}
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

// The state directory deleted under the daemon, and made again or not. The
// daemon still runs, on the directory that was deleted, and holds it. The
// install is refused and says so, whether or not the name leads anywhere now,
// and goes through once the service is stopped.
func TestRealSystemdInstallRefusesADaemonOnADirectoryThatWasDeleted(t *testing.T) {
	for name, again := range map[string]bool{"and made again": true, "and not made again": false} {
		t.Run(name, func(t *testing.T) {
			m := machineAt(t, "/run/sixnet-test-install").served(t, false)
			daemon := mainPID(t)
			if !tableNames(t, daemon, m.dir) {
				t.Skipf("the system's lock table does not name the daemon (process %s) as holding %s here", daemon, m.dir)
			}
			if err := os.RemoveAll(m.dir); err != nil {
				t.Fatal(err)
			}
			if again {
				if err := os.Mkdir(m.dir, 0o700); err != nil {
					t.Fatal(err)
				}
			}

			runner := &between{}
			err := m.install(t, runner)
			plainFailure(t, err)
			if !errors.Is(err, ErrDaemonElsewhere) {
				t.Fatalf("Install = %v, want ErrDaemonElsewhere", err)
			}
			t.Log(err)
			says(t, err, "nothing holds "+m.dir+",", "names process "+daemon+", which is that service's, as holding "+m.dir+" (deleted)",
				"led to the other when the daemon started", "or stop it, and run the install again")
			if strings.Contains(err.Error(), "leads to it now") {
				t.Errorf("the refusal says where the name leads now, which is not asked:\n%v", err)
			}
			if len(runner.lines) != 0 {
				t.Errorf("the refused install ran %q", runner.lines)
			}
			if got := mainPID(t); got != daemon {
				t.Errorf("the daemon is process %s, and was %s before the refused install", got, daemon)
			}
			if _, err := os.Lstat(m.dir); again != (err == nil) {
				t.Errorf("the state directory after the refused install: %v", err)
			}

			if out, err := exec.Command("systemctl", "stop", realUnit).CombinedOutput(); err != nil {
				t.Fatalf("systemctl stop: %v: %s", err, out)
			}
			if err := m.install(t, &between{}); err != nil {
				t.Fatalf("the same command, with the service stopped: %v", err)
			}
			got := loadEnrollment(t, m.dir)
			got.ExpiresAt = mintedEnrollment().ExpiresAt
			if got != mintedEnrollment() {
				t.Errorf("staged %+v", got)
			}
		})
	}
}
