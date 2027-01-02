//go:build linux

package main

import (
	"bytes"
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/accountscli"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/supervise"
)

const (
	serviceUnit    = "6net-connector.service"
	serviceUnitAt  = "/etc/systemd/system/" + serviceUnit
	serviceProgram = "/usr/local/bin/6net"
	serviceTop     = "/run/sixnet-test-departure"
	serviceDir     = serviceTop + "/6net"
)

// onSystemd skips the test unless it is root's on a machine that is nobody's and that
// systemd runs.
func onSystemd(t *testing.T) {
	t.Helper()
	if os.Getenv("SIXNET_TEST_REAL_SYSTEMD") != "throwaway" {
		t.Skip("set SIXNET_TEST_REAL_SYSTEMD=throwaway, on a machine that is nobody's, to run this against systemd")
	}
	if os.Geteuid() != 0 {
		t.Skip("writing units needs root")
	}
	if out, err := exec.Command("systemctl", "is-system-running").Output(); len(bytes.TrimSpace(out)) == 0 {
		t.Skipf("systemd does not answer here: %v", err)
	}
}

// serviceProperty is what systemd says of the service.
func serviceProperty(t *testing.T, name string) string {
	t.Helper()
	out, err := exec.Command("systemctl", "show", "--no-pager", "-p", name, "--", serviceUnit).Output()
	if err != nil {
		t.Fatalf("systemctl show: %v", err)
	}
	return strings.TrimPrefix(strings.TrimSpace(string(out)), name+"=")
}

// departing is a command that takes a device off this machine, on serviceDir.
type departing struct {
	args []string
	// setup puts an identity in the directory. asked is what the command has asked
	// of the service that withdraws the device, and want what that is of one that
	// went to its end. kept says that the identity, and the login, are still there.
	setup func(t *testing.T) (asked func() string, want string, kept func() bool)
}

var departures = map[string]departing{
	"leave": {[]string{"leave", "--yes"}, func(t *testing.T) (func() string, string, func() bool) {
		origin, asked := withdrawals(t, fifthA)
		claimed(t, serviceDir, origin, fifthA, 1)
		return func() string { return strings.Join(asked(), ", ") }, fifthA, (&state.Store{Dir: serviceDir}).HoldsMachine
	}},
	"logout": {[]string{"logout"}, func(t *testing.T) (func() string, string, func() bool) {
		seen := &events{}
		accounts := (&account{seen: seen, removes: joinedNode}).server(t)
		node, auth := &state.Store{Dir: serviceDir}, &accountscli.AuthStore{Dir: serviceDir}
		mustDo(t, os.MkdirAll(serviceDir, 0o700))
		mustDo(t, node.SaveNode(state.Node{NodeID: joinedNode, NodeCredential: "cred", Origin: accounts.URL}))
		mustDo(t, node.StartClaims(joinedNode, state.Claim{Via: state.ViaLogin, EnrollmentID: "enr-1"}))
		mustDo(t, auth.Save(accountscli.Credentials{Origin: accounts.URL, Token: "6nc_token", NodeID: joinedNode}))
		return seen.all, "DELETE /cli/v1/device", func() bool { return node.HoldsMachine() && loggedIn(auth) }
	}},
}

// aServiceRuns installs the service on serviceDir by the installer's own hand, with this
// test's program as its daemon, which holds nothing, and answers its process once it
// runs. What a command asks the machine is the machine's own answer from then on.
func aServiceRuns(t *testing.T) int {
	t.Helper()
	self, err := os.Executable()
	mustDo(t, err)
	text, err := os.ReadFile(self)
	mustDo(t, err)
	mustDo(t, os.MkdirAll(filepath.Dir(serviceProgram), 0o755))
	mustDo(t, os.WriteFile(serviceProgram, text, 0o755))
	var said bytes.Buffer
	// With an interface, as root's daemon: its directory is then root's, and root's
	// `leave` and `logout` are let into it. The daemon brings up none, so the machine is
	// not asked whether it can filter one.
	install := supervise.Options{GOOS: "linux", StateDir: serviceDir, LogDir: serviceTop + "/log", BinaryPath: serviceProgram, Interface: true, Out: &said,
		CheckIngress: func(string) error { return nil }}
	if err := supervise.Install(t.Context(), install, supervise.Exec{Stderr: &said}); err != nil {
		t.Fatalf("installing the service: %v\n%s", err, &said)
	}
	daemon := "0"
	for deadline := time.Now().Add(15 * time.Second); ; time.Sleep(50 * time.Millisecond) {
		if daemon = serviceProperty(t, "MainPID"); daemon != "0" && serviceProperty(t, "ActiveState") == "active" {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("the service is %s with process %s after 15s", serviceProperty(t, "ActiveState"), daemon)
		}
	}
	pid, err := strconv.Atoi(daemon)
	mustDo(t, err)
	was := thisMachine
	t.Cleanup(func() { thisMachine = was })
	thisMachine = realMachine
	return pid
}

