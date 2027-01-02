package supervise

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/state"
)

// stepped is a runner that tells the test of each command before it is run:
// the test looks at the state directory as it is at that moment, changes
// something under the install, or has the command fail.
type stepped struct {
	*fakeRunner
	// before is given each command that is started, as one line. An error it
	// answers is the command's failure, and the command does nothing.
	before func(line string) error
	// given is told each command with the context it was given, for a test
	// of which context that is, whether or not that context lets it start.
	given func(ctx context.Context, line string)
	// stops is the command that stops the service, and letGo what the
	// service's daemon does when it has run: it lets its state directory go
	// (heldAsADaemonHolds). A stop that fails stops nothing.
	stops string
	letGo func()
}

func (s *stepped) Run(ctx context.Context, name string, args ...string) error {
	if s.given != nil {
		s.given(ctx, strings.Join(append([]string{name}, args...), " "))
	}
	// Not started on a context that has ended, as fakeRunner.Run has it.
	if err := ctx.Err(); err != nil {
		s.unstarted = append(s.unstarted, append([]string{name}, args...))
		return err
	}
	if s.before != nil {
		if err := s.before(strings.Join(append([]string{name}, args...), " ")); err != nil {
			s.calls = append(s.calls, append([]string{name}, args...))
			return err
		}
	}
	// A context that before ended, ended while the command ran: the command
	// was started, and is taken to have finished.
	err := s.fakeRunner.run(name, args...)
	if err == nil && s.letGo != nil && strings.Join(append([]string{name}, args...), " ") == s.stops {
		s.letGo()
	}
	return err
}

