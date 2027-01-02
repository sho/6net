package supervise

import (
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"io/fs"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/state"
)

// onDisk is everything under a directory, the lock file with it: each name with its
// owner, mode, links, inode, size, when it was written and changed, and what is in it.
func onDisk(t *testing.T, top string) string {
	t.Helper()
	var all strings.Builder
	must(t, filepath.WalkDir(top, func(path string, entry fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		var st unix.Stat_t
		if err := unix.Lstat(path, &st); err != nil {
			return err
		}
		var in []byte
		switch {
		case entry.Type().IsRegular():
			in, err = os.ReadFile(path)
		case entry.Type() == fs.ModeSymlink:
			var to string
			to, err = os.Readlink(path)
			in = []byte(to)
		}
		fmt.Fprintf(&all, "%s %d:%d %o %d %d %d %v %v %x\n", path, st.Uid, st.Gid, st.Mode, st.Nlink, st.Ino, st.Size, st.Mtim, st.Ctim, sha256.Sum256(in))
		return err
	}))
	return all.String()
}

// asked asks what an install would do, and fails where that did anything: changed
// something on the disk, gave something, ran a command that does more than ask, called
// the caller's step, asked about the ingress filter, or said something.
func (s *starts) asked(t *testing.T) (InstallPlan, error) {
	t.Helper()
	opts, out := s.opts, &strings.Builder{}
	opts.Out = out
	opts.CheckIngress = func(string) error {
		t.Error("the ingress filter was asked about, which puts a table in the kernel")
		return nil
	}
	top := filepath.Dir(opts.StateDir)
	before, whose, ran, called := onDisk(t, top), maps.Clone(given), len(s.runner.argv()), len(s.calls)

	ask := PlanInstall
	if opts.Euid() != 0 {
		ask = func(ctx context.Context, opts Options, runner Runner) (InstallPlan, error) {
			return opts.withDefaults().planned(ctx, runner)
		}
	}
	plan, err := ask(t.Context(), opts, s.runner)

	if after := onDisk(t, top); after != before {
		t.Errorf("asking changed what is on the disk:\n%s\nwas\n%s", after, before)
	}
	if !maps.Equal(given, whose) {
		t.Error("asking gave something to an account")
	}
	for _, line := range s.runner.argv()[ran:] {
		if !strings.HasPrefix(line, "launchctl print ") {
			t.Errorf("asking ran %q", line)
		}
	}
	if len(s.calls) != called {
		t.Error("asking called the caller's step")
	}
	if out.Len() != 0 {
		t.Errorf("asking said %q", out)
	}
	if err != nil && (plan.Way != "" || plan.Service != "" || plan.Reasons != nil) {
		t.Errorf("the plan beside the error %v is %+v, want none", err, plan)
	}
	return plan, err
}

func samePlan(a, b InstallPlan) bool {
	return a.Way == b.Way && a.Service == b.Service && slices.Equal(a.Reasons, b.Reasons)
}

// did fails unless the install that was just run did to the service what way says.
// ran is how many commands came before it.
func (s *starts) did(t *testing.T, plan InstallPlan, ran int) {
	t.Helper()
	lines := s.runner.argv()[ran:]
	restarted := slices.ContainsFunc(lines, func(line string) bool {
		return strings.HasPrefix(line, "systemctl restart ") || strings.HasPrefix(line, "launchctl kickstart -k ") || strings.HasPrefix(line, "launchctl bootout ")
	})
	if len(s.calls) != 1 {
		t.Fatalf("the step was told %+v, want one call", s.calls)
	}
	stopped := s.calls[0].Stopped
	if stopped != (plan.Way == InstallStops) {
		t.Errorf("the plan says %q, and the step was told that the service is stopped: %t", plan.Way, stopped)
	}
	switch plan.Way {
	case InstallStops:
		if got, want := slices.Contains(lines, s.c.stop), plan.Service != ServiceDown; got != want {
			t.Errorf("the service was told to stop: %t, want %t, of a service that is %q: %q", got, want, plan.Service, lines)
		}
	case InstallRestarts:
		if !restarted || slices.Contains(lines, "systemctl stop 6net-connector") {
			t.Errorf("the plan says that it restarts, and it ran %q", lines)
		}
	case InstallLeaves:
		if restarted || slices.Contains(lines, s.c.stop) {
			t.Errorf("the plan says that it leaves the service, and it ran %q", lines)
		}
	default:
		t.Errorf("the plan says %q", plan.Way)
	}
}