// noServiceYet fails where the machine has a 6net, and has what aServiceRuns leaves
// taken away as the test ends.
func noServiceYet(t *testing.T) {
	t.Helper()
	for _, path := range []string{serviceUnitAt, serviceProgram, serviceTop} {
		if _, err := os.Lstat(path); err == nil {
			t.Fatalf("%s is there already: this machine has a 6net, and the test would write over it", path)
		}
	}
	t.Cleanup(func() {
		exec.Command("systemctl", "stop", serviceUnit).Run()
		exec.Command("systemctl", "disable", serviceUnit).Run()
		os.Remove(serviceUnitAt)
		exec.Command("systemctl", "daemon-reload").Run()
		exec.Command("systemctl", "reset-failed", serviceUnit).Run()
		os.Remove(serviceProgram)
		os.RemoveAll(serviceTop)
	})
}

// departs runs the command as a person types it.
func (d departing) departs(t *testing.T) (code int, said string) {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 90*time.Second)
	defer cancel()
	var out bytes.Buffer
	code = run(ctx, append(slices.Clone(d.args), "--state-dir", serviceDir), nil, &out, &out)
	t.Logf("%s exited %d and said:\n%s", d.args[0], code, &out)
	return code, out.String()
}

// `leave` and `logout` on a machine systemd runs, over a service whose
// daemon takes no lock at all: what a daemon by sixnet/join, the egress
// modes, sixnet/embedded or 6net-gateway was at client/v0.3.3, under a unit
// by the service's name. Both ask the service whether it is the directory's
// before they stop it, with the lock on the directory to ask about, and a
// directory that was free under a running daemon was refused as one whose
// daemon is on another directory. Nothing shows that here: each goes on,
// stops and removes the service, and empties the directory, and neither
// says that anything is on another directory.
//
// The daemon is this test's own program, started by systemd as the unit
// says (`<path> serve --state-dir <dir> --interface`), which takes no lock
// and waits to be stopped. Nothing stands in for what the commands ask the machine.
//
// It runs as root on a machine that is nobody's, with
// SIXNET_TEST_REAL_SYSTEMD=throwaway.
func TestRealSystemdLeaveAndLogoutGoOnOverADaemonThatHoldsNoLock(t *testing.T) {
	onSystemd(t)
	for name, d := range departures {
		t.Run(name, func(t *testing.T) {
			noServiceYet(t)
			asked, want, _ := d.setup(t)
			daemon := aServiceRuns(t)
			if free, err := state.Unoccupied(serviceDir); err != nil || !free {
				t.Fatalf("Unoccupied = %t, %v, and the daemon takes no lock", free, err)
			}
			for _, held := range state.HeldDirectories() {
				if held.PID == daemon {
					t.Fatalf("the system's lock table names the daemon as holding %s", held.Path)
				}
			}

			code, said := d.departs(t)
			for _, wrong := range []string{"another directory", "another state directory", supervise.ErrDaemonElsewhere.Error()} {
				if strings.Contains(said, wrong) {
					t.Errorf("%s said %q, and nothing shows the daemon anywhere but on %s", name, wrong, serviceDir)
				}
			}
			if code != 0 {
				t.Fatalf("%s over a daemon that holds no lock exited %d, want 0", name, code)
			}
			wentToItsEnd(t, name, daemon, asked(), want)
		})
	}
}

// wentToItsEnd fails unless the device was withdrawn once, and the service and the
// identity are gone.
func wentToItsEnd(t *testing.T, name string, daemon int, asked, want string) {
	t.Helper()
	if asked != want {
		t.Errorf("%s asked for %q, want %q once", name, asked, want)
	}
	if _, err := os.Lstat(serviceUnitAt); err == nil {
		t.Errorf("%s left the unit, %s", name, serviceUnitAt)
	}
	if got := serviceProperty(t, "MainPID"); got != "0" {
		t.Errorf("the service still has process %s after %s", got, name)
	}
	if syscall.Kill(daemon, 0) == nil {
		t.Errorf("the daemon, process %d, is still running after %s", daemon, name)
	}
	if (&state.Store{Dir: serviceDir}).HoldsMachine() || loggedIn(&accountscli.AuthStore{Dir: serviceDir}) {
		t.Errorf("%s left the identity or the login in %s", name, serviceDir)
	}
}