// heldAsADaemonHolds takes the lock on a state directory as a daemon that
// runs holds it, making the directory when it is not there, and answers what
// lets it go. A service that systemd says has a process, over a directory
// nothing holds, is a service whose daemon is on another directory, and an
// install refuses it (daemonHasIt): so a fixture that says a daemon runs has
// it hold its directory until it is stopped.
func heldAsADaemonHolds(t *testing.T, dir string) func() {
	t.Helper()
	if err := os.MkdirAll(dir, 0o711); err != nil {
		t.Fatal(err)
	}
	d, err := os.Open(dir)
	if err != nil {
		t.Fatal(err)
	}
	if err := unix.Flock(int(d.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != nil {
		d.Close()
		t.Fatalf("holding %s as its daemon does: %v", dir, err)
	}
	var once sync.Once
	letGo := func() { once.Do(func() { d.Close() }) }
	t.Cleanup(letGo)
	return letGo
}

// daemonPID is the process the fixtures' systemd says the service has.
const daemonPID = 4242

func (s *stepped) Output(ctx context.Context, name string, args ...string) (string, error) {
	err := s.Run(ctx, name, args...)
	return s.printed, err
}

// the supervisor's commands, per platform, as the tests name them.
type commands struct{ stop, start, resume string }

func commandsOf(t *testing.T, opts Options) commands {
	t.Helper()
	p, err := platformFor(opts.withDefaults())
	if err != nil {
		t.Fatal(err)
	}
	line := func(argvs [][]string) string { return strings.Join(argvs[0], " ") }
	return commands{stop: line(p.stop), start: line(p.start), resume: line(p.resume)}
}

// served is a machine whose service is installed and whose daemon is up, as
// each supervisor says it: systemd answers active with a process, launchd
// holds the label.
func served(t *testing.T, goos string) (Options, *stepped) {
	t.Helper()
	opts := options(t, goos)
	writeUnit(t, opts, unitOf(opts))
	if goos == "linux" {
		asked := 0
		opts.Show = saysRunning("active", "4242", &asked)
		// The daemon that is running was started with the unit's command.
		opts.Process = startedWith(unitOf(opts).args()...)
	}
	runner := &stepped{fakeRunner: &fakeRunner{loaded: true, printed: launchdRunning}, letGo: func() {}}
	if goos == "linux" {
		// And it holds its state directory until it is stopped, which is
		// what the system's lock table says of it.
		runner.stops = commandsOf(t, opts).stop
		runner.letGo = heldAsADaemonHolds(t, opts.StateDir)
		opts.Holders = func(string) []int { return []int{daemonPID} }
		// And of no other directory: the table names nobody else.
		opts.Holds = func() []state.HeldDirectory { return nil }
	}
	return opts, runner
}

// processes is what a test's system says of its processes: the parent and
// the control group of each one it knows.
type processes map[int]struct {
	parent int
	group  string
}

func (p processes) kin(pid int) (parent int, group string, err error) {
	process, known := p[pid]
	if !known {
		return 0, "", fmt.Errorf("process %d cannot be read", pid)
	}
	return process.parent, process.group, nil
}

// The control group systemd keeps the installed service's processes in, and
// one that is a login's.
const (
	serviceGroup = "/system.slice/6net-connector.service"
	loginGroup   = "/user.slice/user-0.slice/session-3.scope"
)

// startedWith is a machine whose every process was started with argv.
func startedWith(argv ...string) func(int) ([]string, error) {
	return func(int) ([]string, error) { return argv, nil }
}

// launchdRunning is the part of launchd's page about a label that says its
// job has a process, and launchdWaiting the same for a job launchd holds
// and has spawned nothing for: one between two starts.
const (
	launchdRunning = "system/io.6net.connector = {\n\tactive count = 1\n\tstate = running\n\n\tprogram = /usr/local/bin/6net\n\tpid = 4242\n}\n"
	launchdWaiting = "system/io.6net.connector = {\n\tactive count = 0\n\tstate = spawn scheduled\n\n\tprogram = /usr/local/bin/6net\n}\n"
)

// replacing is served, holding an identity, with `--replace` and a fresh
// enrollment in the environment.
func replacing(t *testing.T, goos string) (Options, *stepped, state.Node) {
	t.Helper()
	opts, runner := served(t, goos)
	opts.LookupEnv = environment(minted(t))
	opts.ReplaceIdentity = true
	return opts, runner, exchanged(t, opts.StateDir)
}

// lockFile is the state directory's lock file. Whoever takes the directory's
// lock or asks it leaves one where there was none (state), an install that
// refuses before it writes anything included, and a discard keeps it: it
// holds nothing. So it is left out of what these tests say a directory
// holds, and what an install leaves of it is said once, by
// TestAnInstallLeavesTheLockFileAndNothingElse.
const lockFile = ".lock"

// namesIn is what a directory holds, at its top, but for the lock file.
func namesIn(t *testing.T, dir string) []string {
	t.Helper()
	entries, err := os.ReadDir(dir)
	if err != nil && !os.IsNotExist(err) {
		t.Fatal(err)
	}
	var names []string
	for _, e := range entries {
		if e.Name() == lockFile {
			continue
		}
		names = append(names, e.Name())
	}
	sort.Strings(names)
	return names
}

// pathsUnder is every path under a directory, by its name, as one string.
func pathsUnder(dir string) (string, error) {
	var names []string
	err := filepath.WalkDir(dir, func(path string, _ fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		names = append(names, path)
		return nil
	})
	return strings.Join(names, "\n"), err
}

// everything is every name under a directory, but for the lock file at its
// top, for "nothing in it changed".
func everything(t *testing.T, dir string) string {
	t.Helper()
	all, err := pathsUnder(dir)
	if err != nil {
		t.Fatal(err)
	}
	var kept []string
	for _, name := range strings.Split(all, "\n") {
		if name != filepath.Join(dir, lockFile) {
			kept = append(kept, name)
		}
	}
	return strings.Join(kept, "\n")
}

// lockFileIs fails unless dir holds the lock file as state makes it, a file that only
// its owner can open: one that says that it decides, or one that says nothing.
func lockFileIs(t *testing.T, marked bool, dir, when string) {
	t.Helper()
	info, err := os.Lstat(filepath.Join(dir, lockFile))
	if err != nil || !info.Mode().IsRegular() || info.Mode().Perm() != 0o600 || info.Size() != 0 != marked {
		t.Errorf("%s the lock file is %v, %v, want a file with mode 0600 that says it decides: %t", when, info, err, marked)
	}
}

// What an install leaves of the lock file. One that is refused before
// anything is written has still asked whether the directory is free, and
// that leaves the file in a directory that had none, a daemon from before
// the file's included: it is the one thing such a refusal leaves, and it
// holds nothing. One that discards an identity keeps it.
func TestAnInstallLeavesTheLockFileAndNothingElse(t *testing.T) {
	all := func(t *testing.T, dir string) string {
		t.Helper()
		names, err := pathsUnder(dir)
		if err != nil {
			t.Fatal(err)
		}
		return names
	}
	t.Run("refused before anything is written, on a directory a daemon from before the file holds", func(t *testing.T) {
		opts := options(t, "linux")
		asked := 0
		opts.Show = saysRunning("inactive", "0", &asked)
		seedEnrollment(t, opts.SourceStateDir)
		if err := os.MkdirAll(opts.StateDir, 0o700); err != nil {
			t.Fatal(err)
		}
		// As every program from before the file holds it: the directory
		// alone, and no file.
		d, err := os.Open(opts.StateDir)
		if err != nil {
			t.Fatal(err)
		}
		defer d.Close()
		if err := unix.Flock(int(d.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != nil {
			t.Fatal(err)
		}
		before := all(t, opts.StateDir)

		err = Install(context.Background(), opts, &stepped{fakeRunner: &fakeRunner{}})
		if !errors.Is(err, state.ErrBusy) {
			t.Fatalf("Install = %v, want busy", err)
		}
		says(t, err, "Nothing of the installation was written, and nothing was stopped")
		if got, want := all(t, opts.StateDir), before+"\n"+filepath.Join(opts.StateDir, lockFile); got != want {
			t.Errorf("after the refusal the directory holds:\n%s\nwant what it held and the lock file:\n%s", got, want)
		}
		lockFileIs(t, false, opts.StateDir, "after the refusal")
	})
	t.Run("an identity discarded", func(t *testing.T) {
		opts, runner, _ := replacing(t, "linux")
		if err := Install(context.Background(), opts, runner); err != nil {
			t.Fatalf("Install --replace: %v", err)
		}
		entries, err := os.ReadDir(opts.StateDir)
		if err != nil {
			t.Fatal(err)
		}
		var names []string
		for _, e := range entries {
			names = append(names, e.Name())
		}
		if got := strings.Join(names, " "); got != ".lock enrollment.json" {
			t.Errorf("after the install the directory holds %q, want the lock file and the enrollment", got)
		}
		lockFileIs(t, false, opts.StateDir, "after the install")
	})
}

// free says whether a program that runs the device could take the directory
// now.
func free(t *testing.T, dir string) bool {
	t.Helper()
	release, err := state.Occupy(dir)
	if errors.Is(err, state.ErrBusy) {
		return false
	}
	if err != nil {
		t.Fatal(err)
	}
	release()
	return true
}

// whole fails unless the identity in dir is the one node had, both halves.
func whole(t *testing.T, dir string, node state.Node) {
	t.Helper()
	if got, err := (&state.Store{Dir: dir}).LoadNode(); err != nil || got != node {
		t.Errorf("the identity is not whole: node = %+v (%v), want %+v", got, err, node)
	}
	if _, err := os.Stat(filepath.Join(dir, state.TSNetDir, "tailscaled.state")); err != nil {
		t.Errorf("the identity is not whole: tsnet's half: %v", err)
	}
}

// says fails unless the error has every one of the phrases.
func says(t *testing.T, err error, phrases ...string) {
	t.Helper()
	if err == nil {
		t.Fatal("no error")
	}
	for _, phrase := range phrases {
		if !strings.Contains(err.Error(), phrase) {
			t.Errorf("the error does not say %q:\n%v", phrase, err)
		}
	}
}

// grace is how long launchd is waited for to let go of a label, for the
// length of a test.
func grace(t *testing.T, d time.Duration) {
	t.Helper()
	was := unloadGrace
	unloadGrace = d
	t.Cleanup(func() { unloadGrace = was })
}

// ranLast is the last command the runner was given.
func ranLast(r *stepped) string {
	argv := r.argv()
	if len(argv) == 0 {
		return ""
	}
	return argv[len(argv)-1]
}

// wasRun says whether the runner was given the command.
func wasRun(r *stepped, line string) bool {
	for _, got := range r.argv() {
		if got == line {
			return true
		}
	}
	return false
}

// The defect this order is for: an install with `--replace` used to discard
// the identity and stage the enrollment while the daemon ran, and restart it
// afterwards. Now the daemon is stopped while the identity is whole, the
// directory is held while it is changed, and the daemon is started on a
// directory that holds the enrollment and nothing of the old node.
func TestAnInstallThatReplacesStopsTheDaemonBeforeItChangesAnything(t *testing.T) {
	for _, goos := range []string{"linux", "darwin"} {
		t.Run(goos, func(t *testing.T) {
			opts, runner, node := replacing(t, goos)
			c := commandsOf(t, opts)
			var out bytes.Buffer
			opts.Out = &out

			var atStop, atStart []string
			var freeAtStart, heldAtHandOver, handedOver bool
			runner.before = func(line string) error {
				switch {
				case line == c.stop:
					atStop = namesIn(t, opts.StateDir)
					whole(t, opts.StateDir, node)
				case line == c.start:
					atStart = namesIn(t, opts.StateDir)
					freeAtStart = free(t, opts.StateDir)
				case strings.HasPrefix(line, "give "):
					handedOver = true
					heldAtHandOver = !free(t, opts.StateDir)
				}
				return nil
			}

			if err := Install(context.Background(), opts, runner); err != nil {
				t.Fatalf("Install --replace: %v", err)
			}

			if got := strings.Join(atStop, " "); got != "node.json status.json tailscale" {
				t.Errorf("when the daemon was stopped the directory held %q, want the identity whole and nothing staged", got)
			}
			if got := strings.Join(atStart, " "); got != "enrollment.json" {
				t.Errorf("when the daemon was started the directory held %q, want the enrollment alone", got)
			}
			if !freeAtStart {
				t.Error("the directory was still held when the daemon was started: it would have ended busy")
			}
			if goos == "linux" && (!handedOver || !heldAtHandOver) {
				t.Errorf("the staged enrollment was handed to the daemon's account: %v; with the directory held: %v", handedOver, heldAtHandOver)
			}
			if got := loadEnrollment(t, opts.StateDir); got != mintedEnrollment() {
				t.Errorf("staged %+v, want %+v", got, mintedEnrollment())
			}
			if ranLast(runner) != c.start {
				t.Errorf("the last command was %q, want the start %q:\n%v", ranLast(runner), c.start, runner.argv())
			}
			for _, want := range []string{"discarded node node_01", "took enrollment enr_env", "stopped io.6net.connector before anything in " + opts.StateDir + " was changed", "ran " + c.stop, "ran " + c.start} {
				if !strings.Contains(out.String(), want) {
					t.Errorf("the summary does not say %q:\n%s", want, out.String())
				}
			}
			if strings.Contains(out.String(), "restarted") {
				t.Errorf("the summary speaks of a restart, and there was a stop and a start:\n%s", out.String())
			}
		})
	}
}

// The commands, in order, for an install that stages over a running daemon.
func TestAnInstallThatStagesRunsItsStepsInOrder(t *testing.T) {
	t.Run("linux", func(t *testing.T) {
		opts, runner, _ := replacing(t, "linux")
		if err := Install(context.Background(), opts, runner); err != nil {
			t.Fatal(err)
		}
		runner.wants(t,
			"getent passwd 6net",
			"systemctl stop 6net-connector",
			"give 6net "+opts.StateDir,
			"systemctl daemon-reload",
			"systemctl enable --now 6net-connector",
		)
	})
	t.Run("darwin", func(t *testing.T) {
		opts, runner, _ := replacing(t, "darwin")
		if err := Install(context.Background(), opts, runner); err != nil {
			t.Fatal(err)
		}
		plist := filepath.Join(opts.Root, "Library", "LaunchDaemons", "io.6net.connector.plist")
		runner.wants(t,
			"launchctl print system/io.6net.connector",
			"launchctl bootout system/io.6net.connector",
			"launchctl print system/io.6net.connector",
			"launchctl bootstrap system "+plist,
		)
	})
}

// An install that stages an enrollment says how its unit starts the node where
// the overlay ingress filter cannot be installed, as one that stages none does.
func TestAnInstallThatStagesSaysWhichFilterFlagItsUnitHas(t *testing.T) {
	opts, runner, _ := replacing(t, "linux")
	opts.Interface, opts.RequireIngressFilter = true, true
	opts.CheckIngress = func(string) error { return nil }
	var out strings.Builder
	opts.Out = &out
	if err := Install(context.Background(), opts, runner); err != nil {
		t.Fatalf("Install: %v", err)
	}
	if want := "the unit runs the node only behind the overlay ingress filter (--require-ingress-filter)\n"; strings.Count(out.String(), want) != 1 {
		t.Errorf("the install does not say once %q:\n%s", want, out.String())
	}
}

// Every install that stages goes the same way, and not `--replace` alone: a
// second install that puts a fresh enrollment in the place of a dead one
// stops the daemon that is waiting on the dead one first.
func TestAnInstallThatRestagesStopsTheDaemonFirst(t *testing.T) {
	for _, goos := range []string{"linux", "darwin"} {
		t.Run(goos, func(t *testing.T) {
			opts, runner := served(t, goos)
			c := commandsOf(t, opts)
			save(t, opts.StateDir, expiredEnrollment())
			seedEnrollment(t, opts.SourceStateDir)
			var out bytes.Buffer
			opts.Out = &out

			var atStop, atStart string
			runner.before = func(line string) error {
				switch line {
				case c.stop:
					atStop = loadEnrollment(t, opts.StateDir).EnrollmentID
				case c.start:
					atStart = loadEnrollment(t, opts.StateDir).EnrollmentID
				}
				return nil
			}
			if err := Install(context.Background(), opts, runner); err != nil {
				t.Fatal(err)
			}
			if atStop != "enr_00" || atStart != "enr_01" {
				t.Errorf("staged at the stop %q and at the start %q, want the dead one and then the fresh one", atStop, atStart)
			}
			if _, err := (&state.Store{Dir: opts.SourceStateDir}).LoadEnrollment(); !state.IsNoEnrollment(err) {
				t.Errorf("the person's copy was not cleared: %v", err)
			}
			if !strings.Contains(out.String(), "replaced the enrollment staged in "+opts.StateDir) {
				t.Errorf("the summary:\n%s", out.String())
			}
		})
	}
}

// A service that is not running is not stopped, and is started once the
// enrollment is in place: a first install.
func TestAFirstInstallStopsNothing(t *testing.T) {
	opts := options(t, "linux")
	asked := 0
	opts.Show = saysRunning("inactive", "0", &asked)
	seedEnrollment(t, opts.SourceStateDir)
	runner := &stepped{fakeRunner: &fakeRunner{}}
	if err := Install(context.Background(), opts, runner); err != nil {
		t.Fatal(err)
	}
	if wasRun(runner, "systemctl stop 6net-connector") {
		t.Errorf("a service with no daemon was told to stop:\n%v", runner.argv())
	}
	if ranLast(runner) != "systemctl enable --now 6net-connector" {
		t.Errorf("the last command was %q", ranLast(runner))
	}
}

// A service between two starts has no process and is not inactive: systemd
// starts it again by itself. It is stopped too, or systemd would start it in
// the middle of the change.
func TestAServiceBetweenTwoStartsIsStoppedToo(t *testing.T) {
	opts, runner, _ := replacing(t, "linux")
	asked := 0
	opts.Show = saysRunning("activating", "0", &asked)
	// No process, so nothing of the service's holds the directory.
	runner.letGo()
	if err := Install(context.Background(), opts, runner); err != nil {
		t.Fatal(err)
	}
	if !wasRun(runner, "systemctl stop 6net-connector") {
		t.Errorf("a service systemd was about to start again was not stopped:\n%v", runner.argv())
	}
}

// Under a root that is not this machine's, no systemd knows the unit. One
// that was there before the install is taken to have a service, which is
// stopped; with none there, nothing is.
func TestUnderAnotherRootAUnitThatWasThereIsTakenToHaveAService(t *testing.T) {
	for name, had := range map[string]bool{"a unit was there": true, "no unit was there": false} {
		t.Run(name, func(t *testing.T) {
			opts := options(t, "linux")
			if had {
				writeUnit(t, opts, unitOf(opts))
			}
			opts.LookupEnv = environment(minted(t))
			runner := &stepped{fakeRunner: &fakeRunner{}}
			if err := Install(context.Background(), opts, runner); err != nil {
				t.Fatal(err)
			}
			if wasRun(runner, "systemctl stop 6net-connector") != had {
				t.Errorf("a unit was there: %t, and the service was told to stop: %t\n%v", had, !had, runner.argv())
			}
			if ranLast(runner) != "systemctl enable --now 6net-connector" {
				t.Errorf("the last command was %q", ranLast(runner))
			}
		})
	}
}

// An enrollment with less than a minute left is refused before anything is
// written or stopped: the daemon would be stopped for material it could not
// join on.
func TestAnInstallRefusesAnEnrollmentAboutToRunOutBeforeItWritesAnything(t *testing.T) {
	opts, runner, node := replacing(t, "linux")
	env := minted(t)
	env[enroll.VarExpiresAt] = now.Add(30 * time.Second).Format(time.RFC3339)
	opts.LookupEnv = environment(env)
	opts.Interface = true // a unit that would change, were it written
	p, _ := platformFor(opts.withDefaults())
	unitBefore := read(t, p.unitPath)
	before := everything(t, opts.StateDir)

	err := Install(context.Background(), opts, runner)
	says(t, err, "runs out at 2026-09-06T11:00:30Z", "less than 1m0s from now", "Nothing was written, and nothing was stopped", "For a fresh enrollment")
	if len(runner.calls) != 0 {
		t.Errorf("commands were run: %v", runner.argv())
	}
	if read(t, p.unitPath) != unitBefore {
		t.Error("the unit was written")
	}
	if everything(t, opts.StateDir) != before {
		t.Error("the state directory changed")
	}
	whole(t, opts.StateDir, node)
	if _, fatal := exitcodes.Of(err); fatal {
		t.Errorf("the refusal carries an exit code: %v", err)
	}
}

// The stop is refused: nothing in the directory is touched, the service is
// told to start in case the stop got part of the way, and the error says the
// identity is whole. It is a failure, not something to try again by itself.
func TestAStopThatIsRefusedLeavesTheIdentityWhole(t *testing.T) {
	t.Run("linux", func(t *testing.T) {
		opts, runner, node := replacing(t, "linux")
		before := everything(t, opts.StateDir)
		runner.before = func(line string) error {
			if line == "systemctl stop 6net-connector" {
				return errors.New("Job for 6net-connector.service canceled")
			}
			return nil
		}
		err := Install(context.Background(), opts, runner)
		says(t, err, "stopping io.6net.connector", "Job for 6net-connector.service canceled",
			"Nothing in "+opts.StateDir+" was changed: the identity of node node_01 is whole",
			"was told to start again, in case the stop had ended its daemon")
		if ranLast(runner) != "systemctl start 6net-connector" {
			t.Errorf("the last command was %q, want the service started again:\n%v", ranLast(runner), runner.argv())
		}
		if everything(t, opts.StateDir) != before {
			t.Error("the state directory changed")
		}
		whole(t, opts.StateDir, node)
		if _, fatal := exitcodes.Of(err); fatal {
			t.Errorf("a stop that was refused carries an exit code: %v", err)
		}
	})

	// launchd, told to boot the label out and refusing, holds it still:
	// there is nothing to bootstrap, and a bootstrap would be refused.
	t.Run("darwin", func(t *testing.T) {
		opts, runner, node := replacing(t, "darwin")
		c := commandsOf(t, opts)
		before := everything(t, opts.StateDir)
		// It is waited for all the same, since launchd can say a bootout
		// failed and let the label go: here it never does.
		grace(t, 300*time.Millisecond)
		prints := 0
		runner.before = func(line string) error {
			switch {
			case line == c.stop:
				return errors.New("Boot-out failed: 150: Operation not permitted while System Integrity Protection is engaged")
			case strings.HasPrefix(line, "launchctl print "):
				prints++
			}
			return nil
		}
		err := Install(context.Background(), opts, runner)
		says(t, err, "stopping io.6net.connector", "Boot-out failed", "the identity of node node_01 is whole", "The supervisor still holds io.6net.connector",
			"If it lets go of it later, nothing loads it again: `"+c.resume+"` does")
		if prints < 4 {
			t.Errorf("launchd was asked about the label %d times: before the stop, at least twice while it was waited for, and by the refusal", prints)
		}
		if wasRun(runner, c.start) {
			t.Errorf("a label launchd still holds was bootstrapped:\n%v", runner.argv())
		}
		if everything(t, opts.StateDir) != before {
			t.Error("the state directory changed")
		}
		whole(t, opts.StateDir, node)
	})
}

// The directory is still held once the service has been stopped: something
// else runs the device there. Nothing is discarded, the service is started
// again, and the error is the busy one with its exit code, since the
// directory may be free the next time.
func TestADirectoryStillHeldAfterTheStopIsBusyAndNothingIsDiscarded(t *testing.T) {
	for _, goos := range []string{"linux", "darwin"} {
		t.Run(goos, func(t *testing.T) {
			opts, runner, node := replacing(t, goos)
			c := commandsOf(t, opts)
			before := everything(t, opts.StateDir)
			runner.before = func(line string) error {
				if line == c.stop {
					// The daemon lets go, and something else has it at once.
					runner.letGo()
					release, err := state.Occupy(opts.StateDir)
					if err != nil {
						t.Fatal(err)
					}
					t.Cleanup(release)
				}
				return nil
			}
			err := Install(context.Background(), opts, runner)
			if !errors.Is(err, state.ErrBusy) {
				t.Fatalf("Install = %v, want the busy error", err)
			}
			if code, _ := exitcodes.Of(err); code != exitcodes.Temporary {
				t.Errorf("exit code %d, want %d", code, exitcodes.Temporary)
			}
			says(t, err, "It is not the installed service, which had been stopped by then",
				"Nothing in "+opts.StateDir+" was changed: the identity of node node_01 is whole",
				"which this install had stopped, was told to start again. Where its daemon cannot take the directory while that program holds it, it ends, and the supervisor starts it again, until the directory is free",
				"Run install again once the directory is free")
			// The daemon that was started cannot take the directory, and
			// the refusal does not say it is back on anything.
			for _, untrue := range []string{"was started again on", "runs as they say"} {
				if strings.Contains(err.Error(), untrue) {
					t.Errorf("the refusal says %q of a service whose directory another program holds:\n%v", untrue, err)
				}
			}
			if ranLast(runner) != c.resume {
				t.Errorf("the last command was %q, want %q:\n%v", ranLast(runner), c.resume, runner.argv())
			}
			if everything(t, opts.StateDir) != before {
				t.Error("the state directory changed")
			}
			whole(t, opts.StateDir, node)
		})
	}
}

// The same, with no service running: the directory is held by something
// that is not the service. It is found by asking, before anything is
// written, so that a caller that tries again every few seconds does not
// write the unit and give the directory away each time, under whatever
// holds it.
func TestADirectoryHeldWithNoServiceRunningIsBusyBeforeAnythingIsWritten(t *testing.T) {
	for _, goos := range []string{"linux", "darwin"} {
		t.Run(goos, func(t *testing.T) {
			opts := options(t, goos)
			asked := 0
			opts.Show = saysRunning("inactive", "0", &asked)
			seedEnrollment(t, opts.SourceStateDir)
			release, err := state.Occupy(opts.StateDir)
			if err != nil {
				t.Fatal(err)
			}
			defer release()
			runner := &stepped{fakeRunner: &fakeRunner{}}

			err = Install(context.Background(), opts, runner)
			if code, _ := exitcodes.Of(err); !errors.Is(err, state.ErrBusy) || code != exitcodes.Temporary {
				t.Fatalf("Install = %v (exit code %d), want busy and %d", err, code, exitcodes.Temporary)
			}
			says(t, err, "It is not the installed service, which has no process running", "Nothing of the installation was written, and nothing was stopped",
				"Run install again once the directory is free")
			p, _ := platformFor(opts.withDefaults())
			for _, path := range []string{p.unitPath, opts.LogDir} {
				if _, err := os.Lstat(path); !errors.Is(err, os.ErrNotExist) {
					t.Errorf("%s was written: %v", path, err)
				}
			}
			for _, line := range runner.argv() {
				// launchd is asked whether it holds the label, and nothing
				// else is run: no account made, nothing given away.
				if !strings.HasPrefix(line, "launchctl print ") {
					t.Errorf("ran %q:\n%v", line, runner.argv())
				}
			}
			if got := namesIn(t, opts.StateDir); len(got) != 0 {
				t.Errorf("the state directory holds %v", got)
			}
			if got := loadEnrollment(t, opts.SourceStateDir); got != enrollment() {
				t.Errorf("the person's enrollment was touched: %+v", got)
			}
		})
	}
}

// A directory that is held with the installed service running is held by
// its daemon, which is as it should be: the install goes on, stops it, and
// takes the directory then.
func TestADirectoryHeldByTheServicesOwnDaemonIsNoRefusal(t *testing.T) {
	for _, goos := range []string{"linux", "darwin"} {
		t.Run(goos, func(t *testing.T) {
			opts, runner, _ := replacing(t, goos)
			c := commandsOf(t, opts)
			// The daemon here is this test's, held as a current daemon holds
			// it, lock file and all.
			runner.letGo()
			daemon, err := state.Occupy(opts.StateDir)
			if err != nil {
				t.Fatal(err)
			}
			defer daemon()
			runner.before = func(line string) error {
				if line == c.stop {
					daemon()
				}
				return nil
			}
			if err := Install(context.Background(), opts, runner); err != nil {
				t.Fatalf("Install: %v", err)
			}
			if got := loadEnrollment(t, opts.StateDir); got != mintedEnrollment() {
				t.Errorf("staged %+v, want %+v", got, mintedEnrollment())
			}
			if ranLast(runner) != c.start {
				t.Errorf("the last command was %q, want the start:\n%v", ranLast(runner), runner.argv())
			}
		})
	}
}

// Something that takes the directory after it was asked about, with no
// service running, is found at the lock: busy, and nothing is written.
func TestADirectoryTakenWhileAFirstInstallWritesIsBusy(t *testing.T) {
	opts := options(t, "linux")
	asked := 0
	opts.Show = saysRunning("inactive", "0", &asked)
	seedEnrollment(t, opts.SourceStateDir)
	runner := &stepped{fakeRunner: &fakeRunner{}}
	taken := false
	runner.before = func(line string) error {
		if !taken {
			taken = true
			release, err := state.Occupy(opts.StateDir)
			if err != nil {
				t.Fatal(err)
			}
			t.Cleanup(release)
		}
		return nil
	}

	err := Install(context.Background(), opts, runner)
	if code, _ := exitcodes.Of(err); !errors.Is(err, state.ErrBusy) || code != exitcodes.Temporary {
		t.Fatalf("Install = %v (exit code %d), want busy and %d", err, code, exitcodes.Temporary)
	}
	p, _ := platformFor(opts.withDefaults())
	says(t, err, "It is not the installed service, which was not running", "io.6net.connector was not running, and was not started")
	if _, unit := os.Lstat(p.unitPath); !errors.Is(unit, os.ErrNotExist) || strings.Contains(err.Error(), "left in place") {
		t.Errorf("the unit: %v, want it not written, and nothing said of it:\n%v", unit, err)
	}
	for _, never := range []string{"systemctl stop 6net-connector", "systemctl start 6net-connector", "systemctl enable --now 6net-connector"} {
		if wasRun(runner, never) {
			t.Errorf("ran %q:\n%v", never, runner.argv())
		}
	}
	if got := namesIn(t, opts.StateDir); len(got) != 0 {
		t.Errorf("the state directory holds %v", got)
	}
	if got := loadEnrollment(t, opts.SourceStateDir); got != enrollment() {
		t.Errorf("the person's enrollment was touched: %+v", got)
	}
}

// When the service this install stopped cannot be started again, that is
// said, with the command that starts it, and with the identity whole on
// disk. It is then a plain failure, whatever the cause was: somebody has to
// look.
func TestARestartThatFailsAfterARefusalIsReported(t *testing.T) {
	for name, held := range map[string]bool{"the stop refused": false, "the directory still held": true} {
		for _, goos := range []string{"linux", "darwin"} {
			t.Run(name+", "+goos, func(t *testing.T) {
				opts, runner, node := replacing(t, goos)
				c := commandsOf(t, opts)
				before := everything(t, opts.StateDir)
				runner.before = func(line string) error {
					switch {
					case line == c.stop && held:
						runner.letGo()
						release, err := state.Occupy(opts.StateDir)
						if err != nil {
							t.Fatal(err)
						}
						t.Cleanup(release)
					case line == c.stop && goos == "linux":
						return errors.New("Failed to stop 6net-connector.service: Transaction is destructive")
					case line == c.resume:
						return errors.New("the supervisor would not start it")
					}
					return nil
				}
				if !held && goos == "darwin" {
					// launchd said the bootout had failed and held the label
					// for as long as it was waited for, and had let it go
					// by the time the install came to say so.
					grace(t, -time.Second)
					inner := runner.before
					prints := 0
					runner.before = func(line string) error {
						switch {
						case line == c.stop:
							return errors.New("Boot-out failed: 5: Input/output error")
						case strings.HasPrefix(line, "launchctl print "):
							// Asked before the stop, once in the wait, and
							// then by the refusal.
							if prints++; prints == 3 {
								runner.loaded = false
							}
						}
						return inner(line)
					}
				}

				err := Install(context.Background(), opts, runner)
				says(t, err, "was stopped by this install and could not be started again: the supervisor would not start it",
					"Start it with `"+c.resume+"`", "the identity of node node_01 is whole")
				if _, fatal := exitcodes.Of(err); fatal {
					t.Errorf("an install that left the service down carries an exit code, and is not to be tried again by itself: %v", err)
				}
				if everything(t, opts.StateDir) != before {
					t.Error("the state directory changed")
				}
				whole(t, opts.StateDir, node)
			})
		}
	}
}

// The enrollment's life can run out while the daemon is being stopped, which
// can take a while. It is looked at again once the
// directory is held, and an identity is not discarded for material that is
// about to be dead.
func TestAnEnrollmentThatRunsOutDuringTheStopDiscardsNothing(t *testing.T) {
	opts, runner, node := replacing(t, "linux")
	clock := now
	opts.Now = func() time.Time { return clock }
	before := everything(t, opts.StateDir)
	freeAtResume := false
	runner.before = func(line string) error {
		switch line {
		case "systemctl stop 6net-connector":
			clock = clock.Add(9*time.Minute + 30*time.Second)
		case "systemctl start 6net-connector":
			freeAtResume = free(t, opts.StateDir)
		}
		return nil
	}
	err := Install(context.Background(), opts, runner)
	says(t, err, "runs out at 2026-09-06T11:10:00Z", "the identity of node node_01 is whole",
		"was started again by the unit it had", "For a fresh enrollment")
	if !freeAtResume {
		t.Error("the directory was still held when the service was started again: its daemon would have ended busy")
	}
	if ranLast(runner) != "systemctl start 6net-connector" {
		t.Errorf("the last command was %q:\n%v", ranLast(runner), runner.argv())
	}
	if everything(t, opts.StateDir) != before {
		t.Error("the state directory changed")
	}
	whole(t, opts.StateDir, node)
}

// A discard that is refused at the first thing it would remove has changed
// nothing, and the service is started again on the identity it had.
func TestADiscardRefusedAtItsFirstRemovalStartsTheServiceAgain(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root removes what a mode forbids; the real-systemd test does this with files that nobody may change")
	}
	opts, runner, node := replacing(t, "linux")
	tsnet := filepath.Join(opts.StateDir, state.TSNetDir)
	if err := os.Chmod(tsnet, 0o500); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.Chmod(tsnet, 0o700) })
	before := everything(t, opts.StateDir)
	freeAtResume := false
	runner.before = func(line string) error {
		if line == "systemctl start 6net-connector" {
			freeAtResume = free(t, opts.StateDir)
		}
		return nil
	}

	err := Install(context.Background(), opts, runner)
	says(t, err, "discarding the identity in "+opts.StateDir, "the identity of node node_01 is whole",
		"was started again by the unit it had")
	if !freeAtResume {
		t.Error("the directory was still held when the service was started again: its daemon would have ended busy")
	}
	if ranLast(runner) != "systemctl start 6net-connector" {
		t.Errorf("the last command was %q:\n%v", ranLast(runner), runner.argv())
	}
	if everything(t, opts.StateDir) != before {
		t.Error("the state directory changed")
	}
	whole(t, opts.StateDir, node)
}

// A discard that stops part of the way leaves the service stopped: what is
// left is nothing a daemon can come up on. The same command again finishes
// it.
func TestADiscardThatStopsPartWayLeavesTheServiceStopped(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root removes what a mode forbids")
	}
	opts, runner, _ := replacing(t, "linux")
	// The lock file is there, as a daemon that ran on the directory left
	// it: in a directory nothing can be made in, nothing would make it.
	runner.letGo()
	if !free(t, opts.StateDir) {
		t.Fatal("the directory is held before the install")
	}
	runner.letGo = heldAsADaemonHolds(t, opts.StateDir)
	// tsnet's directory can be emptied and cannot be removed.
	if err := os.Chmod(opts.StateDir, 0o500); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.Chmod(opts.StateDir, 0o700) })

	err := Install(context.Background(), opts, runner)
	says(t, err, "discarding the identity in "+opts.StateDir, "Part of the identity of node node_01 is gone",
		"io.6net.connector is left stopped", "Run the same command again while the enrollment from the OVERLAY_* environment is alive, until 2026-09-06T11:10:00Z",
		"After that a new enrollment is needed")
	for _, never := range []string{"systemctl start 6net-connector", "systemctl enable --now 6net-connector"} {
		if wasRun(runner, never) {
			t.Errorf("the service was started on part of an identity (%q):\n%v", never, runner.argv())
		}
	}
	if _, err := os.Stat(filepath.Join(opts.StateDir, state.TSNetDir, "tailscaled.state")); !os.IsNotExist(err) {
		t.Fatalf("the test did not stop the discard part of the way: %v", err)
	}

	if err := os.Chmod(opts.StateDir, 0o700); err != nil {
		t.Fatal(err)
	}
	again := &stepped{fakeRunner: &fakeRunner{}}
	// The service was left stopped, and systemd says so.
	asked := 0
	opts.Show = saysRunning("inactive", "0", &asked)
	if err := Install(context.Background(), opts, again); err != nil {
		t.Fatalf("the same command again: %v", err)
	}
	if got := strings.Join(namesIn(t, opts.StateDir), " "); got != "enrollment.json" {
		t.Errorf("after the same command again the directory holds %q", got)
	}
	if ranLast(again) != "systemctl enable --now 6net-connector" {
		t.Errorf("the same command again ended on %q", ranLast(again))
	}
}

