package supervise

import (
	"context"
	"errors"
	"fmt"
	"os"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/state"
)

const keptOutUnit = "6net-connector.service"

// shortly has an install look for its daemon for a moment only.
func shortly(t *testing.T) {
	t.Helper()
	wait, last, step := startWait, startLast, startStep
	t.Cleanup(func() { startWait, startLast, startStep = wait, last, step })
	startWait, startLast, startStep = 60*time.Millisecond, 20*time.Millisecond, time.Millisecond
}

// lockers are processes by what the system says of them: systemd itself, the
// service's daemon and a child of it that left its group, and others.
var lockers = map[int]struct {
	parent int
	group  string
}{
	1:  {0, "/init.scope"},
	10: {1, "/system.slice/" + keptOutUnit},
	11: {10, "/system.slice/" + keptOutUnit + "/inside"},
	12: {10, "/elsewhere"},
	20: {1, "/user.slice/user-1000.slice/session-1.scope"},
	21: {1, "/system.slice/another.service"},
	// A person's own service by the same name.
	22: {1, "/user.slice/user-1000.slice/user@1000.service/app.slice/" + keptOutUnit},
	// A container's.
	23: {1, "/machine.slice/a.scope/system.slice/other.service/system.slice/" + keptOutUnit},
	// One whose engine gives it a scope of this machine's systemd.
	24: {1, "/machine.slice/libpod-abc.scope/container/system.slice/" + keptOutUnit},
	30: {1, "/"},
	31: {32, "/user.slice"}, // Its parent cannot be read.
}

func kinOfLockers(pid int) (int, string, error) {
	p, known := lockers[pid]
	if !known {
		return 0, "", fmt.Errorf("process %d is not there", pid)
	}
	return p.parent, p.group, nil
}

// table answers each look at the lock table with what look says of it, by its
// number from 0, and counts them.
func table(m *changing, look func(n int) ([]state.LockHolder, error)) *int {
	looks := 0
	m.opts.Kin = kinOfLockers
	m.opts.look.locked = func(dir string) ([]state.LockHolder, error) {
		if dir != m.opts.StateDir {
			return nil, errors.New("another directory")
		}
		looks++
		return look(looks - 1)
	}
	return &looks
}

