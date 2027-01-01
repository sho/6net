//go:build linux

package supervise

import (
	"context"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/state"
)

// between is the runner that runs things, with the test told of each command
// before it is run and after it has been: the test changes something on the
// machine between two steps of an install, or has a step fail.
type between struct {
	Exec
	// before is given each command as one line. An error it answers is the
	// command's failure, and the command is not run.
	before func(line string) error
	// after is told of a command that was run and did not fail.
	after func(line string)
	lines []string
}

func (b *between) Run(ctx context.Context, name string, args ...string) error {
	line := strings.Join(append([]string{name}, args...), " ")
	b.lines = append(b.lines, line)
	if b.before != nil {
		if err := b.before(line); err != nil {
			return err
		}
	}
	// The state directory is about to be given (toldOfGiving), which is no
	// command.
	if name == "give" {
		return nil
	}
	if err := b.Exec.Run(ctx, name, args...); err != nil {
		return err
	}
	if b.after != nil {
		b.after(line)
	}
	return nil
}

// realInstall is a machine with the service installed by systemd's own hand and
// its daemon running on an identity, and the install with `--replace` and a
// fresh enrollment that is about to be run on it.
type realInstall struct {
	unitPath string
	dir      string
	node     state.Node
	// opts are the replacing install's, and c the supervisor's commands as
	// it runs them.
	opts Options
	c    commands
	said *strings.Builder
}

const (
	installTop  = "/srv/sixnet-test-install"
	installDir  = installTop + "/6net"
	installLogs = installTop + "/log"
	wantsLink   = "/etc/systemd/system/multi-user.target.wants/" + realUnit
)

// machine is a machine with the daemon's program in place, an identity in
// the state directory and a record for the daemon to write in, and no
// service yet. What it makes is taken away when the test ends.
func machine(t *testing.T) *realInstall { return machineAt(t, installTop) }

// machineAt is machine with the state directory and the logs under top. The
// tests that go by what the system's lock table says of the daemon have it
// under /run, a file system of its own on a machine with systemd: on a
// container's layered root the table may report another device for a file
// than the one it is locked by, and then names nobody.
func machineAt(t *testing.T, top string) *realInstall {
	t.Helper()
	installDir, installLogs := top+"/6net", top+"/log"
	unitPath := realSystemd(t)
	putProgram(t, "/usr/local/bin/6net")
	fresh(t, installDir)
	record := filepath.Dir(standInRecord)
	if _, err := os.Lstat(record); err == nil {
		t.Fatalf("%s is there already", record)
	}
	if err := os.Mkdir(record, 0o755); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		exec.Command("systemctl", "stop", realUnit).Run()
		exec.Command("umount", installDir).Run()
		exec.Command("systemctl", "unmask", realUnit).Run()
		exec.Command("systemctl", "disable", realUnit).Run()
		os.Remove(wantsLink)
		os.Remove(unitPath)
		reload(t)
		exec.Command("systemctl", "reset-failed", realUnit).Run()
		os.RemoveAll(record)
	})

	m := &realInstall{unitPath: unitPath, dir: installDir, said: &strings.Builder{}}
	m.node = exchanged(t, installDir)
	m.opts = Options{
		GOOS: "linux", StateDir: installDir, LogDir: installLogs, Interface: true, BinaryPath: "/usr/local/bin/6net",
		SourceStateDir:  filepath.Join(t.TempDir(), "nobody"),
		LookupEnv:       environment(minted(t)),
		ReplaceIdentity: true,
		Out:             m.said,
	}
	m.c = commandsOf(t, m.opts)
	return m
}

// served has the service installed and its daemon running on the identity.
// With old, the unit it runs under is not the one an install writes now: it
// sets a variable for its daemon, which the daemon's record carries, so that
// a test can tell a daemon started under the unit that was there from one
// started under the unit an install wrote.
func (m *realInstall) served(t *testing.T, old bool) *realInstall {
	t.Helper()
	plain := m.opts
	plain.LookupEnv, plain.ReplaceIdentity = environment(nil), false
	if old {
		unit, err := plain.withDefaults().unit()
		if err != nil {
			t.Fatal(err)
		}
		text, err := RenderSystemd(unit)
		if err != nil {
			t.Fatal(err)
		}
		write(t, m.unitPath, strings.Replace(text, "[Service]\n", "[Service]\nEnvironment="+standInUnit+"=old\n", 1))
		reload(t)
		if out, err := exec.Command("systemctl", "enable", "--now", realUnit).CombinedOutput(); err != nil {
			t.Fatalf("systemctl enable --now: %v: %s", err, out)
		}
	} else if err := Install(t.Context(), plain, Exec{Stderr: m.said}); err != nil {
		t.Fatalf("the install that came first: %v\n%s", err, m.said)
	}
	// Its daemon writes that it started once it holds the directory.
	m.record(t, 1)
	m.said.Reset()
	return m
}