// Staging that fails once the identity is gone leaves the service stopped,
// says the enrollment is still where it came from, and is finished by the
// same command.
func TestStagingThatFailsAfterTheDiscardLeavesTheServiceStopped(t *testing.T) {
	for _, goos := range []string{"linux", "darwin"} {
		t.Run(goos, func(t *testing.T) {
			opts, runner, _ := replacing(t, goos)
			c := commandsOf(t, opts)
			// A directory where the enrollment goes: nothing is renamed over it.
			inTheWay := filepath.Join(opts.StateDir, "enrollment.json")
			if err := os.MkdirAll(filepath.Join(inTheWay, "x"), 0o700); err != nil {
				t.Fatal(err)
			}

			err := Install(context.Background(), opts, runner)
			says(t, err, "staging the enrollment in "+opts.StateDir, "The identity of node node_01 has been discarded and nothing is staged in its place",
				"io.6net.connector is left stopped", "still where it came from, the OVERLAY_* environment, alive until 2026-09-06T11:10:00Z",
				"After that a new enrollment is needed")
			for _, never := range []string{c.start, c.resume} {
				if wasRun(runner, never) {
					t.Errorf("the service was started with nothing to come up on (%q):\n%v", never, runner.argv())
				}
			}
			if _, err := (&state.Store{Dir: opts.StateDir}).LoadNode(); !state.IsNotEnrolled(err) {
				t.Errorf("the identity: %v", err)
			}
			if !free(t, opts.StateDir) {
				t.Error("the directory is still held after the install ended")
			}

			if err := os.RemoveAll(inTheWay); err != nil {
				t.Fatal(err)
			}
			again := &stepped{fakeRunner: &fakeRunner{}}
			if goos == "linux" {
				// The service was left stopped, and systemd says so.
				asked := 0
				opts.Show = saysRunning("inactive", "0", &asked)
			}
			if err := Install(context.Background(), opts, again); err != nil {
				t.Fatalf("the same command again: %v", err)
			}
			if got := loadEnrollment(t, opts.StateDir); got != mintedEnrollment() {
				t.Errorf("staged %+v", got)
			}
			if ranLast(again) != c.start {
				t.Errorf("the same command again ended on %q", ranLast(again))
			}
		})
	}
}

