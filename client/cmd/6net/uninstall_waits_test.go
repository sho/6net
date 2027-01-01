package main

import (
	"bytes"
	"context"
	"errors"
	"io"
	"os"
	"path/filepath"
	"slices"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/supervise"
	"github.com/sho/6net/client/sixnet"
)

// leaving is a launchd whose bootout returns while the daemon is on its way out,
// and that holds the label until the daemon is gone.
type leaving struct{ told, gone chan struct{} }

func (l leaving) Run(_ context.Context, _ string, args ...string) error {
	if slices.Contains(args, "bootout") {
		close(l.told)
		return nil
	}
	select {
	case <-l.gone:
		return errors.New("Could not find service in domain for port")
	default:
		return nil
	}
}

// `leave` and `logout` on macOS take the state directory after the daemon, which
// holds it until it is gone, and not while it is on its way out.
func TestLeaveAndLogoutWaitForTheDaemonToBeGone(t *testing.T) {
	for _, command := range []string{"leave", "logout"} {
		t.Run(command, func(t *testing.T) {
			seen := &events{}
			server := (&account{seen: seen, removes: joinedNode}).server(t)
			origin := server.URL
			if command == "leave" {
				origin = revokingOrigin(t, seen).URL
			}
			dir, node, _ := signedIn(t, origin)
			opts := supervise.Options{GOOS: "darwin", Root: t.TempDir(), StateDir: dir, Out: io.Discard}
			unit := filepath.Join(opts.Root, "Library", "LaunchDaemons", sixnet.DefaultProduct().Label+".plist")
			mustDo(t, os.MkdirAll(filepath.Dir(unit), 0o755))
			mustDo(t, os.WriteFile(unit, []byte("<plist/>"), 0o644))

			launchd := leaving{told: make(chan struct{}), gone: make(chan struct{})}
			m := thisDirectory
			m.events = seen
			deps := m.deps()
			deps.ServiceInstalled = func(sixnet.Service) bool { _, err := os.Lstat(unit); return err == nil }
			deps.UninstallService = func(ctx context.Context, _ sixnet.Service) error {
				held := make(chan error, 1)
				go func() {
					defer close(launchd.gone)
					held <- state.Exclusive(dir, func(*state.Store) error {
						held <- nil
						<-launchd.told
						time.Sleep(300 * time.Millisecond)
						return nil
					})
				}()
				if err := <-held; err != nil {
					t.Errorf("the daemon could not take its directory: %v", err)
				}
				return supervise.Uninstall(ctx, opts, launchd)
			}
			args := []string{command, "--state-dir", dir}
			if command == "leave" {
				args = append(args, "--yes")
			}
			var out, stderr bytes.Buffer
			if code := runWithDeps(t.Context(), args, nil, &out, &stderr, sixnet.Service.CheckOwner, deps); code != 0 {
				t.Errorf("%s = %d: %s%s", command, code, out.String(), stderr.String())
			}
			if _, err := node.LoadNode(); !errors.Is(err, state.ErrNotEnrolled) {
				t.Errorf("the device's identity is still there: %v", err)
			}
		})
	}
}