// What PlanInstall says an install would do to the service is what Install then does
// with the same options, and asking changes nothing.
func TestThePlanIsWhatTheInstallDoes(t *testing.T) {
	type rows map[string]struct {
		of   func(*testing.T) *starts
		want InstallPlan
	}
	stops := func(now ServiceNow, why ...InstallReason) InstallPlan { return InstallPlan{InstallStops, now, why} }
	restarts := func(now ServiceNow, why ...InstallReason) InstallPlan {
		return InstallPlan{InstallRestarts, now, why}
	}
	leaves := func(now ServiceNow) InstallPlan { return InstallPlan{InstallLeaves, now, nil} }

	// of is a change of account, as alter makes it another.
	of := func(changes func(*testing.T) *changing, alter func(*testing.T, *changing)) func(*testing.T) *starts {
		return func(t *testing.T) *starts {
			m := changes(t)
			if alter != nil {
				alter(t, m)
			}
			return startsOf(t, m.opts, m.runner)
		}
	}
	staged := func(t *testing.T, m *changing) { m.stages(t) }
	ownUnit := func(t *testing.T, m *changing) {
		t.Helper()
		writeUnit(t, m.opts, unitOf(m.opts))
		m.opts.Process = startedWith(unitOf(m.opts).args()...)
	}
	allGiven := func(t *testing.T, m *changing) {
		t.Helper()
		belongs(m.to, append(strings.Split(everything(t, m.opts.StateDir), "\n"), m.opts.StateDir)...)
	}
	// nothing is an install of what is there already.
	nothing := func(t *testing.T, m *changing) {
		t.Helper()
		allGiven(t, m)
		ownUnit(t, m)
	}
	systemd := func(active, pid string) func(*testing.T, *changing) {
		return func(t *testing.T, m *changing) {
			t.Helper()
			if pid == "0" {
				m.runner.letGo()
				m.opts.Holders = nil
			}
			asked := 0
			m.opts.Show = saysRunning(active, pid, &asked)
		}
	}
	// loads has systemd say what it has loaded of the unit that is installed.
	loads := func(user, stale string) func(*testing.T, *changing) {
		return func(t *testing.T, m *changing) { loading(&m.opts, user, stale) }
	}
	// runs has the daemon be started with another command, where there is one, and as uid.
	runs := func(uid int, argv ...string) func(*testing.T, *changing) {
		return func(t *testing.T, m *changing) {
			if argv != nil {
				if argv[0] == "ITS OWN" {
					argv = append([]string{m.opts.BinaryPath}, argv[1:]...)
				}
				m.opts.Process = startedWith(argv...)
			}
			m.opts.look = m.opts.looks()
			m.opts.look.runsAs = func(pid int) (int, error) {
				if pid != daemonPID {
					t.Errorf("the account of process %d was asked for", pid)
				}
				return uid, nil
			}
		}
	}
	dropIn := func(text string) func(*testing.T, *changing) {
		return func(t *testing.T, m *changing) {
			at := file{at: "/etc/systemd/system/6net-connector.service.d/override.conf", text: text}.put(t, m.opts.Root)
			listing(&m.opts, func() (string, error) { return "DropInPaths=" + at + "\n", nil })
		}
	}
	// notRead is a drop-in that systemd does not list, and does not report either.
	notRead := func(f file) func(*testing.T, *changing) {
		return func(t *testing.T, m *changing) { f.put(t, m.opts.Root); loading(&m.opts, "", "no") }
	}
	queue := func(t *testing.T, m *changing) {
		rest := m.opts.Show
		m.opts.Show = func(unit string, properties []string) (string, error) {
			answer, err := rest(unit, properties)
			if slices.Equal(properties, runningProperties) {
				answer += "Job=1234\n"
			}
			return answer, err
		}
	}
	both := func(first, second func(*testing.T, *changing)) func(*testing.T, *changing) {
		return func(t *testing.T, m *changing) { first(t, m); second(t, m) }
	}
	silent := func(t *testing.T, m *changing) {
		show := m.opts.Show
		m.opts.Show = func(unit string, properties []string) (string, error) {
			if slices.Equal(properties, runningProperties) {
				return "", errors.New("no answer")
			}
			return show(unit, properties)
		}
	}
	first := func(goos string, iface bool, alter ...func(*testing.T, *Options)) func(*testing.T) *starts {
		return func(t *testing.T) *starts {
			s := firstInstall(t, goos, iface).root()
			for _, f := range alter {
				f(t, &s.opts)
			}
			return s
		}
	}
	rootsAlready := func(t *testing.T, opts *Options) {
		unenrolled(t, opts)
		belongs(0, opts.StateDir)
	}
	// mac is macOS, where launchd says page of the label, or does not hold it.
	mac := func(page string, alter ...func(*testing.T, *starts)) func(*testing.T) *starts {
		return func(t *testing.T) *starts {
			opts, runner := served(t, "darwin")
			opts.BinaryPath = rootsBinary(t)
			writeUnit(t, opts, unitOf(opts))
			must(t, os.MkdirAll(opts.StateDir, 0o711))
			exchanged(t, opts.StateDir)
			runner.loaded, runner.printed = page != "", page
			s := startsOf(t, opts, runner).root()
			for _, f := range alter {
				f(t, s)
			}
			return s
		}
	}
	otherUnit := func(t *testing.T, s *starts) {
		must(t, os.WriteFile(s.unit, []byte(read(t, s.unit)+"\n"), 0o644))
	}
	enrolls := func(t *testing.T, s *starts) {
		s.opts.LookupEnv, s.opts.ReplaceIdentity = environment(minted(t)), true
	}
	// places is an install that places its own binary, over one that has placed.
	// Only root could own what it places for root, so it is another account's.
	places := func(page, now string, alter ...func(*testing.T, *starts)) func(*testing.T) *starts {
		return mac(page, append([]func(*testing.T, *starts){func(t *testing.T, s *starts) {
			s.opts = placing(t, s.opts, now)
			s.opts.Euid = func() int { return 1000 }
			at := filepath.Join(s.opts.Root, s.opts.PlaceBinary)
			must(t, os.MkdirAll(filepath.Dir(at), 0o755))
			must(t, os.WriteFile(at, []byte("connector v1"), 0o755))
			unit := unitOf(s.opts)
			unit.BinaryPath = s.opts.PlaceBinary
			writeUnit(t, s.opts, unit)
		}}, alter...)...)
	}
	const wedged = "\tstate = not running\n\tjob state = spawn failed\n"

	for name, c := range (rows{
		"a first install, root's":                     {first("linux", true), stops(ServiceDown, ReasonEnrollment)},
		"a first install, the service user's":         {first("linux", false), stops(ServiceDown, ReasonEnrollment, ReasonAccount)},
		"a first install on macOS":                    {first("darwin", true), stops(ServiceDown, ReasonEnrollment)},
		"a first install that may be unenrolled":      {first("linux", true, rootsAlready), leaves(ServiceDown)},
		"the service user's, which may be unenrolled": {first("linux", false, rootsAlready), stops(ServiceDown, ReasonAccount)},
		"one that has run out, which may be unenrolled": {first("linux", true, rootsAlready, func(t *testing.T, opts *Options) {
			save(t, opts.StateDir, expiredEnrollment())
		}), leaves(ServiceDown)},
		"a first install on macOS, unenrolled":       {first("darwin", true, rootsAlready), leaves(ServiceDown)},
		"to root":                                    {of(changes, nil), stops(ServiceUp, ReasonAccount, ReasonUnit)},
		"to the service user":                        {of(changesBack, nil), stops(ServiceUp, ReasonAccount, ReasonUnit)},
		"to root, given already":                     {of(changes, allGiven), stops(ServiceUp, ReasonAccount, ReasonUnit)},
		"to root, with an enrollment":                {of(changes, staged), stops(ServiceUp, ReasonEnrollment, ReasonAccount, ReasonUnit)},
		"to the service user, with an enrollment":    {of(changesBack, staged), stops(ServiceUp, ReasonEnrollment, ReasonAccount, ReasonUnit)},
		"to root, by root's unit":                    {of(changes, ownUnit), stops(ServiceUp, ReasonAccount)},
		"to the service user, by that unit":          {of(changesBack, ownUnit), stops(ServiceUp, ReasonAccount)},
		"to root, with the service down":             {of(changes, systemd("inactive", "0")), stops(ServiceDown, ReasonAccount, ReasonUnit)},
		"to root, with the service failed":           {of(changes, systemd("failed", "0")), stops(ServiceDown, ReasonAccount, ReasonUnit)},
		"to root, between two starts":                {of(changes, systemd("activating", "0")), stops(ServiceUp, ReasonAccount, ReasonUnit)},
		"root's, the same":                           {of(changes, nothing), leaves(ServiceUp)},
		"the service user's, the same":               {of(changesBack, nothing), leaves(ServiceUp)},
		"root's, the same, and down":                 {of(changes, both(nothing, systemd("inactive", "0"))), leaves(ServiceDown)},
		"root's, the same, and systemd does not say": {of(changes, both(nothing, silent)), leaves(ServiceUnknown)},
		"root's, the same, with an enrollment":       {of(changes, both(nothing, staged)), stops(ServiceUp, ReasonEnrollment)},
		"the service user's, with an enrollment":     {of(changesBack, both(nothing, staged)), stops(ServiceUp, ReasonEnrollment)},
		"root's again, by another unit":              {func(t *testing.T) *starts { return again(t, "linux", true, false) }, restarts(ServiceUp, ReasonUnit)},
		"the service user's again, by another unit":  {func(t *testing.T) *starts { return again(t, "linux", false, false) }, restarts(ServiceUp, ReasonUnit)},
		"root's again, unenrolled":                   {func(t *testing.T) *starts { s := again(t, "linux", true, false); unenrolled(t, &s.opts); return s }, restarts(ServiceUp, ReasonUnit)},
		// What the unit's file does not say: what systemd has loaded, and what runs.
		"root's, the same, as it is loaded and runs":                        {of(changes, both(nothing, both(loads("", "no"), runs(0)))), leaves(ServiceUp)},
		"the service user's, the same, as it is loaded and runs":            {of(changesBack, both(nothing, both(loads("6net", "no"), runs(serviceUID)))), leaves(ServiceUp)},
		"the service user's, loaded by its number":                          {of(changesBack, both(nothing, loads(fmt.Sprint(serviceUID), "no"))), leaves(ServiceUp)},
		"root's, loaded by its name":                                        {of(changes, both(nothing, loads("root", "no"))), leaves(ServiceUp)},
		"root's, loaded by its number":                                      {of(changes, both(nothing, loads("0", "no"))), leaves(ServiceUp)},
		"root's, the same, and not loaded since":                            {of(changes, both(nothing, loads("", "yes"))), restarts(ServiceUp, ReasonNotLoaded)},
		"the service user's, the same, and not loaded since":                {of(changesBack, both(nothing, loads("6net", "yes"))), restarts(ServiceUp, ReasonNotLoaded)},
		"root's, not loaded since, and down":                                {of(changes, both(nothing, both(systemd("inactive", "0"), loads("", "yes")))), restarts(ServiceDown, ReasonNotLoaded)},
		"root's, and a drop-in that systemd always has as changed":          {of(changes, both(nothing, both(loads("", "yes"), dropIn("[Service]\nNice=5\n[Unit\n")))), leaves(ServiceUp)},
		"to root, given and written, and not loaded since":                  {of(changes, both(nothing, loads("6net", "yes"))), stops(ServiceUp, ReasonAccount, ReasonNotLoaded)},
		"to the service user, given and written, and not loaded since":      {of(changesBack, both(nothing, loads("", "yes"))), stops(ServiceUp, ReasonAccount, ReasonNotLoaded)},
		"to root, given and written, and loaded as the other's":             {of(changes, both(nothing, loads("6net", "no"))), stops(ServiceUp, ReasonAccount)},
		"to the service user, given and written, and loaded as the other's": {of(changesBack, both(nothing, loads("root", "no"))), stops(ServiceUp, ReasonAccount)},
		"to root, given and written, not loaded since, and down":            {of(changes, both(nothing, both(systemd("inactive", "0"), loads("6net", "yes")))), stops(ServiceDown, ReasonAccount, ReasonNotLoaded)},
		"root's, and the service user's runs":                               {of(changes, both(nothing, runs(serviceUID))), stops(ServiceUp, ReasonAccount)},
		"the service user's, and root's runs":                               {of(changesBack, both(nothing, runs(0))), stops(ServiceUp, ReasonAccount)},
		"root's by another unit, and the service user's runs":               {of(changes, both(both(nothing, runs(serviceUID)), func(t *testing.T, m *changing) { must(t, os.WriteFile(m.unit, []byte(read(t, m.unit)+"\n"), 0o644)) })), stops(ServiceUp, ReasonAccount, ReasonUnit)},
		"root's, and a third account's runs":                                {of(changes, both(nothing, runs(4711))), restarts(ServiceUp, ReasonDaemon)},
		"root's, a third account's runs, and not loaded since":              {of(changes, both(nothing, both(loads("", "yes"), runs(4711)))), restarts(ServiceUp, ReasonNotLoaded, ReasonDaemon)},
		"root's by another unit, and not loaded since":                      {of(changes, both(both(nothing, loads("", "yes")), func(t *testing.T, m *changing) { must(t, os.WriteFile(m.unit, []byte(read(t, m.unit)+"\n"), 0o644)) })), restarts(ServiceUp, ReasonUnit, ReasonNotLoaded)},
		"root's, and another program runs":                                  {of(changes, both(nothing, runs(0, "/opt/other", "serve"))), leaves(ServiceUp)},
		"root's, and a drop-in with a date to come": {of(changes, both(nothing, both(loads("", "yes"), func(t *testing.T, m *changing) {
			at := file{at: "/etc/systemd/system/6net-connector.service.d/override.conf", text: "[Service]\nNice=5\n"}.put(t, m.opts.Root)
			must(t, os.Chtimes(at, time.Time{}, time.Now().Add(time.Hour)))
			listing(&m.opts, func() (string, error) { return "DropInPaths=" + at + "\n", nil })
		}))), leaves(ServiceUp)},
		"root's, and a drop-in that leads nowhere": {of(changes, both(nothing, both(loads("", "yes"), func(t *testing.T, m *changing) {
			file{at: "/etc/systemd/system/service.d/override.conf", link: "/nonexistent/sixnet-test"}.put(t, m.opts.Root)
		}))), leaves(ServiceUp)},
		"root's, and a drop-in by another name with a heading that does not end": {of(changes, both(nothing, both(loads("", "yes"), func(t *testing.T, m *changing) {
			at := file{at: "/etc/systemd/system/another-name.service.d/a.conf", text: "[Service]\nNice=5\n[Unit\n"}.put(t, m.opts.Root)
			listing(&m.opts, func() (string, error) { return "DropInPaths=" + at + "\n", nil })
		}))), leaves(ServiceUp)},
		"root's, and a drop-in that systemd has not read":              {of(changes, both(nothing, notRead(file{at: "/etc/systemd/system/6net-connector.service.d/a.conf", text: "[Service]\nNice=5\n"}))), restarts(ServiceUp, ReasonNotLoaded)},
		"root's, and one for this boot that systemd has not read":      {of(changes, both(nothing, notRead(file{at: "/run/systemd/system/6net-connector.service.d/a.conf", text: "[Service]\nNice=5\n"}))), restarts(ServiceUp, ReasonNotLoaded)},
		"root's, and an empty one that systemd does not list":          {of(changes, both(nothing, notRead(file{at: "/etc/systemd/system/6net-connector.service.d/a.conf"}))), leaves(ServiceUp)},
		"root's, and a masked one that systemd does not list":          {of(changes, both(nothing, notRead(file{at: "/etc/systemd/system/6net-connector.service.d/a.conf", link: "/dev/null"}))), leaves(ServiceUp)},
		"root's, and one for every service that systemd does not list": {of(changes, both(nothing, notRead(file{at: "/etc/systemd/system/service.d/a.conf", text: "[Service]\nNice=5\n"}))), leaves(ServiceUp)},
		"root's, and one for a part of its name that it does not list": {of(changes, both(nothing, notRead(file{at: "/etc/systemd/system/6net-.service.d/a.conf", text: "[Service]\nNice=5\n"}))), leaves(ServiceUp)},
		"root's, and one of a package's that it does not list":         {of(changes, both(nothing, notRead(file{at: "/usr/lib/systemd/system/6net-connector.service.d/a.conf", text: "[Service]\nNice=5\n"}))), leaves(ServiceUp)},
		"root's, and one whose name not every systemd writes":          {of(changes, both(nothing, notRead(file{at: "/etc/systemd/system/6net-connector.service.d/a b.conf", text: "[Service]\nNice=5\n"}))), leaves(ServiceUp)},
		"root's, and a drop-in that was loaded and is gone": {of(changes, both(nothing, both(loads("", "yes"), func(t *testing.T, m *changing) {
			at := filepath.Join(m.opts.Root, "/etc/systemd/system/6net-connector.service.d/gone.conf")
			listing(&m.opts, func() (string, error) { return "DropInPaths=" + at + "\n", nil })
		}))), restarts(ServiceUp, ReasonNotLoaded)},
		"root's, and a directory with a drop-in's name": {of(changes, both(nothing, both(loads("", "yes"), func(t *testing.T, m *changing) {
			file{at: "/etc/systemd/system/6net-connector.service.d/a.conf", dir: true}.put(t, m.opts.Root)
		}))), leaves(ServiceUp)},
		"root's by another unit, and the command of that one runs": {of(changes, both(both(nothing, runs(0, "ITS OWN", "serve")), func(t *testing.T, m *changing) { must(t, os.WriteFile(m.unit, []byte(read(t, m.unit)+"\n"), 0o644)) })), restarts(ServiceUp, ReasonUnit)},
		"root's, and another command runs":                         {of(changes, both(nothing, runs(0, "ITS OWN", "serve"))), restarts(ServiceUp, ReasonDaemon)},
		"root's, and a drop-in's command runs":                     {of(changes, both(nothing, both(runs(0, "ITS OWN", "serve"), dropIn("[Service]\nExecStart=\nExecStart=/usr/local/bin/6net serve\n")))), leaves(ServiceUp)},
		"root's, and a drop-in that sets something else":           {of(changes, both(nothing, both(runs(0, "ITS OWN", "serve"), dropIn("[Service]\nNice=5\n")))), restarts(ServiceUp, ReasonDaemon)},
		"root's, and what the program, a script, became": {of(changes, both(nothing, both(runs(0, "/bin/sh", "/usr/local/bin/6net"), func(t *testing.T, m *changing) {
			at := filepath.Join(m.opts.Root, m.opts.BinaryPath)
			must(t, os.MkdirAll(filepath.Dir(at), 0o755))
			must(t, os.WriteFile(at, []byte("#!/bin/sh\n"), 0o755))
		}))), leaves(ServiceUp)},
		"to root, with the service between its stop and its start": {of(changes, both(systemd("inactive", "0"), queue)), stops(ServiceUp, ReasonAccount, ReasonUnit)},
		"root's, the same, failed, and to be started":              {of(changes, both(nothing, both(systemd("failed", "0"), queue))), leaves(ServiceUp)},
		"macOS, the same":                               {mac(launchdRunning), leaves(ServiceUp)},
		"macOS, the same, between two starts":           {mac(launchdWaiting), leaves(ServiceUp)},
		"macOS, the same, and launchd does not hold it": {mac(""), leaves(ServiceDown)},
		"macOS, the same, and launchd has given it up":  {mac(wedged), restarts(ServiceUp, ReasonUnspawned)},
		"macOS, by another unit":                        {mac(launchdRunning, otherUnit), restarts(ServiceUp, ReasonUnit)},
		"macOS, by another unit, and given up":          {mac(wedged, otherUnit), restarts(ServiceUp, ReasonUnit)},
		"macOS, with an enrollment":                     {mac(launchdRunning, enrolls), stops(ServiceUp, ReasonEnrollment)},
		"macOS, with an enrollment, and given up":       {mac(wedged, enrolls), stops(ServiceUp, ReasonEnrollment)},
		"the same binary placed":                        {places(launchdRunning, "connector v1"), leaves(ServiceUp)},
		"another binary placed":                         {places(launchdRunning, "connector v2"), restarts(ServiceUp, ReasonBinary)},
		"another binary placed, and given up":           {places(wedged, "connector v2"), restarts(ServiceUp, ReasonBinary, ReasonUnspawned)},
		"another binary placed, by another unit":        {places(launchdRunning, "connector v2", otherUnit), restarts(ServiceUp, ReasonUnit, ReasonBinary)},
		"another binary placed, with an enrollment":     {places(launchdRunning, "connector v2", enrolls), stops(ServiceUp, ReasonEnrollment, ReasonBinary)},
		"a binary placed where a link is": {places(launchdRunning, "connector v1", func(t *testing.T, s *starts) {
			at := filepath.Join(s.opts.Root, s.opts.PlaceBinary)
			must(t, os.Rename(at, at+".it"))
			must(t, os.Symlink(at+".it", at))
		}), restarts(ServiceUp, ReasonBinary)},
	}) {
		t.Run(name, func(t *testing.T) {
			s := c.of(t)
			plan, err := s.asked(t)
			if err != nil {
				t.Fatalf("PlanInstall: %v", err)
			}
			if !samePlan(plan, c.want) {
				t.Fatalf("the plan is %+v, want %+v", plan, c.want)
			}
			if want := c.want.Way != InstallLeaves && c.want.Service != ServiceDown; plan.Interrupts() != want {
				t.Errorf("it says that it interrupts the service: %t, want %t", plan.Interrupts(), want)
			}
			ran := len(s.runner.argv())
			var said strings.Builder
			s.opts.Out = &said
			if err := Install(t.Context(), s.opts, s.runner); err != nil {
				t.Fatalf("Install: %v", err)
			}
			s.did(t, plan, ran)
			forTheUnit := plan.Way == InstallRestarts && slices.ContainsFunc(plan.Reasons, func(why InstallReason) bool {
				return why == ReasonUnit || why == ReasonNotLoaded || why == ReasonDaemon
			})
			if got := strings.Contains(said.String(), "so it runs as the unit just written says"); got != forTheUnit {
				t.Errorf("it says that it restarted the service for its unit: %t, want %t:\n%s", got, forTheUnit, said.String())
			}
		})
	}
}

