package supervise

import (
	"context"
	"errors"
	"fmt"
	"os"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/supervise/systemdtest"
)

// asRunning is o on a machine whose systemd has loaded the units under
// o.Root as they are written, and answers the second question, whether the
// service is running, with what the test says.
func asRunning(o Options, running func() (string, error), process func(pid int) ([]string, error)) Options {
	loaded := systemdtest.AsWritten(o.Root)
	o.Show = func(unit string, properties []string) (string, error) {
		if len(properties) == 2 && properties[0] == "ActiveState" {
			return running()
		}
		return loaded(unit, properties)
	}
	o.Process = process
	if o.Seen == nil {
		// The daemon finds by a name what this command finds by it.
		o.Seen = func(_ int, dir string) (os.FileInfo, error) { return os.Stat(dir) }
	}
	return o
}

// What systemd has loaded is what it starts next. A unit that was written
// again and loaded while the service ran on is loaded for one directory and
// running on another, and "the service" is then a daemon nobody asked about.
// So a service with a daemon is held to the unit by that daemon's own
// command line.
func TestADaemonStartedBeforeTheUnitWasChangedIsARefusal(t *testing.T) {
	const dir = "/var/lib/6net"
	asUnit := []string{"/usr/local/bin/6net", "serve", "--state-dir", dir, "--interface"}
	onB := []string{"/usr/local/bin/6net", "serve", "--state-dir", "/b", "--interface"}
	says := func(text string) func() (string, error) {
		return func() (string, error) { return text, nil }
	}
	started := func(argv []string) func(int) ([]string, error) {
		return func(int) ([]string, error) { return argv, nil }
	}
	never := func(int) ([]string, error) {
		return nil, errors.New("asked for a process when systemd named none")
	}

	for name, c := range map[string]struct {
		running func() (string, error)
		process func(int) ([]string, error)
		// refusal is empty where the unit reads, and otherwise every piece
		// the refusal must have.
		refusal []string
	}{
		"stopped":                  {says("MainPID=0\nActiveState=inactive\n"), never, nil},
		"failed":                   {says("MainPID=0\nActiveState=failed\n"), never, nil},
		"between two starts":       {says("MainPID=0\nActiveState=activating\n"), never, nil},
		"running its ExecStopPost": {says("MainPID=0\nActiveState=deactivating\n"), never, nil},
		"the other order of lines": {says("ActiveState=inactive\nMainPID=0\n"), never, nil},
		"running as the unit says": {says("MainPID=77\nActiveState=active\n"), started(asUnit), nil},

		"running on another directory": {says("MainPID=77\nActiveState=active\n"), started(onB),
			[]string{"names the state directory " + dir, "process 77", "was started on /b", "was not restarted", "`systemctl restart 6net-connector`", "or stop it (`systemctl stop 6net-connector`)", "and run this again"}},
		"being stopped, on another directory": {says("MainPID=77\nActiveState=deactivating\n"), started(onB),
			[]string{"was started on /b"}},
		"running without its interface": {says("MainPID=77\nActiveState=active\n"), started(asUnit[:4]),
			[]string{"another command (/usr/local/bin/6net serve --state-dir " + dir + ")", "was not restarted"}},
		"running another program": {says("MainPID=77\nActiveState=active\n"), started([]string{"/bin/sh", "-c", "sleep 1"}),
			[]string{"another command (/bin/sh -c sleep 1)"}},
		"running another binary on the same directory": {says("MainPID=77\nActiveState=active\n"), started(append([]string{"/opt/6net"}, asUnit[1:]...)),
			[]string{"another command (/opt/6net serve"}},
		"a process that cannot be read": {says("MainPID=77\nActiveState=active\n"), func(int) ([]string, error) { return nil, os.ErrPermission },
			[]string{"process 77", "cannot be read", "permission denied"}},
		"active with no process": {says("MainPID=0\nActiveState=active\n"), never,
			[]string{"is active and names no process"}},
		"reloading with no process": {says("MainPID=0\nActiveState=reloading\n"), never,
			[]string{"is reloading and names no process"}},

		"systemd does not answer the second question": {func() (string, error) { return "", errors.New("Failed to connect to bus") }, never,
			[]string{"could not be asked whether the service is running", "Failed to connect to bus"}},
		"no ActiveState":         {says("MainPID=0\n"), never, []string{"ActiveState 0 times"}},
		"no MainPID":             {says("ActiveState=inactive\n"), never, []string{"MainPID 0 times"}},
		"two of MainPID":         {says("MainPID=0\nMainPID=77\nActiveState=inactive\n"), never, []string{"MainPID 2 times"}},
		"a MainPID of no number": {says("MainPID=\nActiveState=inactive\n"), never, []string{"MainPID that is no process"}},
		"a MainPID below zero":   {says("MainPID=-1\nActiveState=inactive\n"), never, []string{"MainPID that is no process"}},
		"a line nobody asked for": {says("MainPID=0\nActiveState=inactive\nSubState=dead\n"), never,
			[]string{"no property that was asked for"}},
		"no answer at all": {says(""), never, []string{"no property that was asked for"}},
	} {
		t.Run(name, func(t *testing.T) {
			o := Options{GOOS: "linux", Root: t.TempDir(), StateDir: dir, Interface: true, BinaryPath: "/usr/local/bin/6net"}
			unitPath := installUnit(t, o)
			o = asRunning(o, c.running, c.process)

			got, err := UnitStateDir(o)
			runs, runsErr := RunsStateDir(o)
			if c.refusal == nil {
				if err != nil || got != dir || runsErr != nil || !runs {
					t.Fatalf("UnitStateDir = %q, %v; RunsStateDir = %t, %v", got, err, runs, runsErr)
				}
				return
			}
			if err == nil || runsErr == nil || runs {
				t.Fatalf("read as %q (%v), runs %t (%v), want a refusal", got, err, runs, runsErr)
			}
			for _, piece := range append(c.refusal, unitPath, "may not be what systemd runs") {
				if !strings.Contains(err.Error(), piece) || !strings.Contains(runsErr.Error(), piece) {
					t.Errorf("the refusal has no %q:\n%v", piece, err)
				}
			}
		})
	}

	// The process read is the one systemd named.
	o := Options{GOOS: "linux", Root: t.TempDir(), StateDir: dir, Interface: true, BinaryPath: "/usr/local/bin/6net"}
	installUnit(t, o)
	var asked []int
	o = asRunning(o, says("MainPID=4242\nActiveState=active\n"), func(pid int) ([]string, error) {
		asked = append(asked, pid)
		return asUnit, nil
	})
	if _, err := UnitStateDir(o); err != nil || len(asked) != 1 || asked[0] != 4242 {
		t.Fatalf("asked about processes %v (%v), want 4242 once", asked, err)
	}

	// A userspace unit is held to its own command, which has no --interface.
	o = Options{GOOS: "linux", Root: t.TempDir(), StateDir: dir, BinaryPath: "/usr/local/bin/6net"}
	installUnit(t, o)
	if _, err := UnitStateDir(asRunning(o, says("MainPID=5\nActiveState=active\n"), started(asUnit[:4]))); err != nil {
		t.Fatalf("a userspace daemon started as its unit says: %v", err)
	}
	if _, err := UnitStateDir(asRunning(o, says("MainPID=5\nActiveState=active\n"), started(asUnit))); err == nil {
		t.Fatal("a userspace unit read with an interface daemon running")
	}
}

