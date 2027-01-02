package supervise

import (
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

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
		"a first install on macOS, unenrolled":          {first("darwin", true, rootsAlready), leaves(ServiceDown)},
		"to root":                                       {of(changes, nil), stops(ServiceUp, ReasonAccount, ReasonUnit)},
		"to the service user":                           {of(changesBack, nil), stops(ServiceUp, ReasonAccount, ReasonUnit)},
		"to root, given already":                        {of(changes, allGiven), stops(ServiceUp, ReasonAccount, ReasonUnit)},
		"to root, with an enrollment":                   {of(changes, staged), stops(ServiceUp, ReasonEnrollment, ReasonAccount, ReasonUnit)},
		"to the service user, with an enrollment":       {of(changesBack, staged), stops(ServiceUp, ReasonEnrollment, ReasonAccount, ReasonUnit)},
		"to root, by root's unit":                       {of(changes, ownUnit), stops(ServiceUp, ReasonAccount)},
		"to the service user, by that unit":             {of(changesBack, ownUnit), stops(ServiceUp, ReasonAccount)},
		"to root, with the service down":                {of(changes, systemd("inactive", "0")), stops(ServiceDown, ReasonAccount, ReasonUnit)},
		"to root, with the service failed":              {of(changes, systemd("failed", "0")), stops(ServiceDown, ReasonAccount, ReasonUnit)},
		"to root, between two starts":                   {of(changes, systemd("activating", "0")), stops(ServiceUp, ReasonAccount, ReasonUnit)},
		"root's, the same":                              {of(changes, nothing), leaves(ServiceUp)},
		"the service user's, the same":                  {of(changesBack, nothing), leaves(ServiceUp)},
		"root's, the same, and down":                    {of(changes, both(nothing, systemd("inactive", "0"))), leaves(ServiceDown)},
		"root's, the same, and systemd does not say":    {of(changes, both(nothing, silent)), leaves(ServiceUnknown)},
		"root's, the same, with an enrollment":          {of(changes, both(nothing, staged)), stops(ServiceUp, ReasonEnrollment)},
		"the service user's, with an enrollment":        {of(changesBack, both(nothing, staged)), stops(ServiceUp, ReasonEnrollment)},
		"root's again, by another unit":                 {func(t *testing.T) *starts { return again(t, "linux", true, false) }, restarts(ServiceUp, ReasonUnit)},
		"the service user's again, by another unit":     {func(t *testing.T) *starts { return again(t, "linux", false, false) }, restarts(ServiceUp, ReasonUnit)},
		"root's again, unenrolled":                      {func(t *testing.T) *starts { s := again(t, "linux", true, false); unenrolled(t, &s.opts); return s }, restarts(ServiceUp, ReasonUnit)},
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
			s.opts.Out = io.Discard
			if err := Install(t.Context(), s.opts, s.runner); err != nil {
				t.Fatalf("Install: %v", err)
			}
			s.did(t, plan, ran)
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