// Staging that fails with nothing discarded has changed nothing, and the
// service goes back up as it was.
func TestStagingThatFailsWithNothingDiscardedStartsTheServiceAgain(t *testing.T) {
	opts, runner := served(t, "linux")
	opts.LookupEnv = environment(minted(t))
	if err := os.MkdirAll(filepath.Join(opts.StateDir, "enrollment.json", "x"), 0o700); err != nil {
		t.Fatal(err)
	}
	// A directory there is no enrollment the daemon could have read, and no
	// node: the install is offered one by the environment.
	before := everything(t, opts.StateDir)
	freeAtResume := false
	runner.before = func(line string) error {
		if line == "systemctl start 6net-connector" {
			freeAtResume = free(t, opts.StateDir)
		}
		return nil
	}

	err := Install(context.Background(), opts, runner)
	says(t, err, "staging the enrollment in "+opts.StateDir, "Nothing in "+opts.StateDir+" was changed.", "was started again by the unit it had")
	if strings.Contains(err.Error(), "identity") {
		t.Errorf("the directory held no identity, and the refusal speaks of one:\n%v", err)
	}
	if !freeAtResume {
		t.Error("the directory was still held when the service was started again: its daemon would have ended busy")
	}
	if ranLast(runner) != "systemctl start 6net-connector" {
		t.Errorf("the last command was %q:\n%v", ranLast(runner), runner.argv())
	}
	if everything(t, opts.StateDir) != before {
		t.Error("the state directory changed")
	}
}