// slowStart shortens the wait for a process to start the daemon's program,
// and sets the manager's own command line.
func slowStart(t *testing.T, wait time.Duration, manager ...string) {
	t.Helper()
	wasWait, wasStep, wasManager := programWait, programStep, managerCommand
	programWait, programStep, managerCommand = wait, time.Millisecond, func() []string { return manager }
	t.Cleanup(func() { programWait, programStep, managerCommand = wasWait, wasStep, wasManager })
}

// systemd names the service's process before the daemon's program is started
// in it. Its command line is systemd's own until then, and is read again and
// not taken for another command than the unit's.
func TestAProcessThatHasNotStartedTheDaemonYetIsReadAgain(t *testing.T) {
	const dir = "/var/lib/6net"
	asUnit := []string{"/usr/local/bin/6net", "serve", "--state-dir", dir, "--interface"}
	manager := []string{"/usr/lib/systemd/systemd", "--switched-root", "--system"}
	running := func() (string, error) { return "MainPID=77\nActiveState=active\n", nil }
	for name, before := range map[string]func() ([]string, error){
		"the manager's own": func() ([]string, error) { return manager, nil },
		"systemd-executor's": func() ([]string, error) {
			return []string{"/usr/lib/systemd/systemd-executor", "--deserialize", "79"}, nil
		},
		"the name in brackets":   func() ([]string, error) { return []string{"(6net)"}, nil },
		"the name and its blank": func() ([]string, error) { return []string{"(6net)", "", "", ""}, nil },
		"the name, cut short":    func() ([]string, error) { return []string{"(6ne"}, nil },
		"the name, its blank and what was there": func() ([]string, error) {
			return []string{"(6net)", "", "", "--deserialize", "11", "--log-level", "info"}, nil
		},
		"none, as it changes": func() ([]string, error) {
			return commandLine(77, func(string) ([]byte, error) { return nil, nil }, true, nil)
		},
	} {
		t.Run(name, func(t *testing.T) {
			unit := func(process func(int) ([]string, error)) Options {
				o := Options{GOOS: "linux", Root: t.TempDir(), StateDir: dir, Interface: true, BinaryPath: "/usr/local/bin/6net"}
				installUnit(t, o)
				return asRunning(o, running, process)
			}
			slowStart(t, time.Minute, manager...)
			looks := 0
			if got, err := UnitStateDir(unit(func(int) ([]string, error) {
				if looks++; looks < 4 {
					return before()
				}
				return asUnit, nil
			})); err != nil || got != dir || looks != 4 {
				t.Errorf("UnitStateDir = %q, %v after %d looks, want %s after 4", got, err, looks, dir)
			}

			// What it starts is held to the unit as ever.
			looks = 0
			_, err := UnitStateDir(unit(func(int) ([]string, error) {
				if looks++; looks < 4 {
					return before()
				}
				return []string{"/usr/local/bin/6net", "serve", "--state-dir", "/b", "--interface"}, nil
			}))
			says(t, err, "was started on /b")

			// One that never starts it is refused for that, and is not said
			// to run another command.
			slowStart(t, 10*time.Millisecond, manager...)
			_, err = UnitStateDir(unit(func(int) ([]string, error) { return before() }))
			says(t, err, "process 77", "the command it was started with cannot be read")
			if strings.Contains(err.Error(), "another command") {
				t.Errorf("the refusal says the process was started with another command:\n%v", err)
			}
		})
	}

	// A command that is no stage of a start is read once.
	slowStart(t, time.Minute, manager...)
	for _, argv := range [][]string{asUnit, {"/usr/lib/systemd/systemd", "--user"}, {"/srv/(6net)", "serve"}, {"/bin/sh", "-c", "(true)"}} {
		looks := 0
		got, err := Options{Process: func(int) ([]string, error) { looks++; return argv, nil }}.process(t.Context(), 77)
		if err != nil || looks != 1 || !slices.Equal(got, argv) {
			t.Errorf("%q read as %q (%v) in %d looks, want one", argv, got, err, looks)
		}
	}
	// And so is one that cannot be read.
	looks := 0
	if _, err := (Options{Process: func(int) ([]string, error) { looks++; return nil, os.ErrPermission }}).process(t.Context(), 77); !errors.Is(err, os.ErrPermission) || looks != 1 {
		t.Errorf("a process that cannot be read: %v in %d looks, want one", err, looks)
	}
}

