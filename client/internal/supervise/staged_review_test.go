package supervise

import (
	"bytes"
	"context"
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/state"
)

// unitText is the unit that is installed, as it reads.
func unitText(t *testing.T, opts Options) string {
	t.Helper()
	p, err := platformFor(opts.withDefaults())
	if err != nil {
		t.Fatal(err)
	}
	text, err := os.ReadFile(p.unitPath)
	if err != nil {
		t.Fatal(err)
	}
	return string(text)
}

// The service that is installed runs the daemon on one directory, where the
// device's identity is, and an install is given another, with an enrollment
// to put there. It used to write the unit for the directory it was given,
// stop the daemon, and start one on the other directory: on the enrollment
// when all went well, and on nothing when a later step refused, with the
// refusal saying the service had been started again on the identity it had.
// It is refused now by reading, before anything is written.
func TestAnInstallThatStagesRefusesAServiceThatRunsAnotherDirectory(t *testing.T) {
	for _, goos := range []string{"linux", "darwin"} {
		t.Run(goos, func(t *testing.T) {
			opts, runner := served(t, goos)
			runs := opts.StateDir
			node := exchanged(t, runs)
			unit := unitText(t, opts)
			before := everything(t, runs)

			opts.StateDir = filepath.Join(filepath.Dir(runs), "given")
			opts.LookupEnv = environment(minted(t))
			err := Install(context.Background(), opts, runner)
			if !errors.Is(err, ErrUnitElsewhere) {
				t.Fatalf("Install = %v, want ErrUnitElsewhere", err)
			}
			if _, fatal := exitcodes.Of(err); fatal {
				t.Errorf("the refusal carries an exit code, and it needs a person: %v", err)
			}
			p, _ := platformFor(opts.withDefaults())
			says(t, err, p.unitPath+" runs the daemon on "+runs, "this install was given "+opts.StateDir,
				"Nothing was written, and nothing was stopped")
			if got := unitText(t, opts); got != unit {
				t.Errorf("the unit was written:\n%s", got)
			}
			for _, path := range []string{opts.StateDir, opts.LogDir} {
				if _, err := os.Lstat(path); !errors.Is(err, fs.ErrNotExist) {
					t.Errorf("%s was made: %v", path, err)
				}
			}
			if len(runner.calls) != 0 {
				t.Errorf("commands were run:\n%v", runner.argv())
			}
			if everything(t, runs) != before {
				t.Error("the directory the service runs on changed")
			}
			whole(t, runs, node)
		})
	}
}

// The same directory by another name is the same directory: an install given
// a path that leads to the one the unit names, by a link earlier in it, is not
// refused as another's.
func TestAnInstallGivenAnotherNameForTheServicesDirectoryStages(t *testing.T) {
	for _, goos := range []string{"linux", "darwin"} {
		t.Run(goos, func(t *testing.T) {
			opts, runner, _ := replacing(t, goos)
			link := filepath.Join(filepath.Dir(opts.StateDir), "by-another-name")
			if err := os.Symlink(filepath.Dir(opts.StateDir), link); err != nil {
				t.Fatal(err)
			}
			runs := opts.StateDir
			opts.StateDir = filepath.Join(link, filepath.Base(runs))
			if err := Install(context.Background(), opts, runner); err != nil {
				t.Fatalf("Install by another name for the same directory: %v", err)
			}
			if got := loadEnrollment(t, runs); got != mintedEnrollment() {
				t.Errorf("staged %+v, want %+v", got, mintedEnrollment())
			}
		})
	}
}

