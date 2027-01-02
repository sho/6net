package supervise

import (
	"context"
	"errors"
	"fmt"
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

// loading has the test's systemd say what it has loaded of the unit that is installed:
// the account it starts it as, and whether a file has changed since ("yes" or "no").
func loading(opts *Options, user, stale string) {
	rest := opts.Show
	opts.Show = func(unit string, properties []string) (string, error) {
		if slices.Equal(properties, loadedProperties) {
			return "LoadState=loaded\nUser=" + user + "\nNeedDaemonReload=" + stale + "\n", nil
		}
		return rest(unit, properties)
	}
}

// A drop-in that has the service run as another account than the one the install is for
// is refused before anything is written or stopped, whether or not systemd has loaded it,
// and by whichever name of the unit systemd reads it. One that names the same account, or
// none, is in the way of nothing.
func TestADropInThatSetsAnotherAccountIsInTheWay(t *testing.T) {
	const (
		own   = "/etc/systemd/system/6net-connector.service.d/override.conf"
		lower = "/usr/lib/systemd/system/6net-connector.service.d/override.conf"
		every = "/etc/systemd/system/service.d/account.conf"
		alias = "/etc/systemd/system/another-name.service.d/account.conf"
	)
	sets := func(user string) string { return "[Service]\nUser=" + user + "\n" }
	for name, c := range map[string]struct {
		files []file
		// loaded is the account systemd starts the service as, and "" for the unit's.
		loaded string
		// lists is what it says of the drop-ins it reads, under the root.
		lists string
		// refused is the file the refusal names, and says what it says of it.
		refused, says string
		theirs        bool
	}{
		"the service user's, for root":         {files: []file{{at: own, text: sets("6net")}}, refused: own, says: "sets User=6net"},
		"root's, for the service user":         {files: []file{{at: own, text: sets("root")}}, refused: own, says: "sets User=root", theirs: true},
		"none, for the service user":           {files: []file{{at: own, text: sets("")}}, refused: own, says: "sets User=", theirs: true},
		"a third account's":                    {files: []file{{at: own, text: sets("alice")}}, refused: own, says: "sets User=alice"},
		"another number":                       {files: []file{{at: own, text: sets("4711")}}, refused: own, says: "sets User=4711", theirs: true},
		"what only systemd can tell":           {files: []file{{at: own, text: sets("%i")}}, refused: own, says: "sets User=%i"},
		"one for every service":                {files: []file{{at: every, text: sets("alice")}}, refused: every, says: "sets User=alice"},
		"the last one in the file":             {files: []file{{at: own, text: sets("root") + "User=alice\n"}}, refused: own, says: "sets User=alice"},
		"by the older reading alone":           {files: []file{{at: own, text: "[Service]\nNice=5 \\\n# x\nUser=alice\n"}}, refused: own, says: "sets User=alice"},
		"by the newer reading alone":           {files: []file{{at: own, text: "[Service]\n# x \\\nUser=alice\n"}}, refused: own, says: "sets User=alice"},
		"lines that are not read one way":      {files: []file{{at: own, text: "[Service]\nNice=5\rUser=alice\n"}}, refused: own, says: "cannot be read to see whether it sets User: it cannot be read as systemd reads it"},
		"one that systemd has loaded":          {files: []file{{at: own, text: sets("6net")}}, loaded: "6net", lists: own, refused: own, says: "sets User=6net"},
		"by another name of the unit":          {files: []file{{at: alias, text: sets("alice")}}, loaded: "alice", lists: alias, refused: alias, says: "sets User=alice"},
		"one whose name is not printed":        {loaded: "alice", lists: unprintable, says: "whose name cannot be told from its answer"},
		"root's, for root":                     {files: []file{{at: own, text: sets("0")}}},
		"the service user's, for it":           {files: []file{{at: own, text: sets("6net")}}, theirs: true},
		"the service user's number":            {files: []file{{at: own, text: sets(fmt.Sprint(serviceUID))}}, theirs: true},
		"the first is not the last":            {files: []file{{at: own, text: sets("alice") + "User=root\n"}}},
		"in another section":                   {files: []file{{at: own, text: "[Unit]\nUser=alice\n"}}},
		"in a comment":                         {files: []file{{at: own, text: "[Service]\n# User=alice\n"}}},
		"another key":                          {files: []file{{at: own, text: "[Service]\nDynamicUser=no\n"}}},
		"line ends of another system":          {files: []file{{at: own, text: "[Service]\r\nNice=5\r\n"}}},
		"one masked by a link":                 {files: []file{{at: own, link: "/dev/null"}, {at: lower, text: sets("alice")}}},
		"the service user's, loaded, and gone": {loaded: "6net", lists: own},
		"one that systemd has and is gone":     {loaded: "alice", lists: alias},
	} {
		t.Run(name, func(t *testing.T) {
			m := changes(t)
			if c.theirs {
				m = changesBack(t)
			}
			for _, f := range c.files {
				f.put(t, m.opts.Root)
			}
			user := c.loaded
			if user == "" {
				user = runsAs(read(t, m.unit))
			}
			loading(&m.opts, user, "no")
			listing(&m.opts, func() (string, error) {
				lists := c.lists
				if strings.HasPrefix(lists, "/") {
					lists = filepath.Join(m.opts.Root, lists)
				}
				return "DropInPaths=" + lists + "\n", nil
			})
			s := startsOf(t, m.opts, m.runner)
			before := everything(t, m.opts.StateDir)
			plan, asked := s.asked(t)
			err := Install(t.Context(), s.opts, s.runner)
			if c.says == "" {
				if err != nil || asked != nil {
					t.Fatalf("PlanInstall = %v, and Install = %v", asked, err)
				}
				return
			}
			if !errors.Is(err, ErrUnitDropIn) || asked == nil || asked.Error() != err.Error() {
				t.Fatalf("Install = %v, and PlanInstall = %v, want both the same ErrUnitDropIn", err, asked)
			}
			if !samePlan(plan, InstallPlan{}) || plan.Way == InstallLeaves || !plan.Interrupts() {
				t.Errorf("the plan with the error is %+v, want the empty one", plan)
			}
			if c.refused != "" {
				says(t, err, "its drop-in "+filepath.Join(m.opts.Root, c.refused)+" ")
			}
			says(t, err, c.says, "Nothing was written, and nothing was stopped", map[bool]string{false: "runs as root", true: "runs as the 6net account"}[c.theirs])
			if code, coded := exitcodes.Of(err); coded {
				t.Errorf("the refusal carries exit code %d, want a plain failure", code)
			}
			m.asItWas(t)
			if everything(t, m.opts.StateDir) != before || wasRun(m.runner, m.c.stop) || len(s.calls) != 0 {
				t.Errorf("something was done: %q", m.runner.argv())
			}
		})
	}
}

// It counts wherever systemd reads it: in the directory of the unit's own name, of the
// start of that name and of every service, in each place on the load path. One of another
// unit's does not.
func TestADropInOfAnotherAccountCountsInEveryDirectorySystemdReads(t *testing.T) {
	for _, place := range unitLoadPath {
		for name, counts := range map[string]bool{
			"6net-connector.service.d": true, "6net-.service.d": true, "service.d": true,
			"another.service.d": false, "6net.service.d": false,
		} {
			at := filepath.Join(place, name, "account.conf")
			t.Run(at, func(t *testing.T) {
				m := changes(t)
				file{at: at, text: "[Service]\nUser=alice\n"}.put(t, m.opts.Root)
				loading(&m.opts, runsAs(read(t, m.unit)), "no")
				s := startsOf(t, m.opts, m.runner)
				if _, err := s.asked(t); errors.Is(err, ErrUnitDropIn) != counts || err != nil && !counts {
					t.Fatalf("PlanInstall = %v, want it refused: %t", err, counts)
				}
			})
		}
	}
}

// One that cannot be read is refused to root, in the same words and with the same error,
// whatever it would set. A user's install gives the directory to nobody and asks neither.
func TestADropInThatCannotBeReadIsInTheWayOfRootsInstall(t *testing.T) {
	const own = "/etc/systemd/system/6net-connector.service.d/override.conf"
	for name, c := range map[string]struct {
		put  func(*testing.T, string)
		says string
		// root has nothing that it is not let read.
		unlessRoot bool
	}{
		"one nobody is let read": {func(t *testing.T, root string) {
			file{at: own, text: "[Service]\nNice=5\n", unreadable: true}.put(t, root)
		}, "cannot be read to see whether it sets User: it cannot be read", true},
		"a pipe": {func(t *testing.T, root string) {
			at := filepath.Join(root, own)
			must(t, os.MkdirAll(filepath.Dir(at), 0o755))
			must(t, unix.Mkfifo(at, 0o644))
		}, "cannot be read to see whether it sets User: it is neither a file nor a link to /dev/null", false},
		"another account's": {func(t *testing.T, root string) {
			file{at: own, text: "[Service]\nUser=alice\n"}.put(t, root)
		}, "sets User=alice", false},
	} {
		t.Run(name, func(t *testing.T) {
			if c.unlessRoot && os.Geteuid() == 0 {
				t.Skip("root reads every file")
			}
			m := changesBack(t)
			c.put(t, m.opts.Root)
			loading(&m.opts, runsAs(read(t, m.unit)), "no")
			s := startsOf(t, m.opts, m.runner)
			plan, asked := PlanInstall(t.Context(), s.opts, s.runner)
			err := Install(t.Context(), s.opts, s.runner)
			if !errors.Is(err, ErrUnitDropIn) || asked == nil || asked.Error() != err.Error() || !samePlan(plan, InstallPlan{}) {
				t.Fatalf("Install = %v, and PlanInstall = %+v, %v, want both the same ErrUnitDropIn", err, plan, asked)
			}
			says(t, err, c.says, "make it readable", "Nothing was written, and nothing was stopped")
			m.asItWas(t)

			s.opts.Euid = func() int { return 501 }
			if _, err := PlanInstall(t.Context(), s.opts, s.runner); !errors.Is(err, ErrPlanNeedsRoot) {
				t.Errorf("a user's PlanInstall = %v", err)
			}
			if err := Install(t.Context(), s.opts, s.runner); err != nil {
				t.Errorf("a user's Install = %v", err)
			}
		})
	}
}

// Where systemd does not say as what it starts the service, nothing is written.
func TestAnInstallThatCannotAskWhatIsLoadedIsRefused(t *testing.T) {
	for name, answer := range map[string]func() (string, error){
		"no answer":              func() (string, error) { return "", errors.New("no answer") },
		"no account":             func() (string, error) { return "LoadState=loaded\nNeedDaemonReload=no\n", nil },
		"two accounts":           func() (string, error) { return "LoadState=loaded\nUser=a\nUser=b\n", nil },
		"what was not asked for": func() (string, error) { return "LoadState=loaded\nUser=\nNice=5\n", nil },
	} {
		t.Run(name, func(t *testing.T) {
			m := changes(t)
			rest := m.opts.Show
			m.opts.Show = func(unit string, properties []string) (string, error) {
				if slices.Equal(properties, loadedProperties) {
					return answer()
				}
				return rest(unit, properties)
			}
			err := Install(t.Context(), m.opts, m.runner)
			if err == nil {
				t.Fatal("it was installed")
			}
			says(t, err, "systemd", "Nothing was written, and nothing was stopped")
			m.asItWas(t)
		})
	}
}

// Nothing that is read of the service's files waits for another program: a pipe by a
// drop-in's name is nobody's to fill.
func TestADropInThatIsAPipeIsNotWaitedFor(t *testing.T) {
	m := changes(t)
	at := filepath.Join(m.opts.Root, "/etc/systemd/system/6net-connector.service.d/override.conf")
	must(t, os.MkdirAll(filepath.Dir(at), 0o755))
	must(t, unix.Mkfifo(at, 0o644))
	// Whoever waits for it is let go at the end, so that the test fails and does not hang.
	done := make(chan struct{})
	go func() {
		defer close(done)
		if _, err := readDropIn(at); err == nil || !strings.Contains(err.Error(), "neither a file nor a link") {
			t.Errorf("readDropIn = %v", err)
		}
		if _, err := dropInsLeaveExecStart(m.opts.Root, "6net-connector.service"); err == nil || !strings.Contains(err.Error(), "neither a file nor a link") {
			t.Errorf("dropInsLeaveExecStart = %v", err)
		}
		if path, _ := unendedHeading([]string{at}); path != "" {
			t.Errorf("unendedHeading = %s", path)
		}
		if err := Install(t.Context(), m.opts, m.runner); !errors.Is(err, ErrUnitDropIn) {
			t.Errorf("Install = %v, want ErrUnitDropIn", err)
		}
	}()
	ends(t, done, at)
	m.asItWas(t)
}

// The account of a process is the one it was started by.
func TestTheAccountOfAProcess(t *testing.T) {
	proc := t.TempDir()
	must(t, os.Mkdir(filepath.Join(proc, "42"), 0o755))
	status := filepath.Join(proc, "42", "status")
	must(t, os.WriteFile(status, []byte("Name:\tUid: 5\nUid:\t998\t0\t0\t0\nGid:\t5\t5\t5\t5\n"), 0o644))
	if uid, err := uidOf(proc, 42); err != nil || uid != 998 {
		t.Errorf("uidOf = %d, %v, want 998", uid, err)
	}
	// It is the one systemd started it as where that is root, or where USER names one.
	environ := filepath.Join(proc, "42", "environ")
	for first, started := range map[string]bool{
		"HOME=/\x00USER=6net\x00": true, "USER=\x00": false, "USER=root\x00": false, "HOME=/\x00NOT=USER=6net\x00": false, "": false,
	} {
		must(t, os.WriteFile(environ, []byte(first), 0o644))
		if uid, err := startedAs(proc, 42); (err == nil) != started || started && uid != 998 {
			t.Errorf("with %q: startedAs = %d, %v", first, uid, err)
		}
	}
	must(t, os.Remove(environ))
	if uid, err := startedAs(proc, 42); err == nil {
		t.Errorf("with nothing to read: startedAs = %d", uid)
	}
	must(t, os.WriteFile(status, []byte("Uid:\t0\t0\t0\t0\n"), 0o644))
	if uid, err := startedAs(proc, 42); err != nil || uid != 0 {
		t.Errorf("root's: startedAs = %d, %v", uid, err)
	}
	must(t, os.WriteFile(status, []byte("Name:\ta\n"), 0o644))
	for _, pid := range []int{42, 43} {
		if uid, err := uidOf(proc, pid); err == nil {
			t.Errorf("uidOf(%d) = %d, want an error", pid, uid)
		}
	}
}

// ends waits for done, and fails where that waits for the pipe at path, which it then lets
// go.
func ends(t *testing.T, done <-chan struct{}, path string) {
	t.Helper()
	select {
	case <-done:
	case <-time.After(20 * time.Second):
		t.Error("it waits for the pipe")
		f, err := os.OpenFile(path, os.O_RDWR|unix.O_NONBLOCK, 0)
		must(t, err)
		f.Close()
		<-done
	}
}

// An install that is called off while it looks at the daemon's command writes nothing,
// also where it has nothing else to ask before the first thing it writes.
func TestAnInstallCalledOffAtTheDaemonsCommandWritesNothing(t *testing.T) {
	m := changes(t)
	belongs(m.to, append(strings.Split(everything(t, m.opts.StateDir), "\n"), m.opts.StateDir)...)
	writeUnit(t, m.opts, unitOf(m.opts))
	loading(&m.opts, "", "no")
	calledOff := errors.New("called off")
	ctx, cancel := context.WithCancelCause(t.Context())
	m.opts.Process = func(int) ([]string, error) { cancel(calledOff); return nil, calledOff }
	before := everything(t, m.opts.Root)
	err := Install(ctx, m.opts, m.runner)
	if !errors.Is(err, calledOff) {
		t.Fatalf("Install = %v, want it called off", err)
	}
	says(t, err, "Nothing was written, and nothing was stopped")
	if everything(t, m.opts.Root) != before || len(m.runner.calls) != 0 {
		t.Errorf("something was done: %q", m.runner.argv())
	}
}

// A job is counted for a service that is down, and for no other: one that runs is up
// whatever systemd has still to do with it.
func TestAJobIsCountedForAServiceThatIsDown(t *testing.T) {
	for answer, want := range map[string]struct {
		active string
		pid    int
	}{
		"ActiveState=inactive\nMainPID=0\nJob=7\n": {queued, 0},
		"ActiveState=failed\nMainPID=0\nJob=7\n":   {queued, 0},
		"ActiveState=inactive\nMainPID=0\nJob=0\n": {"inactive", 0},
		"ActiveState=inactive\nMainPID=0\nJob=\n":  {"inactive", 0},
		"ActiveState=inactive\nMainPID=0\n":        {"inactive", 0},
		"ActiveState=active\nMainPID=9\nJob=7\n":   {"active", 9},
	} {
		o := Options{Show: func(string, []string) (string, error) { return answer, nil }}
		if active, pid, err := o.running(keptOutUnit); err != nil || active != want.active || pid != want.pid {
			t.Errorf("of %q running = %q, %d, %v, want %q, %d", answer, active, pid, err, want.active, want.pid)
		}
	}
}

// Who waits for the lock is told from who holds it. Another program that waits is in the
// way. One that is the service's, or is not known to be another's, is not, and it does not
// stand in for a holder either: what has the directory is what is asked about.
func TestWhoWaitsIsToldFromWhoHolds(t *testing.T) {
	const other, child, unread = 5151, 5152, 5153
	lock := func(pid int, waits bool) state.LockHolder {
		return state.LockHolder{PID: pid, UID: -1, Directory: true, Waits: waits}
	}
	for name, c := range map[string]struct {
		locks []state.LockHolder
		says  string
	}{
		"the daemon's alone":                {[]state.LockHolder{lock(daemonPID, false)}, ""},
		"another waits":                     {[]state.LockHolder{lock(daemonPID, false), lock(other, true)}, "as waiting for its lock"},
		"its own waits":                     {[]state.LockHolder{lock(daemonPID, false), lock(child, true)}, ""},
		"one that cannot be read waits":     {[]state.LockHolder{lock(daemonPID, false), lock(unread, true)}, ""},
		"one not named waits":               {[]state.LockHolder{lock(daemonPID, false), lock(0, true)}, ""},
		"another has it, and its own waits": {[]state.LockHolder{lock(other, false), lock(child, true)}, "as what took its lock"},
	} {
		t.Run(name, func(t *testing.T) {
			m := changes(t)
			m.opts.Holders = nil
			m.opts.look = m.opts.looks()
			m.opts.look.locked = func(string) ([]state.LockHolder, error) { return c.locks, nil }
			m.opts.Kin = processes{daemonPID: {1, serviceGroup}, child: {daemonPID, serviceGroup}, other: {1, loginGroup}}.kin
			err := m.opts.anothersBeside(keptOutUnit, daemonPID, "Nothing was done")
			if c.says == "" {
				if err != nil {
					t.Errorf("it is refused: %v", err)
				}
				return
			}
			if !errors.Is(err, state.ErrBusy) {
				t.Fatalf("anothersBeside = %v, want it busy", err)
			}
			says(t, err, c.says, fmt.Sprintf("process %d", other), "Nothing was done")
		})
	}
}