// With nothing to stand in for it, the daemon's command line is read from
// /proc, and a process that is not there is one that cannot be read.
func TestTheDaemonsCommandLineIsReadFromProc(t *testing.T) {
	argv, err := Options{}.process(t.Context(), os.Getpid())
	if _, statErr := os.Stat("/proc/self/cmdline"); statErr != nil {
		if err == nil {
			t.Fatalf("read %v on a machine with no /proc", argv)
		}
		return
	}
	if err != nil || len(argv) == 0 || argv[0] != os.Args[0] || len(argv) != len(os.Args) {
		t.Fatalf("this process read as %q (%v), and it was started as %q", argv, err, os.Args)
	}
	if argv, err := (Options{}).process(t.Context(), 1<<30); err == nil {
		t.Fatalf("a process that is not there read as %q", argv)
	}
}

// A machine systemd did not start has nobody to ask what a unit runs. That
// is said for what it is, with what was done (nothing) and what to do, and
// systemctl is not run to say "System has not been booted with systemd".
func TestAUnitWhereSystemdIsNotRunningIsSaidPlainly(t *testing.T) {
	o := Options{GOOS: "linux", Root: t.TempDir(), StateDir: "/var/lib/6net", Interface: true, BinaryPath: "/usr/local/bin/6net"}
	unitPath := installUnit(t, o)
	o.Show = func(string, []string) (string, error) {
		t.Error("systemd was asked on a machine it did not start")
		return "", errors.New("System has not been booted with systemd as init system (PID 1). Can't operate.")
	}
	o.Process = func(int) ([]string, error) {
		t.Error("a process was asked about")
		return nil, errors.New("not asked")
	}
	for what, read := range map[string]func() (any, error){
		"UnitStateDir": func() (any, error) { return UnitStateDir(o) },
		"RunsStateDir": func() (any, error) { return RunsStateDir(o) },
	} {
		got, err := read()
		if err == nil {
			t.Fatalf("%s = %v with no systemd to ask", what, got)
		}
		for _, piece := range []string{"systemd is not running here", unitPath, "Nothing was changed", "`6net uninstall --state-dir /var/lib/6net`, as root, removes it", "this can then be run again"} {
			if !strings.Contains(err.Error(), piece) {
				t.Errorf("%s: the refusal has no %q:\n%v", what, piece, err)
			}
		}
		if strings.Contains(err.Error(), "booted") || strings.Contains(err.Error(), "may not be what systemd runs") {
			t.Errorf("%s: %v", what, err)
		}
	}

	// A unit that does not read back is refused for that first: it is true
	// of the file wherever it is.
	putUnit(t, unitPath, "[Service]\nExecStart=/bin/sh -c true\n")
	if _, err := UnitStateDir(o); err == nil || !strings.Contains(err.Error(), "is not one this program wrote") {
		t.Fatalf("a unit this program did not write, with no systemd: %v", err)
	}
}