// An install that started the service says who has the state directory where it is
// not the service: the process that is named at every look of the last part, with no
// process of the service on the directory. Everything else it does it has done.
func TestAnInstallWhoseDaemonIsKeptOutSaysSo(t *testing.T) {
	shortly(t)
	on := func(pid int) state.LockHolder {
		return state.LockHolder{PID: pid, UID: 998, Command: "other", Directory: true}
	}
	file := func(pid int) state.LockHolder { h := on(pid); h.Directory = false; return h }
	ended := on(40)
	ended.Ended, ended.UID, ended.Command = true, -1, ""
	colored := on(20)
	colored.Command = "a\x1b[2Jb"
	turned := on(20)
	turned.Command = "a\u202eb\u200bc"
	always := func(all ...state.LockHolder) func(int) ([]state.LockHolder, error) {
		return func(int) ([]state.LockHolder, error) { return all, nil }
	}
	var begun time.Time
	held := func(pid int) []KeptOutHolder { return []KeptOutHolder{{PID: pid, UID: 998, Command: "other"}} }
	for name, c := range map[string]struct {
		look  func(n int) ([]state.LockHolder, error)
		want  []KeptOutHolder
		note  string
		looks int // how many there are, where the first answer ends them
	}{
		"another process":                      {look: always(on(20)), want: held(20)},
		"another service":                      {look: always(on(21)), want: held(21)},
		"a person's service of the name":       {look: always(on(22)), want: held(22)},
		"a container's":                        {look: always(on(23)), want: held(23)},
		"a container's, in a scope":            {look: always(on(24)), want: held(24)},
		"another, with the lock file alone":    {look: always(file(20)), want: held(20)},
		"another, and the daemon has the file": {look: always(file(10), on(20))},
		"another, and the daemon comes for the file": {want: held(20), look: func(n int) ([]state.LockHolder, error) {
			return []state.LockHolder{on(20), file(10)}[:1+n%2], nil
		}},
		"another, and each daemon has the file once": {want: held(20), look: func(n int) ([]state.LockHolder, error) {
			return []state.LockHolder{on(20), file(10 + n%3)}, nil
		}},
		"another, and the daemon had the file before the last part": {want: held(20), look: func(n int) ([]state.LockHolder, error) {
			if n == 0 {
				begun = time.Now()
			}
			if time.Since(begun) < startWait-startLast-5*time.Millisecond {
				return []state.LockHolder{on(20), file(10)}, nil
			}
			return []state.LockHolder{on(20)}, nil
		}},
		"another, and the daemon has the file from late on": {look: func(n int) ([]state.LockHolder, error) {
			if n == 0 {
				begun = time.Now()
			}
			if time.Since(begun) < startWait-startLast/2 {
				return []state.LockHolder{on(20)}, nil
			}
			return []state.LockHolder{on(20), file(10)}, nil
		}},
		"two that share it":                      {look: always(on(20), on(21)), want: append(held(20), held(21)...)},
		"one that has ended":                     {look: always(ended), want: []KeptOutHolder{{PID: 40, Ended: true, UID: -1}}},
		"one with a name a terminal acts on":     {look: always(colored), want: []KeptOutHolder{{PID: 20, UID: 998, Command: "a\uFFFD[2Jb"}}},
		"one with a name that turns the text":    {look: always(turned), want: []KeptOutHolder{{PID: 20, UID: 998, Command: "a\uFFFDb\uFFFDc"}}},
		"the daemon":                             {look: always(on(10)), looks: 1},
		"a process in a group inside":            {look: always(on(11)), looks: 1},
		"a child of the daemon in another group": {look: always(on(12)), looks: 1},
		"the daemon, after another": {looks: 4, look: func(n int) ([]state.LockHolder, error) {
			if n < 3 {
				return []state.LockHolder{on(20)}, nil
			}
			return []state.LockHolder{on(10)}, nil
		}},
		"nobody": {look: always()},
		"another at each look": {look: func(n int) ([]state.LockHolder, error) {
			return []state.LockHolder{on(20 + n%2)}, nil
		}},
		"another at every second look": {look: func(n int) ([]state.LockHolder, error) {
			return []state.LockHolder{on(20)}[:n%2], nil
		}},
		"a table that cannot be read": {looks: 1, note: "no table", look: func(int) ([]state.LockHolder, error) { return []state.LockHolder{on(20)}, errors.New("no table") }},
		"one that cannot be read":     {look: always(on(41)), note: "process 41, which has a lock on it, cannot be read: process 41 is not there"},
		"one whose parent cannot be":  {look: always(on(31)), note: "process 31, which has a lock on it, cannot be read: process 32 is not there"},
		"one in no group":             {look: always(on(20), on(30)), note: "process 30, which has a lock on it, is in no control group"},
	} {
		// An install that stops nothing, one that stops the service for a change of
		// account, and one that stages an enrollment.
		for _, how := range []string{"plain", "a change", "staged"} {
			t.Run(name+", "+how, func(t *testing.T) {
				m := changes(t)
				switch how {
				case "plain":
					m = changesBack(t)
					m.opts.Interface = true
				case "staged":
					m.stages(t)
				}
				looks := table(m, c.look)
				// A check that did not end by itself would end here, and say so.
				ctx, stop := context.WithTimeout(t.Context(), 10*time.Second)
				defer stop()
				err := Install(ctx, m.opts, m.runner)
				var kept *KeptOutError
				if errors.As(err, &kept) != (c.want != nil) || (err != nil) != (c.want != nil) {
					t.Fatalf("Install = %v", err)
				}
				if kept != nil && (!reflect.DeepEqual(kept.Holders, c.want) || kept.Label != m.opts.withDefaults().Label || kept.StateDir != m.opts.StateDir) {
					t.Errorf("it names %+v", kept)
				}
				if errors.Is(err, state.ErrBusy) {
					t.Error("it is taken for an install that changed nothing")
				}
				if c.looks != 0 && *looks != c.looks || c.looks == 0 && *looks < 2 {
					t.Errorf("%d looks, want %d", *looks, c.looks)
				}
				// The last thing the install does, and after all it says.
				supervised := "is now supervised and will come back after a reboot, a crash and a binary swap\n"
				note := ""
				if c.note != "" {
					note = "note: whether " + m.opts.withDefaults().Label + " has its state directory could not be checked: " + c.note + "\n"
				}
				if !strings.HasSuffix(m.said.String(), supervised+note) {
					t.Errorf("it said\n%s", m.said)
				}
				want, err := RenderSystemd(unitOf(m.opts))
				must(t, err)
				if got := read(t, m.unit); got != want {
					t.Errorf("the unit is\n%s", got)
				}
				if got := ranLast(m.runner); got != "systemctl enable --now 6net-connector" {
					t.Errorf("the last command was %q", got)
				}
			})
		}
	}
}