// Nobody takes what comes with an error for a service that is left alone.
func TestThePlanOfAnErrorInterrupts(t *testing.T) {
	if !(InstallPlan{}).Interrupts() {
		t.Error("the zero plan interrupts nothing")
	}
	for _, way := range []InstallWay{InstallRestarts, InstallStops} {
		if !(InstallPlan{Way: way, Service: ServiceUnknown}).Interrupts() {
			t.Errorf("an install that %s a service nobody can be asked about interrupts nothing", way)
		}
	}
}

// A later release may have another way, or another word for the service. Neither is taken
// for a service that is left alone.
func TestAPlanThatIsNotKnownInterrupts(t *testing.T) {
	for _, plan := range []InstallPlan{
		{Way: "another", Service: ServiceUp}, {Way: "another", Service: ServiceUnknown}, {Way: "another", Service: "another"},
		{Way: InstallRestarts, Service: "another"}, {Way: InstallStops, Service: "another"},
	} {
		if !plan.Interrupts() {
			t.Errorf("%+v interrupts nothing", plan)
		}
	}
}

// The directory that an enrollment is read from is let go with the answer.
func TestThePlanKeepsNoDirectoryOpen(t *testing.T) {
	m := changes(t)
	seedEnrollment(t, m.opts.SourceStateDir)
	m.opts.ReplaceIdentity = true
	s := startsOf(t, m.opts, m.runner)
	leavesNothingOpen(t, func() {
		if plan, err := s.asked(t); err != nil || !slices.Contains(plan.Reasons, ReasonEnrollment) {
			t.Fatalf("PlanInstall = %+v, %v, want one with an enrollment", plan, err)
		}
	})
}