// record waits for the daemon's record to have n lines, and answers them.
func (m *realInstall) record(t *testing.T, n int) []string {
	t.Helper()
	var lines []string
	for i := 0; i < 600; i++ {
		text, _ := os.ReadFile(standInRecord)
		lines = strings.Split(strings.TrimSuffix(string(text), "\n"), "\n")
		if len(text) > 0 && len(lines) >= n {
			return lines
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatalf("the daemon's record has %d lines, and %d were waited for:\n%s\n%s", len(lines), n, strings.Join(lines, "\n"), systemdSays(t))
	return nil
}

// recorded fails unless the daemon's record is these lines and no others.
func (m *realInstall) recorded(t *testing.T, want ...string) {
	t.Helper()
	got := m.record(t, len(want))
	t.Logf("the daemon's record:\n\t%s", strings.Join(got, "\n\t"))
	if strings.Join(got, "\n") != strings.Join(want, "\n") {
		t.Errorf("the daemon's record is not\n\t%s", strings.Join(want, "\n\t"))
	}
}

// install runs the replacing install, and says in the log what it printed
// and what it answered.
func (m *realInstall) install(t *testing.T, runner *between) error {
	t.Helper()
	runner.Exec = Exec{Stderr: m.said}
	opts := m.opts
	opts.handing = toldOfGiving
	err := Install(t.Context(), opts, runner)
	t.Logf("install ran:\n\t%s", strings.Join(runner.lines, "\n\t"))
	if m.said.Len() > 0 {
		t.Logf("install said:\n%s", m.said)
	}
	m.said.Reset()
	if err != nil {
		code, typed := exitcodes.Of(err)
		t.Logf("install answered (exit code typed: %t, %d): %v", typed, code, err)
	}
	return err
}

// plainFailure fails unless the error carries no exit code of its own, which
// both binaries end on as 1: a failure somebody has to look at, and not one
// to run again unattended.
func plainFailure(t *testing.T, err error) {
	t.Helper()
	if code, typed := exitcodes.Of(err); typed {
		t.Errorf("the error carries exit code %d, want a plain failure", code)
	}
	if errors.Is(err, state.ErrBusy) {
		t.Error("the error is the busy error")
	}
}

// masked takes the unit away and masks the service, as an operator who does
// not want it started does. Nothing starts a masked service.
func (m *realInstall) masked(t *testing.T) {
	t.Helper()
	if err := os.Remove(m.unitPath); err != nil {
		t.Fatal(err)
	}
	if out, err := exec.Command("systemctl", "mask", realUnit).CombinedOutput(); err != nil {
		t.Fatalf("systemctl mask: %v: %s", err, out)
	}
}

const (
	identity       = "node.json status.json tailscale"
	identityRunOn  = "node.json status.json tailscale witness"
	enrolmentAlone = "enrollment.json witness"
)

// With `--replace` and a daemon running: the daemon is stopped while the
// identity is whole under it, and the daemon that is started finds the
// enrollment and nothing of the old node. Before this order the daemon ran
// while its identity was removed, and was restarted after.
func TestRealSystemdInstallReplacesUnderAStoppedDaemon(t *testing.T) {
	m := machine(t).served(t, false)
	runner := &between{}
	var heldAtHandOver, freeAtStart bool
	given := 0
	runner.before = func(line string) error {
		switch {
		case strings.HasPrefix(line, "give "):
			if given++; given == 2 {
				heldAtHandOver = !free(t, m.dir)
			}
		case line == m.c.start:
			// The daemon takes the directory a moment after systemd starts
			// it, so whether it would have found it held is looked at here.
			freeAtStart = free(t, m.dir)
		}
		return nil
	}
	said := &strings.Builder{}
	m.opts.Out = said
	if err := m.install(t, runner); err != nil {
		t.Fatalf("Install --replace: %v", err)
	}
	t.Logf("install printed:\n%s", said)

	m.recorded(t, "start [] "+identity, "stop [] "+identityRunOn, "start [] "+enrolmentAlone)
	if state := is(t, "active"); state != "active" {
		t.Errorf("the service is %s: %s", state, systemdSays(t))
	}
	want := []string{"give root " + installDir, "systemctl daemon-reload", m.c.stop,
		"give root " + installDir, m.c.start}
	if strings.Join(runner.lines, "\n") != strings.Join(want, "\n") {
		t.Errorf("install ran\n\t%s\nwant\n\t%s", strings.Join(runner.lines, "\n\t"), strings.Join(want, "\n\t"))
	}
	if !heldAtHandOver {
		t.Error("the directory was not held while it was changed")
	}
	if !freeAtStart {
		t.Error("the directory was still held when the service was started: its daemon would have ended busy")
	}
	if _, err := (&state.Store{Dir: m.dir}).LoadNode(); !state.IsNotEnrolled(err) {
		t.Errorf("the old identity: %v", err)
	}
	got := loadEnrollment(t, m.dir)
	got.ExpiresAt = mintedEnrollment().ExpiresAt
	if got != mintedEnrollment() {
		t.Errorf("staged %+v", got)
	}
	for _, line := range []string{"ran " + m.c.stop, "ran " + m.c.start, "discarded node node_01",
		"stopped io.6net.connector before anything in " + installDir + " was changed and started it after"} {
		if !strings.Contains(said.String(), line) {
			t.Errorf("the summary has no %q", line)
		}
	}
}

// A stop that returned is not a directory that is free. Something else has
// it by the time the install comes to take it: the install ends busy, with
// nothing discarded, and starts the service again. The daemon ends busy too,
// as it does, until the directory is let go.
func TestRealSystemdInstallIsBusyWhenTheStopDoesNotFreeTheDirectory(t *testing.T) {
	m := machine(t).served(t, false)
	before := everything(t, m.dir)
	var release func()
	runner := &between{after: func(line string) {
		if line == m.c.stop {
			var err error
			if release, err = state.Occupy(m.dir); err != nil {
				t.Fatalf("taking the directory after the stop: %v", err)
			}
		}
	}}
	err := m.install(t, runner)
	if release == nil {
		t.Fatalf("the service was never stopped: %v", err)
	}
	defer release()
	if !errors.Is(err, state.ErrBusy) {
		t.Fatalf("Install = %v, want the busy error", err)
	}
	if code, _ := exitcodes.Of(err); code != exitcodes.Temporary {
		t.Errorf("exit code %d, want %d", code, exitcodes.Temporary)
	}
	says(t, err, "It is not the installed service, which had been stopped by then",
		"Nothing in "+installDir+" was changed: the identity of node node_01 is whole",
		"which this install had stopped, was told to start again. Its daemon cannot take the directory while that program holds it: it ends, and the supervisor starts it again, until the directory is free",
		"Run install again once the directory is free")
	if strings.Contains(err.Error(), "was started again on") {
		t.Errorf("the refusal says the service is back on something, and its daemon cannot take the directory:\n%v", err)
	}
	if last := runner.lines[len(runner.lines)-1]; last != m.c.resume {
		t.Errorf("the last command was %q, want %q", last, m.c.resume)
	}
	if everything(t, m.dir) != before {
		t.Error("the state directory changed")
	}
	whole(t, m.dir, m.node)

	// The daemon the install started finds the directory held, and ends
	// busy: systemd starts it again, until the holder lets go.
	lines := m.record(t, 3)
	if lines[2] != "busy [] "+identityRunOn {
		t.Errorf("after the refusal the daemon recorded %q", lines[2:])
	}
	release()
	for i := 0; i < 600 && !strings.HasPrefix(lines[len(lines)-1], "start "); i++ {
		time.Sleep(20 * time.Millisecond)
		lines = m.record(t, 3)
	}
	t.Logf("the daemon's record:\n\t%s", strings.Join(lines, "\n\t"))
	if last := lines[len(lines)-1]; last != "start [] "+identityRunOn {
		t.Errorf("the daemon that came up in the end recorded %q", last)
	}
	for _, line := range lines[2 : len(lines)-1] {
		if line != "busy [] "+identityRunOn {
			t.Errorf("while the directory was held the daemon recorded %q", line)
		}
	}
	whole(t, m.dir, m.node)
}

// The restart after a refusal can fail too. That is said, with the command
// to start the service, and the error is no longer the busy one: somebody
// has to look. The identity is whole on disk.
func TestRealSystemdInstallSaysWhenTheServiceCouldNotBeStartedAgain(t *testing.T) {
	m := machine(t).served(t, false)
	before := everything(t, m.dir)
	var release func()
	runner := &between{after: func(line string) {
		if line == m.c.stop {
			var err error
			if release, err = state.Occupy(m.dir); err != nil {
				t.Fatalf("taking the directory after the stop: %v", err)
			}
			m.masked(t)
		}
	}}
	err := m.install(t, runner)
	if release == nil {
		t.Fatalf("the service was never stopped: %v", err)
	}
	release()
	plainFailure(t, err)
	says(t, err, "the state directory is in use by another 6net program",
		"Nothing in "+installDir+" was changed: the identity of node node_01 is whole",
		"io.6net.connector was stopped by this install and could not be started again: "+m.c.resume,
		"Start it with `"+m.c.resume+"`")
	if everything(t, m.dir) != before {
		t.Error("the state directory changed")
	}
	whole(t, m.dir, m.node)
	if state := is(t, "inactive"); state != "inactive" {
		t.Errorf("the service is %s: %s", state, systemdSays(t))
	}
	m.recorded(t, "start [] "+identity, "stop [] "+identityRunOn)
}

// The enrollment runs out of life while the daemon is being stopped: nothing
// is discarded for it, and the service is started again on the identity it
// had. The daemon that is started again runs under the unit this install
// wrote, and not the one it was stopped under.
func TestRealSystemdInstallDiscardsNothingForAnEnrollmentThatRanOutDuringTheStop(t *testing.T) {
	m := machine(t).served(t, true)
	before := everything(t, m.dir)
	stoppedAt := false
	m.opts.Now = func() time.Time {
		if stoppedAt {
			return time.Now().Add(9*time.Minute + 30*time.Second)
		}
		return time.Now()
	}
	runner := &between{after: func(line string) {
		if line == m.c.stop {
			stoppedAt = true
		}
	}}
	err := m.install(t, runner)
	plainFailure(t, err)
	says(t, err, "the enrollment from the OVERLAY_* environment runs out at", "which is less than 1m0s from now",
		"Nothing in "+installDir+" was changed: the identity of node node_01 is whole",
		"which this install had stopped, was started again on the identity it had",
		"What this install wrote before that is left in place: the unit at "+m.unitPath+". The daemon was started after that, and runs as they say.")
	m.recorded(t, "start [old] "+identity, "stop [old] "+identityRunOn, "start [] "+identityRunOn)
	if everything(t, m.dir) != before {
		t.Error("the state directory changed")
	}
	whole(t, m.dir, m.node)
}

// The stop itself is refused. The old daemon runs on, under a unit file that
// this install has written anew and systemd has read. A restart then starts
// the daemon as the new unit says, on the identity it had: the unit is what
// the operator asked to have installed, and the identity is not in it.
func TestRealSystemdInstallLeavesTheOldDaemonUnderTheNewUnitWhenTheStopIsRefused(t *testing.T) {
	m := machine(t).served(t, true)
	before := everything(t, m.dir)
	runner := &between{before: func(line string) error {
		if line == m.c.stop {
			return errors.New("the test's refusal of the stop")
		}
		return nil
	}}
	err := m.install(t, runner)
	plainFailure(t, err)
	says(t, err, "stopping io.6net.connector, which is done before anything in "+installDir+" is changed: the test's refusal of the stop",
		"Nothing in "+installDir+" was changed: the identity of node node_01 is whole",
		"was told to start again, in case the stop had ended its daemon",
		"A daemon that is still running was started from what was there before, and takes them up the next time it is started.")
	if everything(t, m.dir) != before {
		t.Error("the state directory changed")
	}
	// The daemon was never stopped, and systemd has the unit just written.
	m.recorded(t, "start [old] "+identity)
	if unit, err := os.ReadFile(m.unitPath); err != nil || strings.Contains(string(unit), standInUnit) {
		t.Errorf("the unit on disk is not the one this install writes: %v", err)
	}
	if out, _ := exec.Command("systemctl", "show", "-p", "NeedDaemonReload", realUnit).Output(); strings.TrimSpace(string(out)) != "NeedDaemonReload=no" {
		t.Errorf("systemd has not read the unit just written: %s", out)
	}

	if out, err := exec.Command("systemctl", "restart", realUnit).CombinedOutput(); err != nil {
		t.Fatalf("systemctl restart: %v: %s", err, out)
	}
	m.recorded(t, "start [old] "+identity, "stop [old] "+identityRunOn, "start [] "+identityRunOn)
	whole(t, m.dir, m.node)
}

// The discard is refused at the first thing it would remove: the directory
// is read-only by the time the daemon has stopped. Nothing is gone, and the
// service is started again on the identity it had.
func TestRealSystemdInstallStartsTheServiceAgainWhenTheDiscardIsRefused(t *testing.T) {
	m := machine(t).served(t, false)
	before := everything(t, m.dir)
	runner := &between{after: func(line string) {
		if line == m.c.stop {
			for _, argv := range [][]string{{"mount", "--bind", m.dir, m.dir}, {"mount", "-o", "remount,ro,bind", m.dir}} {
				if out, err := exec.Command(argv[0], argv[1:]...).CombinedOutput(); err != nil {
					t.Fatalf("%v: %v: %s", argv, err, out)
				}
			}
		}
	}}
	err := m.install(t, runner)
	plainFailure(t, err)
	says(t, err, "discarding the identity in "+installDir, "read-only file system",
		"Nothing in "+installDir+" was changed: the identity of node node_01 is whole",
		"which this install had stopped, was started again on the identity it had",
		"Run install again once the directory can be written")
	m.recorded(t, "start [] "+identity, "stop [] "+identityRunOn, "start [] "+identityRunOn)
	if state := is(t, "active"); state != "active" {
		t.Errorf("the service is %s: %s", state, systemdSays(t))
	}
	if everything(t, m.dir) != before {
		t.Error("the state directory changed")
	}
	whole(t, m.dir, m.node)
}

// Staging fails after the discard: the identity is gone and nothing is in
// its place, so the service is left stopped and the error says the
// enrollment is still where it came from. The same command again, with what
// was in the way gone, stages it and starts the daemon.
func TestRealSystemdInstallIsFinishedByTheSameCommandWhenStagingFailed(t *testing.T) {
	m := machine(t).served(t, false)
	inTheWay := filepath.Join(m.dir, "enrollment.json")
	runner := &between{}
	// A directory where the enrollment goes, once the directory was looked at
	// for the last time: nothing is renamed over it.
	beforeDiscard = func() {
		if err := os.MkdirAll(filepath.Join(inTheWay, "x"), 0o700); err != nil {
			t.Fatal(err)
		}
	}
	t.Cleanup(func() { beforeDiscard = nil })
	err := m.install(t, runner)
	beforeDiscard = nil
	plainFailure(t, err)
	says(t, err, "staging the enrollment in "+installDir, "The identity of node node_01 has been discarded and nothing is staged in its place",
		"io.6net.connector is left stopped", "still where it came from, the OVERLAY_* environment, alive until",
		"run the same command again before then. After that a new enrollment is needed")
	for _, line := range runner.lines {
		if line == m.c.start || line == m.c.resume {
			t.Errorf("the service was started with nothing to come up on: %q", line)
		}
	}
	if state := is(t, "inactive"); state != "inactive" {
		t.Errorf("the service is %s: %s", state, systemdSays(t))
	}
	if _, err := (&state.Store{Dir: m.dir}).LoadNode(); !state.IsNotEnrolled(err) {
		t.Errorf("the identity: %v", err)
	}
	if !free(t, m.dir) {
		t.Error("the directory is still held after the install ended")
	}
	m.recorded(t, "start [] "+identity, "stop [] "+identityRunOn)

	if err := os.RemoveAll(inTheWay); err != nil {
		t.Fatal(err)
	}
	if err := m.install(t, &between{}); err != nil {
		t.Fatalf("the same command again: %v", err)
	}
	m.recorded(t, "start [] "+identity, "stop [] "+identityRunOn, "start [] "+enrolmentAlone)
	if state := is(t, "active"); state != "active" {
		t.Errorf("the service is %s: %s", state, systemdSays(t))
	}
}

// The start is refused: the service was masked while the install ran. The
// identity is discarded and the enrollment staged by then, nothing is
// running, and the error says so. An install over the mask is refused
// before it writes anything. Unmasked, a plain install starts the daemon on
// what is staged.
func TestRealSystemdInstallIsFinishedByTheNextInstallWhenTheStartWasRefused(t *testing.T) {
	m := machine(t).served(t, false)
	runner := &between{before: func(line string) error {
		if line == m.c.start {
			m.masked(t)
		}
		return nil
	}}
	err := m.install(t, runner)
	plainFailure(t, err)
	says(t, err, "starting io.6net.connector: "+m.c.start,
		"The enrollment is staged in "+installDir+" and the identity of node node_01 has been discarded, and nothing is running",
		"Run install again before the enrollment runs out at")
	if state := is(t, "inactive"); state != "inactive" {
		t.Errorf("the service is %s: %s", state, systemdSays(t))
	}
	staged := loadEnrollment(t, m.dir)
	m.recorded(t, "start [] "+identity, "stop [] "+identityRunOn)

	// A person who runs a plain install to mend it: nothing in the
	// environment, and the identity not to be replaced.
	m.opts.LookupEnv, m.opts.ReplaceIdentity = environment(nil), false

	// While the service is still masked that install is refused before it
	// writes anything, and says what unmasks it. The mask is systemd's own
	// (`systemctl mask`): a link to /dev/null, which is still one after.
	masked := &between{}
	err = m.install(t, masked)
	plainFailure(t, err)
	if !errors.Is(err, ErrUnitMasked) {
		t.Fatalf("an install over the masked unit = %v, want ErrUnitMasked", err)
	}
	says(t, err, "the unit is masked", m.unitPath, "Nothing was written", "`systemctl unmask "+realUnit+"`")
	if len(masked.lines) != 0 {
		t.Errorf("the refused install ran %q", masked.lines)
	}
	if to, err := os.Readlink(m.unitPath); err != nil || to != os.DevNull {
		t.Errorf("the mask after the refused install: a link to %q, %v", to, err)
	}
	if null, err := os.Stat(os.DevNull); err != nil || null.Mode()&os.ModeCharDevice == 0 || null.Size() != 0 {
		t.Errorf("%s after the refused install: %v, %v", os.DevNull, null, err)
	}
	if got := loadEnrollment(t, m.dir); got != staged {
		t.Errorf("the refused install changed what was staged: %+v, was %+v", got, staged)
	}
	m.recorded(t, "start [] "+identity, "stop [] "+identityRunOn)

	if out, err := exec.Command("systemctl", "unmask", realUnit).CombinedOutput(); err != nil {
		t.Fatalf("systemctl unmask: %v: %s", err, out)
	}
	if err := m.install(t, &between{}); err != nil {
		t.Fatalf("the next install: %v", err)
	}
	m.recorded(t, "start [] "+identity, "stop [] "+identityRunOn, "start [] "+enrolmentAlone)
	if got := loadEnrollment(t, m.dir); got != staged {
		t.Errorf("the next install changed what was staged: %+v, was %+v", got, staged)
	}
}

// A first install on a machine where a daemon is run by hand, with no
// service: the directory is held, and the install ends busy before it writes
// anything, so that trying again changes nothing under that daemon. With the
// daemon gone, the same command installs the service on the enrollment.
func TestRealSystemdInstallIsBusyOnADirectoryADaemonRunByHandHolds(t *testing.T) {
	m := machine(t)
	before := everything(t, m.dir)
	release, err := state.Occupy(m.dir)
	if err != nil {
		t.Fatal(err)
	}
	defer release()

	runner := &between{}
	err = m.install(t, runner)
	if !errors.Is(err, state.ErrBusy) {
		t.Fatalf("Install = %v, want the busy error", err)
	}
	if code, _ := exitcodes.Of(err); code != exitcodes.Temporary {
		t.Errorf("exit code %d, want %d", code, exitcodes.Temporary)
	}
	says(t, err, "It is not the installed service, which has no process running",
		"Nothing of the installation was written, and nothing was stopped", "Run install again once the directory is free")
	if len(runner.lines) != 0 {
		t.Errorf("the install ran %q", runner.lines)
	}
	if _, err := os.Lstat(m.unitPath); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("the unit was written: %v", err)
	}
	if everything(t, m.dir) != before {
		t.Error("the state directory changed")
	}
	whole(t, m.dir, m.node)
	if _, err := os.Lstat(wantsLink); err == nil {
		t.Error("the service was enabled")
	}
	if state := is(t, "inactive"); state != "inactive" {
		t.Errorf("the service is %s: %s", state, systemdSays(t))
	}

	release()
	if err := m.install(t, &between{}); err != nil {
		t.Fatalf("the same command, with the directory free: %v", err)
	}
	m.recorded(t, "start [] enrollment.json")
}

// loadState is what systemd has the unit as.
func loadState(t *testing.T) string {
	t.Helper()
	out, err := exec.Command("systemctl", "show", "--no-pager", "-p", "LoadState", "--", realUnit).Output()
	if err != nil {
		t.Fatalf("systemctl show: %v", err)
	}
	return strings.TrimPrefix(strings.TrimSpace(string(out)), "LoadState=")
}

// mainPID is the process systemd has as the service's daemon, "0" for none.
func mainPID(t *testing.T) string {
	t.Helper()
	out, err := exec.Command("systemctl", "show", "--no-pager", "-p", "MainPID", "--", realUnit).Output()
	if err != nil {
		t.Fatalf("systemctl show: %v", err)
	}
	return strings.TrimPrefix(strings.TrimSpace(string(out)), "MainPID=")
}

// A mask is wherever systemd finds one. With the unit's own file whole and
// its daemon running, a mask in the directory systemd reads before
// /etc/systemd/system used to go unseen: the daemon was stopped, the
// identity discarded, the enrollment staged, and the start refused.
//
// The files are read for it, and systemd is not taken at its word. With no
// reload, systemd still has the unit as loaded: the mask is on disk and
// not in what it answers, and an install that asked it alone went on, to
// have its own daemon-reload apply the mask once the identity was gone. So
// the install is refused the same with systemd told and not told. With the
// mask taken away as the refusal says, the same command goes through.
func TestRealSystemdInstallRefusesAMaskInSystemControlUnderARunningDaemon(t *testing.T) {
	for name, reloaded := range map[string]bool{"systemd told to read it": true, "systemd not told": false} {
		t.Run(name, func(t *testing.T) {
			unmake := ifMadeHere(controlDir)
			m := machine(t).served(t, false)
			mask := filepath.Join(controlDir, realUnit)
			t.Cleanup(func() { os.Remove(mask); unmake(); exec.Command("systemctl", "daemon-reload").Run() })
			if err := os.MkdirAll(controlDir, 0o755); err != nil {
				t.Fatal(err)
			}
			if err := os.Symlink(os.DevNull, mask); err != nil {
				t.Fatal(err)
			}
			want := "loaded"
			if reloaded {
				reload(t)
				want = "masked"
			}
			if got := loadState(t); got != want {
				t.Fatalf("systemd has the unit as %q, and %q is what this case is about", got, want)
			}
			unit, err := os.ReadFile(m.unitPath)
			if err != nil {
				t.Fatal(err)
			}
			before, daemon := everything(t, m.dir), mainPID(t)

			runner := &between{}
			err = m.install(t, runner)
			plainFailure(t, err)
			if !errors.Is(err, ErrUnitMasked) {
				t.Fatalf("an install under a mask in %s = %v, want ErrUnitMasked", controlDir, err)
			}
			says(t, err, mask+" is a link to /dev/null, and it is the first file by that name systemd finds", "Nothing was written, and nothing was stopped",
				"remove "+mask+" and run `systemctl daemon-reload`")
			if len(runner.lines) != 0 {
				t.Errorf("the refused install ran %q", runner.lines)
			}
			if got, err := os.ReadFile(m.unitPath); err != nil || string(got) != string(unit) {
				t.Errorf("the unit after the refused install: %v", err)
			}
			if state := is(t, "active"); state != "active" {
				t.Errorf("the service is %s, and its daemon was running: %s", state, systemdSays(t))
			}
			if got := mainPID(t); got != daemon {
				t.Errorf("the daemon is process %s, and was %s before the refused install", got, daemon)
			}
			if everything(t, m.dir) != before {
				t.Error("the state directory changed")
			}
			whole(t, m.dir, m.node)
			m.recorded(t, "start [] "+identity)

			// As the refusal says.
			if err := os.Remove(mask); err != nil {
				t.Fatal(err)
			}
			reload(t)
			if err := m.install(t, &between{}); err != nil {
				t.Fatalf("the same command with the mask taken away: %v", err)
			}
			m.recorded(t, "start [] "+identity, "stop [] "+identityRunOn, "start [] "+enrolmentAlone)
		})
	}
}

// A link that leads nowhere at the unit's name, in a directory systemd reads
// before /etc, was passed over as no unit at all. An install with an
// identity to discard went its whole way over one: the daemon stopped, the
// identity discarded, the enrollment staged, and `enable --now` refused
// (`Unit file 6net-connector.service does not exist` from systemd 252,
// `Failed to lookup unit file state: Invalid argument` from 239), with
// nothing running, and the same again from the next install. Whether or not
// systemd was told to read its units, and with or without a unit in /etc.
//
// It is refused before anything is run, the refusal names the link, and the
// same command goes through once the link is gone.
func TestRealSystemdInstallRefusesALinkThatLeadsNowhereAtTheUnitsName(t *testing.T) {
	const target = "/srv/sixnet-test-units/no-such-unit"
	plant := func(t *testing.T) string {
		t.Helper()
		unmake := ifMadeHere(controlDir)
		link := filepath.Join(controlDir, realUnit)
		t.Cleanup(func() { os.Remove(link); unmake(); exec.Command("systemctl", "daemon-reload").Run() })
		if err := os.MkdirAll(controlDir, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink(target, link); err != nil {
			t.Fatal(err)
		}
		return link
	}
	refused := func(t *testing.T, err error, link string, runner *between) {
		t.Helper()
		plainFailure(t, err)
		if !errors.Is(err, ErrUnitLeadsNowhere) || errors.Is(err, ErrUnitMasked) {
			t.Fatalf("an install under a link to nothing in %s = %v, want ErrUnitLeadsNowhere", controlDir, err)
		}
		says(t, err, link+` is a link to "`+target+`", and nothing is there`, "Nothing was written, and nothing was stopped",
			"Remove "+link+" and run `systemctl daemon-reload`, then run the install again")
		if len(runner.lines) != 0 {
			t.Errorf("the refused install ran %q", runner.lines)
		}
		if got, err := os.Readlink(link); err != nil || got != target {
			t.Errorf("the link after the refused install: %q, %v", got, err)
		}
		if _, err := os.Lstat(target); !errors.Is(err, os.ErrNotExist) {
			t.Errorf("something was put where the link leads: %v", err)
		}
	}
	for name, reloaded := range map[string]bool{"under a running daemon, systemd told to read it": true, "under a running daemon, systemd not told": false} {
		t.Run(name, func(t *testing.T) {
			m := machine(t).served(t, false)
			link := plant(t)
			if reloaded {
				reload(t)
			}
			// 239 passes over the link and has the unit in /etc; 252 and
			// 257 have no unit by the name once they have read the link.
			state := loadState(t)
			if state != "loaded" && !(reloaded && state == "not-found") {
				t.Fatalf("systemd has the unit as %q, and this case is about one it has as loaded, or as not found once it has read the link", state)
			}
			t.Logf("systemd has the unit as %q", state)
			unit, err := os.ReadFile(m.unitPath)
			if err != nil {
				t.Fatal(err)
			}
			before, daemon := everything(t, m.dir), mainPID(t)

			runner := &between{}
			refused(t, m.install(t, runner), link, runner)
			if got, err := os.ReadFile(m.unitPath); err != nil || string(got) != string(unit) {
				t.Errorf("the unit after the refused install: %v", err)
			}
			if state := is(t, "active"); state != "active" {
				t.Errorf("the service is %s, and its daemon was running: %s", state, systemdSays(t))
			}
			if got := mainPID(t); got != daemon {
				t.Errorf("the daemon is process %s, and was %s before the refused install", got, daemon)
			}
			if everything(t, m.dir) != before {
				t.Error("the state directory changed")
			}
			whole(t, m.dir, m.node)
			m.recorded(t, "start [] "+identity)

			// As the refusal says.
			if err := os.Remove(link); err != nil {
				t.Fatal(err)
			}
			reload(t)
			if err := m.install(t, &between{}); err != nil {
				t.Fatalf("the same command with the link taken away: %v", err)
			}
			m.recorded(t, "start [] "+identity, "stop [] "+identityRunOn, "start [] "+enrolmentAlone)
		})
	}
	t.Run("a first install, with no unit in /etc", func(t *testing.T) {
		m := machine(t)
		link := plant(t)
		reload(t)
		t.Logf("systemd has the unit as %q", loadState(t))
		before := everything(t, m.dir)

		runner := &between{}
		refused(t, m.install(t, runner), link, runner)
		if _, err := os.Lstat(m.unitPath); !errors.Is(err, os.ErrNotExist) {
			t.Errorf("the unit was written: %v", err)
		}
		if everything(t, m.dir) != before {
			t.Error("the state directory changed")
		}
		whole(t, m.dir, m.node)

		if err := os.Remove(link); err != nil {
			t.Fatal(err)
		}
		reload(t)
		if err := m.install(t, &between{}); err != nil {
			t.Fatalf("the same command with the link taken away: %v", err)
		}
		m.recorded(t, "start [] enrollment.json")
	})
}

// A mask made for this boot (`systemctl mask --runtime`) is in /run, and a
// first install has no file in /etc to read: the unit it wrote there would
// outrank the mask, and the service somebody masked would run. It is the
// first file by the unit's name, and the install is refused with nothing
// written.
func TestRealSystemdInstallRefusesAMaskMadeForThisBoot(t *testing.T) {
	m := machine(t)
	mask := "/run/systemd/system/" + realUnit
	t.Cleanup(func() { os.Remove(mask); exec.Command("systemctl", "daemon-reload").Run() })
	if out, err := exec.Command("systemctl", "mask", "--runtime", realUnit).CombinedOutput(); err != nil {
		t.Fatalf("systemctl mask --runtime: %v: %s", err, out)
	}
	if got := loadState(t); got != "masked" {
		t.Fatalf("systemd has the unit as %q: the test set up no mask", got)
	}
	before := everything(t, m.dir)

	runner := &between{}
	err := m.install(t, runner)
	plainFailure(t, err)
	if !errors.Is(err, ErrUnitMasked) {
		t.Fatalf("an install under a mask in /run = %v, want ErrUnitMasked", err)
	}
	says(t, err, mask+" is a link to /dev/null, and it is the first file by that name systemd finds", "Nothing was written, and nothing was stopped",
		"remove "+mask+" and run `systemctl daemon-reload`")
	if len(runner.lines) != 0 {
		t.Errorf("the refused install ran %q", runner.lines)
	}
	if _, err := os.Lstat(m.unitPath); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("the unit was written: %v", err)
	}
	if everything(t, m.dir) != before {
		t.Error("the state directory changed")
	}
	whole(t, m.dir, m.node)

	if err := os.Remove(mask); err != nil {
		t.Fatal(err)
	}
	reload(t)
	if err := m.install(t, &between{}); err != nil {
		t.Fatalf("the same command with the mask taken away: %v", err)
	}
	m.recorded(t, "start [] enrollment.json")
}

// A unit file that is empty is a mask to systemd, as a link to /dev/null
// is. An install over one used to write the unit and start the service
// somebody had masked. It is refused, the file is left empty, and
// `systemctl unmask`, which the refusal names, takes it away.
func TestRealSystemdInstallRefusesAnEmptyUnitFile(t *testing.T) {
	m := machine(t)
	write(t, m.unitPath, "")
	reload(t)
	if got := loadState(t); got != "masked" {
		t.Fatalf("systemd has the unit as %q: the test set up no mask", got)
	}
	before := everything(t, m.dir)

	runner := &between{}
	err := m.install(t, runner)
	plainFailure(t, err)
	if !errors.Is(err, ErrUnitMasked) {
		t.Fatalf("an install over an empty unit file = %v, want ErrUnitMasked", err)
	}
	says(t, err, m.unitPath+" is an empty file, which tells systemd never to start "+realUnit, "Nothing was written, and nothing was stopped",
		"`systemctl unmask "+realUnit+"` unmasks it")
	if len(runner.lines) != 0 {
		t.Errorf("the refused install ran %q", runner.lines)
	}
	if text, err := os.ReadFile(m.unitPath); err != nil || len(text) != 0 {
		t.Errorf("the empty unit file after the refused install: %q, %v", text, err)
	}
	if everything(t, m.dir) != before {
		t.Error("the state directory changed")
	}
	whole(t, m.dir, m.node)

	if out, err := exec.Command("systemctl", "unmask", realUnit).CombinedOutput(); err != nil {
		t.Fatalf("systemctl unmask: %v: %s", err, out)
	}
	if err := m.install(t, &between{}); err != nil {
		t.Fatalf("the same command once unmasked: %v", err)
	}
	m.recorded(t, "start [] enrollment.json")
}

// The unit's own file emptied under its running daemon, with systemd told
// nothing: it still has the unit as loaded, and an install that asked it
// alone wrote the unit over the mask. The file is read, the install is
// refused, the file is left empty, and the daemon runs on.
func TestRealSystemdInstallRefusesAUnitFileEmptiedUnderARunningDaemon(t *testing.T) {
	m := machine(t).served(t, false)
	unit, err := os.ReadFile(m.unitPath)
	if err != nil {
		t.Fatal(err)
	}
	// Put back before the machine is taken down, so that it is taken down
	// as any other.
	t.Cleanup(func() { os.WriteFile(m.unitPath, unit, 0o644) })
	write(t, m.unitPath, "")
	if got := loadState(t); got != "loaded" {
		t.Fatalf("systemd has the unit as %q, and this case is one it still has as loaded", got)
	}
	before, daemon := everything(t, m.dir), mainPID(t)

	runner := &between{}
	err = m.install(t, runner)
	plainFailure(t, err)
	if !errors.Is(err, ErrUnitMasked) {
		t.Fatalf("an install over a unit file emptied under its daemon = %v, want ErrUnitMasked", err)
	}
	says(t, err, m.unitPath+" is an empty file, which tells systemd never to start "+realUnit, "Nothing was written, and nothing was stopped")
	if len(runner.lines) != 0 {
		t.Errorf("the refused install ran %q", runner.lines)
	}
	if text, err := os.ReadFile(m.unitPath); err != nil || len(text) != 0 {
		t.Errorf("the empty unit file after the refused install: %q, %v", text, err)
	}
	if state := is(t, "active"); state != "active" {
		t.Errorf("the service is %s, and its daemon was running: %s", state, systemdSays(t))
	}
	if got := mainPID(t); got != daemon {
		t.Errorf("the daemon is process %s, and was %s before the refused install", got, daemon)
	}
	if everything(t, m.dir) != before {
		t.Error("the state directory changed")
	}
	whole(t, m.dir, m.node)
	m.recorded(t, "start [] "+identity)
}

// A unit that does not read back as one this program wrote, with one word
// more in its ExecStart, whose daemon runs on one directory, and an install
// given another: it used to end well, with that daemon stopped, the unit
// written over for the other directory, and the identity held by nothing.
// The unit's text names its directory, which is not the one given, and the
// install is refused with the daemon running on.
func TestRealSystemdInstallRefusesAUnitByHandThatRunsAnotherDirectory(t *testing.T) {
	m := machine(t).served(t, false)
	text, err := os.ReadFile(m.unitPath)
	if err != nil {
		t.Fatal(err)
	}
	command := "serve --state-dir " + installDir + " --interface"
	byHand := strings.Replace(string(text), command+"\n", command+" one-word-more\n", 1)
	if byHand == string(text) {
		t.Fatalf("the unit has no %q to add a word to:\n%s", command, text)
	}
	write(t, m.unitPath, byHand)
	reload(t)
	if out, err := exec.Command("systemctl", "restart", realUnit).CombinedOutput(); err != nil {
		t.Fatalf("systemctl restart: %v: %s", err, out)
	}
	m.recorded(t, "start [] "+identity, "stop [] "+identityRunOn, "start [] "+identityRunOn)
	before, daemon := everything(t, m.dir), mainPID(t)

	other := installTop + "/other"
	m.opts.StateDir = other
	runner := &between{}
	err = m.install(t, runner)
	plainFailure(t, err)
	if !errors.Is(err, ErrUnitElsewhere) {
		t.Fatalf("an install given %s over a unit by hand that runs %s = %v, want ErrUnitElsewhere", other, installDir, err)
	}
	says(t, err, m.unitPath+" runs the daemon on "+installDir, "this install was given "+other, "Nothing was written, and nothing was stopped")
	if len(runner.lines) != 0 {
		t.Errorf("the refused install ran %q", runner.lines)
	}
	if got, err := os.ReadFile(m.unitPath); err != nil || string(got) != byHand {
		t.Errorf("the unit after the refused install: %v\n%s", err, got)
	}
	if _, err := os.Lstat(other); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("%s was made: %v", other, err)
	}
	if state := is(t, "active"); state != "active" {
		t.Errorf("the service is %s, and its daemon was running: %s", state, systemdSays(t))
	}
	if got := mainPID(t); got != daemon {
		t.Errorf("the daemon is process %s, and was %s before the refused install", got, daemon)
	}
	if everything(t, m.dir) != before {
		t.Error("the state directory the daemon runs on changed")
	}
	whole(t, m.dir, m.node)
}