// The end of the check is put off for a process of the service that has just come for
// the lock file, and for no other.
func TestTheCheckIsNotPutOffForAnother(t *testing.T) {
	shortly(t)
	startLast = 20 * time.Second
	m := changesBack(t)
	m.opts.Interface = true
	table(m, func(n int) ([]state.LockHolder, error) {
		return []state.LockHolder{{PID: 20 + n%2, UID: 998, Command: "other", Directory: true}}, nil
	})
	began := time.Now()
	must(t, Install(t.Context(), m.opts, m.runner))
	if took := time.Since(began); took >= startLast {
		t.Errorf("it took %v", took)
	}
}

// One that is there from the look at which the check would have ended is looked at for
// the whole of the last part, however long a look takes.
func TestADaemonThatComesAtTheEndOfTheCheckIsLookedAtInFull(t *testing.T) {
	shortly(t)
	startWait, startLast = 200*time.Millisecond, 200*time.Millisecond
	m := changesBack(t)
	m.opts.Interface = true
	table(m, func(n int) ([]state.LockHolder, error) {
		// The second look, the first that finds it, ends after startWait, and the third
		// less than startLast after that.
		time.Sleep([]time.Duration{0, 260 * time.Millisecond, 150 * time.Millisecond, 0}[min(n, 3)])
		return []state.LockHolder{
			{PID: 20, UID: 998, Command: "other", Directory: true},
			{PID: 10, UID: 0, Command: "6net"},
		}[:min(n+1, 2)], nil
	})
	must(t, Install(t.Context(), m.opts, m.runner))
}

// An install that is called off while it looks has done all there is to do.
func TestAnInstallCalledOffWhileItLooksIsDone(t *testing.T) {
	shortly(t)
	startWait = 2 * time.Second
	m := changes(t)
	var calledOff time.Time
	ctx, callOff := context.WithCancel(t.Context())
	defer callOff()
	table(m, func(n int) ([]state.LockHolder, error) {
		if n == 2 {
			calledOff = time.Now()
			callOff()
		}
		return nil, nil
	})
	must(t, Install(ctx, m.opts, m.runner))
	if took := time.Since(calledOff); took >= startWait {
		t.Errorf("it ended %v after it was called off", took)
	}
	if !strings.HasSuffix(m.said.String(), "could not be checked: context canceled\n") {
		t.Errorf("it said\n%s", m.said)
	}
}

// It is beside what else the install ends with once the daemon is started, and takes
// the place of neither.
func TestAnInstallWhoseDaemonIsKeptOutNamesTheCopyThatIsLeftToo(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root removes what a mode forbids")
	}
	shortly(t)
	opts, runner := served(t, "linux")
	seedEnrollment(t, opts.SourceStateDir)
	must(t, os.Chmod(opts.SourceStateDir, 0o500))
	t.Cleanup(func() { os.Chmod(opts.SourceStateDir, 0o700) })
	opts.Kin = kinOfLockers
	opts.look.locked = func(string) ([]state.LockHolder, error) { return []state.LockHolder{{PID: 20, UID: 998}}, nil }

	err := Install(t.Context(), opts, runner)
	var kept *KeptOutError
	if !errors.As(err, &kept) || kept.Holders[0].PID != 20 {
		t.Errorf("Install = %v", err)
	}
	says(t, err, "process 20, of uid 998, holds the lock", "clearing the enrollment from "+opts.SourceStateDir, "is a second copy")
}

