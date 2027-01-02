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

	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/state"
)

// nothingDone fails the test unless the install ran nothing, left the unit as
// it read, and left the directory and its identity as they were.
func nothingDone(t *testing.T, opts Options, runner *stepped, unit, before string, node state.Node) {
	t.Helper()
	if len(runner.calls) != 0 {
		t.Errorf("commands were run:\n%v", runner.argv())
	}
	if got := unitText(t, opts); got != unit {
		t.Errorf("the unit was written:\n%s", got)
	}
	if got := everything(t, opts.StateDir); got != before {
		t.Errorf("the state directory changed:\n%s\nwas:\n%s", got, before)
	}
	whole(t, opts.StateDir, node)
}

// otherDirectory is a second state directory, and what the system knows it
// by.
func otherDirectory(t *testing.T) (string, os.FileInfo) {
	t.Helper()
	dir := filepath.Join(t.TempDir(), "other", "6net")
	if err := os.MkdirAll(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	info, err := os.Stat(dir)
	if err != nil {
		t.Fatal(err)
	}
	return dir, info
}

// asksOfTheProcess counts how often an install asks systemd for the
// service's process.
func asksOfTheProcess(opts *Options) *int {
	asked := 0
	opts.Show = saysRunning("active", "4242", &asked)
	return &asked
}

// A daemon that takes no lock is a daemon all the same. `6net serve` holds
// its state directory; the other ways a program runs a device (sixnet/join,
// the egress modes, sixnet/embedded, 6net-gateway) took no lock at
// client/v0.3.3, and a unit by the service's name runs those too. An install
// over such a daemon waited three seconds for it to take a lock it never
// takes, refused, and refused again on every run after. A directory nothing
// holds, under a service with a daemon, is what an install has always gone
// on over, and it goes on: the daemon is stopped, and the enrollment staged.
func TestAnInstallGoesOnOverADaemonThatHoldsNoLock(t *testing.T) {
	// The control: a daemon that holds its directory, and how often systemd
	// is asked for its process then.
	control, held, _ := replacing(t, "linux")
	want := asksOfTheProcess(&control)
	if err := Install(context.Background(), control, held); err != nil {
		t.Fatalf("Install over a daemon that holds its directory: %v", err)
	}

	other, otherInfo := otherDirectory(t)
	for name, tc := range map[string]struct {
		holds func(opts Options) []state.HeldDirectory
		kin   processes
	}{
		"and the table names nobody": {},
		"and the table names another program's directory": {
			holds: func(Options) []state.HeldDirectory {
				return []state.HeldDirectory{{PID: 999, Path: other, Info: otherInfo}}
			},
			kin: processes{daemonPID: {1, serviceGroup}, 999: {1, loginGroup}},
		},
		"and a process that cannot be read holds another directory": {
			holds: func(Options) []state.HeldDirectory {
				return []state.HeldDirectory{{PID: 999, Path: other, Info: otherInfo}}
			},
			kin: processes{daemonPID: {1, serviceGroup}},
		},
		"and a process holds another directory, on a machine whose groups cannot be read": {
			holds: func(Options) []state.HeldDirectory {
				return []state.HeldDirectory{{PID: 999, Path: other, Info: otherInfo}}
			},
			kin: processes{999: {1, loginGroup}},
		},
		"and the daemon has come for it since the lock was asked": {
			holds: func(opts Options) []state.HeldDirectory {
				info, err := os.Stat(opts.StateDir)
				if err != nil {
					t.Fatal(err)
				}
				return []state.HeldDirectory{{PID: daemonPID, Path: other, Info: otherInfo}, {PID: daemonPID, Path: opts.StateDir, Info: info}}
			},
		},
	} {
		t.Run(name, func(t *testing.T) {
			opts, runner, _ := replacing(t, "linux")
			// The daemon runs, and holds nothing.
			runner.letGo()
			asked := asksOfTheProcess(&opts)
			opts.Holders = func(string) []int {
				t.Error("the table was asked who holds a directory that nothing holds")
				return nil
			}
			if tc.holds != nil {
				opts.Holds = func() []state.HeldDirectory { return tc.holds(opts) }
			}
			opts.Kin = tc.kin.kin

			err := Install(context.Background(), opts, runner)
			if err != nil {
				t.Fatalf("Install over a daemon that holds no lock: %v", err)
			}
			if !wasRun(runner, commandsOf(t, opts).stop) {
				t.Errorf("the daemon was not stopped:\n%v", runner.argv())
			}
			if got := loadEnrollment(t, opts.StateDir); got != mintedEnrollment() {
				t.Errorf("staged %+v, want %+v", got, mintedEnrollment())
			}
			// Nothing is waited for: systemd is asked for the process as
			// often as it is over a daemon that holds its directory.
			if *asked != *want {
				t.Errorf("systemd was asked for the service's process %d times, and %d times over a daemon that holds its directory", *asked, *want)
			}
		})
	}
}

// A name says where a path leads now. With a link in the unit's
// `--state-dir` made to lead to another directory after the daemon started,
// the unit and the daemon's command line both name the link and agree, and
// the daemon is on the directory the link led to before, where the device
// is. An install went through on what the link leads to now: it stopped that
// daemon, discarded and staged in the other directory, and started a daemon
// there, with nothing said of the device it had stopped.
//
// What the name cannot be made to do is hold the daemon's lock. A service
// whose process the system's lock table names as holding another directory,
// over a directory nothing holds, is refused, and the refusal names both.
func TestAnInstallRefusesAServiceWhoseDaemonHoldsAnotherDirectory(t *testing.T) {
	for name, tc := range map[string]struct {
		holder int
		kin    processes
	}{
		"the service's main process":             {holder: daemonPID},
		"a process the main process started":     {holder: 5000, kin: processes{5000: {daemonPID, loginGroup}}},
		"one two starts from the main process":   {holder: 5001, kin: processes{5001: {5000, loginGroup}, 5000: {daemonPID, loginGroup}}},
		"one in the unit's control group":        {holder: 6000, kin: processes{daemonPID: {1, serviceGroup}, 6000: {1, serviceGroup}}},
		"one in a group inside the unit's group": {holder: 6000, kin: processes{daemonPID: {1, serviceGroup + "/supervisor"}, 6000: {1, serviceGroup + "/payload"}}},
	} {
		t.Run(name, func(t *testing.T) {
			opts, runner, node := replacing(t, "linux")
			// The daemon runs, and on another directory: nothing holds this one.
			runner.letGo()
			other, otherInfo := otherDirectory(t)
			// Another program's hold comes first, and is passed over.
			opts.Holds = func() []state.HeldDirectory {
				return []state.HeldDirectory{{PID: 999, Path: "/srv/another-program", Info: otherInfo}, {PID: tc.holder, Path: other, Info: otherInfo}}
			}
			kin := processes{999: {1, loginGroup}}
			for pid, process := range tc.kin {
				kin[pid] = process
			}
			if _, known := kin[daemonPID]; !known {
				kin[daemonPID] = struct {
					parent int
					group  string
				}{1, serviceGroup}
			}
			opts.Kin = kin.kin
			unit, before := unitText(t, opts), everything(t, opts.StateDir)

			err := Install(context.Background(), opts, runner)
			if !errors.Is(err, ErrDaemonElsewhere) {
				t.Fatalf("Install = %v, want ErrDaemonElsewhere", err)
			}
			says(t, err, "6net-connector.service is running (process 4242)", "nothing holds "+opts.StateDir,
				fmt.Sprintf("the system's lock table names process %d, which is that service's, as holding %s", tc.holder, other),
				"the path it names it by led to the other when the daemon started",
				"the device the daemon runs would have nothing running it",
				"Nothing of the installation was written, and nothing was stopped",
				"`systemctl restart 6net-connector`", "or stop it, and run the install again")
			if strings.Contains(err.Error(), "/srv/another-program") {
				t.Errorf("the refusal names a directory another program holds:\n%v", err)
			}
			if code, coded := exitcodes.Of(err); coded {
				t.Errorf("the refusal carries exit code %d, and it is a plain failure: trying again changes nothing", code)
			}
			nothingDone(t, opts, runner, unit, before, node)
		})
	}
}

// The directory the name leads to now may be one another program holds: a
// daemon started by hand on it. Held, with the service running, used to be
// taken for the service's own daemon: the install stopped the service's
// daemon, which was on the other directory, found this one still held, and
// started the service again on a directory it could not take. The system's
// lock table says who holds a directory, and when every process it names is
// known to be no process of the service, it is busy before anything is
// written or stopped.
//
// The process that took the lock need not be the one systemd calls the
// service's. A unit whose command is a wrapper that stays has the wrapper
// as its main process and the daemon under it: that was refused as busy on
// every run, with the device up, and told its daemon was on another
// directory. A holder is the service's when it is the main process, when
// its parents lead to it, or when it is in the unit's control group.
func TestAnInstallAsksTheLockTableWhoHoldsTheDirectory(t *testing.T) {
	theDaemon := struct {
		parent int
		group  string
	}{1, serviceGroup}
	for name, tc := range map[string]struct {
		holders []int
		kin     processes
		busy    bool
		// elsewhere has the table name the service's daemon as holding
		// another directory as well.
		elsewhere bool
	}{
		"only another process": {holders: []int{999}, kin: processes{daemonPID: theDaemon, 999: {1, loginGroup}}, busy: true},
		"two others":           {holders: []int{999, 1001}, kin: processes{daemonPID: theDaemon, 999: {1, loginGroup}, 1001: {999, loginGroup}}, busy: true},
		"another, in a group whose name only starts as the unit's does": {holders: []int{999},
			kin: processes{daemonPID: theDaemon, 999: {1, serviceGroup + ".d/payload"}}, busy: true},
		"another, while the daemon holds another directory": {holders: []int{999}, kin: processes{daemonPID: theDaemon, 999: {1, loginGroup}}, busy: true, elsewhere: true},
		"the daemon":                         {holders: []int{daemonPID}},
		"another and then the daemon":        {holders: []int{999, daemonPID}, kin: processes{daemonPID: theDaemon, 999: {1, loginGroup}}},
		"the daemon and then another":        {holders: []int{daemonPID, 999}, kin: processes{daemonPID: theDaemon, 999: {1, loginGroup}}},
		"a wrapper's daemon":                 {holders: []int{5000}, kin: processes{daemonPID: theDaemon, 5000: {daemonPID, loginGroup}}},
		"a wrapper's daemon, two starts on":  {holders: []int{5001}, kin: processes{daemonPID: theDaemon, 5001: {5000, loginGroup}, 5000: {daemonPID, loginGroup}}},
		"one that left its parent":           {holders: []int{6000}, kin: processes{daemonPID: theDaemon, 6000: {1, serviceGroup}}},
		"one in a group inside the unit's":   {holders: []int{6000}, kin: processes{daemonPID: {1, serviceGroup + "/supervisor"}, 6000: {1, serviceGroup + "/payload"}}},
		"a process that cannot be read":      {holders: []int{999}, kin: processes{daemonPID: theDaemon}},
		"a daemon whose group is not known":  {holders: []int{999}, kin: processes{999: {1, loginGroup}}},
		"a daemon in no group of a unit":     {holders: []int{999}, kin: processes{daemonPID: {1, "/"}, 999: {1, loginGroup}}},
		"a parent that cannot be read":       {holders: []int{999}, kin: processes{daemonPID: theDaemon, 999: {998, loginGroup}}},
		"nobody the table names":             {},
		"nobody, and the table has no kin":   {kin: processes{}},
		"another whose parents go in a ring": {holders: []int{999}, kin: processes{daemonPID: theDaemon, 999: {998, loginGroup}, 998: {999, loginGroup}}},
	} {
		t.Run(name, func(t *testing.T) {
			opts, runner, node := replacing(t, "linux")
			opts.Holders = func(dir string) []int {
				if dir != opts.StateDir {
					t.Errorf("the table was asked about %s, want %s", dir, opts.StateDir)
				}
				return tc.holders
			}
			opts.Kin = tc.kin.kin
			other, otherInfo := otherDirectory(t)
			if tc.elsewhere {
				opts.Holds = func() []state.HeldDirectory {
					return []state.HeldDirectory{{PID: daemonPID, Path: other, Info: otherInfo}}
				}
			}
			unit, before := unitText(t, opts), everything(t, opts.StateDir)

			err := Install(context.Background(), opts, runner)
			if !tc.busy {
				if err != nil {
					t.Fatalf("Install: %v", err)
				}
				if got := loadEnrollment(t, opts.StateDir); got != mintedEnrollment() {
					t.Errorf("staged %+v, want %+v", got, mintedEnrollment())
				}
				return
			}
			if code, _ := exitcodes.Of(err); !errors.Is(err, state.ErrBusy) || code != exitcodes.Temporary {
				t.Fatalf("Install = %v (exit code %d), want state.ErrBusy with the temporary code", err, code)
			}
			if errors.Is(err, ErrDaemonElsewhere) {
				t.Errorf("the refusal is ErrDaemonElsewhere, and the directory is held:\n%v", err)
			}
			says(t, err, "The system's lock table names process 999", "that is no process of the installed service",
				"the service's main process is 4242", "was not started by it and is not in its control group",
				"Nothing of the installation was written, and nothing was stopped", "Stop what holds the directory, or the service if it is the service that runs it, and run install again")
			if len(tc.holders) == 2 {
				says(t, err, "process 999 and process 1001")
			}
			// Where the daemon is, is said only when the table showed it.
			onAnother := strings.Contains(err.Error(), "another directory") || strings.Contains(err.Error(), "`systemctl restart")
			switch {
			case tc.elsewhere:
				says(t, err, "The service's own daemon holds "+other+" (process 4242)", "`systemctl restart 6net-connector`")
			case onAnother || strings.Contains(err.Error(), other):
				t.Errorf("the refusal says where the service's daemon is, or to restart it, and nothing showed that:\n%v", err)
			}
			nothingDone(t, opts, runner, unit, before, node)
		})
	}
}

// With nothing holding the directory, whether the service has a daemon is
// what decides, and a systemd that cannot be asked is a refusal: it used to
// be gone on with, unasked. It is a plain failure, as the same failure is
// where an install asks systemd anything else: systemd not answering is not
// a directory that is busy for a moment.
func TestAFreeDirectoryUnderAServiceThatCannotBeAskedAboutIsRefused(t *testing.T) {
	for name, held := range map[string]bool{"nothing holds the directory": false, "the directory is held": true} {
		t.Run(name, func(t *testing.T) {
			opts, runner, node := replacing(t, "linux")
			if !held {
				runner.letGo()
			}
			counted, asked := 0, 0
			answers := saysRunning("active", "4242", &counted)
			opts.Show = func(unit string, properties []string) (string, error) {
				if slices.Equal(properties, runningProperties) {
					// What runs is asked about twice before this question.
					if asked++; asked > 2 {
						return "", errors.New("Failed to connect to bus")
					}
				}
				return answers(unit, properties)
			}
			unit, before := unitText(t, opts), everything(t, opts.StateDir)

			err := Install(context.Background(), opts, runner)
			if err == nil || errors.Is(err, ErrDaemonElsewhere) {
				t.Fatalf("Install = %v, want a refusal that says systemd could not be asked", err)
			}
			says(t, err, "systemd could not be asked whether 6net-connector.service has a process", "Failed to connect to bus",
				"Nothing of the installation was written, and nothing was stopped")
			code, coded := exitcodes.Of(err)
			switch {
			case held && (code != exitcodes.Temporary || !errors.Is(err, state.ErrBusy)):
				t.Errorf("a directory that is held, with a service that cannot be asked about, is exit code %d (%t), want busy and %d:\n%v", code, coded, exitcodes.Temporary, err)
			case !held && (coded || errors.Is(err, state.ErrBusy)):
				t.Errorf("a directory nothing holds, with a service that cannot be asked about, carries exit code %d, and it is a plain failure:\n%v", code, err)
			}
			nothingDone(t, opts, runner, unit, before, node)
		})
	}
}

// The question is put where systemd can be asked for the service's process.
// launchd is asked what it always was, and an install with no unit yet, or
// with a service that is down, has no daemon to hold anything.
func TestAFreeDirectoryIsGoneOnWithWhereNoDaemonRuns(t *testing.T) {
	t.Run("the service is down", func(t *testing.T) {
		opts, runner, _ := replacing(t, "linux")
		runner.letGo()
		asked := 0
		opts.Show = saysRunning("inactive", "0", &asked)
		opts.Holds = func() []state.HeldDirectory {
			t.Error("the table was asked what a service with no process holds")
			return nil
		}
		if err := Install(context.Background(), opts, runner); err != nil {
			t.Fatalf("Install: %v", err)
		}
	})
	// A systemd that stands in is there to be asked, whatever the root: it
	// is the system that decides that launchd is not asked for a process,
	// and not only that nobody is there to ask.
	t.Run("launchd, which names no process to hold to it", func(t *testing.T) {
		opts, runner, _ := replacing(t, "darwin")
		opts.Show = func(unit string, properties []string) (string, error) {
			t.Errorf("systemd was asked about %s (%s) on macOS", unit, strings.Join(properties, ","))
			return "", errors.New("there is no systemd on macOS")
		}
		opts.Holds = func() []state.HeldDirectory {
			t.Error("the lock table was asked what a service holds on macOS")
			return nil
		}
		opts.Kin = func(pid int) (int, string, error) {
			t.Errorf("process %d was asked about on macOS", pid)
			return 0, "", errors.New("there is no such table on macOS")
		}
		if err := Install(context.Background(), opts, runner); err != nil {
			t.Fatalf("Install: %v", err)
		}
	})
}

// dropIn puts a drop-in of the unit under the install's root.
func dropIn(t *testing.T, opts Options, base, dir, text string) string {
	t.Helper()
	path := filepath.Join(opts.Root, base, dir, "override.conf")
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(text), 0o644); err != nil {
		t.Fatal(err)
	}
	return path
}