// The enrollment is cleared from the person's directory only once it is
// staged: staging that fails leaves it there, for the same command again.
func TestStagingThatFailsLeavesTheEnrollmentWhereItCameFrom(t *testing.T) {
	opts, runner := served(t, "linux")
	opts.ReplaceIdentity = true
	exchanged(t, opts.StateDir)
	seedEnrollment(t, opts.SourceStateDir)
	if err := os.MkdirAll(filepath.Join(opts.StateDir, "enrollment.json", "x"), 0o700); err != nil {
		t.Fatal(err)
	}

	err := Install(context.Background(), opts, runner)
	says(t, err, "staging the enrollment in "+opts.StateDir, "The enrollment is still where it came from, "+opts.SourceStateDir)
	if got := loadEnrollment(t, opts.SourceStateDir); got != enrollment() {
		t.Errorf("the person's directory holds %+v, want the enrollment as it was", got)
	}
}

// The state directory is there before it is given to the account the daemon
// runs as, on a first install too.
func TestTheStateDirectoryIsMadeBeforeItIsGivenToTheDaemonsAccount(t *testing.T) {
	opts := options(t, "linux")
	opts.LookupEnv = environment(minted(t))
	runner := &stepped{fakeRunner: &fakeRunner{}}
	given := 0
	runner.before = func(line string) error {
		if strings.HasPrefix(line, "give ") {
			given++
			if _, err := os.Stat(opts.StateDir); err != nil {
				t.Errorf("when %q was run: %v", line, err)
			}
		}
		return nil
	}
	if err := Install(context.Background(), opts, runner); err != nil {
		t.Fatal(err)
	}
	if given != 1 {
		t.Errorf("the directory was given to the daemon's account %d times, want once it is staged in:\n%v", given, runner.argv())
	}
}