// Where nobody says whether the service runs, the plan stands, and says so.
func TestThePlanWhereTheSupervisorDoesNotAnswer(t *testing.T) {
	m := changes(t)
	show := m.opts.Show
	m.opts.Show = func(unit string, properties []string) (string, error) {
		if slices.Equal(properties, runningProperties) {
			return "", errors.New("no answer")
		}
		return show(unit, properties)
	}
	plan, err := startsOf(t, m.opts, m.runner).asked(t)
	if want := (InstallPlan{InstallStops, ServiceUnknown, []InstallReason{ReasonAccount, ReasonUnit}}); err != nil || !samePlan(plan, want) || !plan.Interrupts() {
		t.Errorf("PlanInstall = %+v, %v, want %+v, which interrupts", plan, err, want)
	}
}

// A launchctl that fails is not launchd saying that it does not hold the label: an install
// by another unit boots that label out all the same.
func TestThePlanWhereLaunchctlFails(t *testing.T) {
	s := again(t, "darwin", true, false).root()
	s.opts.BinaryPath = rootsBinary(t)
	s.runner.fail = map[string]error{"launchctl": errors.New("fork/exec /bin/launchctl: resource temporarily unavailable")}
	plan, err := s.asked(t)
	if want := (InstallPlan{InstallRestarts, ServiceUnknown, []InstallReason{ReasonUnit}}); err != nil || !samePlan(plan, want) || !plan.Interrupts() {
		t.Errorf("PlanInstall = %+v, %v, want %+v, which interrupts", plan, err, want)
	}
}

