//go:build linux

package supervise

import (
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"
)

// What an install that was killed part way leaves, and what a drop-in of another User
// does, each made by hand on a service that runs: the plan, the install, and the account
// and the command of the daemon that runs after. One after another, on one machine, each
// from what the one before left.
func TestRealSystemdAnInstallAsksWhatIsLoadedAndWhatRuns(t *testing.T) {
	m := machineAt(t, "/run/sixnet-test-started")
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
	m.opts.LookupEnv, m.opts.ReplaceIdentity = environment(nil), false
	m.served(t, false)

	run := func(name string, args ...string) {
		t.Helper()
		if out, err := exec.Command(name, args...).CombinedOutput(); err != nil {
			t.Fatalf("%s %q: %v: %s", name, args, err, out)
		}
	}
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
	// unit is what the install writes.
	unit := func() Unit {
		t.Helper()
		u, err := m.opts.withDefaults().unit()
		must(t, err)
		return u
	}
	written := func() {
		t.Helper()
		text, err := RenderSystemd(unit())
		must(t, err)
		must(t, os.WriteFile(m.unitPath, []byte(text), 0o644))
	}
	// gives has the directory be the account's that the daemon is to run as, and the
	// unit be that account's.
	gives := func(root bool) {
		t.Helper()
		owner := "6net:6net"
		if root {
			owner = "root:root"
		}
		run("chown", "-R", owner, m.dir)
		m.opts.Interface = root
		written()
	}
	// given is an install that was killed before systemd read its units again, and loaded
	// one after that, where the daemon from before runs.
	given := func(root bool) { t.Helper(); run("systemctl", "stop", realUnit); gives(root) }
	loaded := func(root bool) {
		t.Helper()
		was := mainPID(t)
		gives(root)
		reload(t)
		if now := mainPID(t); now != was {
			t.Fatalf("a reload made process %s of %s", now, was)
		}
	}
	dropIn := filepath.Join(m.unitPath+".d", "account.conf")
	t.Cleanup(func() { os.Remove(dropIn); os.Remove(filepath.Dir(dropIn)) })
	sets := func(lines string) {
		t.Helper()
		must(t, os.MkdirAll(filepath.Dir(dropIn), 0o755))
		must(t, os.WriteFile(dropIn, []byte("[Service]\n"+lines+"\n"), 0o644))
	}
	unset := func() { t.Helper(); must(t, os.Remove(dropIn)); reload(t) }
	// changed is whether systemd has the unit as changed since it was loaded.
	changed := func() bool {
		t.Helper()
		out, err := exec.Command("systemctl", "show", "--no-pager", "-p", "NeedDaemonReload", "--", realUnit).Output()
		must(t, err)
		return strings.TrimSpace(string(out)) == "NeedDaemonReload=yes"
	}
	current := filepath.Join(filepath.Dir(standInRecord), "current")
	another := "ExecStart=\nExecStart=/usr/local/bin/6net serve --state-dir " + m.dir + " --interface --allow-unfiltered-interface"
	const wrapper = "/usr/local/bin/6net-sixnet-test"
	must(t, os.WriteFile(wrapper, []byte("#!/bin/sh\nexec /usr/local/bin/6net \"$@\" --allow-unfiltered-interface\n"), 0o755))
	t.Cleanup(func() { os.Remove(wrapper) })
	const beside = "sixnet-test-beside.service"
	t.Cleanup(func() {
		exec.Command("systemctl", "disable", beside).Run()
		os.Remove("/etc/systemd/system/" + beside)
		reload(t)
	})

	leaves := InstallPlan{InstallLeaves, ServiceUp, nil}
	restarts := func(why ...InstallReason) InstallPlan {
		return InstallPlan{InstallRestarts, ServiceUp, why}
	}
	stops := func(s ServiceNow, why ...InstallReason) InstallPlan {
		return InstallPlan{InstallStops, s, append([]InstallReason{ReasonAccount}, why...)}
	}
	type step struct {
		name string
		with func()
		want InstallPlan
		// refused is an install that is ErrUnitDropIn.
		refused bool
		// fails is a daemon that does not have the directory before the install: it is
		// another account's.
		fails bool
		// theirs is a daemon whose command is not the unit's.
		theirs bool
	}
	do := func(step step) {
		t.Helper()
		runs()
		step.with()
		if !step.fails && step.want.Service == ServiceUp || step.refused {
			runs()
		}
		was := mainPID(t)
		plan, err := PlanInstall(t.Context(), m.opts, &between{})
		if step.refused {
			if !errors.Is(err, ErrUnitDropIn) {
				t.Fatalf("%s: PlanInstall = %+v, %v, want ErrUnitDropIn", step.name, plan, err)
			}
			if err := m.install(t, &between{}); !errors.Is(err, ErrUnitDropIn) || mainPID(t) != was {
				t.Fatalf("%s: Install = %v, and the daemon is process %s, and was %s", step.name, err, mainPID(t), was)
			}
			return
		}
		if err != nil || !samePlan(plan, step.want) {
			t.Errorf("%s: PlanInstall = %+v, %v, want %+v: %s", step.name, plan, err, step.want, systemdSays(t))
		}
		if err := m.install(t, &between{}); err != nil {
			t.Fatalf("%s: Install: %v", step.name, err)
		}
		now := runs()
		if (now == was) != (step.want.Way == InstallLeaves) {
			t.Errorf("%s: the daemon is process %s, and was %s, by a plan that says %q", step.name, now, was, plan.Way)
		}
		pid, err := strconv.Atoi(now)
		must(t, err)
		want := 0
		if !m.opts.Interface {
			want = account6net(t)
		}
		if uid, err := startedAs("/proc", pid); err != nil || uid != want {
			t.Errorf("%s: the daemon runs as uid %d, %v, want %d", step.name, uid, err, want)
		}
		argv, err := commandLine(pid, os.ReadFile, true, nil)
		if err != nil || slices.Equal(argv, unit().args()) == step.theirs {
			t.Errorf("%s: the daemon was started with %q, %v, and the unit has %q", step.name, argv, err, unit().args())
		}
		// Whatever it was, it is over: the next one has nothing to do.
		for range 2 {
			if plan, err := PlanInstall(t.Context(), m.opts, &between{}); err != nil || !samePlan(plan, leaves) {
				t.Errorf("%s, and again: PlanInstall = %+v, %v, want %+v", step.name, plan, err, leaves)
			}
			if err := m.install(t, &between{}); err != nil || mainPID(t) != now {
				t.Errorf("%s, and again: Install = %v, and the daemon is process %s, and was %s", step.name, err, mainPID(t), now)
			}
		}
	}
	for _, step := range []step{
		{name: "the same", with: func() {}, want: leaves},
		{name: "another unit, written and not loaded", with: func() { m.opts.AllowUnfilteredInterface = true; written() }, want: restarts(ReasonNotLoaded, ReasonDaemon)},
		{name: "another unit, written and loaded", with: func() { m.opts.AllowUnfilteredInterface = false; written(); reload(t) }, want: restarts(ReasonDaemon)},
		{name: "a drop-in, not loaded", with: func() { sets("Nice=5") }, want: restarts(ReasonNotLoaded)},
		{name: "a drop-in, edited and not loaded", with: func() { sets("Environment=A=b") }, want: restarts(ReasonNotLoaded)},
		{name: "a drop-in, loaded", with: func() { sets("Environment=A=c"); reload(t) }, want: leaves},
		{name: "a drop-in's command, loaded", with: func() { sets(another); reload(t); run("systemctl", "restart", realUnit) }, want: leaves, theirs: true},
		{name: "a drop-in's wrapper, not loaded", with: func() { sets("ExecStart=\nExecStart=" + wrapper + " serve --state-dir " + m.dir + " --interface") }, want: restarts(ReasonNotLoaded), theirs: true},
		{name: "a drop-in's wrapper, loaded and gone", with: func() { must(t, os.Remove(dropIn)) }, want: restarts(ReasonNotLoaded, ReasonDaemon)},
		{name: "a drop-in with a date to come", with: func() {
			sets("Nice=5")
			must(t, os.Chtimes(dropIn, time.Time{}, time.Now().Add(time.Hour)))
			reload(t)
			t.Logf("with a drop-in that has a date to come, and was loaded, systemd has the unit as changed: %t", changed())
		}, want: leaves},
		{name: "a wrapper in the unit", with: func() { unset(); m.opts.BinaryPath = wrapper }, want: restarts(ReasonUnit), theirs: true},
		{name: "the daemon in the unit", with: func() { m.opts.BinaryPath = "/usr/local/bin/6net" }, want: restarts(ReasonUnit)},
		{name: "another unit, enabled and not loaded", with: func() {
			write(t, "/etc/systemd/system/"+beside, "[Service]\nExecStart=/bin/true\n[Install]\nWantedBy=multi-user.target\n")
			reload(t)
			run("systemctl", "--no-reload", "enable", beside)
			t.Logf("with another unit enabled and not loaded, systemd has this one as changed: %t", changed())
		}},
		{name: "a third account's daemon", with: func() {
			// It takes no lock, which that account could not.
			must(t, os.Remove(current))
			sets("User=nobody")
			reload(t)
			run("systemctl", "restart", realUnit)
			unset()
			must(t, os.WriteFile(current, nil, 0o644))
			if mainPID(t) == "0" {
				t.Fatalf("the third account's daemon does not run: %s", systemdSays(t))
			}
		}, want: restarts(ReasonDaemon), fails: true},
		{name: "a drop-in of another account, not loaded", with: func() { sets("User=6net") }, refused: true},
		{name: "a drop-in of another account, loaded", with: func() { reload(t) }, refused: true},
		{name: "that drop-in, loaded and gone", with: func() { must(t, os.Remove(dropIn)) }, want: stops(ServiceUp, ReasonNotLoaded)},
		{name: "a drop-in of the same account", with: func() { sets("User=root"); reload(t) }, want: leaves},
		{name: "given to the service user, and down", with: func() { unset(); given(false) }, want: stops(ServiceDown, ReasonNotLoaded)},
		{name: "a drop-in of root, for the service user's", with: func() { sets("User=root"); reload(t) }, refused: true},
		{name: "given to root, and down", with: func() { unset(); given(true) }, want: stops(ServiceDown, ReasonNotLoaded)},
		{name: "given to the service user, and started as it was loaded", with: func() { given(false); run("systemctl", "start", realUnit) }, want: stops(ServiceUp, ReasonNotLoaded), fails: true},
		{name: "given to root, loaded, and the service user's runs", with: func() { loaded(true) }, want: stops(ServiceUp)},
		{name: "given to the service user, loaded, and root's runs", with: func() { loaded(false) }, want: stops(ServiceUp)},
		{name: "given to root by a file with an earlier date, and the service user's started as it was loaded", with: func() {
			given(true)
			must(t, os.Chtimes(m.unitPath, time.Time{}, time.Now().Add(-24*time.Hour)))
			run("systemctl", "start", realUnit)
			if changed() {
				t.Error("systemd has a unit with an earlier date as changed: the test set up something else")
			}
		}, want: stops(ServiceUp), fails: true},
		{name: "the same binary placed, and a drop-in not loaded", with: func() {
			m.opts.BinaryPath, m.opts.PlaceBinary = "", "/usr/local/bin/6net"
			sets("Nice=5")
		}, want: restarts(ReasonNotLoaded)},
	} {
		if step.want.Way == "" && !step.refused {
			// Some releases have every unit as changed then.
			with := step.with
			runs()
			with()
			step.with, step.want = func() {}, leaves
			if changed() {
				step.want = restarts(ReasonNotLoaded)
			}
		}
		do(step)
	}
}