// The enrollment is written as whoever runs the install, and the daemon may
// be another account. When it cannot be handed over, it is not staged, and the
// daemon is not started.
func TestAnEnrollmentThatCannotBeHandedOverLeavesTheServiceStopped(t *testing.T) {
	opts, runner, _ := replacing(t, "linux")
	runner.before = func(line string) error {
		if strings.HasPrefix(line, "give ") {
			return errors.New("operation not permitted")
		}
		return nil
	}
	err := Install(context.Background(), opts, runner)
	says(t, err, "giving 6net its directories", "The enrollment is not staged in "+opts.StateDir+" and the identity of node node_01 has been discarded, and io.6net.connector is left stopped",
		"The enrollment is still where it came from, ", ", alive until 2026-09-06T11:10:00Z: run the same command again before then")
	if got := enrollmentsIn(t, opts.StateDir); len(got) != 0 {
		t.Errorf("it left %q", got)
	}
	for _, never := range []string{"systemctl start 6net-connector", "systemctl enable --now 6net-connector"} {
		if wasRun(runner, never) {
			t.Errorf("ran %q:\n%v", never, runner.argv())
		}
	}
	if !free(t, opts.StateDir) {
		t.Error("the directory is still held after the install ended")
	}
}

// A start that fails leaves the enrollment staged and nothing running, and
// the next install, with nothing on offer, starts the service on it.
func TestAStartThatFailsIsFinishedByTheNextInstall(t *testing.T) {
	for _, goos := range []string{"linux", "darwin"} {
		t.Run(goos, func(t *testing.T) {
			opts, runner, _ := replacing(t, goos)
			c := commandsOf(t, opts)
			runner.before = func(line string) error {
				if line == c.start {
					return errors.New("the supervisor would not start it")
				}
				return nil
			}
			err := Install(context.Background(), opts, runner)
			says(t, err, "starting io.6net.connector: the supervisor would not start it", "The enrollment is staged in "+opts.StateDir+" and the identity of node node_01 has been discarded, and nothing is running",
				"Run install again before the enrollment runs out at 2026-09-06T11:10:00Z")
			if got := loadEnrollment(t, opts.StateDir); got != mintedEnrollment() {
				t.Errorf("staged %+v", got)
			}

			// A person who runs a plain install to mend it: nothing in the
			// environment, no flag. The service is down by now.
			opts.LookupEnv = environment(nil)
			opts.ReplaceIdentity = false
			if goos == "linux" {
				asked := 0
				opts.Show = saysRunning("inactive", "0", &asked)
			}
			next := &stepped{fakeRunner: &fakeRunner{}}
			if err := Install(context.Background(), opts, next); err != nil {
				t.Fatalf("the next install: %v", err)
			}
			if ranLast(next) != c.start {
				t.Errorf("the next install ended on %q, want the start %q:\n%v", ranLast(next), c.start, next.argv())
			}
			if got := loadEnrollment(t, opts.StateDir); got != mintedEnrollment() {
				t.Errorf("the next install changed what was staged: %+v", got)
			}
		})
	}
}

