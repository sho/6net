package supervise

import (
	"context"
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
	"testing"

	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/state"
)

// runsOnly is a runner that cannot hand back what a command printed.
type runsOnly struct{ r *fakeRunner }

func (o runsOnly) Run(ctx context.Context, name string, args ...string) error {
	return o.r.Run(ctx, name, args...)
}

// refusedWithNothingDone fails unless a refused install left the unit as it
// read, made no log directory, changed nothing in the state directory, and
// ran nothing but questions to launchd.
func refusedWithNothingDone(t *testing.T, opts Options, runner *stepped, unit, before string) {
	t.Helper()
	if got := unitText(t, opts); got != unit {
		t.Errorf("the unit was written:\n%s", got)
	}
	if _, err := os.Lstat(opts.LogDir); !errors.Is(err, fs.ErrNotExist) {
		t.Errorf("%s was made: %v", opts.LogDir, err)
	}
	for _, line := range runner.argv() {
		if !strings.HasPrefix(line, "launchctl print ") {
			t.Errorf("ran %q:\n%v", line, runner.argv())
		}
	}
	if before != "" && everything(t, opts.StateDir) != before {
		t.Error("the state directory changed")
	}
}

// A question put to launchd on a context that has ended is not answered: the
// command is not started. That is not launchd saying it does not hold the
// label, which is what its failure was read as.
func TestAnAnswerNotGivenIsNotThatTheLabelIsNotLoaded(t *testing.T) {
	ended, cancel := context.WithCancel(context.Background())
	cancel()
	label := []string{"launchctl", "print", "system/io.6net.connector"}
	for name, runner := range map[string]func(loaded bool) Runner{
		"a runner that reads the page": func(loaded bool) Runner { return &fakeRunner{loaded: loaded} },
		"a runner that only runs":      func(loaded bool) Runner { return runsOnly{&fakeRunner{loaded: loaded}} },
	} {
		t.Run(name, func(t *testing.T) {
			for _, loaded := range []bool{true, false} {
				if got := probe(ended, runner(loaded), label); got != unasked {
					t.Errorf("a label that is loaded (%t), asked about on a context that had ended: %v, want unasked (%v)", loaded, got, unasked)
				}
			}
			if got := probe(context.Background(), runner(true), label); got != loadedLive {
				t.Errorf("a loaded label: %v, want loadedLive", got)
			}
			if got := probe(context.Background(), runner(false), label); got != notLoaded {
				t.Errorf("a label that is not loaded: %v, want notLoaded", got)
			}
			if awaitUnloaded(ended, runner(true), label) {
				t.Error("a label launchd holds was said to be gone, on a context that had ended")
			}
		})
	}
}

// The caller gives up while launchd is still letting the label go. The
// install used to stop waiting at once (every question to launchd failed on
// the context that had ended, and a failure read as "not loaded"), look once
// more on a live context, find the label still held, and start nothing: the
// label went a moment later, and nothing loaded it again. The wait is not
// the caller's to call off. The label is waited for, and bootstrapped again.
func TestALabelOnItsWayOutWhenTheCallerGivesUpIsWaitedForAndLoadedAgain(t *testing.T) {
	for name, cut := range map[string]bool{
		"the bootout had returned":  false,
		"the bootout was cut short": true,
	} {
		t.Run(name, func(t *testing.T) {
			opts, runner, node := replacing(t, "darwin")
			c := commandsOf(t, opts)
			before := everything(t, opts.StateDir)
			// launchd holds the label for two more looks after the bootout.
			runner.lingers = 2
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			runner.before = func(line string) error {
				if line == c.stop {
					cancel()
					if cut {
						return context.Canceled
					}
				}
				return nil
			}
			stopped, resumed := false, false
			var atResume error
			runner.given = func(given context.Context, line string) {
				switch {
				case line == c.stop:
					stopped = true
				case line == c.resume && stopped:
					resumed, atResume = true, given.Err()
				}
			}

			err := Install(ctx, opts, runner)
			says(t, err, "the install was called off before anything in "+opts.StateDir+" was changed", "context canceled",
				"the identity of node node_01 is whole", "which this install had stopped, was started again by the unit it had")
			if strings.Contains(err.Error(), "still holds") {
				t.Errorf("the label was not waited for:\n%v", err)
			}
			if !resumed {
				t.Fatalf("the label went, and nothing loaded it again:\n%v", runner.argv())
			}
			if atResume != nil {
				t.Errorf("the bootstrap was given a context that had ended: %v", atResume)
			}
			if ranLast(runner) != c.resume {
				t.Errorf("the last command was %q, want %q:\n%v", ranLast(runner), c.resume, runner.argv())
			}
			if len(runner.unstarted) != 0 {
				t.Errorf("commands were handed over on a context that had ended, and were not run: %v", runner.unstarted)
			}
			if everything(t, opts.StateDir) != before {
				t.Error("the state directory changed")
			}
			whole(t, opts.StateDir, node)
		})
	}
}

// A caller that had given up before launchd was asked anything: launchd is
// not taken to hold nothing, and not taken to hold the label. Nothing is
// stopped, and the refusal says the question could not be put.
func TestAnInstallCalledOffBeforeLaunchdIsAskedStopsNothing(t *testing.T) {
	opts, runner, node := replacing(t, "darwin")
	before := everything(t, opts.StateDir)
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	err := Install(ctx, opts, runner)
	says(t, err, "launchd could not be asked whether it holds io.6net.connector", "context canceled",
		"Nothing in "+opts.StateDir+" was changed, and io.6net.connector was not stopped")
	if len(runner.calls) != 0 {
		t.Errorf("commands were run on a context that had ended:\n%v", runner.argv())
	}
	if everything(t, opts.StateDir) != before {
		t.Error("the state directory changed")
	}
	whole(t, opts.StateDir, node)
}

