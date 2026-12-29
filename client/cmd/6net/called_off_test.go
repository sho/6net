package main

import (
	"bytes"
	"context"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/supervise"
	"github.com/sho/6net/client/sixnet"
)

// interrupting is a supervisor whose caller gives up while it is asked for
// something.
type interrupting struct{ interrupt func() }

func (i interrupting) Run(ctx context.Context, _ string, _ ...string) error {
	i.interrupt()
	return ctx.Err()
}

// What `leave` and `logout` do, and say, when they are called off before the
// service's removal begins and during it. The removal is the real one, of a
// unit under a directory of the test's.
func TestLeaveAndLogoutCalledOffRoundTheServicesRemoval(t *testing.T) {
	for name, tc := range map[string]struct {
		command string
		during  bool
		code    int
		says    []string
		// What is left: the unit, the device's identity, and the login.
		unit, device, login bool
		asked               string
	}{
		"leave, before": {command: "leave", code: 1, unit: true, device: true, login: true,
			says: []string{"called off before anything was stopped or removed"}},
		"leave, during": {command: "leave", during: true, code: 1, device: true, login: true,
			says: []string{"The installed service had been stopped and removed by then", "it is still on 6net", "Run leave again to finish"}},
		"logout, before": {command: "logout", code: 1, unit: true, device: true, login: true, asked: "DELETE /cli/v1/device",
			says: []string{"was removed from your account", "called off before anything was stopped or removed", "Run `6net logout` again to finish"}},
		"logout, during": {command: "logout", during: true, asked: "DELETE /cli/v1/device"},
	} {
		t.Run(name, func(t *testing.T) {
			seen := &events{}
			server := (&account{seen: seen, removes: joinedNode}).server(t)
			dir, node, auth := signedIn(t, server.URL)
			opts := supervise.Options{GOOS: "darwin", Root: t.TempDir(), StateDir: dir, Out: io.Discard}
			unit := filepath.Join(opts.Root, "Library", "LaunchDaemons", sixnet.DefaultProduct().Label+".plist")
			mustDo(t, os.MkdirAll(filepath.Dir(unit), 0o755))
			mustDo(t, os.WriteFile(unit, []byte("<plist/>"), 0o644))
			there := func() bool { _, err := os.Lstat(unit); return err == nil }

			ctx, interrupt := context.WithCancel(t.Context())
			defer interrupt()
			m := thisDirectory
			m.events = seen
			deps := m.deps()
			deps.ServiceInstalled = func(sixnet.Service) bool { return there() }
			deps.UninstallService = func(ctx context.Context, _ sixnet.Service) error {
				if !tc.during {
					interrupt()
				}
				return supervise.Uninstall(ctx, opts, interrupting{interrupt})
			}
			args := []string{tc.command, "--state-dir", dir}
			if tc.command == "leave" {
				args = append(args, "--yes")
			}
			var out, stderr bytes.Buffer
			code := runWithDeps(ctx, args, nil, &out, &stderr, sixnet.Service.CheckOwner, deps)

			if code != tc.code {
				t.Errorf("%s = %d, want %d: %s%s", tc.command, code, tc.code, out.String(), stderr.String())
			}
			for _, want := range tc.says {
				if !strings.Contains(stderr.String(), want) {
					t.Errorf("it said %q, want %q in it", stderr.String(), want)
				}
			}
			if there() != tc.unit {
				t.Errorf("the unit is there: %t, want %t", there(), tc.unit)
			}
			if _, err := node.LoadNode(); (err == nil) != tc.device || (err != nil && !errors.Is(err, state.ErrNotEnrolled)) {
				t.Errorf("the device's identity: %v, want it there: %t", err, tc.device)
			}
			if loggedIn(auth) != tc.login {
				t.Errorf("the login is there: %t, want %t", loggedIn(auth), tc.login)
			}
			if got := seen.all(); got != tc.asked {
				t.Errorf("6net was asked %q, want %q", got, tc.asked)
			}
		})
	}
}