// The unit file names one directory and the daemon that is running was
// started on another: the unit was written again for the second and loaded,
// and the service was never restarted. The file reads back and names the
// directory the install is given, which is free, so every question that
// went by the file passed, and the stop was of the daemon on the first. The
// daemon's own command line is read, and the install is refused.
func TestRealSystemdInstallRefusesADaemonStartedOnAnotherDirectoryThanItsUnitNames(t *testing.T) {
	m := machine(t).served(t, false)
	other := installTop + "/other"
	plain := m.opts
	plain.LookupEnv, plain.ReplaceIdentity, plain.StateDir = environment(nil), false, other
	unit, err := plain.withDefaults().unit()
	if err != nil {
		t.Fatal(err)
	}
	text, err := RenderSystemd(unit)
	if err != nil {
		t.Fatal(err)
	}
	write(t, m.unitPath, text)
	reload(t)
	before, daemon := everything(t, m.dir), mainPID(t)

	m.opts.StateDir = other
	runner := &between{}
	err = m.install(t, runner)
	plainFailure(t, err)
	if !errors.Is(err, ErrUnitElsewhere) {
		t.Fatalf("an install given %s over a daemon started on %s = %v, want ErrUnitElsewhere", other, installDir, err)
	}
	says(t, err, m.unitPath+" names "+other, "the daemon that is running (process "+daemon+") was started on "+installDir,
		"Nothing was written, and nothing was stopped", "`systemctl restart 6net-connector`")
	if len(runner.lines) != 0 {
		t.Errorf("the refused install ran %q", runner.lines)
	}
	if _, err := os.Lstat(other); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("%s was made: %v", other, err)
	}
	if state := is(t, "active"); state != "active" {
		t.Errorf("the service is %s, and its daemon was running: %s", state, systemdSays(t))
	}
	if got := mainPID(t); got != daemon {
		t.Errorf("the daemon is process %s, and was %s before the refused install", got, daemon)
	}
	if everything(t, m.dir) != before {
		t.Error("the state directory the daemon runs on changed")
	}
	whole(t, m.dir, m.node)
	m.recorded(t, "start [] "+identity)
}

