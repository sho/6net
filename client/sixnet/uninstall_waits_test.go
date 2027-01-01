package sixnet

import (
	"context"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"

	"github.com/sho/6net/client/internal/supervise"
)

// slowLaunchd is a launchd whose bootout returns, with said, while the daemon is
// on its way out, and that holds the label until the daemon is gone: after takes,
// or never where that is 0.
type slowLaunchd struct {
	takes time.Duration
	said  error
	up    atomic.Bool
}

func (l *slowLaunchd) Run(_ context.Context, _ string, args ...string) error {
	switch args[0] {
	case "bootout":
		if l.takes > 0 {
			time.AfterFunc(l.takes, func() { l.up.Store(false) })
		}
		return l.said
	case "print":
		if !l.up.Load() {
			return errors.New("Could not find service in domain for port")
		}
	}
	return nil
}

// An uninstall on macOS is over once launchd has let go of the daemon, so the
// resolver's cleanup and a leave come after the daemon and not beside it. A
// daemon that launchd still holds when the wait is over is a stop that failed,
// whatever the bootout said, and the cleanup is left to be run.
func TestAnUninstallOnMacOSWaitsForTheDaemonToBeGone(t *testing.T) {
	inProgress := errors.New("Boot-out failed: 36: Operation now in progress")
	for name, tc := range map[string]struct {
		takes time.Duration
		said  error
		// calledOff has the caller give up a second into the wait.
		calledOff bool
		fails     string
	}{
		"gone after the whole time a stop may take": {takes: 25 * time.Second},
		"the bootout answered with an error":        {takes: 5 * time.Second, said: inProgress},
		"the caller gave up during the wait":        {takes: 5 * time.Second, calledOff: true},
		"held for good":                             {fails: "the supervisor still holds io.6net.connector 30s after it was told to let it go"},
		"held for good, and the bootout failed":     {said: inProgress, fails: "Operation now in progress, and the supervisor still holds io.6net.connector"},
	} {
		t.Run(name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				root, dir := t.TempDir(), "/var/lib/6net"
				plist := unitFor(t, "darwin", root, dir)
				launchd := &slowLaunchd{takes: tc.takes, said: tc.said}
				launchd.up.Store(true)
				cleaned := false
				s := Service{Product: DefaultProduct(), Output: io.Discard, cleanup: func() error {
					cleaned = true
					if launchd.up.Load() {
						t.Error("the resolver was cleaned up with the daemon still on its way out")
					}
					return nil
				}}
				ctx, cancel := context.WithCancel(t.Context())
				defer cancel()
				if tc.calledOff {
					time.AfterFunc(time.Second, cancel)
				}
				began := time.Now()
				err := s.uninstall(ctx, "darwin", root, 0, launchd)

				if _, statErr := os.Lstat(filepath.Clean(plist)); !errors.Is(statErr, os.ErrNotExist) {
					t.Errorf("the plist is still there: %v", statErr)
				}
				if tc.fails == "" {
					if err != nil || launchd.up.Load() || !cleaned {
						t.Errorf("uninstall = %v, with the daemon up %t and the resolver cleaned up %t", err, launchd.up.Load(), cleaned)
					}
					return
				}
				var stop *supervise.StopError
				if !errors.As(err, &stop) || !strings.Contains(err.Error(), tc.fails) ||
					!strings.Contains(err.Error(), "run `sudo 6net cleanup --interface` once the daemon has stopped") {
					t.Errorf("uninstall = %v, want a StopError that says %q", err, tc.fails)
				}
				if cleaned {
					t.Error("the resolver was cleaned up with the daemon still held")
				}
				if took := time.Since(began); took > time.Minute {
					t.Errorf("a label that is held for good was waited for for %s", took)
				}
			})
		})
	}
}