// unanswered is a runner whose questions are cut short: the caller's context
// ends while one is being asked.
type unanswered struct {
	*fakeRunner
	cancel func()
}

func (u unanswered) Output(ctx context.Context, name string, args ...string) (string, error) {
	u.cancel()
	return "", ctx.Err()
}

// An uninstall with no plist asks launchd whether a job is loaded by the
// label all the same. Not being able to ask is said as that, and not as a
// job that is loaded, nor as none.
func TestUninstallSaysWhenLaunchdCouldNotBeAsked(t *testing.T) {
	opts := options(t, "darwin")
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	// Called off while launchd is being asked.
	err := Uninstall(ctx, opts, unanswered{&fakeRunner{loaded: true}, cancel})
	says(t, err, "launchd could not be asked whether it has a job loaded by this label", "Nothing was stopped, and nothing was removed")
	if err != nil && strings.Contains(err.Error(), "launchd has a job loaded") {
		t.Errorf("the refusal says a job is loaded, which nobody answered:\n%v", err)
	}
}

// A directory that is held while the installed service is between two starts
// is held by something else: a service with no process holds no lock. It is
// that program's refusal of the directory that puts the service there, every
// two seconds, and an install that took "on its way to a daemon" for
// "running" went on each time: it gave the directory away, wrote the unit,
// stopped and started the service, and answered busy. It is busy before
// anything is written, as often as it is tried.
func TestADirectoryHeldWhileTheServiceHasNoProcessIsBusyBeforeAnythingIsWritten(t *testing.T) {
	for _, goos := range []string{"linux", "darwin"} {
		t.Run(goos, func(t *testing.T) {
			opts, runner, node := replacing(t, goos)
			if goos == "linux" {
				asked := 0
				opts.Show = saysRunning("activating", "0", &asked)
			} else {
				runner.printed = launchdWaiting
			}
			// No daemon, so nothing of the service's holds the directory.
			runner.letGo()
			release, err := state.Occupy(opts.StateDir)
			if err != nil {
				t.Fatal(err)
			}
			defer release()
			unit, before := unitText(t, opts), everything(t, opts.StateDir)

			for try := 1; try <= 3; try++ {
				err := Install(context.Background(), opts, runner)
				if code, _ := exitcodes.Of(err); !errors.Is(err, state.ErrBusy) || code != exitcodes.Temporary {
					t.Fatalf("try %d: Install = %v (exit code %d), want busy and %d", try, err, code, exitcodes.Temporary)
				}
				says(t, err, "It is not the installed service, which has no process running",
					"Nothing of the installation was written, and nothing was stopped", "Run install again once the directory is free")
				refusedWithNothingDone(t, opts, runner, unit, before)
			}
			whole(t, opts.StateDir, node)
		})
	}
}

// A directory that is held, under a service that cannot be asked whether it
// has a process: held is known, and by whom is not. It is busy, with nothing
// written, and not a plain failure and not a go-ahead.
func TestADirectoryHeldUnderAServiceThatCannotBeAskedAboutIsBusy(t *testing.T) {
	busy := func(t *testing.T, err error, phrases ...string) {
		t.Helper()
		if code, _ := exitcodes.Of(err); !errors.Is(err, state.ErrBusy) || code != exitcodes.Temporary {
			t.Fatalf("Install = %v (exit code %d), want busy and %d", err, code, exitcodes.Temporary)
		}
		says(t, err, append([]string{"Whether it is the installed service's daemon that holds it is not known",
			"Nothing of the installation was written, and nothing was stopped"}, phrases...)...)
	}

	// systemd answers what the unit's reading asks, and then no more.
	t.Run("linux, systemd stops answering", func(t *testing.T) {
		opts, runner, node := replacing(t, "linux")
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
		// Held, and by whom is not known: here by this test.
		runner.letGo()
		release, err := state.Occupy(opts.StateDir)
		if err != nil {
			t.Fatal(err)
		}
		defer release()
		unit, before := unitText(t, opts), everything(t, opts.StateDir)

		busy(t, Install(context.Background(), opts, runner), "systemd could not be asked whether 6net-connector.service has a process", "Failed to connect to bus")
		if len(runner.calls) != 0 {
			t.Errorf("commands were run:\n%v", runner.argv())
		}
		refusedWithNothingDone(t, opts, runner, unit, before)
		whole(t, opts.StateDir, node)
	})

	t.Run("darwin, the caller has gone", func(t *testing.T) {
		opts, runner, node := replacing(t, "darwin")
		release, err := state.Occupy(opts.StateDir)
		if err != nil {
			t.Fatal(err)
		}
		defer release()
		unit, before := unitText(t, opts), everything(t, opts.StateDir)
		ctx, cancel := context.WithCancel(context.Background())
		cancel()

		busy(t, Install(ctx, opts, runner), "launchd could not be asked whether io.6net.connector has a process", "context canceled")
		if len(runner.calls) != 0 {
			t.Errorf("commands were run:\n%v", runner.argv())
		}
		refusedWithNothingDone(t, opts, runner, unit, before)
		whole(t, opts.StateDir, node)
	})

	// A runner that cannot hand the page back is asked whether the label is
	// loaded, and gives no answer on a context that has ended either.
	t.Run("darwin, a runner that only runs, the caller has gone", func(t *testing.T) {
		opts, runner, node := replacing(t, "darwin")
		release, err := state.Occupy(opts.StateDir)
		if err != nil {
			t.Fatal(err)
		}
		defer release()
		unit, before := unitText(t, opts), everything(t, opts.StateDir)
		ctx, cancel := context.WithCancel(context.Background())
		cancel()

		busy(t, Install(ctx, opts, runsOnly{runner.fakeRunner}), "launchd could not be asked whether io.6net.connector has a process", "context canceled")
		if len(runner.calls) != 0 {
			t.Errorf("commands were run:\n%v", runner.argv())
		}
		refusedWithNothingDone(t, opts, runner, unit, before)
		whole(t, opts.StateDir, node)
	})
}