// A daemon run by hand holds the directory, and the installed service is
// between two starts: its own daemon finds the directory held, ends, and is
// started again two seconds later, with no process in between. An install
// used to take that for a service that is running, whose daemon is the
// holder, and went on each time it was tried: it gave the directory away,
// had systemd read its units, stopped and started the service, and answered
// busy. It answers busy before it writes anything, every time.
func TestRealSystemdInstallIsBusyOnAHeldDirectoryWhileTheServiceIsBetweenTwoStarts(t *testing.T) {
	m := machine(t).served(t, false)
	if out, err := exec.Command("systemctl", "stop", realUnit).CombinedOutput(); err != nil {
		t.Fatalf("systemctl stop: %v: %s", err, out)
	}
	release, err := state.Occupy(m.dir)
	if err != nil {
		t.Fatal(err)
	}
	defer release()
	if out, err := exec.Command("systemctl", "start", realUnit).CombinedOutput(); err != nil {
		t.Fatalf("systemctl start: %v: %s", err, out)
	}
	unit, err := os.ReadFile(m.unitPath)
	if err != nil {
		t.Fatal(err)
	}
	before := everything(t, m.dir)

	// Its record so far: started, stopped, and then busy once for each
	// start systemd makes.
	seen := 2
	for try := 1; try <= 3; try++ {
		// Just after a start that ended busy: systemd waits two seconds
		// before the next, and the service has no process until then.
		seen++
		lines := m.record(t, seen)
		seen = len(lines)
		if last := lines[len(lines)-1]; !strings.HasPrefix(last, "busy ") {
			t.Fatalf("try %d: the daemon recorded %q, and it was to end busy", try, last)
		}
		if pid := mainPID(t); pid != "0" {
			t.Fatalf("try %d: the service has process %s, and this case is one with none: %s", try, pid, systemdSays(t))
		}
		runner := &between{}
		err := m.install(t, runner)
		if code, _ := exitcodes.Of(err); !errors.Is(err, state.ErrBusy) || code != exitcodes.Temporary {
			t.Fatalf("try %d: Install = %v (exit code %d), want busy and %d", try, err, code, exitcodes.Temporary)
		}
		says(t, err, "It is not the installed service, which has no process running", "Nothing of the installation was written, and nothing was stopped")
		if len(runner.lines) != 0 {
			t.Errorf("try %d: the install ran %q", try, runner.lines)
		}
		if got, err := os.ReadFile(m.unitPath); err != nil || string(got) != string(unit) {
			t.Errorf("try %d: the unit after the install: %v", try, err)
		}
		if everything(t, m.dir) != before {
			t.Errorf("try %d: the state directory changed", try)
		}
	}
	whole(t, m.dir, m.node)

	// With the holder gone the service's own daemon comes up, by itself.
	release()
	lines := m.record(t, seen+1)
	for i := 0; i < 600 && !strings.HasPrefix(lines[len(lines)-1], "start "); i++ {
		time.Sleep(20 * time.Millisecond)
		lines = m.record(t, seen+1)
	}
	if last := lines[len(lines)-1]; last != "start [] "+identityRunOn {
		t.Errorf("with the directory free the daemon recorded %q", last)
	}
}