// Another account's install does something else than root's, so nobody else is told.
func TestOnlyRootIsToldWhatAnInstallWouldDo(t *testing.T) {
	m := changes(t)
	m.opts.Euid = func() int { return 1000 }
	plan, err := PlanInstall(t.Context(), m.opts, m.runner)
	if code, _ := exitcodes.Of(err); !errors.Is(err, ErrPlanNeedsRoot) || code != exitcodes.Usage || !samePlan(plan, InstallPlan{}) {
		t.Errorf("PlanInstall = %+v, %v (%d), want none, %v and %d", plan, err, code, ErrPlanNeedsRoot, exitcodes.Usage)
	}
}

// An install that is refused before it has decided what it does is refused to who
// asks, with the same error.
func TestWhatRefusesTheInstallRefusesThePlan(t *testing.T) {
	is := func(target error) func(error) bool { return func(err error) bool { return errors.Is(err, target) } }
	onUnit := func(alter func(*testing.T, *changing)) func(*testing.T) *starts {
		return func(t *testing.T) *starts {
			m := changes(t)
			alter(t, m)
			return startsOf(t, m.opts, m.runner)
		}
	}
	noIPv6 := func(o *Options) { o.CheckIPv6 = func() error { return errors.New("it is off") } }
	for name, c := range map[string]struct {
		of   func(*testing.T) *starts
		want func(error) bool
	}{
		"two binaries":                {onUnit(func(_ *testing.T, m *changing) { m.opts.PlaceBinary = "/usr/local/bin/6net" }), is(ErrBinaryAndPlaceBinary)},
		"a path that is not absolute": {onUnit(func(_ *testing.T, m *changing) { m.opts.BinaryPath, m.opts.PlaceBinary = "", "6net" }), is(ErrPlaceBinaryPath)},
		"a state directory that is a link": {onUnit(func(t *testing.T, m *changing) {
			must(t, os.Rename(m.opts.StateDir, m.opts.StateDir+".it"))
			must(t, os.Symlink(m.opts.StateDir+".it", m.opts.StateDir))
		}), is(state.ErrLinkedDir)},
		"no systemd":    {onUnit(func(_ *testing.T, m *changing) { m.opts.Booted = func() bool { return false } }), is(ErrNotBooted)},
		"a masked unit": {onUnit(func(t *testing.T, m *changing) { replace(t, m.unit, "/dev/null") }), is(ErrUnitMasked)},
		"a state directory that is another's": {onUnit(func(_ *testing.T, m *changing) {
			belongs(65534, m.opts.StateDir)
		}), is(ErrUntrustedDirectory)},
		"a binary others can change": {func(t *testing.T) *starts {
			s := firstInstall(t, "linux", true).root()
			s.opts.BinaryPath = filepath.Join(t.TempDir(), "6net")
			must(t, os.WriteFile(s.opts.BinaryPath, nil, 0o777))
			must(t, os.Chmod(s.opts.BinaryPath, 0o777))
			return s
		}, is(ErrUntrustedBinary)},
		"both filter flags": {onUnit(func(_ *testing.T, m *changing) {
			m.opts.RequireIngressFilter, m.opts.AllowUnfilteredInterface = true, true
		}), func(err error) bool { code, _ := exitcodes.Of(err); return code == exitcodes.Usage }},
		"a first join without IPv6": {func(t *testing.T) *starts {
			s := firstInstall(t, "linux", true).root()
			noIPv6(&s.opts)
			return s
		}, is(ErrNoIPv6)},
		"one that may be unenrolled, without IPv6": {func(t *testing.T) *starts {
			s := firstInstall(t, "linux", true).root()
			unenrolled(t, &s.opts)
			noIPv6(&s.opts)
			return s
		}, is(ErrNoIPv6)},
		"a second identity without IPv6": {onUnit(func(t *testing.T, m *changing) { m.stages(t); noIPv6(&m.opts) }), is(ErrNoIPv6)},
		"no identity and no enrollment": {func(t *testing.T) *starts {
			s := firstInstall(t, "linux", true).root()
			s.opts.LookupEnv = environment(nil)
			return s
		}, state.IsNoEnrollment},
		"an identity that would be replaced": {onUnit(func(t *testing.T, m *changing) {
			m.opts.LookupEnv = environment(minted(t))
		}), func(err error) bool { return errors.As(err, new(*WouldReplaceError)) }},
		"an identity at another head": {onUnit(func(_ *testing.T, m *changing) {
			m.opts.ExpectHeadURL = "https://another.example"
		}), func(err error) bool { return errors.As(err, new(*UnconfirmedHeadError)) }},
		"an identity root cannot keep": {onUnit(func(t *testing.T, m *changing) {
			m.node.NodeID = "node 01"
			must(t, (&state.Store{Dir: m.opts.StateDir}).SaveNode(m.node))
			belongs(serviceUID, filepath.Join(m.opts.StateDir, "node.json"))
		}), is(ErrUnfitIdentity)},
		"a unit of another directory": {onUnit(func(t *testing.T, m *changing) {
			m.stages(t)
			unit := unitOf(m.opts)
			unit.StateDir = filepath.Join(filepath.Dir(m.opts.StateDir), "another")
			writeUnit(t, m.opts, unit)
		}), is(ErrUnitElsewhere)},
	} {
		t.Run(name, func(t *testing.T) {
			s := c.of(t)
			_, asked := s.asked(t)
			installed := Install(t.Context(), s.opts, s.runner)
			if !c.want(installed) {
				t.Fatalf("Install = %v: the test set up something else", installed)
			}
			if !c.want(asked) || asked.Error() != installed.Error() {
				t.Errorf("PlanInstall = %v\nwant what Install answers, %v", asked, installed)
			}
			askedCode, _ := exitcodes.Of(asked)
			if code, _ := exitcodes.Of(installed); askedCode != code {
				t.Errorf("PlanInstall's exit code is %d, want %d", askedCode, code)
			}
		})
	}
}