// fromNowhere is the unit this program's own renderer writes for a state
// directory that is no absolute path. It reads back, and what it names is a
// directory only the place the daemon is started from decides.
func fromNowhere(opts Options, goos string) string {
	const stand = "/a/stand-in/for/the/directory"
	u := unitOf(opts)
	u.StateDir = stand
	text := renderLaunchd(u)
	if goos != "darwin" {
		var err error
		if text, err = RenderSystemd(u); err != nil {
			panic(err)
		}
	}
	return strings.ReplaceAll(text, stand, "var/lib/6net")
}

// byHand is a systemd unit somebody wrote, which starts exec.
func byHand(exec string) string {
	return "[Unit]\nDescription=written by hand\n\n[Service]\nExecStart=" + exec + "\nRestart=always\n\n[Install]\nWantedBy=multi-user.target\n"
}

// plistWith is the property list this program writes for dir, with one key
// more: it names the directory, and does not read back.
func plistWith(t *testing.T, opts Options, dir string) string {
	t.Helper()
	u := unitOf(opts)
	u.StateDir = dir
	text := renderLaunchd(u)
	more := strings.Replace(text, "<dict>\n", "<dict>\n\t<key>Nice</key>\n\t<integer>5</integer>\n", 1)
	if more == text {
		t.Fatal("the property list has no <dict> to add a key to")
	}
	return more
}