// The discard stops part of the way: tsnet's half is gone and node.json
// cannot be removed. What is left is nothing a daemon can come up on, so
// the service is left stopped, and the error says the same command finishes
// it. With what was in the way gone, it does.
func TestRealSystemdInstallIsFinishedByTheSameCommandWhenTheDiscardStoppedPartWay(t *testing.T) {
	m := machine(t).served(t, false)
	node := filepath.Join(m.dir, "node.json")
	t.Cleanup(func() { exec.Command("umount", node).Run() })
	runner := &between{after: func(line string) {
		if line == m.c.stop {
			// A file something is mounted on cannot be removed, by root
			// either: the discard gets as far as it and no further.
			if out, err := exec.Command("mount", "--bind", node, node).CombinedOutput(); err != nil {
				t.Fatalf("mount --bind: %v: %s", err, out)
			}
		}
	}}
	err := m.install(t, runner)
	plainFailure(t, err)
	says(t, err, "discarding the identity in "+installDir, "Part of the identity of node node_01 is gone, so io.6net.connector is left stopped",
		"Run the same command again while the enrollment from the OVERLAY_* environment is alive")
	for _, line := range runner.lines {
		if line == m.c.start || line == m.c.resume {
			t.Errorf("the service was started on half an identity: %q", line)
		}
	}
	if state := is(t, "inactive"); state != "inactive" {
		t.Errorf("the service is %s: %s", state, systemdSays(t))
	}
	if _, err := os.Lstat(filepath.Join(m.dir, state.TSNetDir)); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("tsnet's half after a discard that stopped part of the way: %v", err)
	}
	if _, err := os.Lstat(node); err != nil {
		t.Errorf("node.json after a discard that stopped part of the way: %v", err)
	}
	if _, err := os.Lstat(filepath.Join(m.dir, "enrollment.json")); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("an enrollment was staged beside half an identity: %v", err)
	}
	if !free(t, m.dir) {
		t.Error("the directory is still held after the install ended")
	}
	m.recorded(t, "start [] "+identity, "stop [] "+identityRunOn)

	if out, err := exec.Command("umount", node).CombinedOutput(); err != nil {
		t.Fatalf("umount: %v: %s", err, out)
	}
	if err := m.install(t, &between{}); err != nil {
		t.Fatalf("the same command again: %v", err)
	}
	m.recorded(t, "start [] "+identity, "stop [] "+identityRunOn, "start [] "+enrolmentAlone)
	if _, err := (&state.Store{Dir: m.dir}).LoadNode(); !state.IsNotEnrolled(err) {
		t.Errorf("the identity after the same command again: %v", err)
	}
}

