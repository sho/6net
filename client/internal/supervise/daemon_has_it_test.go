package supervise

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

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

// A name says where a path leads now. With a link in the unit's
// `--state-dir` made to lead to another directory after the daemon started,
// the unit and the daemon's command line both name the link and agree, and
// the daemon is on the directory the link led to before, where the device
// is. An install went through on what the link leads to now: it stopped that
// daemon, discarded and staged in the other directory, and started a daemon
// there, with nothing said of the device it had stopped.
//
// What the name cannot be made to do is hold the daemon's lock. A service
// with a daemon, over a directory nothing holds, is refused.
func TestAnInstallRefusesAServiceWhoseDaemonDoesNotHoldTheDirectory(t *testing.T) {
	opts, runner, node := replacing(t, "linux")
	// The daemon runs, and on another directory: nothing holds this one.
	runner.letGo()
	opts.FreeWait = 90 * time.Millisecond
	unit, before := unitText(t, opts), everything(t, opts.StateDir)

	began := time.Now()
	err := Install(context.Background(), opts, runner)
	if !errors.Is(err, ErrDaemonElsewhere) {
		t.Fatalf("Install = %v, want ErrDaemonElsewhere", err)
	}
	switch waited := time.Since(began); {
	case waited < opts.FreeWait:
		t.Errorf("the daemon was given %s to take its directory, want %s", waited, opts.FreeWait)
	case waited >= DefaultFreeWait:
		t.Errorf("the daemon was waited for %s, as long as an install that was given no wait, and this one was given %s", waited, opts.FreeWait)
	}
	says(t, err, "6net-connector.service is running (process 4242)", "its unit names "+opts.StateDir,
		"its daemon is on another, which that name led to when it started",
		"the device the daemon runs would have nothing running it",
		"Nothing of the installation was written, and nothing was stopped",
		"`systemctl restart 6net-connector`", "or stop it, and run the install again")
	if code, coded := exitcodes.Of(err); coded {
		t.Errorf("the refusal carries exit code %d, and it is a plain failure: trying again changes nothing", code)
	}
	nothingDone(t, opts, runner, unit, before, node)
}

// A daemon that systemd has only just started has not taken its directory
// yet. It is waited for, and the install goes on once it has.
func TestAnInstallWaitsForADaemonThatHasOnlyJustStarted(t *testing.T) {
	opts, runner, _ := replacing(t, "linux")
	runner.letGo()
	opts.FreeWait = 5 * time.Second

	var mu sync.Mutex
	var late func()
	runner.letGo = func() {
		mu.Lock()
		defer mu.Unlock()
		if late != nil {
			late()
		}
	}
	taken := make(chan struct{})
	go func() {
		defer close(taken)
		time.Sleep(150 * time.Millisecond)
		mu.Lock()
		defer mu.Unlock()
		late = heldAsADaemonHolds(t, opts.StateDir)
	}()

	began := time.Now()
	err := Install(context.Background(), opts, runner)
	<-taken
	if err != nil {
		t.Fatalf("Install: %v", err)
	}
	if waited := time.Since(began); waited >= opts.FreeWait {
		t.Errorf("the install took %s, and the daemon had its directory after a moment", waited)
	}
	if !wasRun(runner, commandsOf(t, opts).stop) {
		t.Errorf("the daemon was not stopped:\n%v", runner.argv())
	}
	if got := loadEnrollment(t, opts.StateDir); got != mintedEnrollment() {
		t.Errorf("staged %+v, want %+v", got, mintedEnrollment())
	}
}