// A machine that has joined is not refused for its IPv6, and the system is not asked:
// the question may change something in the kernel for a moment.
func TestThePlanAsksAboutIPv6OnlyWhereItDecides(t *testing.T) {
	m := changes(t)
	m.opts.CheckIPv6 = func() error { t.Error("IPv6 was asked about"); return nil }
	if _, err := PlanInstall(t.Context(), m.opts, m.runner); err != nil {
		t.Errorf("PlanInstall: %v", err)
	}
}

// What was asked on a context that has ended may not have been answered.
func TestACancelledQuestionHasNoPlan(t *testing.T) {
	for _, goos := range []string{"linux", "darwin"} {
		s := again(t, goos, true, false).root()
		s.opts.BinaryPath = rootsBinary(t)
		ctx, cancel := context.WithCancel(t.Context())
		cancel()
		if plan, err := PlanInstall(ctx, s.opts, s.runner); !errors.Is(err, context.Canceled) || !samePlan(plan, InstallPlan{}) {
			t.Errorf("%s: PlanInstall = %+v, %v, want none and %v", goos, plan, err, context.Canceled)
		}
	}
}

// Every reason there is to restart or to stop a service that is up, or may be, interrupts
// it, one that is not known here among them.
func TestEveryReasonInterruptsAServiceThatIsUp(t *testing.T) {
	for _, reason := range append(slices.Collect(maps.Keys(reasonsWords)), "one of a later release") {
		for _, way := range []InstallWay{InstallRestarts, InstallStops} {
			for now, want := range map[ServiceNow]bool{ServiceUp: true, ServiceUnknown: true, ServiceDown: false} {
				if got := (InstallPlan{way, now, []InstallReason{reason}}).Interrupts(); got != want {
					t.Errorf("%s for %q, and the service is %s: Interrupts is %t", way, reason, now, got)
				}
			}
		}
	}
}