// The person's copy that cannot be cleared does not keep the daemon down:
// the enrollment is staged and good. The install says what it did, and then
// fails, naming the copy.
func TestACopyThatCannotBeClearedIsNamedAfterTheDaemonIsStarted(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root removes what a mode forbids")
	}
	opts, runner := served(t, "linux")
	seedEnrollment(t, opts.SourceStateDir)
	if err := os.Chmod(opts.SourceStateDir, 0o500); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.Chmod(opts.SourceStateDir, 0o700) })
	var out bytes.Buffer
	opts.Out = &out

	err := Install(context.Background(), opts, runner)
	copyLeft := filepath.Join(opts.SourceStateDir, "enrollment.json")
	says(t, err, "clearing the enrollment from "+opts.SourceStateDir, "io.6net.connector was started on it", copyLeft+" is a second copy", "delete it",
		"Delete it before an install is run again, and do not run this one again to mend it",
		"would take it for a fresh enrollment, and stage it over the one the daemon is joining on")
	if ranLast(runner) != "systemctl enable --now 6net-connector" {
		t.Errorf("the daemon was not started: the last command was %q", ranLast(runner))
	}
	if got := loadEnrollment(t, opts.StateDir); got != enrollment() {
		t.Errorf("staged %+v", got)
	}
	if !strings.Contains(out.String(), "took enrollment enr_01") || !strings.Contains(out.String(), "is now supervised") {
		t.Errorf("the summary of what was done:\n%s", out.String())
	}
}

// A supervisor that will not read the unit has the install end with the service
// stopped, and what is staged is what the next one starts it on.
func TestAUnitTheSupervisorDoesNotReadLeavesTheServiceStopped(t *testing.T) {
	opts, runner, _ := replacing(t, "linux")
	opts.Interface = true // the unit changes
	runner.before = func(line string) error {
		if line == "systemctl daemon-reload" {
			return errors.New("Failed to reload daemon: Access denied")
		}
		return nil
	}
	err := Install(context.Background(), opts, runner)
	p, _ := platformFor(opts.withDefaults())
	says(t, err, "having the supervisor read "+p.unitPath, "Access denied", "The enrollment is staged in "+opts.StateDir, "nothing is running",
		"What this install wrote before that is left in place: the unit at "+p.unitPath, "Run install again before the enrollment runs out")
	if got := ranLast(runner); got != "systemctl daemon-reload" {
		t.Errorf("the last command was %q, want nothing started", got)
	}

	opts.LookupEnv, opts.ReplaceIdentity = environment(nil), false
	asked := 0
	opts.Show = saysRunning("inactive", "0", &asked)
	next := &stepped{fakeRunner: &fakeRunner{}}
	must(t, Install(context.Background(), opts, next))
	if got := ranLast(next); got != "systemctl enable --now 6net-connector" {
		t.Errorf("the next install ran %q last, want the start", got)
	}
	if got := loadEnrollment(t, opts.StateDir); got != mintedEnrollment() {
		t.Errorf("staged %+v", got)
	}
}