// A drop-in that sets ExecStart, under a service that is stopped. The unit
// names the directory the install was given and there is no process whose
// command line could say otherwise. An install with an identity to discard
// went through: it discarded the identity, staged the enrollment, said the
// service was supervised, and systemd started the drop-in's command, on
// whatever directory that names. It is refused before anything is written,
// wherever systemd reads drop-ins from, with a unit there or none.
func TestAnInstallThatStagesRefusesADropInThatSetsExecStart(t *testing.T) {
	const elsewhere = "[Service]\nExecStart=\nExecStart=/usr/local/bin/6net serve --state-dir /srv/elsewhere\n"
	for name, tc := range map[string]struct {
		base, dir, text string
		noUnit          bool
		says            string
	}{
		"beside the unit":                     {base: "/etc/systemd/system", dir: "6net-connector.service.d", text: elsewhere, says: "sets ExecStart"},
		"where systemd keeps what it is told": {base: "/etc/systemd/system.control", dir: "6net-connector.service.d", text: elsewhere, says: "sets ExecStart"},
		"in /run":                             {base: "/run/systemd/system", dir: "6net-connector.service.d", text: elsewhere, says: "sets ExecStart"},
		"for every unit named 6net-":          {base: "/etc/systemd/system", dir: "6net-.service.d", text: elsewhere, says: "sets ExecStart"},
		"for every service":                   {base: "/usr/lib/systemd/system", dir: "service.d", text: elsewhere, says: "sets ExecStart"},
		"with no unit yet":                    {base: "/etc/systemd/system", dir: "6net-connector.service.d", text: elsewhere, noUnit: true, says: "sets ExecStart"},
		"one systemd reads otherwise":         {base: "/etc/systemd/system", dir: "6net-connector.service.d", text: "[Service]\r\nEnvironment=A=b\r\n", says: "cannot be read to see whether it sets ExecStart: it cannot be read as systemd reads it"},
	} {
		t.Run(name, func(t *testing.T) {
			opts, runner, node := replacing(t, "linux")
			// Stopped: nothing runs, and nothing holds the directory.
			runner.letGo()
			asked := 0
			opts.Show = saysRunning("inactive", "0", &asked)
			p, _ := platformFor(opts.withDefaults())
			if tc.noUnit {
				if err := os.Remove(p.unitPath); err != nil {
					t.Fatal(err)
				}
			}
			path := dropIn(t, opts, tc.base, tc.dir, tc.text)
			before := everything(t, opts.StateDir)

			err := Install(context.Background(), opts, runner)
			if !errors.Is(err, ErrUnitDropIn) {
				t.Fatalf("Install = %v, want ErrUnitDropIn", err)
			}
			says(t, err, "its drop-in "+path+" "+tc.says, "Nothing was written, and nothing was stopped",
				"Remove the drop-in, or take ExecStart out of it", "`systemctl daemon-reload`")
			if len(runner.calls) != 0 {
				t.Errorf("commands were run:\n%v", runner.argv())
			}
			if _, statErr := os.Lstat(p.unitPath); tc.noUnit && !errors.Is(statErr, os.ErrNotExist) {
				t.Errorf("a unit was written: %v", statErr)
			}
			if got := everything(t, opts.StateDir); got != before {
				t.Errorf("the state directory changed:\n%s\nwas:\n%s", got, before)
			}
			whole(t, opts.StateDir, node)
			if _, statErr := os.Lstat(filepath.Join(opts.StateDir, lockFile)); !errors.Is(statErr, os.ErrNotExist) {
				t.Errorf("the lock was asked before the drop-ins were read: %v", statErr)
			}
		})
	}
}