// systemd keeps a unit it has loaded until it reads its units again, and one
// whose daemon stopped with an error for longer. After an uninstall removed
// the file, the name can still answer as loaded, from the file that is gone.
// That is this program's own leftover and no service, so the next command is
// not refused for it, unless something of it is still running.
func TestAUnitSystemdStillHoldsAfterItsFileWasRemovedIsNoService(t *testing.T) {
	const argv = "/usr/local/bin/6net serve --state-dir /var/lib/6net --interface"
	for name, c := range map[string]struct {
		running func() (string, error)
		refusal []string
	}{
		"failed, as a refused device's daemon leaves it": {func() (string, error) { return "MainPID=0\nActiveState=failed\n", nil }, nil},
		"stopped": {func() (string, error) { return "MainPID=0\nActiveState=inactive\n", nil }, nil},

		"still running":             {func() (string, error) { return "MainPID=77\nActiveState=active\n", nil }, []string{"still runs the service", "(it is active)", "`systemctl stop 6net-connector.service`", "run this again"}},
		"between two starts":        {func() (string, error) { return "MainPID=0\nActiveState=activating\n", nil }, []string{"(it is activating)", "`systemctl stop"}},
		"being stopped":             {func() (string, error) { return "MainPID=0\nActiveState=deactivating\n", nil }, []string{"(it is deactivating)"}},
		"failed and with a daemon":  {func() (string, error) { return "MainPID=77\nActiveState=failed\n", nil }, []string{"still runs the service"}},
		"systemd does not say":      {func() (string, error) { return "", errors.New("Failed to connect to bus") }, []string{"could not be asked whether it still runs a service by that name", "Failed to connect to bus"}},
		"an answer that is not one": {func() (string, error) { return "ActiveState=failed\n", nil }, []string{"could not be asked whether it still runs a service by that name", "MainPID 0 times"}},
	} {
		t.Run(name, func(t *testing.T) {
			o := Options{GOOS: "linux", Root: t.TempDir()}
			startedBySystemd(t, o.Root)
			p, err := platformFor(o.withDefaults())
			if err != nil {
				t.Fatal(err)
			}
			o.Show = func(unit string, properties []string) (string, error) {
				if len(properties) == 2 && properties[0] == "ActiveState" {
					return c.running()
				}
				return systemdtest.Answer{Unit: unit, LoadState: "loaded", FragmentPath: p.unitPath, Commands: [][]string{strings.Fields(argv)}}.Show(properties), nil
			}
			o.Process = func(int) ([]string, error) {
				t.Error("a process was read: what a leftover's daemon was started as decides nothing")
				return nil, errors.New("not asked")
			}
			err = NoUnitElsewhere(o)
			if c.refusal == nil {
				if err != nil {
					t.Fatalf("NoUnitElsewhere = %v, want this program's own leftover passed over", err)
				}
				return
			}
			if err == nil {
				t.Fatal("NoUnitElsewhere = nil")
			}
			for _, piece := range append(c.refusal, p.unitPath, "which has been removed") {
				if !strings.Contains(err.Error(), piece) {
					t.Errorf("the refusal has no %q:\n%v", piece, err)
				}
			}
			if strings.Contains(err.Error(), "does not put one") {
				t.Errorf("the refusal says the unit is somewhere install does not put one, and it is where it does:\n%v", err)
			}
		})
	}

	// Loaded from anywhere else, failed or not, it is still somebody else's.
	o := Options{GOOS: "linux", Root: t.TempDir()}
	startedBySystemd(t, o.Root)
	o.Show = func(unit string, properties []string) (string, error) {
		if len(properties) == 2 && properties[0] == "ActiveState" {
			return "MainPID=0\nActiveState=failed\n", nil
		}
		return systemdtest.Answer{Unit: unit, LoadState: "loaded", FragmentPath: "/etc/systemd/system/" + unit}.Show(properties), nil
	}
	if err := NoUnitElsewhere(o); err == nil || !strings.Contains(err.Error(), "does not put one") {
		t.Fatalf("a failed unit loaded from another root's /etc: %v", err)
	}

	// And one whose file is there after all is not a leftover.
	o = Options{GOOS: "linux", Root: t.TempDir(), StateDir: "/var/lib/6net", Interface: true, BinaryPath: "/usr/local/bin/6net"}
	unitPath := installUnit(t, o)
	o = asRunning(o, func() (string, error) { return "MainPID=0\nActiveState=failed\n", nil }, nil)
	if err := NoUnitElsewhere(o); err == nil || !strings.Contains(err.Error(), fmt.Sprintf("the unit %s appeared", unitPath)) {
		t.Fatalf("a unit that is there, asked about as if it were not: %v", err)
	}
}

// An install that is called off while it waits for the service's process to
// start the daemon's program does not wait on.
func TestTheWaitForTheDaemonsProgramEndsWithTheInstall(t *testing.T) {
	slowStart(t, time.Minute)
	opts, runner, node := replacing(t, "linux")
	asked := 0
	opts.Show = saysRunning("active", "77", &asked)
	calledOff := errors.New("called off")
	ctx, cancel := context.WithCancelCause(t.Context())
	looks := 0
	opts.Process = func(int) ([]string, error) {
		if looks++; looks == 2 {
			cancel(calledOff)
		}
		return []string{"(6net)"}, nil
	}
	unit, before := unitText(t, opts), everything(t, opts.StateDir)
	began := time.Now()

	err := Install(ctx, opts, runner)
	if !errors.Is(err, calledOff) {
		t.Fatalf("Install = %v, want %v", err, calledOff)
	}
	if took := time.Since(began); took > 30*time.Second {
		t.Errorf("it took %s, and was called off at the second look", took)
	}
	says(t, err, "Nothing was written, and nothing was stopped")
	nothingDone(t, opts, runner, unit, before, node)
}
