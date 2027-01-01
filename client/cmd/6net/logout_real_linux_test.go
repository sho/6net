//go:build linux

package main

import (
	"bytes"
	"context"
	"os"
	"os/exec"
	"strings"
	"syscall"
	"testing"
	"time"
)

// The same on a machine systemd runs, with nothing standing in for what the
// command asks the machine: whether a service is installed and whether it
// runs this directory are put to systemd and the unit's place on disk, and
// root is root. No service is installed, and another process, as a daemon
// run by hand is one, holds the directory. Logout ends 75 with the account
// asked nothing; with that process gone, the same command asks the account
// once and empties the directory.
//
// It runs as root on a machine that is nobody's, with
// SIXNET_TEST_REAL_SYSTEMD=throwaway, as the supervise package's tests of
// real systemd do. It installs nothing.
func TestRealSystemdLogoutBesideADaemonRunByHandAsksTheAccountNothing(t *testing.T) {
	if os.Getenv("SIXNET_TEST_REAL_SYSTEMD") != "throwaway" {
		t.Skip("set SIXNET_TEST_REAL_SYSTEMD=throwaway, on a machine that is nobody's, to run this against systemd")
	}
	if os.Geteuid() != 0 {
		t.Skip("this is root's logout")
	}
	if out, err := exec.Command("systemctl", "is-system-running").Output(); len(bytes.TrimSpace(out)) == 0 {
		t.Skipf("systemd does not answer here: %v", err)
	}
	if _, err := os.Lstat("/etc/systemd/system/6net-connector.service"); err == nil {
		t.Skip("a 6net service is installed on this machine, and this test is about one with none")
	}
	flock, err := exec.LookPath("flock")
	if err != nil {
		t.Skipf("no flock(1) to hold the directory from another process: %v", err)
	}

	// What the command asks the machine is the machine's own answer.
	was := thisMachine
	t.Cleanup(func() { thisMachine = was })
	thisMachine = realMachine

	seen := &events{}
	accounts := (&account{seen: seen, removes: joinedNode}).server(t)
	dir, node, auth := signedIn(t, accounts.URL)

	// Another process holds the directory, as a daemon run by hand does.
	// flock(1) runs its command as a child that has the lock too, so the two
	// are ended together, as a group.
	daemon := exec.Command(flock, "--exclusive", "--nonblock", dir, "sleep", "300")
	daemon.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	mustDo(t, daemon.Start())
	gone := make(chan struct{})
	go func() { daemon.Wait(); close(gone) }()
	stop := func() {
		syscall.Kill(-daemon.Process.Pid, syscall.SIGKILL)
		<-gone
	}
	t.Cleanup(stop)
	for deadline := time.Now().Add(10 * time.Second); !isHeld(t, dir); {
		if time.Now().After(deadline) {
			t.Fatal("the other process did not take the directory in 10s")
		}
		time.Sleep(20 * time.Millisecond)
	}

	logout := func() (int, string) {
		ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
		defer cancel()
		var out bytes.Buffer
		return run(ctx, []string{"logout", "--state-dir", dir}, nil, &out, &out), out.String()
	}

	code, said := logout()
	if got := seen.all(); got != "" {
		t.Fatalf("logout beside a daemon run by hand did %q, want the account asked nothing:\n%s", got, said)
	}
	if code != 75 {
		t.Errorf("logout beside a daemon run by hand exited %d, want 75:\n%s", code, said)
	}
	for _, want := range []string{"is locked while its lock file (.lock) is free", "Nothing was removed, here or from your account"} {
		if !strings.Contains(said, want) {
			t.Errorf("logout did not say %q:\n%s", want, said)
		}
	}
	if !node.HoldsMachine() || !loggedIn(auth) {
		t.Error("something was deleted in a directory another process holds")
	}

	stop()
	for deadline := time.Now().Add(10 * time.Second); isHeld(t, dir); {
		if time.Now().After(deadline) {
			t.Fatal("the directory is still held 10s after the other process ended")
		}
		time.Sleep(20 * time.Millisecond)
	}
	code, said = logout()
	if code != 0 || seen.all() != "DELETE /cli/v1/device" {
		t.Fatalf("logout once the directory is free = %d, did %q:\n%s", code, seen.all(), said)
	}
	if node.HoldsMachine() || loggedIn(auth) {
		t.Error("logout left the identity or the login")
	}
}