// A unit that does not read back as one this program wrote used to be taken
// for one that says nothing, and the install went on: with one word more in
// its ExecStart, a unit that ran the daemon on A let an install given B stop
// that daemon, write the unit over for B and start a daemon there, with A's
// identity held by nothing and no word of A in the summary.
//
// Its text is read for the directories it names. One, the one given: gone on
// with. One, another: refused, as a unit that reads back and names another
// is. None, several, or one that cannot be read for certain: refused while
// the service is up, since something runs and nothing says on what, and gone
// on with when it is not.
func TestAnInstallOverAUnitThatDoesNotReadBack(t *testing.T) {
	const (
		stages = iota
		elsewhere
		unread
	)
	type unit struct {
		goos string
		// text is the unit, given the directory the install is given and
		// another one.
		text func(t *testing.T, opts Options, given, other string) string
		// down says the service is not up: inactive, or a label not loaded.
		down bool
		// between says it is between two starts, with no process.
		between bool
		want    int
		says    []string
	}
	linux := func(exec func(given, other string) string) func(*testing.T, Options, string, string) string {
		return func(_ *testing.T, _ Options, given, other string) string { return byHand(exec(given, other)) }
	}
	const bin = "/usr/local/bin/6net serve "
	for name, tc := range map[string]unit{
		"linux: one word more, the directory given": {goos: "linux", want: stages,
			text: linux(func(given, _ string) string { return bin + "--state-dir " + given + " --verbose" })},
		"linux: the flag and the directory as one word": {goos: "linux", want: stages,
			text: linux(func(given, _ string) string { return bin + "--state-dir=" + given })},
		"linux: quoted words": {goos: "linux", want: stages,
			text: linux(func(given, _ string) string { return bin + `"--state-dir" "` + given + `" --verbose` })},
		"linux: one word more, another directory": {goos: "linux", want: elsewhere,
			text: linux(func(_, other string) string { return bin + "--state-dir " + other + " --verbose" })},
		"linux: another directory, with the service down": {goos: "linux", want: elsewhere, down: true,
			text: linux(func(_, other string) string { return bin + "--state-dir " + other + " --verbose" })},
		"linux: no directory, the service up": {goos: "linux", want: unread,
			text: linux(func(_, _ string) string { return "/opt/elsewhere/daemon run" }),
			says: []string{"names no --state-dir", "that service is running, or on its way to it", "`systemctl stop 6net-connector`"}},
		"linux: no directory, the service between two starts": {goos: "linux", want: unread, between: true,
			text: linux(func(_, _ string) string { return "/opt/elsewhere/daemon run" }),
			says: []string{"names no --state-dir", "that service is running, or on its way to it"}},
		"linux: no directory, the service down": {goos: "linux", want: stages, down: true,
			text: linux(func(_, _ string) string { return "/opt/elsewhere/daemon run" })},
		"linux: two directories, the service up": {goos: "linux", want: unread,
			text: func(_ *testing.T, _ Options, given, other string) string {
				return "# was: --state-dir " + other + "\n" + byHand(bin+"--state-dir "+given+" --verbose")
			},
			says: []string{"names --state-dir 2 times"}},
		"linux: two directories, the service down": {goos: "linux", want: stages, down: true,
			text: func(_ *testing.T, _ Options, given, other string) string {
				return "# was: --state-dir " + other + "\n" + byHand(bin+"--state-dir "+given+" --verbose")
			}},
		"linux: a directory systemd works out, the service up": {goos: "linux", want: unread,
			text: linux(func(_, _ string) string { return bin + "--state-dir %S/6net" }),
			says: []string{"names its --state-dir in a way that cannot be read for certain"}},
		"linux: a directory from a variable, the service up": {goos: "linux", want: unread,
			text: linux(func(_, _ string) string { return bin + "--state-dir ${STATE}" }),
			says: []string{"names its --state-dir in a way that cannot be read for certain"}},
		// Go's flag package reads `-state-dir` as `--state-dir`, and the
		// daemon runs on the last: this one runs on the other directory.
		"linux: the directory given, and another after it with one dash, the service up": {goos: "linux", want: unread,
			text: linux(func(given, other string) string { return bin + "--state-dir " + given + " -state-dir " + other }),
			says: []string{"names --state-dir 2 times"}},
		"linux: the directory given, and another after it with one dash and =, the service up": {goos: "linux", want: unread,
			text: linux(func(given, other string) string { return bin + "--state-dir=" + given + " -state-dir=" + other }),
			says: []string{"names --state-dir 2 times"}},
		"linux: one dash, the directory given": {goos: "linux", want: stages,
			text: linux(func(given, _ string) string { return bin + "-state-dir " + given })},
		"linux: one dash, another directory": {goos: "linux", want: elsewhere,
			text: linux(func(_, other string) string { return bin + "-state-dir " + other })},
		"linux: a flag that only starts like it, the service up": {goos: "linux", want: unread,
			text: linux(func(given, _ string) string { return bin + "--state-dir-old " + given }),
			says: []string{"names its --state-dir in a way that cannot be read for certain"}},

		"linux: as this program writes it, for a path from wherever it is started, the service up": {goos: "linux", want: unread,
			text: func(_ *testing.T, opts Options, _, _ string) string { return fromNowhere(opts, "linux") },
			says: []string{"names its --state-dir in a way that cannot be read for certain", "that service is running, or on its way to it"}},
		"linux: as this program writes it, for a path from wherever it is started, the service down": {goos: "linux", want: stages, down: true,
			text: func(_ *testing.T, opts Options, _, _ string) string { return fromNowhere(opts, "linux") }},
		"darwin: as this program writes it, for a path from wherever it is started, the label loaded": {goos: "darwin", want: unread,
			text: func(_ *testing.T, opts Options, _, _ string) string { return fromNowhere(opts, "darwin") },
			says: []string{"names its --state-dir in a way that cannot be read for certain"}},

		"darwin: one key more, the directory given": {goos: "darwin", want: stages,
			text: func(t *testing.T, opts Options, given, _ string) string { return plistWith(t, opts, given) }},
		"darwin: one key more, another directory": {goos: "darwin", want: elsewhere,
			text: func(t *testing.T, opts Options, _, other string) string { return plistWith(t, opts, other) }},
		"darwin: no directory, the label loaded": {goos: "darwin", want: unread,
			text: func(t *testing.T, opts Options, given, _ string) string {
				return strings.Replace(plistWith(t, opts, given), "<string>--state-dir</string>\n\t\t<string>"+given+"</string>\n", "", 1)
			},
			says: []string{"names no --state-dir", "that service is running, or on its way to it", "`launchctl bootout system/io.6net.connector`"}},
		"darwin: no directory, the label not loaded": {goos: "darwin", want: stages, down: true,
			text: func(t *testing.T, opts Options, given, _ string) string {
				return strings.Replace(plistWith(t, opts, given), "<string>--state-dir</string>\n\t\t<string>"+given+"</string>\n", "", 1)
			}},
		"darwin: not a property list, the label loaded": {goos: "darwin", want: unread,
			text: func(*testing.T, Options, string, string) string { return "<plist><dict><string>--state-dir</string>" },
			says: []string{"names its --state-dir in a way that cannot be read for certain"}},
	} {
		t.Run(name, func(t *testing.T) {
			opts, runner, node := replacing(t, tc.goos)
			given := opts.StateDir
			other := filepath.Join(filepath.Dir(given), "other")
			another := exchanged(t, other)
			p, _ := platformFor(opts.withDefaults())
			text := tc.text(t, opts, given, other)
			if err := os.WriteFile(p.unitPath, []byte(text), 0o644); err != nil {
				t.Fatal(err)
			}
			if tc.goos == "linux" {
				asked := 0
				switch {
				case tc.down:
					opts.Show = saysRunning("inactive", "0", &asked)
					runner.letGo()
				case tc.between:
					opts.Show = saysRunning("activating", "0", &asked)
					runner.letGo()
				}
				// What runs is what the unit starts.
				if words, ok := systemdWords(strings.TrimPrefix(strings.Split(text[strings.Index(text, "ExecStart="):], "\n")[0], "ExecStart=")); ok {
					opts.Process = startedWith(words...)
				}
			} else if tc.down {
				runner.loaded = false
			}
			before, otherBefore := everything(t, given), everything(t, other)

			err := Install(context.Background(), opts, runner)
			switch tc.want {
			case stages:
				if err != nil {
					t.Fatalf("Install: %v", err)
				}
				if got := loadEnrollment(t, given); got != mintedEnrollment() {
					t.Errorf("staged %+v, want %+v", got, mintedEnrollment())
				}
				if got := unitText(t, opts); got == text {
					t.Error("the unit was not written over")
				}
			case elsewhere:
				if !errors.Is(err, ErrUnitElsewhere) {
					t.Fatalf("Install = %v, want ErrUnitElsewhere", err)
				}
				says(t, err, p.unitPath+" runs the daemon on "+other, "this install was given "+given, "Nothing was written, and nothing was stopped")
			case unread:
				if err == nil || errors.Is(err, ErrUnitElsewhere) {
					t.Fatalf("Install = %v, want a refusal that names no other directory", err)
				}
				says(t, err, append([]string{p.unitPath + " is not a unit this program wrote", "Nothing was written, and nothing was stopped"}, tc.says...)...)
			}
			if tc.want != stages {
				if _, typed := exitcodes.Of(err); typed {
					t.Errorf("the refusal carries an exit code, and it needs a person: %v", err)
				}
				refusedWithNothingDone(t, opts, runner, text, before)
				whole(t, given, node)
			}
			// Whatever became of the install, the other directory is as it was.
			if everything(t, other) != otherBefore {
				t.Error("the other directory changed")
			}
			whole(t, other, another)
		})
	}
}