// A service that systemd has a start for, and that waits for another unit's start to be
// done, is on its way to a daemon: it is not down.
func TestRealSystemdAServiceThatWaitsToBeStartedIsNotDown(t *testing.T) {
	m := machineAt(t, "/run/sixnet-test-queued")
	m.opts.LookupEnv, m.opts.ReplaceIdentity = environment(nil), false
	m.opts.CheckIngress, m.opts.CheckIPv6 = func(string) error { return nil }, func() error { return nil }
	m.served(t, false)
	o := m.opts.withDefaults()
	running := func() (string, int) {
		t.Helper()
		active, pid, err := o.running(realUnit)
		must(t, err)
		return active, pid
	}
	if out, err := exec.Command("systemctl", "stop", realUnit).CombinedOutput(); err != nil {
		t.Fatalf("systemctl stop: %v: %s", err, out)
	}
	if active, pid := running(); active != "inactive" || pid != 0 {
		t.Fatalf("with no job the service is %q, process %d", active, pid)
	}

	const slow = "sixnet-test-slow.service"
	dropIn := filepath.Join(m.unitPath+".d", "after.conf")
	t.Cleanup(func() {
		exec.Command("systemctl", "stop", realUnit, slow).Run()
		os.Remove("/run/systemd/system/" + slow)
		os.Remove(dropIn)
		os.Remove(filepath.Dir(dropIn))
		reload(t)
	})
	write(t, "/run/systemd/system/"+slow, "[Service]\nType=oneshot\nExecStart=/bin/sleep 60\n")
	must(t, os.MkdirAll(filepath.Dir(dropIn), 0o755))
	write(t, dropIn, "[Unit]\nAfter="+slow+"\nWants="+slow+"\n")
	reload(t)
	if out, err := exec.Command("systemctl", "start", "--no-block", realUnit).CombinedOutput(); err != nil {
		t.Fatalf("systemctl start: %v: %s", err, out)
	}
	if active, pid := running(); active != queued || pid != 0 {
		t.Errorf("with a start that waits the service is %q, process %d, want %q", active, pid, queued)
	}
	if plan, err := PlanInstall(t.Context(), m.opts, &between{}); err != nil || plan.Service != ServiceUp {
		t.Errorf("PlanInstall = %+v, %v, want the service up", plan, err)
	}
}