// A unit that does not read back as one this program wrote, and names the
// directory the install was given and no other, is gone on with. A refusal
// that starts the service again then does not say it is back on the identity
// it had: it says what it knows, that the service was started by the unit
// just written, and that the unit before it was not this program's.
func TestARefusalOverAUnitThatDoesNotReadBackClaimsNothingOfWhatRuns(t *testing.T) {
	opts, runner, node := replacing(t, "linux")
	p, _ := platformFor(opts.withDefaults())
	// One word more than this program writes.
	if err := os.WriteFile(p.unitPath, []byte("[Service]\nExecStart=/usr/local/bin/6net serve --state-dir "+opts.StateDir+" --verbose\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	opts.Process = startedWith("/usr/local/bin/6net", "serve", "--state-dir", opts.StateDir, "--verbose")
	clock := now
	opts.Now = func() time.Time { return clock }
	runner.before = func(line string) error {
		if line == "systemctl stop 6net-connector" {
			clock = clock.Add(9*time.Minute + 30*time.Second)
		}
		return nil
	}
	err := Install(context.Background(), opts, runner)
	says(t, err, "the identity of node node_01 is whole",
		"was started again by the unit this install wrote, which runs the daemon on "+opts.StateDir,
		"The unit before it was not one this program wrote, so which directory its daemon ran on is not known")
	if strings.Contains(err.Error(), "on the identity it had") {
		t.Errorf("the refusal says the service is back on the identity it had, which nothing read:\n%v", err)
	}
	whole(t, opts.StateDir, node)
}

// A caller's context that ends while the daemon is being stopped ends the
// install with nothing changed: the identity is not discarded for a caller
// that has gone. And the service is started again on a context of its own,
// since the caller gave up on the install and not on the device.
func TestAContextThatEndsDuringTheStopDiscardsNothingAndTheServiceIsStartedAgain(t *testing.T) {
	for _, goos := range []string{"linux", "darwin"} {
		t.Run(goos, func(t *testing.T) {
			opts, runner, node := replacing(t, goos)
			c := commandsOf(t, opts)
			before := everything(t, opts.StateDir)
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			runner.before = func(line string) error {
				if line == c.stop {
					cancel()
				}
				return nil
			}
			stopped, resumed, freeAtResume := false, false, false
			var atResume error
			runner.given = func(given context.Context, line string) {
				switch {
				case line == c.stop:
					stopped = true
				case line == c.resume && stopped:
					resumed, atResume, freeAtResume = true, given.Err(), free(t, opts.StateDir)
				}
			}

			err := Install(ctx, opts, runner)
			says(t, err, "the install was called off before anything in "+opts.StateDir+" was changed", "context canceled",
				"the identity of node node_01 is whole", "which this install had stopped, was started again on the identity it had")
			if !resumed {
				t.Fatalf("the service was not started again:\n%v", runner.argv())
			}
			if atResume != nil {
				t.Errorf("the service was started again on a context that had ended: %v", atResume)
			}
			if !freeAtResume {
				t.Error("the directory was still held when the service was started again")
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

// The stop that fails because the context ended is a stop that failed, and
// the start that follows it is not made on the context that ended.
func TestAStopCutShortByItsContextIsFollowedByAStartOnALiveOne(t *testing.T) {
	opts, runner, node := replacing(t, "linux")
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	runner.before = func(line string) error {
		if line == "systemctl stop 6net-connector" {
			cancel()
			return context.Canceled
		}
		return nil
	}
	var atResume error = errors.New("never started again")
	runner.given = func(given context.Context, line string) {
		if line == "systemctl start 6net-connector" {
			atResume = given.Err()
		}
	}
	err := Install(ctx, opts, runner)
	says(t, err, "stopping io.6net.connector", "context canceled", "the identity of node node_01 is whole",
		"was told to start again, in case the stop had ended its daemon")
	if atResume != nil {
		t.Errorf("the start that follows a stop cut short: %v", atResume)
	}
	whole(t, opts.StateDir, node)
}

// Once the install has looked at its context with the directory held, it
// goes to its end: a context that ends after that does not leave a machine
// with its identity discarded, an enrollment staged, and a daemon that was
// never started because the command that starts it was handed a context
// that had ended.
func TestAContextThatEndsOnceTheDirectoryIsBeingChangedDoesNotStopTheInstall(t *testing.T) {
	for _, goos := range []string{"linux", "darwin"} {
		t.Run(goos, func(t *testing.T) {
			opts, runner, _ := replacing(t, goos)
			c := commandsOf(t, opts)
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			stopped := false
			// The clock is read once more after the context is, and before
			// the discard: that is where the caller goes away.
			opts.Now = func() time.Time {
				if stopped {
					cancel()
				}
				return now
			}
			ended := map[string]error{}
			runner.given = func(given context.Context, line string) {
				if line == c.stop {
					stopped = true
					return
				}
				if stopped {
					ended[line] = given.Err()
				}
			}
			if err := Install(ctx, opts, runner); err != nil {
				t.Fatalf("Install: %v", err)
			}
			if ctx.Err() == nil {
				t.Fatal("the test did not end the context")
			}
			if _, started := ended[c.start]; !started {
				t.Fatalf("the service was not started:\n%v", runner.argv())
			}
			for line, err := range ended {
				if err != nil {
					t.Errorf("%q was given a context that had ended: %v", line, err)
				}
			}
			if got := loadEnrollment(t, opts.StateDir); got != mintedEnrollment() {
				t.Errorf("staged %+v, want %+v", got, mintedEnrollment())
			}
			if _, err := (&state.Store{Dir: opts.StateDir}).LoadNode(); !state.IsNotEnrolled(err) {
				t.Errorf("the identity after the install: %v", err)
			}
		})
	}
}

// masked is a systemd that has the unit as masked, from the file it names,
// and a service that is running.
func masked(fragment string) func(string, []string) (string, error) {
	return func(unit string, properties []string) (string, error) {
		switch strings.Join(properties, ",") {
		case "LoadState,FragmentPath":
			return "LoadState=masked\nFragmentPath=" + fragment + "\n", nil
		case "ActiveState,MainPID":
			return "ActiveState=active\nMainPID=4242\n", nil
		}
		return "", errors.New("the test's systemd was asked something else: " + strings.Join(properties, ","))
	}
}

// A mask is wherever systemd finds one, and the unit's own name in
// /etc/systemd/system is one place of several. A mask in a directory systemd
// reads before that one, with the unit's file whole and its daemon running,
// used to be the first defect again: the daemon stopped, the identity
// discarded, the enrollment staged, and the start refused.
//
// The files are read for it, along systemd's load path, and systemd is not
// taken at its word: every systemd here says the unit is loaded, which is
// what a real one says of a mask made by hand under a unit it has loaded,
// until it is told to read its units again. The install that believed it
// went on, and its own daemon-reload was what applied the mask.
func TestInstallRefusesAMaskOnDiskThatSystemdHasNotRead(t *testing.T) {
	const unit = "6net-connector.service"
	link := func(t *testing.T, path string) {
		if err := os.Symlink(os.DevNull, path); err != nil {
			t.Fatal(err)
		}
	}
	empty := func(t *testing.T, path string) {
		if err := os.WriteFile(path, nil, 0o644); err != nil {
			t.Fatal(err)
		}
	}
	for name, tc := range map[string]struct {
		at    string
		mask  func(t *testing.T, path string)
		wants []string
	}{
		"a link in system.control": {
			at: "/etc/systemd/system.control/" + unit, mask: link,
			wants: []string{"is a link to /dev/null, and it is the first file by that name systemd finds", "`systemctl unmask " + unit + "` does not reach a mask there on every systemd", "and run `systemctl daemon-reload`"},
		},
		"an empty file in system.control": {
			at: "/etc/systemd/system.control/" + unit, mask: empty,
			wants: []string{"is an empty file, and it is the first file by that name systemd finds", "and run `systemctl daemon-reload`"},
		},
		"an empty file in the run-time system.control": {
			at: "/run/systemd/system.control/" + unit, mask: empty,
			wants: []string{"is an empty file, and it is the first file by that name systemd finds"},
		},
		"the unit's own file, emptied under the daemon": {
			at: "/etc/systemd/system/" + unit, mask: func(t *testing.T, path string) {
				if err := os.Truncate(path, 0); err != nil {
					t.Fatal(err)
				}
			},
			wants: []string{"is an empty file, which tells systemd never to start " + unit, "`systemctl unmask " + unit + "` unmasks it"},
		},
	} {
		t.Run(name, func(t *testing.T) {
			opts, runner, node := replacing(t, "linux")
			path := filepath.Join(opts.Root, tc.at)
			if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
				t.Fatal(err)
			}
			tc.mask(t, path)
			was, err := os.Lstat(path)
			if err != nil {
				t.Fatal(err)
			}
			text := unitText(t, opts)
			before := everything(t, opts.StateDir)

			err = Install(context.Background(), opts, runner)
			if !errors.Is(err, ErrUnitMasked) {
				t.Fatalf("Install = %v, want ErrUnitMasked", err)
			}
			says(t, err, append([]string{path, "Nothing was written, and nothing was stopped"}, tc.wants...)...)
			if len(runner.calls) != 0 {
				t.Errorf("commands were run, and the daemon was running:\n%v", runner.argv())
			}
			if got := unitText(t, opts); got != text {
				t.Errorf("the unit was written:\n%s", got)
			}
			if info, err := os.Lstat(path); err != nil || info.Mode() != was.Mode() || info.Size() != was.Size() {
				t.Errorf("the mask is no longer what it was: %v, %v", info, err)
			}
			if _, err := os.Lstat(opts.LogDir); !errors.Is(err, fs.ErrNotExist) {
				t.Errorf("%s was made: %v", opts.LogDir, err)
			}
			if everything(t, opts.StateDir) != before {
				t.Error("the state directory changed")
			}
			whole(t, opts.StateDir, node)
		})
	}
}

// A mask is the first file by the unit's name along systemd's load path, and
// no other: one that a unit in an earlier directory outranks masks nothing.
func TestAMaskThatAUnitOutranksIsNoMask(t *testing.T) {
	const unit = "6net-connector.service"
	for name, plant := range map[string]func(t *testing.T, root string){
		// The unit's own file in /etc is read before /run.
		"a mask for this boot, under a unit in /etc": func(t *testing.T, root string) {
			if err := os.MkdirAll(filepath.Join(root, "run/systemd/system"), 0o755); err != nil {
				t.Fatal(err)
			}
			if err := os.Symlink(os.DevNull, filepath.Join(root, "run/systemd/system", unit)); err != nil {
				t.Fatal(err)
			}
		},
		"an empty file where units are installed, under a unit in /etc": func(t *testing.T, root string) {
			if err := os.MkdirAll(filepath.Join(root, "usr/lib/systemd/system"), 0o755); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(filepath.Join(root, "usr/lib/systemd/system", unit), nil, 0o644); err != nil {
				t.Fatal(err)
			}
		},
	} {
		t.Run(name, func(t *testing.T) {
			opts, runner, _ := replacing(t, "linux")
			plant(t, opts.Root)
			if err := Install(context.Background(), opts, runner); err != nil {
				t.Fatalf("Install: %v", err)
			}
			if got := loadEnrollment(t, opts.StateDir); got != mintedEnrollment() {
				t.Errorf("staged %+v, want %+v", got, mintedEnrollment())
			}
		})
	}
}

// With no unit in /etc, the first file by the name is wherever it is: a mask
// made for this boot is one a first install is refused by.
func TestAFirstInstallIsRefusedByAMaskMadeForThisBoot(t *testing.T) {
	opts := options(t, "linux")
	seedEnrollment(t, opts.SourceStateDir)
	mask := filepath.Join(opts.Root, "run/systemd/system/6net-connector.service")
	if err := os.MkdirAll(filepath.Dir(mask), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(os.DevNull, mask); err != nil {
		t.Fatal(err)
	}
	runner := &fakeRunner{}
	err := Install(context.Background(), opts, runner)
	if !errors.Is(err, ErrUnitMasked) {
		t.Fatalf("Install = %v, want ErrUnitMasked", err)
	}
	says(t, err, mask+" is a link to /dev/null", "remove "+mask+" and run `systemctl daemon-reload`")
	if len(runner.calls) != 0 {
		t.Errorf("commands were run:\n%v", runner.argv())
	}
	if _, err := os.Lstat(unitPathOf(t, opts)); !errors.Is(err, fs.ErrNotExist) {
		t.Errorf("the unit was written: %v", err)
	}
	if got := loadEnrollment(t, opts.SourceStateDir); got != enrollment() {
		t.Errorf("the enrollment was taken from where it was: %+v", got)
	}
}

// The other half: what systemd has loaded. A mask it has, with no file that
// masks the unit on disk now, is a systemd that has not read its units since
// they changed, and an install over it would be started into the mask all
// the same. It is refused with what puts that right, which is the reload and
// not an unmask: there is nothing on disk to unmask.
func TestInstallRefusesAUnitSystemdHasAsMaskedWhenTheFilesDoNotSaySo(t *testing.T) {
	const unit = "6net-connector.service"
	for name, tc := range map[string]struct {
		fragment string
		wants    []string
	}{
		"from a file it names":            {"/etc/systemd/system.control/" + unit, []string{"as masked, by /etc/systemd/system.control/" + unit + ", which is how"}},
		"from a file an older one names":  {os.DevNull, []string{"as masked, which is how"}},
		"from the unit's own name in etc": {"/etc/systemd/system/" + unit, []string{"as masked, by /etc/systemd/system/" + unit}},
	} {
		t.Run(name, func(t *testing.T) {
			opts, runner, node := replacing(t, "linux")
			opts.Show = masked(tc.fragment)
			text := unitText(t, opts)
			before := everything(t, opts.StateDir)

			err := Install(context.Background(), opts, runner)
			if !errors.Is(err, ErrUnitMasked) {
				t.Fatalf("Install = %v, want ErrUnitMasked", err)
			}
			says(t, err, append([]string{"systemd has " + unit + " as masked", "the files do not say so now",
				"Nothing was written, and nothing was stopped", "Run `systemctl daemon-reload`, and run the install again"}, tc.wants...)...)
			if strings.Contains(err.Error(), "systemctl unmask") {
				t.Errorf("the refusal speaks of an unmask, and no mask is on disk:\n%v", err)
			}
			if len(runner.calls) != 0 {
				t.Errorf("commands were run, and the daemon was running:\n%v", runner.argv())
			}
			if got := unitText(t, opts); got != text {
				t.Errorf("the unit was written:\n%s", got)
			}
			if _, err := os.Lstat(opts.LogDir); !errors.Is(err, fs.ErrNotExist) {
				t.Errorf("%s was made: %v", opts.LogDir, err)
			}
			if everything(t, opts.StateDir) != before {
				t.Error("the state directory changed")
			}
			whole(t, opts.StateDir, node)
		})
	}
}

// A systemd that runs this machine and cannot be asked about the mask is a
// refusal, with nothing written: going on would be going on without knowing.
func TestInstallRefusesWhenSystemdCannotBeAskedAboutAMask(t *testing.T) {
	opts, runner, node := replacing(t, "linux")
	opts.Show = func(string, []string) (string, error) { return "", errors.New("Failed to connect to bus") }
	text := unitText(t, opts)
	err := Install(context.Background(), opts, runner)
	says(t, err, "systemd could not be asked whether 6net-connector.service is masked", "Failed to connect to bus",
		"Nothing was written, and nothing was stopped")
	if len(runner.calls) != 0 {
		t.Errorf("commands were run:\n%v", runner.argv())
	}
	if got := unitText(t, opts); got != text {
		t.Errorf("the unit was written:\n%s", got)
	}
	whole(t, opts.StateDir, node)
}

// The person's directory is read as root long before the enrollment is
// cleared from it: the daemon is stopped in between. A person who renames
// the directory away meanwhile and puts a link in its place used to have
// root remove enrollment.json from wherever the link led. It is removed now
// from the directory that was read, by way of what was opened then.
func TestTheEnrollmentIsClearedFromTheDirectoryThatWasReadAndNotByItsName(t *testing.T) {
	for name, target := range map[string]func(t *testing.T, opts Options) string{
		// Another device's state directory, with an enrollment staged.
		"a link to another device's directory": func(t *testing.T, opts Options) string {
			other := filepath.Join(t.TempDir(), "other")
			seedEnrollment(t, other)
			return other
		},
		// The daemon's own, where this install stages: cleared by name, the
		// install would end with neither identity nor enrollment, and say
		// nothing was wrong.
		"a link to the daemon's own directory": func(t *testing.T, opts Options) string {
			return opts.StateDir
		},
	} {
		t.Run(name, func(t *testing.T) {
			opts, runner := served(t, "linux")
			opts.Euid = func() int { return 0 }
			seedEnrollment(t, opts.SourceStateDir)
			leads := target(t, opts)
			away := opts.SourceStateDir + ".away"
			runner.before = func(line string) error {
				if line == "systemctl stop 6net-connector" {
					if err := os.Rename(opts.SourceStateDir, away); err != nil {
						t.Fatal(err)
					}
					if err := os.Symlink(leads, opts.SourceStateDir); err != nil {
						t.Fatal(err)
					}
				}
				return nil
			}
			if err := Install(context.Background(), opts, runner); err != nil {
				t.Fatalf("Install: %v", err)
			}
			if got := loadEnrollment(t, opts.StateDir); got != enrollment() {
				t.Errorf("staged %+v, want %+v", got, enrollment())
			}
			if got := loadEnrollment(t, leads); got != enrollment() {
				t.Errorf("where the link leads holds %+v: its enrollment was removed by the name", got)
			}
			if _, err := os.Lstat(filepath.Join(away, "enrollment.json")); !errors.Is(err, fs.ErrNotExist) {
				t.Errorf("the directory that was read still holds the enrollment: %v", err)
			}
		})
	}
}

// launchd can answer a bootout with an error while the job goes all the
// same. What it said is a note, and the label is waited for: when it has
// gone the install goes on, and the service is bootstrapped at its end. A
// bootout taken at its word ended the install with the label on its way
// out and nothing to load it again.
func TestABootoutThatErrsWhileItProceedsIsWaitedFor(t *testing.T) {
	const inProgress = "Boot-out failed: 36: Operation now in progress"
	leaving := func(t *testing.T) (Options, *stepped, state.Node, commands) {
		opts, runner, node := replacing(t, "darwin")
		c := commandsOf(t, opts)
		// launchd holds the label for two more looks, then has let it go.
		runner.lingers = 2
		runner.before = func(line string) error {
			if line == c.stop {
				return errors.New(inProgress)
			}
			return nil
		}
		return opts, runner, node, c
	}

	t.Run("the install goes on", func(t *testing.T) {
		opts, runner, _, c := leaving(t)
		var out bytes.Buffer
		opts.Out = &out
		if err := Install(context.Background(), opts, runner); err != nil {
			t.Fatalf("Install: %v", err)
		}
		if ranLast(runner) != c.start {
			t.Errorf("the last command was %q, want the bootstrap:\n%v", ranLast(runner), runner.argv())
		}
		if got := loadEnrollment(t, opts.StateDir); got != mintedEnrollment() {
			t.Errorf("staged %+v, want %+v", got, mintedEnrollment())
		}
		if want := "note: " + inProgress + "; the supervisor let go of io.6net.connector all the same"; !strings.Contains(out.String(), want) {
			t.Errorf("the summary does not say %q:\n%s", want, out.String())
		}
	})

	t.Run("a refusal after it bootstraps the service again", func(t *testing.T) {
		opts, runner, node, c := leaving(t)
		clock := now
		opts.Now = func() time.Time { return clock }
		inner := runner.before
		runner.before = func(line string) error {
			if line == c.stop {
				clock = clock.Add(9*time.Minute + 30*time.Second)
			}
			return inner(line)
		}
		err := Install(context.Background(), opts, runner)
		says(t, err, "runs out at", "the identity of node node_01 is whole", "was started again on the identity it had")
		if ranLast(runner) != c.resume {
			t.Errorf("the last command was %q, want the bootstrap:\n%v", ranLast(runner), runner.argv())
		}
		whole(t, opts.StateDir, node)
	})
}

// A state directory on a file system that takes no locks is found by
// asking, before anything is written or stopped. It used to be found at the
// lock, after the daemon had been stopped, and the daemon was started again
// for nothing. It is a refusal with the exit code that is not tried again.
func TestAFileSystemWithNoLocksIsRefusedBeforeAnythingIsStopped(t *testing.T) {
	for _, goos := range []string{"linux", "darwin"} {
		t.Run(goos, func(t *testing.T) {
			opts, runner, node := replacing(t, goos)
			text := unitText(t, opts)
			before := everything(t, opts.StateDir)
			back := state.Answering(syscall.ENOLCK)
			err := Install(context.Background(), opts, runner)
			back()
			if code, _ := exitcodes.Of(err); !errors.Is(err, state.ErrNoLocks) || code != exitcodes.Usage {
				t.Fatalf("Install = %v (exit code %d), want ErrNoLocks and %d", err, code, exitcodes.Usage)
			}
			says(t, err, "Nothing of the installation was written, and nothing was stopped")
			if len(runner.calls) != 0 {
				t.Errorf("commands were run, and the daemon was running:\n%v", runner.argv())
			}
			if got := unitText(t, opts); got != text {
				t.Errorf("the unit was written:\n%s", got)
			}
			if _, err := os.Lstat(opts.LogDir); !errors.Is(err, fs.ErrNotExist) {
				t.Errorf("%s was made: %v", opts.LogDir, err)
			}
			if everything(t, opts.StateDir) != before {
				t.Error("the state directory changed")
			}
			whole(t, opts.StateDir, node)
		})
	}
}

// Running the same install again over a copy that could not be cleared is
// what discards the identity the daemon has just earned. The message that
// names the copy says so, for an install that was told to replace.
func TestAnUnclearedCopySaysWhatRunningAgainWouldDiscard(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root removes what a mode forbids")
	}
	opts, runner := served(t, "linux")
	opts.ReplaceIdentity = true
	exchanged(t, opts.StateDir)
	seedEnrollment(t, opts.SourceStateDir)
	if err := os.Chmod(opts.SourceStateDir, 0o500); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.Chmod(opts.SourceStateDir, 0o700) })

	err := Install(context.Background(), opts, runner)
	says(t, err, filepath.Join(opts.SourceStateDir, "enrollment.json")+" is a second copy", "delete it",
		"Delete it before an install is run again, and do not run this one again to mend it",
		"one told to replace the identity would discard the identity the daemon has just earned with it, for material that has been spent")
	if ranLast(runner) != "systemctl enable --now 6net-connector" {
		t.Errorf("the daemon was not started: the last command was %q", ranLast(runner))
	}
}

// inTheWayOfTheDiscard puts something in a state directory that the discard
// cannot remove, whoever runs it: a directory that is not empty where the
// status snapshot goes. A mode root does not obey is no use for that, and
// the tests that use one skip as root.
func inTheWayOfTheDiscard(t *testing.T, dir string) string {
	t.Helper()
	status := filepath.Join(dir, "status.json")
	if err := os.Remove(status); err != nil && !errors.Is(err, fs.ErrNotExist) {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(status, "x"), 0o700); err != nil {
		t.Fatal(err)
	}
	return status
}

// A discard that stops part of the way, for root as for anybody: tsnet's
// half goes, and the next thing cannot be removed. The service is left
// stopped, nothing is staged beside half an identity, and the same command,
// with what was in the way gone, discards the rest and goes on.
func TestADiscardThatStopsPartWayIsFinishedByTheSameCommand(t *testing.T) {
	opts, runner, _ := replacing(t, "linux")
	status := inTheWayOfTheDiscard(t, opts.StateDir)

	err := Install(context.Background(), opts, runner)
	says(t, err, "discarding the identity in "+opts.StateDir, "Part of the identity of node node_01 is gone, so io.6net.connector is left stopped",
		"Run the same command again while the enrollment from the OVERLAY_* environment is alive")
	if _, fatal := exitcodes.Of(err); fatal {
		t.Errorf("a discard that stopped part of the way carries an exit code: %v", err)
	}
	for _, never := range []string{"systemctl start 6net-connector", "systemctl enable --now 6net-connector"} {
		if wasRun(runner, never) {
			t.Errorf("the service was started on half an identity (%q):\n%v", never, runner.argv())
		}
	}
	if got := strings.Join(namesIn(t, opts.StateDir), " "); got != "node.json status.json" {
		t.Errorf("after a discard that stopped part of the way the directory holds %q, want node.json and what was in the way", got)
	}
	if !free(t, opts.StateDir) {
		t.Error("the directory is still held after the install ended")
	}

	if err := os.RemoveAll(status); err != nil {
		t.Fatal(err)
	}
	// Nothing runs now, so systemd is asked and says so.
	asked := 0
	opts.Show = saysRunning("inactive", "0", &asked)
	if err := Install(context.Background(), opts, runner); err != nil {
		t.Fatalf("the same command again: %v", err)
	}
	if got := strings.Join(namesIn(t, opts.StateDir), " "); got != "enrollment.json" {
		t.Errorf("after the same command again the directory holds %q, want the enrollment alone", got)
	}
	if ranLast(runner) != "systemctl enable --now 6net-connector" {
		t.Errorf("the last command was %q, want the start:\n%v", ranLast(runner), runner.argv())
	}
}

// Another program at work in the same directory is no sign that a discard
// removed anything: what it writes between the two listings is not in them, and
// a directory of its that cannot be read is not opened.
func TestADiscardIsNotToldByAnotherProgramsFiles(t *testing.T) {
	opts, runner, _ := replacing(t, "linux")
	must(t, os.RemoveAll(filepath.Join(opts.StateDir, state.TSNetDir)))
	inTheWayOfTheDiscard(t, opts.StateDir)
	jobs := filepath.Join(opts.StateDir, "jobs")
	must(t, os.Mkdir(jobs, 0o700))
	store := &state.Store{Dir: opts.StateDir}
	before, err := holds(store)
	must(t, err)
	must(t, os.WriteFile(filepath.Join(jobs, "43"), nil, 0o600))
	if after, err := holds(store); err != nil || after != before {
		t.Errorf("the listing is\n%s (%v)\nand was\n%s", after, err, before)
	}

	must(t, os.Chmod(jobs, 0))
	t.Cleanup(func() { os.Chmod(jobs, 0o700) })
	err = Install(t.Context(), opts, runner)
	says(t, err, "Nothing in "+opts.StateDir+" was changed", "was started again on the identity it had")
	if got := ranLast(runner); got != "systemctl start 6net-connector" {
		t.Errorf("the last command was %q, want the service started again", got)
	}
}

// A discard refused at the first thing it would remove, for root as for
// anybody: nothing is gone, so the service is started again, on a directory
// that has been let go, and the refusal says nothing was changed.
func TestADiscardRefusedBeforeItRemovedAnythingStartsTheServiceAgain(t *testing.T) {
	opts, runner, _ := replacing(t, "linux")
	// No tsnet half to remove first: the first thing the discard would
	// remove is the one that cannot be.
	if err := os.RemoveAll(filepath.Join(opts.StateDir, state.TSNetDir)); err != nil {
		t.Fatal(err)
	}
	inTheWayOfTheDiscard(t, opts.StateDir)
	before := everything(t, opts.StateDir)
	freeAtResume := false
	runner.before = func(line string) error {
		if line == "systemctl start 6net-connector" {
			freeAtResume = free(t, opts.StateDir)
		}
		return nil
	}

	err := Install(context.Background(), opts, runner)
	says(t, err, "discarding the identity in "+opts.StateDir, "Nothing in "+opts.StateDir+" was changed",
		"which this install had stopped, was started again on the identity it had", "Run install again once the directory can be written")
	if strings.Contains(err.Error(), "is gone") {
		t.Errorf("nothing was removed, and the refusal says part of the identity is gone:\n%v", err)
	}
	if !freeAtResume {
		t.Error("the directory was still held when the service was started again: its daemon would have ended busy")
	}
	if ranLast(runner) != "systemctl start 6net-connector" {
		t.Errorf("the last command was %q, want the service started again:\n%v", ranLast(runner), runner.argv())
	}
	if everything(t, opts.StateDir) != before {
		t.Error("the state directory changed")
	}
}
