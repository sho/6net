package main

import (
	"bytes"
	"context"
	"errors"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/supervise"
	"github.com/sho/6net/client/sixnet"
)

// interrupting is a launchd whose caller gives up while it is asked for
// something, and that has let go of the label when it is asked about it.
type interrupting struct{ interrupt func() }

func (i interrupting) Run(ctx context.Context, _ string, args ...string) error {
	i.interrupt()
	if args[0] == "print" {
		return errors.New("Could not find service in domain for port")
	}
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

// A hangup, which is a terminal that closed, and a closed pipe, which is the
// program the output went to gone, end none of the commands that remove the
// service while they do.
func TestTheServicesRemovalOutlivesTheTerminalAndThePipe(t *testing.T) {
	const removes = "SIXNET_TEST_REMOVES_AT"
	for _, command := range []string{"uninstall", "leave", "logout"} {
		t.Run(command, func(t *testing.T) {
			if finished := os.Getenv(removes); finished != "" {
				// The command, with nobody left to read what it prints.
				server := (&account{seen: &events{}, removes: joinedNode}).server(t)
				dir, _, _ := signedIn(t, server.URL)
				m := thisDirectory
				m.events = &events{}
				deps := m.deps()
				deps.UninstallService = func(context.Context, sixnet.Service) error {
					mustDo(t, syscall.Kill(os.Getpid(), syscall.SIGHUP))
					time.Sleep(50 * time.Millisecond)
					if _, err := os.Stdout.WriteString("ran a command\n"); !errors.Is(err, syscall.EPIPE) {
						t.Errorf("writing to a closed pipe: %v", err)
					}
					return os.WriteFile(finished, nil, 0o600)
				}
				args := []string{command, "--state-dir", dir}
				if command == "leave" {
					args = append(args, "--yes")
				}
				runWithDeps(t.Context(), args, nil, os.Stdout, os.Stdout, func(sixnet.Service) error { return nil }, deps)
				return
			}

			finished := filepath.Join(t.TempDir(), "finished")
			r, w, err := os.Pipe()
			if err != nil {
				t.Fatal(err)
			}
			defer w.Close()
			mustDo(t, r.Close())
			program := exec.Command(os.Args[0], "-test.run=^TestTheServicesRemovalOutlivesTheTerminalAndThePipe$/^"+command+"$", "-test.timeout=30s")
			program.Env = append(os.Environ(), removes+"="+finished)
			program.Stdout = w
			err = program.Run()
			if _, unfinished := os.Lstat(finished); err != nil || unfinished != nil {
				t.Errorf("%s with its terminal and its reader gone: %v, and what the removal wrote at its end: %v", command, err, unfinished)
			}
		})
	}
}