// Before the stop, nothing has been stopped: a supervisor that cannot be asked
// whether the service runs ends the install with the daemon running as it was.
func TestAFailureBeforeTheStopStopsNothing(t *testing.T) {
	// systemd stops answering once the install has begun to make what is missing:
	// the service is not stopped on a guess.
	t.Run("systemd cannot be asked just before the stop", func(t *testing.T) {
		opts, runner, node := replacing(t, "linux")
		asked := 0
		answers := saysRunning("active", "4242", &asked)
		begun := false
		opts.Show = func(unit string, properties []string) (string, error) {
			if begun {
				return "", errors.New("Failed to connect to bus")
			}
			return answers(unit, properties)
		}
		runner.before = func(line string) error {
			begun = begun || strings.HasPrefix(line, "getent ")
			return nil
		}
		before := everything(t, opts.StateDir)
		err := Install(context.Background(), opts, runner)
		says(t, err, "systemd could not be asked whether 6net-connector.service is running", "Failed to connect to bus",
			"Nothing in "+opts.StateDir+" was changed, and io.6net.connector was not stopped")
		if wasRun(runner, "systemctl stop 6net-connector") {
			t.Errorf("the service was stopped:\n%v", runner.argv())
		}
		if everything(t, opts.StateDir) != before {
			t.Error("the state directory changed")
		}
		whole(t, opts.StateDir, node)
	})

	t.Run("systemd cannot be asked", func(t *testing.T) {
		opts, runner, node := replacing(t, "linux")
		// It answered about the mask, the drop-ins and what it has loaded,
		// which are asked first, and not after.
		opts.Show = func(unit string, properties []string) (string, error) {
			switch strings.Join(properties, ",") {
			case "LoadState,FragmentPath":
				return "LoadState=loaded\nFragmentPath=/etc/systemd/system/" + unit + "\n", nil
			case "DropInPaths":
				return "DropInPaths=\n", nil
			case strings.Join(loadedProperties, ","):
				return "LoadState=loaded\nUser=6net\nNeedDaemonReload=no\n", nil
			}
			return "", errors.New("Failed to connect to bus")
		}
		before := everything(t, opts.StateDir)
		err := Install(context.Background(), opts, runner)
		says(t, err, "systemd could not be asked whether 6net-connector.service has a daemon running", "Failed to connect to bus",
			"Nothing was written, and nothing was stopped")
		if len(runner.calls) != 0 {
			t.Errorf("commands were run:\n%v", runner.argv())
		}
		if strings.Contains(err.Error(), "left in place") {
			t.Errorf("the unit did not change, and the error speaks of what was written:\n%v", err)
		}
		if wasRun(runner, "systemctl stop 6net-connector") {
			t.Errorf("the service was stopped:\n%v", runner.argv())
		}
		if everything(t, opts.StateDir) != before {
			t.Error("the state directory changed")
		}
		whole(t, opts.StateDir, node)
	})
}

// What an install wrote of the service before it refused stays, and the
// refusal says which of it, and what the service makes of it: one that is up
// runs what it was started from, and one that is down runs nothing and is not
// said to be running.
func TestARefusalSaysWhatOfTheServiceWasWritten(t *testing.T) {
	w := written{unit: "/etc/systemd/system/x.service", binary: "/usr/local/bin/x", hadUnit: true}
	for _, now := range []service{untouched, down} {
		if got := w.stays(now); got != "" {
			t.Errorf("nothing was written, and it says %q", got)
		}
	}
	w.changed, w.placed = true, true
	what := "the unit at /etc/systemd/system/x.service and the binary at /usr/local/bin/x."
	for now, want := range map[service]string{
		untouched: what + " A daemon that is still running was started from what was there before",
		down:      what + " The service takes them up when it is next started.",
	} {
		if got := w.stays(now); !strings.Contains(got, want) {
			t.Errorf("stays(%v) = %q, want it to say %q", now, got, want)
		}
	}
	if got := w.stays(down); strings.Contains(got, "still running") {
		t.Errorf("a service that is down is said to have a daemon running: %q", got)
	}
	first := written{unit: "/etc/systemd/system/x.service"}
	for _, now := range []service{untouched, down} {
		if got := first.stays(now); !strings.Contains(got, "the unit at /etc/systemd/system/x.service. Nothing has been enabled or started from them.") {
			t.Errorf("a first install: %q", got)
		}
	}
}

// After a refusal that started the service again, the service runs by the unit it
// had: this install's is not written until nothing can be refused.
func TestAServiceStartedAgainRunsByTheUnitItHad(t *testing.T) {
	for _, goos := range []string{"linux", "darwin"} {
		t.Run(goos, func(t *testing.T) {
			opts, runner, _ := replacing(t, goos)
			unit, c := older(t, opts), commandsOf(t, opts)
			had := read(t, unit)
			// The enrollment runs out while the daemon is being stopped.
			clock := now
			opts.Now = func() time.Time { return clock }
			runner.before = func(line string) error {
				if line == c.stop {
					clock = clock.Add(9*time.Minute + 30*time.Second)
				}
				return nil
			}
			err := Install(context.Background(), opts, runner)
			says(t, err, "was started again by the unit it had. ")
			if strings.Contains(err.Error(), "left in place") {
				t.Errorf("nothing was written, and the error speaks of what was:\n%v", err)
			}
			if !wasRun(runner, c.stop) || ranLast(runner) != c.resume {
				t.Errorf("it ran %q, want the stop, and the start of what was there last", runner.argv())
			}
			if got := read(t, unit); got != had {
				t.Errorf("the unit was written:\n%s", got)
			}
		})
	}
}

// And the service an install starts runs by the unit that install writes, a
// first install's too: it is there, whole, when the supervisor is told to start
// the service.
func TestTheServiceIsStartedByTheUnitTheInstallWrites(t *testing.T) {
	for _, goos := range []string{"linux", "darwin"} {
		for name, first := range map[string]bool{"a first install": true, "over another unit": false} {
			t.Run(goos+", "+name, func(t *testing.T) {
				opts, runner, _ := replacing(t, goos)
				unit, c := older(t, opts), commandsOf(t, opts)
				had := read(t, unit)
				if first {
					s := firstInstall(t, goos, true)
					opts, runner, unit, c, had = s.opts, s.runner, s.unit, s.c, ""
				}
				by := ""
				runner.before = func(line string) error {
					if line == c.start {
						text, _ := os.ReadFile(unit)
						by = string(text)
					}
					return nil
				}
				must(t, Install(t.Context(), opts, runner))
				if wrote := read(t, unit); by != wrote || by == had || by == "" {
					t.Errorf("it was started by\n%s\nwant what the install wrote\n%s", by, wrote)
				}
			})
		}
	}
}

// older has the installed unit be another text than an install writes, and
// answers its path.
func older(t *testing.T, opts Options) string {
	t.Helper()
	p, err := platformFor(opts.withDefaults())
	must(t, err)
	must(t, os.WriteFile(p.unitPath, []byte(read(t, p.unitPath)+"\n"), 0o644))
	return p.unitPath
}