// Whether a service is up cannot be asked: a unit that names no directory is
// not gone on with on a guess.
func TestAUnitThatDoesNotReadBackUnderAServiceThatCannotBeAskedAboutIsRefused(t *testing.T) {
	t.Run("systemd does not answer", func(t *testing.T) {
		opts, runner, node := replacing(t, "linux")
		p, _ := platformFor(opts.withDefaults())
		text := byHand("/opt/elsewhere/daemon run")
		if err := os.WriteFile(p.unitPath, []byte(text), 0o644); err != nil {
			t.Fatal(err)
		}
		opts.Show = func(unit string, properties []string) (string, error) {
			switch strings.Join(properties, ",") {
			case "LoadState,FragmentPath":
				return "LoadState=loaded\nFragmentPath=/etc/systemd/system/" + unit + "\n", nil
			case "DropInPaths":
				// It answers the three questions put before the unit is read.
				return "DropInPaths=\n", nil
			case strings.Join(loadedProperties, ","):
				return "LoadState=loaded\nUser=6net\nNeedDaemonReload=no\n", nil
			}
			return "", errors.New("Failed to connect to bus")
		}
		before := everything(t, opts.StateDir)
		err := Install(context.Background(), opts, runner)
		says(t, err, "is not a unit this program wrote", "names no --state-dir", "systemd could not be asked whether 6net-connector.service is running",
			"Failed to connect to bus", "Nothing was written, and nothing was stopped")
		refusedWithNothingDone(t, opts, runner, text, before)
		whole(t, opts.StateDir, node)
	})

	// Under a root that is not this machine's there is nobody to ask, and a
	// unit that is there is not written over on the strength of that.
	t.Run("under another root", func(t *testing.T) {
		opts, runner, node := replacing(t, "linux")
		opts.Show = nil
		p, _ := platformFor(opts.withDefaults())
		text := byHand("/opt/elsewhere/daemon run")
		if err := os.WriteFile(p.unitPath, []byte(text), 0o644); err != nil {
			t.Fatal(err)
		}
		before := everything(t, opts.StateDir)
		err := Install(context.Background(), opts, runner)
		says(t, err, "is not a unit this program wrote", "names no --state-dir", "under "+opts.Root+" nobody can be asked whether that service is running",
			"Nothing was written", "Remove the unit, and run the install again")
		refusedWithNothingDone(t, opts, runner, text, before)
		whole(t, opts.StateDir, node)
	})
}