// An install that is refused before it writes anything, for a directory that is held
// with no process of the service, says who has it where the table names anyone.
func TestTheRefusalOfAHeldDirectoryNamesWhoHasIt(t *testing.T) {
	const before, after = "It is not the installed service, which has no process running. ", "Nothing of the installation was written, and nothing was stopped"
	for name, c := range map[string]struct {
		unit bool
		pids []int
		want string
	}{
		"nobody, and no unit": {want: before + after},
		"one, and no unit":    {pids: []int{4321}, want: before + "The system's lock table names process 4321 as what took its lock. " + after},
		"one, and a unit":     {unit: true, pids: []int{4321}, want: before + "The system's lock table names process 4321 as what took its lock. " + after},
		"two, and a unit":     {unit: true, pids: []int{4321, 7}, want: before + "The system's lock table names process 4321 and process 7 as what took its lock. " + after},
	} {
		t.Run(name, func(t *testing.T) {
			opts := options(t, "linux")
			if c.unit {
				writeUnit(t, opts, unitOf(opts))
			}
			asked := 0
			opts.Show = saysRunning("inactive", "0", &asked)
			opts.Holders = func(string) []int { return c.pids }
			seedEnrollment(t, opts.SourceStateDir)
			release, err := state.Occupy(opts.StateDir)
			must(t, err)
			defer release()
			err = Install(t.Context(), opts, &stepped{fakeRunner: &fakeRunner{}})
			if !errors.Is(err, state.ErrBusy) {
				t.Errorf("Install = %v", err)
			}
			says(t, err, c.want)
		})
	}
}

// What it says of each.
func TestWhatAnInstallWhoseDaemonIsKeptOutSays(t *testing.T) {
	one := KeptOutHolder{PID: 4321, UID: 998, Command: "na\x1bme\u202e"}
	ended := KeptOutHolder{PID: 4321, UID: -1, Ended: true}
	const begins = "supervise: io.6net.connector is installed and was started, and cannot run yet: "
	const ends = ", and the service runs: systemd starts it again every two seconds. Install need not be run again"
	for want, holders := range map[string][]KeptOutHolder{
		"process 4321 (na\uFFFDme\uFFFD), of uid 998, holds the lock on its state directory, /var/lib/6net, and is no process of the service. Nothing was done to that process. End it":                                                                                       {one},
		"process 4321, which has ended since, took the lock on its state directory, /var/lib/6net, and what it handed the directory to still holds it. Nothing was done to what holds it. Stop whatever has the directory open":                                               {ended},
		"process 4321 (na\uFFFDme\uFFFD), of uid 998, holds the lock on its state directory, /var/lib/6net, and is no process of the service, and process 7 holds the lock on that directory and is no process of the service. Nothing was done to those processes. End them": {one, {PID: 7, UID: -1}},
	} {
		err := &KeptOutError{Label: "io.6net.connector", StateDir: "/var/lib/6net", Holders: holders}
		if got := err.Error(); got != begins+want+ends {
			t.Errorf("it says\n%s\nwant\n%s", got, begins+want+ends)
		}
	}
}

// A service is this machine's systemd's where its group is, from where that systemd
// has its own.
func TestInGroupOf(t *testing.T) {
	const unit = keptOutUnit
	for _, c := range []struct {
		first, group string
		is           bool
	}{
		{"/init.scope", "/system.slice/" + unit, true},
		{"/init.scope", "/system.slice/" + unit + "/payload", true},
		{"/", "/system.slice/" + unit, true},
		{"/init.scope", "/system.slice/another.service", false},
		{"/init.scope", "/system.slice/another.service/" + unit, false},
		{"/init.scope", "/system.slice/x" + unit, false},
		{"/init.scope", "/system.slice/docker-abc.scope/system.slice/" + unit, false},
		{"/init.scope", "/machine.slice/libpod-abc.scope/container/system.slice/" + unit, false},
		{"/init.scope", "/", false},
		// In a container that sees the groups of the machine it is on.
		{"/system.slice/docker-abc.scope/init.scope", "/system.slice/docker-abc.scope/system.slice/" + unit, true},
		{"/system.slice/engine.service/abc/init.scope", "/system.slice/engine.service/abc/system.slice/" + unit, true},
		{"/system.slice/engine.service/abc/init.scope", "/system.slice/" + unit, false},
		{"/system.slice/engine.service/abc/init.scope", "/system.slice/engine.service/abcd/system.slice/" + unit, false},
	} {
		if got := inGroupOf(unit, c.first, c.group); got != c.is {
			t.Errorf("%s, with systemd in %s: %t", c.group, c.first, got)
		}
	}
}
