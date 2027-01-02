//go:build linux

package supervise

import (
	"os"
	"os/exec"
	"path/filepath"
	"testing"
	"time"
)

// Asked beside a running daemon, the plan is what the install then does, and asking is
// nothing to the daemon: the same process runs before and after. One after another, on
// one machine, each from what the one before left.
func TestRealSystemdThePlanIsWhatTheInstallDoes(t *testing.T) {
	m := machineAt(t, "/run/sixnet-test-plan")
	must(t, os.WriteFile(filepath.Join(m.dir, "tailscale/tailscaled.state"), engineState(t), 0o600))
	must(t, os.WriteFile(filepath.Join(filepath.Dir(standInRecord), "current"), nil, 0o644))
	if exec.Command("getent", "passwd", "6net").Run() != nil {
		t.Cleanup(func() {
			exec.Command("userdel", "6net").Run()
			exec.Command("groupdel", "6net").Run()
		})
	}
	m.opts.CheckIngress, m.opts.CheckIPv6 = func(string) error { return nil }, func() error { return nil }
	m.opts.ExpectHeadURL = m.node.HeadURL
	enrolls := m.opts.LookupEnv
	m.opts.LookupEnv, m.opts.ReplaceIdentity = environment(nil), false
	m.served(t, false)

	self, err := os.Executable()
	must(t, err)
	program, err := os.ReadFile(self)
	must(t, err)
	another := filepath.Join(t.TempDir(), "6net")
	must(t, os.WriteFile(another, append(program, 0), 0o755))
	places := func(path string) func() {
		return func() {
			m.opts.BinaryPath, m.opts.PlaceBinary = "", "/usr/local/bin/6net"
			m.opts.Executable = func() (string, error) { return path, nil }
		}
	}
	// runs waits for a daemon of the service's that has the directory.
	runs := func() string {
		t.Helper()
		for range 250 {
			if pid := mainPID(t); pid != "0" && !free(t, m.dir) {
				return pid
			}
			time.Sleep(20 * time.Millisecond)
		}
		t.Fatalf("the daemon does not run: %s", systemdSays(t))
		return ""
	}
	watched := func() string {
		t.Helper()
		return onDisk(t, filepath.Dir(m.dir)) + onDisk(t, filepath.Dir(m.unitPath)) + onDisk(t, "/usr/local/bin")
	}

	for _, step := range []struct {
		name string
		with func()
		want InstallPlan
	}{
		{"the same", func() {}, InstallPlan{InstallLeaves, ServiceUp, nil}},
		{"the same binary placed", places(self), InstallPlan{InstallLeaves, ServiceUp, nil}},
		{"another binary placed", places(another), InstallPlan{InstallRestarts, ServiceUp, []InstallReason{ReasonBinary}}},
		{"another unit", func() { m.opts.AllowUnfilteredInterface = true }, InstallPlan{InstallRestarts, ServiceUp, []InstallReason{ReasonUnit}}},
		{"to the service user", func() { m.opts.AllowUnfilteredInterface, m.opts.Interface = false, false }, InstallPlan{InstallStops, ServiceUp, []InstallReason{ReasonAccount, ReasonUnit}}},
		{"the service user's, the same", func() {}, InstallPlan{InstallLeaves, ServiceUp, nil}},
		{"back to root", func() { m.opts.Interface = true }, InstallPlan{InstallStops, ServiceUp, []InstallReason{ReasonAccount, ReasonUnit}}},
		{"the same, and stopped", func() {
			if out, err := exec.Command("systemctl", "stop", realUnit).CombinedOutput(); err != nil {
				t.Fatalf("systemctl stop: %v: %s", err, out)
			}
		}, InstallPlan{InstallLeaves, ServiceDown, nil}},
		{"with an enrollment", func() { m.opts.LookupEnv, m.opts.ReplaceIdentity = enrolls, true }, InstallPlan{InstallStops, ServiceUp, []InstallReason{ReasonEnrollment}}},
	} {
		if step.want.Service == ServiceUp {
			runs()
		}
		step.with()
		was, before := mainPID(t), watched()
		asking := &between{}
		plan, err := PlanInstall(t.Context(), m.opts, asking)
		if err != nil || !samePlan(plan, step.want) {
			t.Fatalf("%s: PlanInstall = %+v, %v, want %+v", step.name, plan, err, step.want)
		}
		if len(asking.lines) != 0 {
			t.Errorf("%s: asking ran %q", step.name, asking.lines)
		}
		if got := mainPID(t); got != was {
			t.Errorf("%s: after the question the daemon is process %s, and was %s", step.name, got, was)
		}
		if after := watched(); after != before {
			t.Errorf("%s: asking changed what is on the disk:\n%s\nwas\n%s", step.name, after, before)
		}
		if err := m.install(t, &between{}); err != nil {
			t.Fatalf("%s: Install: %v", step.name, err)
		}
		if now := runs(); (now == was) != (step.want.Way == InstallLeaves && step.want.Service == ServiceUp) {
			t.Errorf("%s: the daemon is process %s, and was %s, by a plan that says %q", step.name, now, was, plan.Way)
		}
	}
}