// A service whose daemon is gone by the time it is asked again has nothing
// running anywhere: the directory is free, and the install goes on.
func TestAnInstallGoesOnWhenTheDaemonEndsWhileItIsWaitedFor(t *testing.T) {
	opts, runner, _ := replacing(t, "linux")
	runner.letGo()
	opts.FreeWait = 5 * time.Second
	counted, asked := 0, 0
	up, gone := saysRunning("active", "4242", &counted), saysRunning("inactive", "0", &counted)
	opts.Show = func(unit string, properties []string) (string, error) {
		if strings.Join(properties, ",") == "ActiveState,MainPID" {
			// The unit's reading asks once, and the lock's question once
			// more, of a daemon that runs. After that it has ended.
			if asked++; asked > 2 {
				return gone(unit, properties)
			}
		}
		return up(unit, properties)
	}

	began := time.Now()
	if err := Install(context.Background(), opts, runner); err != nil {
		t.Fatalf("Install: %v", err)
	}
	if waited := time.Since(began); waited >= opts.FreeWait {
		t.Errorf("the install took %s, and the daemon was gone after a moment", waited)
	}
	if got := loadEnrollment(t, opts.StateDir); got != mintedEnrollment() {
		t.Errorf("staged %+v, want %+v", got, mintedEnrollment())
	}
}

// The directory the name leads to now may be one another program holds: a
// daemon started by hand on it. Held, with the service running, used to be
// taken for the service's own daemon: the install stopped the service's
// daemon, which was on the other directory, found this one still held, and
// started the service again on a directory it could not take. The system's
// lock table says who holds a directory, and when it names only others it is
// busy before anything is written or stopped.
func TestAnInstallAsksTheLockTableWhoHoldsTheDirectory(t *testing.T) {
	for name, tc := range map[string]struct {
		holders []int
		busy    bool
	}{
		"only another process":             {holders: []int{999}, busy: true},
		"two others":                       {holders: []int{999, 1001}, busy: true},
		"the daemon":                       {holders: []int{daemonPID}},
		"the daemon and one that asks too": {holders: []int{999, daemonPID}},
		"nobody the table names":           {},
	} {
		t.Run(name, func(t *testing.T) {
			opts, runner, node := replacing(t, "linux")
			opts.Holders = func(dir string) []int {
				if dir != opts.StateDir {
					t.Errorf("the table was asked about %s, want %s", dir, opts.StateDir)
				}
				return tc.holders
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
			says(t, err, "The system's lock table names process 999", "the installed service's daemon is process 4242",
				"the service's daemon is on another directory", "Nothing of the installation was written, and nothing was stopped",
				"Stop what holds the directory, or restart the service (`systemctl restart 6net-connector`)")
			if len(tc.holders) == 2 {
				says(t, err, "process 999 and process 1001")
			}
			nothingDone(t, opts, runner, unit, before, node)
		})
	}
}

// With nothing holding the directory, whether the service has a daemon is
// what decides, and a systemd that cannot be asked is a refusal: it used to
// be gone on with, unasked.
func TestAFreeDirectoryUnderAServiceThatCannotBeAskedAboutIsRefused(t *testing.T) {
	opts, runner, node := replacing(t, "linux")
	runner.letGo()
	counted, asked := 0, 0
	answers := saysRunning("active", "4242", &counted)
	opts.Show = func(unit string, properties []string) (string, error) {
		if strings.Join(properties, ",") == "ActiveState,MainPID" {
			if asked++; asked > 1 {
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
	nothingDone(t, opts, runner, unit, before, node)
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
		if err := Install(context.Background(), opts, runner); err != nil {
			t.Fatalf("Install: %v", err)
		}
	})
	t.Run("launchd, which names no process to hold to it", func(t *testing.T) {
		opts, runner, _ := replacing(t, "darwin")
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
		"one systemd reads otherwise":         {base: "/etc/systemd/system", dir: "6net-connector.service.d", text: "[Service]\r\nEnvironment=A=b\r\n", says: "cannot be read as systemd reads it"},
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
	t.Run("launchd has no drop-ins", func(t *testing.T) {
		opts, runner, _ := replacing(t, "darwin")
		dropIn(t, opts, "/etc/systemd/system", "io.6net.connector.service.d", "[Service]\nExecStart=/x\n")
		if err := Install(context.Background(), opts, runner); err != nil {
			t.Fatalf("Install: %v", err)
		}
	})
}
