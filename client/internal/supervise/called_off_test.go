package supervise

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"testing/synctest"
	"time"

	"golang.org/x/sys/unix"
)

// An uninstall whose caller had given up before it began is the caller's
// context's error: nothing is run, and the unit and the state directory are
// as they were.
func TestAnUninstallCalledOffBeforeItBeginsChangesNothing(t *testing.T) {
	for _, goos := range []string{"linux", "darwin"} {
		t.Run(goos, func(t *testing.T) {
			opts, runner := served(t, goos)
			exchanged(t, opts.StateDir)
			unit, before := unitText(t, opts), everything(t, opts.StateDir)
			ctx, cancel := context.WithCancelCause(t.Context())
			cancel(errors.New("interrupt signal received"))

			err := Uninstall(ctx, opts, runner)
			if !errors.Is(err, context.Canceled) {
				t.Errorf("Uninstall = %v, want an error that is %v", err, context.Canceled)
			}
			var stop *StopError
			if errors.As(err, &stop) {
				t.Errorf("Uninstall = a StopError, with the supervisor asked for nothing: %v", err)
			}
			says(t, err, "called off before anything was stopped or removed", "interrupt signal received")
			if len(runner.calls)+len(runner.unstarted) != 0 {
				t.Errorf("commands were handed over: %v, %v", runner.calls, runner.unstarted)
			}
			if unitText(t, opts) != unit || everything(t, opts.StateDir) != before {
				t.Error("the unit or the state directory changed")
			}
		})
	}
}

// One whose caller gives up while the service is being stopped goes to its
// end: every command it runs is run, on a context that has not ended, and
// the unit is removed.
func TestAnUninstallThatHasBegunGoesToItsEnd(t *testing.T) {
	for name, serve := range map[string]func(*testing.T) (Options, *stepped){
		"linux":  func(t *testing.T) (Options, *stepped) { return served(t, "linux") },
		"darwin": func(t *testing.T) (Options, *stepped) { return served(t, "darwin") },
		// systemd is told to drop the failure as well.
		"linux, a service that had failed": func(t *testing.T) (Options, *stepped) {
			opts, runner := served(t, "linux")
			opts.Show = func(string, []string) (string, error) { return "MainPID=0\nActiveState=failed\n", nil }
			return opts, runner
		},
	} {
		t.Run(name, func(t *testing.T) {
			// What one that nobody called off runs.
			opts, runner := serve(t)
			if err := Uninstall(t.Context(), opts, runner); err != nil {
				t.Fatal(err)
			}
			want := runner.argv()
			if len(want) == 0 {
				t.Fatal("an uninstall ran nothing: the test set up nothing")
			}
			if forgets := strings.Contains(strings.Join(want, "\n"), "reset-failed"); forgets != strings.Contains(name, "failed") {
				t.Fatalf("an uninstall ran %q: the test set up something else", want)
			}

			opts, runner = serve(t)
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			var given context.Context
			runner.given = func(ctx context.Context, _ string) { given = ctx }
			runner.before = func(line string) error {
				cancel()
				if err := given.Err(); err != nil {
					t.Errorf("%s runs on a context that ended with the caller's: %v", line, err)
				}
				return nil
			}
			if err := Uninstall(ctx, opts, runner); err != nil {
				t.Errorf("Uninstall = %v", err)
			}
			if got := runner.argv(); strings.Join(got, "\n") != strings.Join(want, "\n") || len(runner.unstarted) != 0 {
				t.Errorf("ran %q, and not %q, want %q", got, runner.unstarted, want)
			}
			p, err := platformFor(opts.withDefaults())
			if err != nil {
				t.Fatal(err)
			}
			if _, err := os.Lstat(p.unitPath); !errors.Is(err, os.ErrNotExist) {
				t.Errorf("the unit is still there: %v", err)
			}
		})
	}
}