// A daemon that does not run as root is handed what root staged for it. The
// unit names the service's own account, the install stages the enrollment
// as root with that daemon stopped, and gives the directory to the account
// before it starts the daemon: which then comes up as that account, takes
// the directory and writes in it, with the enrollment its own to read.
func TestRealSystemdInstallHandsTheStagedEnrollmentToTheServicesAccount(t *testing.T) {
	m := machine(t)
	m.opts.Interface = false
	const account = "6net"
	if exec.Command("getent", "passwd", account).Run() != nil {
		// The install makes the account. It is taken away with the test.
		t.Cleanup(func() {
			exec.Command("userdel", account).Run()
			exec.Command("groupdel", account).Run()
		})
	}
	uidOf := func(path string) int {
		t.Helper()
		info, err := os.Lstat(path)
		if err != nil {
			t.Fatalf("%s: %v", path, err)
		}
		return int(info.Sys().(*syscall.Stat_t).Uid)
	}
	witness := filepath.Join(m.dir, "witness")
	await := func(what string, done func() bool) {
		t.Helper()
		for i := 0; i < 600; i++ {
			if done() {
				return
			}
			time.Sleep(20 * time.Millisecond)
		}
		t.Fatalf("%s: %s", what, systemdSays(t))
	}
	written := func() bool { _, err := os.Lstat(witness); return err == nil }

	// The service as it was: a daemon of that account, on the identity. The
	// daemon's record is root's and outside what such a daemon may write, so
	// what it wrote in its own directory is looked at.
	plain := m.opts
	plain.LookupEnv, plain.ReplaceIdentity = environment(nil), false
	if err := Install(t.Context(), plain, Exec{Stderr: m.said}); err != nil {
		t.Fatalf("the install that came first: %v\n%s", err, m.said)
	}
	await("the daemon that came first wrote nothing in its directory", written)
	m.said.Reset()

	var rootsAtHandOver bool
	given := 0
	runner := &between{before: func(line string) error {
		if !strings.HasPrefix(line, "give ") {
			return nil
		}
		if given++; given == 2 {
			// Staged by root, and not yet the daemon's. What the daemon
			// that was stopped wrote is taken away, so that what is found
			// later is the next one's.
			rootsAtHandOver = uidOf(filepath.Join(m.dir, "enrollment.json")) == 0
			if err := os.Remove(witness); err != nil {
				t.Fatal(err)
			}
		}
		return nil
	}}
	if err := m.install(t, runner); err != nil {
		t.Fatalf("Install --replace for a daemon that is not root: %v", err)
	}
	if !rootsAtHandOver {
		t.Error("the enrollment was not root's when it came to be handed over: the test looked at nothing")
	}
	await("the daemon started on the staged enrollment wrote nothing in its directory", written)

	uid := uidOf(m.dir)
	if uid == 0 {
		t.Fatalf("%s is root's after the install, and the daemon is not root", m.dir)
	}
	staged := filepath.Join(m.dir, "enrollment.json")
	if got := uidOf(staged); got != uid {
		t.Errorf("the staged enrollment belongs to uid %d, and the daemon's directory to %d: the daemon could not read it", got, uid)
	}
	if info, err := os.Lstat(staged); err != nil || info.Mode().Perm() != 0o600 {
		t.Errorf("the staged enrollment: %v, %v", info, err)
	}
	if got := uidOf(witness); got != uid {
		t.Errorf("what the daemon wrote belongs to uid %d, want the service's account, %d", got, uid)
	}
	out, err := exec.Command("systemctl", "show", "--no-pager", "-p", "User,MainPID", "--", realUnit).Output()
	if err != nil || !strings.Contains(string(out), "User="+account+"\n") {
		t.Errorf("systemd runs the service as: %q, %v", out, err)
	}
	if state := is(t, "active"); state != "active" {
		t.Errorf("the service is %s: %s", state, systemdSays(t))
	}
	if _, err := (&state.Store{Dir: m.dir}).LoadNode(); !state.IsNotEnrolled(err) {
		t.Errorf("the old identity: %v", err)
	}
}