// The unit file says what the service is started with next, and what is
// running was started with what systemd had loaded then. A unit that names
// the directory the install was given, over a daemon that was started on
// another (the unit edited since, or a drop-in that starts something else),
// used to pass every question: the file named the directory, the directory
// was free, and the stop was of whatever ran. The daemon's own command line
// is read, and one that names another directory is a refusal.
func TestAnInstallRefusesADaemonStartedOnAnotherDirectoryThanItsUnitNames(t *testing.T) {
	const bin = "/usr/local/bin/6net"
	for name, tc := range map[string]struct {
		// byHand has the unit not read back, and name the directory given.
		byHand  bool
		process func(given, other string) func(int) ([]string, error)
		pid     string
		refused []string
		// elsewhere says the refusal is ErrUnitElsewhere.
		elsewhere bool
	}{
		"started on another directory": {
			process: func(_, other string) func(int) ([]string, error) {
				return startedWith(bin, "serve", "--state-dir", other)
			},
			elsewhere: true, refused: []string{"the daemon that is running (process 4242) was started on ", "`systemctl restart 6net-connector`"},
		},
		"a unit by hand, started on another directory": {
			byHand: true,
			process: func(_, other string) func(int) ([]string, error) {
				return startedWith(bin, "serve", "--state-dir", other)
			},
			elsewhere: true, refused: []string{"the daemon that is running (process 4242) was started on "},
		},
		"started with a command that names no directory": {
			process: func(_, _ string) func(int) ([]string, error) { return startedWith("/opt/elsewhere/daemon", "run") },
			refused: []string{"was started with another command, which names no one directory (/opt/elsewhere/daemon run)"},
		},
		"started with a command that names the directory and another": {
			process: func(given, other string) func(int) ([]string, error) {
				return startedWith(bin, "serve", "--state-dir", given, "--state-dir", other)
			},
			refused: []string{"was started with another command, which names no one directory"},
		},
		"started with a command that names the directory, and another with one dash": {
			process: func(given, other string) func(int) ([]string, error) {
				return startedWith(bin, "serve", "--state-dir", given, "-state-dir", other)
			},
			refused: []string{"was started with another command, which names no one directory"},
		},
		"started on another directory, named with one dash": {
			process: func(_, other string) func(int) ([]string, error) {
				return startedWith(bin, "serve", "-state-dir="+other)
			},
			elsewhere: true, refused: []string{"the daemon that is running (process 4242) was started on "},
		},
		"started on the directory, named with one dash": {
			process: func(given, _ string) func(int) ([]string, error) {
				return startedWith(bin, "serve", "-state-dir", given)
			},
		},
		"started on a path from wherever it was started": {
			process: func(_, _ string) func(int) ([]string, error) {
				return startedWith(bin, "serve", "--state-dir", "var/lib/6net")
			},
			refused: []string{"was started with another command, which names no one directory (" + bin + " serve --state-dir var/lib/6net)"},
		},
		"a process that cannot be read": {
			process: func(_, _ string) func(int) ([]string, error) {
				return func(int) ([]string, error) { return nil, errors.New("no such process") }
			},
			refused: []string{"the command that process was started with cannot be read", "no such process"},
		},
		"started on the directory, by another name for it": {
			process: func(given, _ string) func(int) ([]string, error) {
				return startedWith(bin, "serve", "--state-dir", given+"-by-another-name")
			},
		},
		"no process: between two starts": {
			pid:     "0",
			process: func(_, _ string) func(int) ([]string, error) { return startedWith("/opt/elsewhere/daemon", "run") },
		},
	} {
		t.Run(name, func(t *testing.T) {
			opts, runner, node := replacing(t, "linux")
			given := opts.StateDir
			other := filepath.Join(filepath.Dir(given), "other")
			another := exchanged(t, other)
			if err := os.Symlink(given, given+"-by-another-name"); err != nil {
				t.Fatal(err)
			}
			p, _ := platformFor(opts.withDefaults())
			if tc.byHand {
				if err := os.WriteFile(p.unitPath, []byte(byHand(bin+" serve --state-dir "+given+" --verbose")), 0o644); err != nil {
					t.Fatal(err)
				}
			}
			if tc.pid != "" {
				asked := 0
				opts.Show = saysRunning("activating", tc.pid, &asked)
			}
			if tc.pid == "0" {
				// No process, so nothing of the service's holds the directory.
				runner.letGo()
			}
			opts.Process = tc.process(given, other)
			text, before, otherBefore := unitText(t, opts), everything(t, given), everything(t, other)

			err := Install(context.Background(), opts, runner)
			if tc.refused == nil {
				if err != nil {
					t.Fatalf("Install: %v", err)
				}
				if got := loadEnrollment(t, given); got != mintedEnrollment() {
					t.Errorf("staged %+v, want %+v", got, mintedEnrollment())
				}
			} else {
				if errors.Is(err, ErrUnitElsewhere) != tc.elsewhere {
					t.Errorf("Install = %v, and ErrUnitElsewhere: want %t", err, tc.elsewhere)
				}
				says(t, err, append([]string{"Nothing was written, and nothing was stopped"}, tc.refused...)...)
				if tc.elsewhere {
					says(t, err, "was started on "+other)
				}
				if _, typed := exitcodes.Of(err); typed {
					t.Errorf("the refusal carries an exit code, and it needs a person: %v", err)
				}
				if len(runner.calls) != 0 {
					t.Errorf("commands were run:\n%v", runner.argv())
				}
				refusedWithNothingDone(t, opts, runner, text, before)
				whole(t, given, node)
			}
			if everything(t, other) != otherBefore {
				t.Error("the other directory changed")
			}
			whole(t, other, another)
		})
	}
}

// The directory of a daemon that cannot be told from the one in hand is
// printed without the terminal's controls, in the reason as well.
func TestADaemonsDirectoryThatCannotBeToldIsPrintedSafely(t *testing.T) {
	opts, runner, _ := replacing(t, "linux")
	loop := filepath.Join(t.TempDir(), "loop\x1b[2J\a")
	if err := os.Symlink(loop, loop); err != nil {
		t.Fatal(err)
	}
	opts.Process = startedWith("/usr/local/bin/6net", "serve", "--state-dir", loop)
	err := Install(context.Background(), opts, runner)
	says(t, err, "which its unit names, cannot be told", "Nothing was written, and nothing was stopped")
	if strings.ContainsAny(err.Error(), "\x1b\a") {
		t.Errorf("the refusal carries the terminal's controls: %q", err.Error())
	}
	if !errors.Is(err, syscall.ELOOP) {
		t.Errorf("Install = %v, and the reason is no longer in it", err)
	}
	if len(runner.calls) != 0 {
		t.Errorf("commands were run:\n%v", runner.argv())
	}
}