// A drop-in that sets anything but ExecStart is passed over, and an install
// that stages nothing is as it was: it changes nothing in the state
// directory, and is not asked.
func TestADropInIsNoRefusalWhereItChangesNothingAnInstallDoes(t *testing.T) {
	t.Run("it sets no ExecStart", func(t *testing.T) {
		opts, runner, _ := replacing(t, "linux")
		dropIn(t, opts, "/etc/systemd/system", "6net-connector.service.d", "[Service]\nEnvironment=A=b\nLimitNOFILE=4096\n# ExecStart=/x\n")
		if err := Install(context.Background(), opts, runner); err != nil {
			t.Fatalf("Install: %v", err)
		}
		if got := loadEnrollment(t, opts.StateDir); got != mintedEnrollment() {
			t.Errorf("staged %+v, want %+v", got, mintedEnrollment())
		}
	})
	t.Run("the install stages nothing", func(t *testing.T) {
		opts, runner := served(t, "linux")
		node := exchanged(t, opts.StateDir)
		dropIn(t, opts, "/etc/systemd/system", "6net-connector.service.d", "[Service]\nExecStart=\nExecStart=/usr/local/bin/6net serve --state-dir /srv/elsewhere\n")
		if err := Install(context.Background(), opts, runner); err != nil {
			t.Fatalf("Install: %v", err)
		}
		whole(t, opts.StateDir, node)
	})
	// Where a drop-in of the property list would be, if launchd read any:
	// by the name of the file the install writes, and by each name
	// dropInDirs makes of it.
	t.Run("launchd has no drop-ins", func(t *testing.T) {
		opts, runner, _ := replacing(t, "darwin")
		p, err := platformFor(opts.withDefaults())
		if err != nil {
			t.Fatal(err)
		}
		dirs := dropInDirs(filepath.Base(p.unitPath))
		if len(dirs) < 2 {
			t.Fatalf("%s has the drop-in directories %q", p.unitPath, dirs)
		}
		for _, dir := range dirs {
			for _, base := range unitLoadPath {
				dropIn(t, opts, base, dir, "[Service]\nExecStart=/x\n")
			}
		}
		if files, err := dropInFiles(opts.Root, filepath.Base(p.unitPath)); err != nil || len(files) == 0 {
			t.Fatalf("the test put no drop-in where one of %s would be read: %q, %v", p.unitPath, files, err)
		}
		if err := Install(context.Background(), opts, runner); err != nil {
			t.Fatalf("Install: %v", err)
		}
	})
}