// A Ctrl-C goes to the process group of the program that uninstalls, as a
// terminal sends it, while the supervisor's command runs: the command is in a
// session of its own, is not reached, and the uninstall goes to its end. On
// macOS the same is so of the question whether launchd has let go of the label.
func TestACtrlCDoesNotReachTheCommandsOfAnUninstall(t *testing.T) {
	const uninstalls = "SIXNET_TEST_UNINSTALLS_WITH"
	for name, tc := range map[string]struct{ goos, tool, atOnce string }{
		"linux":                     {goos: "linux", tool: "systemctl"},
		"darwin":                    {goos: "darwin", tool: "launchctl", atOnce: "[ \"$1\" = print ] && exit 113\n"},
		"darwin,_while_it_is_asked": {goos: "darwin", tool: "launchctl", atOnce: "[ \"$1\" = bootout ] && exit 0\n[ -e \"$0.asked\" ] && exit 113\n: > \"$0.asked\"\n"},
	} {
		goos, tool := tc.goos, tc.tool
		t.Run(name, func(t *testing.T) {
			if tools := os.Getenv(uninstalls); tools != "" {
				// The program that uninstalls, in a process group of its own.
				ctx, stop := signal.NotifyContext(t.Context(), os.Interrupt)
				defer stop()
				opts, _ := served(t, goos)
				toolDirs = []string{tools}
				if err := Uninstall(ctx, opts, Exec{Stderr: os.Stderr}); err != nil {
					t.Errorf("Uninstall = %v", err)
				}
				if ctx.Err() == nil {
					t.Error("no Ctrl-C came: the test set up nothing")
				}
				return
			}

			tools := t.TempDir()
			in := func(name string) string { return filepath.Join(tools, name) }
			script := fmt.Sprintf("#!/bin/sh\n"+tc.atOnce+"echo $$ >> %s\nwhile [ ! -e %s ]; do sleep 0.02; done\necho $$ >> %s\n", in("began"), in("go"), in("ended"))
			if err := os.WriteFile(in(tool), []byte(script), 0o755); err != nil {
				t.Fatal(err)
			}
			program := exec.Command(os.Args[0], "-test.run=^TestACtrlCDoesNotReachTheCommandsOfAnUninstall$/^"+name+"$", "-test.timeout=30s")
			program.Env = append(os.Environ(), uninstalls+"="+tools)
			program.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
			var said strings.Builder
			program.Stdout, program.Stderr = &said, &said
			if err := program.Start(); err != nil {
				t.Fatal(err)
			}
			pids := func(name string) []string {
				text, _ := os.ReadFile(in(name))
				return strings.Fields(string(text))
			}
			for deadline := time.Now().Add(20 * time.Second); len(pids("began")) == 0 && time.Now().Before(deadline); {
				time.Sleep(5 * time.Millisecond)
			}
			if began := pids("began"); len(began) == 0 {
				t.Error("no command was run")
			} else if pid, err := strconv.Atoi(began[0]); err != nil {
				t.Error(err)
			} else if session, err := unix.Getsid(pid); err != nil || session != pid {
				t.Errorf("the command, process %d, is in session %d, %v, want one of its own", pid, session, err)
			}
			if err := syscall.Kill(-program.Process.Pid, syscall.SIGINT); err != nil {
				t.Error(err)
			}
			if err := os.WriteFile(in("go"), nil, 0o644); err != nil {
				t.Error(err)
			}
			if err := program.Wait(); err != nil {
				t.Errorf("the program that uninstalls: %v\n%s", err, said.String())
			}
			if began, ended := pids("began"), pids("ended"); strings.Join(began, " ") != strings.Join(ended, " ") {
				t.Errorf("the commands %q began, and %q went to their end", began, ended)
			}
		})
	}
}

// A step that goes to its end has no limit while its caller waits for it,
// and finishTime from when the caller gives up, or from its own start when
// the caller had by then.
func TestAStepThatFinishesIsBoundedOnceItsCallerGaveUp(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		ctx, cancel := context.WithCancel(t.Context())
		step, done := Finishing(ctx)
		defer done()
		lives := func(step context.Context, when string) {
			t.Helper()
			synctest.Wait()
			if err := step.Err(); err != nil {
				t.Fatalf("%s: %v", when, err)
			}
		}
		ends := func(step context.Context, when string) {
			t.Helper()
			synctest.Wait()
			if step.Err() == nil {
				t.Fatalf("%s, the step goes on", when)
			}
		}
		time.Sleep(10 * finishTime)
		lives(step, "with a caller that waits")
		cancel()
		time.Sleep(finishTime - time.Second)
		lives(step, "with time left since the caller gave up")
		time.Sleep(time.Second)
		ends(step, "with the time over")

		next, done := Finishing(ctx)
		defer done()
		time.Sleep(finishTime - time.Second)
		lives(next, "a step begun after the caller gave up, with time left")
		time.Sleep(time.Second)
		ends(next, "with the time of that step over")

		over, done := Finishing(ctx)
		done()
		ends(over, "let go of")
	})
}