// What the text of a unit names after `--state-dir`, and when that cannot be
// read for certain.
func TestTheDirectoriesAUnitNames(t *testing.T) {
	plist := func(strs ...string) string {
		text := "<plist version=\"1.0\"><dict><key>ProgramArguments</key><array>"
		for _, s := range strs {
			text += "<string>" + s + "</string>"
		}
		return text + "</array></dict></plist>"
	}
	for name, tc := range map[string]struct {
		goos, text string
		dirs       []string
		certain    bool
	}{
		"two words":                   {"linux", "ExecStart=/b serve --state-dir /var/lib/x", []string{"/var/lib/x"}, true},
		"one word":                    {"linux", "ExecStart=/b serve --state-dir=/var/lib/x --y", []string{"/var/lib/x"}, true},
		"quoted, with a space":        {"linux", `ExecStart=/b serve --state-dir "/srv/a b"`, []string{"/srv/a b"}, true},
		"single quotes":               {"linux", `ExecStart=/b serve --state-dir '/srv/a b'`, []string{"/srv/a b"}, true},
		"an escaped space":            {"linux", `ExecStart=/b serve --state-dir /srv/a\ b`, []string{"/srv/a b"}, true},
		"quoted in part":              {"linux", `ExecStart=/b serve --state-dir /srv/"a b"/c`, []string{"/srv/a b/c"}, true},
		"a doubled percent":           {"linux", "ExecStart=/b serve --state-dir /srv/100%%", []string{"/srv/100%"}, true},
		"a doubled dollar":            {"linux", "ExecStart=/b serve --state-dir /srv/a$$b", []string{"/srv/a$b"}, true},
		"a dollar inside a word":      {"linux", "ExecStart=/b serve --state-dir /srv/a$b", []string{"/srv/a$b"}, true},
		"over two lines":              {"linux", "ExecStart=/b serve --state-dir \\\n  /var/lib/x", []string{"/var/lib/x"}, true},
		"twice":                       {"linux", "ExecStart=/b serve --state-dir /a\nExecStartPre=/b check --state-dir /c", []string{"/a", "/c"}, true},
		"in a comment as well":        {"linux", "# --state-dir /old\nExecStart=/b serve --state-dir /a", []string{"/old", "/a"}, true},
		"none":                        {"linux", "ExecStart=/b run", nil, true},
		"a specifier":                 {"linux", "ExecStart=/b serve --state-dir %S/x", nil, false},
		"a variable":                  {"linux", "ExecStart=/b serve --state-dir ${X}", nil, false},
		"a variable as the word":      {"linux", "ExecStart=/b serve --state-dir $X", nil, false},
		"a specifier inside the path": {"linux", "ExecStart=/b serve --state-dir /var/lib/%N", nil, false},
		"a variable inside the path":  {"linux", "ExecStart=/b serve --state-dir /var/${X}/6net", nil, false},
		"nothing after it":            {"linux", "ExecStart=/b serve --state-dir", nil, false},
		"not an absolute path":        {"linux", "ExecStart=/b serve --state-dir var/lib/x", nil, false},
		"another flag that starts so": {"linux", "ExecStart=/b serve --state-dir-old /a", nil, false},
		"a quote that does not end":   {"linux", `ExecStart=/b serve --state-dir "/a`, nil, false},
		"an escape it does not read":  {"linux", `ExecStart=/b serve --state-dir /a\x20b`, nil, false},
		"the flag as its own value":   {"linux", "ExecStart=/b serve --state-dir --state-dir", nil, false},

		// Go's flag package reads one dash as two, and the last one given
		// is the one the daemon runs on.
		"one dash":                                 {"linux", "ExecStart=/b serve -state-dir /A", []string{"/A"}, true},
		"one dash, one word":                       {"linux", "ExecStart=/b serve -state-dir=/A", []string{"/A"}, true},
		"two dashes and then one":                  {"linux", "ExecStart=/b serve --state-dir /B -state-dir /A", []string{"/B", "/A"}, true},
		"one dash and then two, as one word each":  {"linux", "ExecStart=/b serve -state-dir=/A --state-dir=/B", []string{"/A", "/B"}, true},
		"one dash, in a comment as well":           {"linux", "# -state-dir /old\nExecStart=/b serve --state-dir /a", []string{"/old", "/a"}, true},
		"one dash, nothing after it":               {"linux", "ExecStart=/b serve -state-dir", nil, false},
		"one dash, a variable":                     {"linux", "ExecStart=/b serve -state-dir ${X}", nil, false},
		"one dash, another flag that starts so":    {"linux", "ExecStart=/b serve -state-dir-old /a", nil, false},
		"another flag that ends so":                {"linux", "ExecStart=/b install --source-state-dir /a", nil, false},
		"three dashes":                             {"linux", "ExecStart=/b serve ---state-dir /a", nil, false},
		"a directory with the flag's name in it":   {"linux", "ExecStart=/b serve --state-dir /srv/6net-state-dir", []string{"/srv/6net-state-dir"}, true},
		"such a directory, as one word":            {"linux", "ExecStart=/b serve -state-dir=/srv/6net-state-dir/x", []string{"/srv/6net-state-dir/x"}, true},
		"such a directory, and the flag in a note": {"linux", "# -state-dir\nExecStart=/b serve --state-dir /srv/6net-state-dir", nil, false},
		"such a directory, quoted in part":         {"linux", `ExecStart=/b serve --state-dir "/srv/6net-state"-dir`, nil, false},
		"a directory with the whole flag in it":    {"linux", "ExecStart=/b serve --state-dir /srv/a--state-dir", nil, false},
		// The flag is counted in the text as it stands, and systemd takes
		// the quotes away: a quoted flag is in a word and not in the count.
		"a quoted flag, and a word that only has it": {"linux", `ExecStart=/b serve "--state"-dir /A x--state-dir`, nil, false},
		"a quoted flag, and the flag with no value":  {"linux", `ExecStart=/b serve "--state"-dir /A --state-dir`, nil, false},
		"a quoted flag, and a word with one dash":    {"linux", `ExecStart=/b serve "--state"-dir /A x-state-dir`, nil, false},
		"a quoted flag, and one dash with no value":  {"linux", `ExecStart=/b serve "-state"-dir /A -state-dir`, nil, false},

		"a property list":                     {"darwin", plist("/b", "serve", "--state-dir", "/var/lib/x"), []string{"/var/lib/x"}, true},
		"a property list, one word":           {"darwin", plist("/b", "serve", "--state-dir=/var/lib/x"), []string{"/var/lib/x"}, true},
		"a property list, an entity":          {"darwin", plist("/b", "serve", "--state-dir", "/srv/a&amp;b"), []string{"/srv/a&b"}, true},
		"a property list, none":               {"darwin", plist("/b", "run"), nil, true},
		"a property list, twice":              {"darwin", plist("/b", "--state-dir", "/a", "--state-dir", "/c"), []string{"/a", "/c"}, true},
		"a property list, nothing after":      {"darwin", plist("/b", "serve", "--state-dir"), nil, false},
		"a property list, in a comment":       {"darwin", "<!-- --state-dir /old -->" + plist("/b", "serve", "--state-dir", "/a"), nil, false},
		"a property list, in a key":           {"darwin", "<plist><dict><key>--state-dir</key><string>/a</string></dict></plist>", nil, false},
		"a property list, not one":            {"darwin", "<plist><dict><string>--state-dir</string>", nil, false},
		"a property list, a relative one":     {"darwin", plist("/b", "serve", "--state-dir", "x"), nil, false},
		"a property list, one dash":           {"darwin", plist("/b", "serve", "-state-dir", "/var/lib/x"), []string{"/var/lib/x"}, true},
		"a property list, one dash, one word": {"darwin", plist("/b", "serve", "-state-dir=/var/lib/x"), []string{"/var/lib/x"}, true},
		"a property list, two dashes and one": {"darwin", plist("/b", "serve", "--state-dir", "/B", "-state-dir", "/A"), []string{"/B", "/A"}, true},
		"a property list, one dash in a note": {"darwin", "<!-- -state-dir /old -->" + plist("/b", "serve", "--state-dir", "/a"), nil, false},
		"a property list, one dash, no value": {"darwin", plist("/b", "serve", "-state-dir"), nil, false},
		"a property list, a word that has it": {"darwin", plist("/b", "serve", "x-state-dir", "/a"), nil, false},
		"a property list, such a directory":   {"darwin", plist("/b", "serve", "--state-dir", "/srv/6net-state-dir"), []string{"/srv/6net-state-dir"}, true},
	} {
		t.Run(name, func(t *testing.T) {
			dirs, certain := namedStateDirs(tc.goos, tc.text)
			if certain != tc.certain || (certain && !slices.Equal(dirs, tc.dirs)) {
				t.Errorf("namedStateDirs = %q, %t, want %q, %t", dirs, certain, tc.dirs, tc.certain)
			}
		})
	}
}