// The plan as a sentence has the way, and each reason's own words, and is fit for a
// terminal whatever is in it.
func TestThePlanInWords(t *testing.T) {
	plan := func(way InstallWay, now ServiceNow, why ...InstallReason) InstallPlan {
		return InstallPlan{way, now, why}
	}
	for _, c := range []struct {
		plan InstallPlan
		want string
	}{
		{plan(InstallLeaves, ServiceUp), "the service will be left as it is"},
		{plan(InstallLeaves, ServiceUnknown), "the service will be left as it is"},
		{plan(InstallLeaves, ServiceDown), "the service is down, and will be started"},
		{plan(InstallStops, ServiceUp, ReasonEnrollment), "the service will be stopped, and started again: there is an enrollment for its daemon"},
		{plan(InstallStops, ServiceUp, ReasonAccount), "the service will be stopped, and started again: its daemon or its state directory changes accounts"},
		{plan(InstallStops, ServiceDown, ReasonAccount, ReasonUnit), "the service is down, and will be started: its daemon or its state directory changes accounts; its file changes"},
		{plan(InstallRestarts, ServiceUp, ReasonUnit), "the service will be restarted: its file changes"},
		{plan(InstallRestarts, ServiceUnknown, ReasonNotLoaded), "the service will be restarted: its file or a drop-in has changed since systemd loaded it, and which of them is not known"},
		{plan(InstallRestarts, ServiceUp, ReasonDaemon), "the service will be restarted: its daemon was started with another command, or as another account, than its file says"},
		{plan(InstallRestarts, ServiceUp, ReasonBinary), "the service will be restarted: its program changes"},
		{plan(InstallRestarts, ServiceUp, ReasonUnspawned), "the service will be restarted: launchd has given up starting it"},
		{plan(InstallRestarts, ServiceUp), "the service will be restarted"},
		{plan(InstallRestarts, ServiceUp, "a\x1b[2Jb"), "the service will be restarted: a\uFFFD[2Jb"},
		{plan("another way", ServiceUp, ReasonUnit), "it is not known what will be done to the service"},
		{InstallPlan{}, "it is not known what will be done to the service"},
	} {
		if got := c.plan.String(); got != c.want {
			t.Errorf("%#v is %q, want %q", c.plan, got, c.want)
		}
	}
}
