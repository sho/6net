//go:build linux

package main

import (
	"bytes"
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/accountscli"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/supervise"
	"github.com/sho/6net/client/sixnet"
)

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
	if os.Getenv("SIXNET_TEST_REAL_SYSTEMD") != "throwaway" {
		t.Skip("set SIXNET_TEST_REAL_SYSTEMD=throwaway, on a machine that is nobody's, to run this against systemd")
	}
	if os.Geteuid() != 0 {
		t.Skip("writing units needs root")
	}
	if out, err := exec.Command("systemctl", "is-system-running").Output(); len(bytes.TrimSpace(out)) == 0 {
		t.Skipf("systemd does not answer here: %v", err)
	}
	const (
		unit    = "6net-connector.service"
		unitAt  = "/etc/systemd/system/" + unit
		program = "/usr/local/bin/6net"
		top     = "/run/sixnet-test-departure"
		dir     = top + "/6net"
	)
	property := func(t *testing.T, name string) string {
		t.Helper()
		out, err := exec.Command("systemctl", "show", "--no-pager", "-p", name, "--", unit).Output()
		if err != nil {
			t.Fatalf("systemctl show: %v", err)
		}
		return strings.TrimPrefix(strings.TrimSpace(string(out)), name+"=")
	}

	for name, tc := range map[string]struct {
		args []string
		// setup puts an identity in the directory, and answers what says
		// that the command went to its end.
		setup func(t *testing.T) (done func(t *testing.T))
	}{
		"leave": {[]string{"leave", "--yes"}, func(t *testing.T) func(*testing.T) {
			origin, asked := withdrawals(t, fifthA)
			claimed(t, dir, origin, fifthA, 1)
			return func(t *testing.T) {
				if got := asked(); len(got) != 1 || got[0] != fifthA {
					t.Errorf("the head was asked to withdraw %v, want %s once", got, fifthA)
				}
			}
		}},
		"logout": {[]string{"logout"}, func(t *testing.T) func(*testing.T) {
			seen := &events{}
			accounts := (&account{seen: seen, removes: joinedNode}).server(t)
			node, auth := &state.Store{Dir: dir}, &accountscli.AuthStore{Dir: dir}
			mustDo(t, os.MkdirAll(dir, 0o700))
			mustDo(t, node.SaveNode(state.Node{NodeID: joinedNode, NodeCredential: "cred", Origin: accounts.URL}))
			mustDo(t, node.StartClaims(joinedNode, state.Claim{Via: state.ViaLogin, EnrollmentID: "enr-1"}))
			mustDo(t, auth.Save(accountscli.Credentials{Origin: accounts.URL, Token: "6nc_token", NodeID: joinedNode}))
			return func(t *testing.T) {
				if got := seen.all(); got != "DELETE /cli/v1/device" {
					t.Errorf("the account was asked %q, want the device removed once", got)
				}
				if loggedIn(auth) {
					t.Error("logout left the login")
				}
			}
		}},
	} {
		t.Run(name, func(t *testing.T) {
			for _, path := range []string{unitAt, program, top} {
				if _, err := os.Lstat(path); err == nil {
					t.Fatalf("%s is there already: this machine has a 6net, and the test would write over it", path)
				}
			}
			self, err := os.Executable()
			mustDo(t, err)
			text, err := os.ReadFile(self)
			mustDo(t, err)
			mustDo(t, os.MkdirAll(filepath.Dir(program), 0o755))
			mustDo(t, os.WriteFile(program, text, 0o755))
			t.Cleanup(func() {
				exec.Command("systemctl", "stop", unit).Run()
				exec.Command("systemctl", "disable", unit).Run()
				os.Remove(unitAt)
				exec.Command("systemctl", "daemon-reload").Run()
				exec.Command("systemctl", "reset-failed", unit).Run()
				os.Remove(program)
				os.RemoveAll(top)
			})
			done := tc.setup(t)

			// The service, installed by the installer's own hand, with its
			// daemon running on the identity and holding nothing.
			var said bytes.Buffer
			// With an interface, as root's daemon: its directory is then
			// root's, and root's `leave` and `logout` are let into it.
			install := supervise.Options{GOOS: "linux", StateDir: dir, LogDir: top + "/log", BinaryPath: program, Interface: true, Out: &said}
			if err := supervise.Install(t.Context(), install, supervise.Exec{Stderr: &said}); err != nil {
				t.Fatalf("installing the service: %v\n%s", err, &said)
			}
			daemon := "0"
			for deadline := time.Now().Add(15 * time.Second); ; time.Sleep(50 * time.Millisecond) {
				if daemon = property(t, "MainPID"); daemon != "0" && property(t, "ActiveState") == "active" {
					break
				}
				if time.Now().After(deadline) {
					t.Fatalf("the service is %s with process %s after 15s", property(t, "ActiveState"), daemon)
				}
			}
			pid, err := strconv.Atoi(daemon)
			mustDo(t, err)
			if free, err := state.Unoccupied(dir); err != nil || !free {
				t.Fatalf("Unoccupied = %t, %v, and the daemon takes no lock", free, err)
			}
			for _, held := range state.HeldDirectories() {
				if held.PID == pid {
					t.Fatalf("the system's lock table names the daemon as holding %s", held.Path)
				}
			}

			// What the command asks the machine is the machine's own answer.
			was := thisMachine
			t.Cleanup(func() { thisMachine = was })
			thisMachine.installed = sixnet.Service.Installed
			thisMachine.supervises = sixnet.Service.Supervises
			thisMachine.uninstall = func(ctx context.Context, svc sixnet.Service) error { return svc.Uninstall(ctx) }

			ctx, cancel := context.WithTimeout(t.Context(), 90*time.Second)
			defer cancel()
			var out bytes.Buffer
			code := run(ctx, append(tc.args, "--state-dir", dir), nil, &out, &out)
			t.Logf("%s exited %d and said:\n%s", name, code, &out)
			for _, wrong := range []string{"another directory", "another state directory", supervise.ErrDaemonElsewhere.Error()} {
				if strings.Contains(out.String(), wrong) {
					t.Errorf("%s said %q, and nothing shows the daemon anywhere but on %s", name, wrong, dir)
				}
			}
			if code != 0 {
				t.Fatalf("%s over a daemon that holds no lock exited %d, want 0", name, code)
			}
			done(t)
			if _, err := os.Lstat(unitAt); err == nil {
				t.Errorf("%s left the unit, %s", name, unitAt)
			}
			if got := property(t, "MainPID"); got != "0" {
				t.Errorf("the service still has process %s after %s", got, name)
			}
			if err := exec.Command("kill", "-0", daemon).Run(); err == nil {
				t.Errorf("the daemon, process %s, is still running after %s", daemon, name)
			}
			if (&state.Store{Dir: dir}).HoldsMachine() {
				t.Errorf("%s left the identity in %s", name, dir)
			}
		})
	}
}
