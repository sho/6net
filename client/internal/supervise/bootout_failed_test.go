package supervise

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// A bootout that failed is a stop only where launchd says that it does not hold
// the label. A launchctl that fails whatever it is asked has not said so.
func TestABootoutThatFailedIsAStopOnlyWhereLaunchdSaysSo(t *testing.T) {
	const fails = "[ \"$1\" = bootout ] && { echo 'Boot-out failed: 3: No such process'; exit 3; }\n"
	for name, tc := range map[string]struct {
		launchctl string
		stopped   bool
	}{
		"no daemon was loaded":            {fails + "echo 'Could not find service \"io.6net.connector\" in domain for system'; exit 113", true},
		"only the exit code says so":      {fails + "exit 113", true},
		"only the words say so":           {fails + "echo 'Could not find service'; exit 1", true},
		"launchctl is refused":            {"echo 'Operation not permitted'; exit 1", false},
		"the question is killed":          {fails + "kill -9 $$", false},
		"there is no launchctl to be run": {"", false},
	} {
		t.Run(name, func(t *testing.T) {
			opts, _ := served(t, "darwin")
			withLaunchctl(t, tc.launchctl)
			err := Uninstall(t.Context(), opts, Exec{Stderr: opts.Out})
			var unstopped *StopError
			if stopped := err == nil; stopped != tc.stopped || !stopped && !errors.As(err, &unstopped) {
				t.Errorf("Uninstall = %v, want a daemon that is stopped: %t", err, tc.stopped)
			}
			if err != nil && !tc.stopped && !strings.Contains(err.Error(), "launchd did not say whether it still holds "+DefaultLabel) {
				t.Errorf("Uninstall = %v, which does not say what is not known", err)
			}
		})
	}
}

// A launchctl that does not answer is given up when the wait is over, and the
// time the error names is the time that was waited.
func TestAQuestionLaunchdDoesNotAnswerEndsWithTheWait(t *testing.T) {
	opts, _ := served(t, "darwin")
	var out strings.Builder
	opts.Out = &out
	grace(t, 2*time.Second)
	withLaunchctl(t, "[ \"$1\" = bootout ] && exit 0\nexec sleep 20")
	began := time.Now()
	err := Uninstall(t.Context(), opts, Exec{Stderr: opts.Out})
	var unstopped *StopError
	if !errors.As(err, &unstopped) || !strings.Contains(err.Error(), "2s after it was told to let it go") {
		t.Errorf("Uninstall = %v, want a StopError that names the wait", err)
	}
	if took := time.Since(began); took > 15*time.Second {
		t.Errorf("a wait of 2s took %s", took)
	}
	if !strings.Contains(out.String(), "waiting for the daemon to be gone, for up to 2s\n") {
		t.Errorf("the wait is not announced:\n%s", out.String())
	}
}

// withLaunchctl has the package run this script as launchctl, and find none
// where it is empty.
func withLaunchctl(t *testing.T, script string) {
	t.Helper()
	tools, was := t.TempDir(), toolDirs
	toolDirs = []string{tools}
	t.Cleanup(func() { toolDirs = was })
	if script == "" {
		return
	}
	if err := os.WriteFile(filepath.Join(tools, "launchctl"), []byte("#!/bin/sh\n"+script+"\n"), 0o755); err != nil {
		t.Fatal(err)
	}
}