// A refusal over a daemon that was started with another command prints that
// command, or the directory it names, and both are what the process was
// given: the terminal's controls are taken out of them.
func TestARefusalPrintsADaemonsCommandWithoutTerminalControls(t *testing.T) {
	for name, tc := range map[string]struct {
		argv []string
		says string
	}{
		"a command that names no directory": {[]string{"/usr/local/bin/6net", "serve", "a\x1b[2J\rword"}, "was started with another command, which names no one directory (/usr/local/bin/6net serve a"},
		"another directory":                 {[]string{"/usr/local/bin/6net", "serve", "--state-dir", "/srv/else\x1b[2J\rwhere", "--interface"}, "was started on /srv/else"},
	} {
		t.Run(name, func(t *testing.T) {
			opts, runner, node := replacing(t, "linux")
			opts.Process = startedWith(tc.argv...)
			unit, before := unitText(t, opts), everything(t, opts.StateDir)

			err := Install(context.Background(), opts, runner)
			says(t, err, tc.says, "Nothing was written, and nothing was stopped")
			for _, r := range err.Error() {
				if r < 32 || r >= 127 && r <= 159 {
					t.Errorf("the refusal carries the control %#x: %q", r, err)
				}
			}
			nothingDone(t, opts, runner, unit, before, node)
		})
	}
}