// released are the units the two released clients write, as their own
// renderers wrote them (testdata/released), and the directory each names.
var released = map[string]string{
	"userspace":      "/var/lib/6net",
	"interface":      "/var/lib/6net",
	"spaced":         "/srv/6net state/a&b",
	"trailing-slash": "/var/lib/6net/",
	"dollar-percent": "/srv/a$b/100%/x",
}

// A unit a released client wrote is one an install must go on over, when it
// is given the directory that unit names: it reads back, or its text names
// that directory and no other. And it is refused as any unit is when it is
// given another. Some do not read back: a release wrote a `$` as it stood,
// and its property list is not, byte for byte, the one written now.
func TestAUnitAReleasedClientWroteIsReadForItsDirectory(t *testing.T) {
	for _, version := range []string{"v0.3.2", "v0.3.3"} {
		for name, named := range released {
			for goos, ext := range map[string]string{"linux": ".service", "darwin": ".plist"} {
				t.Run(version+"/"+name+ext, func(t *testing.T) {
					raw, err := os.ReadFile(filepath.Join("testdata", "released", version, name+ext))
					if err != nil {
						t.Fatal(err)
					}
					text := string(raw)
					dirs, certain := namedStateDirs(goos, text)
					if !certain || !slices.Equal(dirs, []string{named}) {
						t.Fatalf("its text names %q (certain: %t), want %q alone", dirs, certain, named)
					}

					// Under a root of its own, so that no systemd is asked.
					opts := Options{GOOS: goos, Root: t.TempDir(), StateDir: filepath.Clean(named)}.withDefaults()
					p, err := platformFor(opts)
					if err != nil {
						t.Fatal(err)
					}
					runner := &fakeRunner{}
					if err := unitRunsOn(context.Background(), opts, runner, p, text); err != nil {
						t.Fatalf("given the directory it names: %v", err)
					}

					opts.StateDir = "/srv/sixnet-test-no-such-directory"
					if err := unitRunsOn(context.Background(), opts, runner, p, text); !errors.Is(err, ErrUnitElsewhere) {
						t.Errorf("given another directory: %v, want ErrUnitElsewhere", err)
					}
					if len(runner.calls) != 0 {
						t.Errorf("commands were run:\n%v", runner.argv())
					}
				})
			}
		}
	}
}

// The whole of it, over a released unit whose service is running: the text
// of the unit as the release wrote it, with the test's directories in place
// of the release's defaults. The install stages and writes the unit over.
func TestAnInstallOverAReleasedUnitStages(t *testing.T) {
	for _, version := range []string{"v0.3.2", "v0.3.3"} {
		for goos, ext := range map[string]string{"linux": ".service", "darwin": ".plist"} {
			t.Run(version+ext, func(t *testing.T) {
				raw, err := os.ReadFile(filepath.Join("testdata", "released", version, "userspace"+ext))
				if err != nil {
					t.Fatal(err)
				}
				opts, runner, _ := replacing(t, goos)
				text := strings.NewReplacer("/var/lib/6net", opts.StateDir, "/var/log/6net", opts.LogDir).Replace(string(raw))
				if !strings.Contains(text, opts.StateDir) {
					t.Fatal("the released unit does not name the default directory")
				}
				p, _ := platformFor(opts.withDefaults())
				if err := os.WriteFile(p.unitPath, []byte(text), 0o644); err != nil {
					t.Fatal(err)
				}
				if err := Install(context.Background(), opts, runner); err != nil {
					t.Fatalf("Install: %v", err)
				}
				if got := loadEnrollment(t, opts.StateDir); got != mintedEnrollment() {
					t.Errorf("staged %+v, want %+v", got, mintedEnrollment())
				}
				c := commandsOf(t, opts)
				if !wasRun(runner, c.stop) || ranLast(runner) != c.start {
					t.Errorf("the daemon was not stopped and started:\n%v", runner.argv())
				}
			})
		}
	}
}
