package supervise

import (
	"context"
	"errors"
	"os"
	"strings"
	"testing"
	"testing/synctest"
	"time"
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
