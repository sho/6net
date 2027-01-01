//go:build linux && directories_root

package sixnet

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/sixnet/supervise"
)

// This starts the daemon as root on directories whose files are in fact
// another account's. The account is a number that no account has to have:
//
//	go test -tags directories_root -exec sudo -run '^TestRootStarts' ./sixnet ./sixnet/join ./sixnet/egress
//
// It takes the lock that one daemon with an interface on a machine holds, and
// brings no interface up: nothing in the directories is enrolled.
func TestRootStartsWithAnInterfaceOnlyWhereTheStateIsRoots(t *testing.T) {
	if os.Geteuid() != 0 {
		t.Fatal("this test takes root")
	}
	if _, err := os.Lstat(interfaceLockPath); errors.Is(err, os.ErrNotExist) {
		t.Cleanup(func() { os.Remove(interfaceLockPath) })
	}
	const user = 52311
	start := func(dir string, iface bool) error {
		ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
		defer cancel()
		return Client{Dir: dir, Interface: iface}.Run(ctx)
	}
	for _, name := range []string{"", "status.json", "node.json", ".lock", "tailscale", "tailscale/tailscaled.state", "tailscale/link", "jobs/1"} {
		t.Run("the user's "+name, func(t *testing.T) {
			dir := t.TempDir()
			if err := os.Chmod(dir, 0o711); err != nil {
				t.Fatal(err)
			}
			for _, sub := range []string{"tailscale", "jobs"} {
				if err := os.Mkdir(filepath.Join(dir, sub), 0o700); err != nil {
					t.Fatal(err)
				}
			}
			for _, file := range []string{"status.json", "tailscale/tailscaled.state", "jobs/1", name} {
				if _, err := os.Lstat(filepath.Join(dir, file)); errors.Is(err, os.ErrNotExist) && file != "node.json" && file != "tailscale/link" {
					if err := os.WriteFile(filepath.Join(dir, file), []byte("{}"), 0o600); err != nil {
						t.Fatal(err)
					}
				}
			}
			// A link is its own owner's, whatever it leads to.
			switch name {
			case "node.json", "tailscale/link":
				if err := os.Symlink("/etc/hostname", filepath.Join(dir, name)); err != nil {
					t.Fatal(err)
				}
			}
			if err := os.Lchown(filepath.Join(dir, name), user, user); err != nil {
				t.Fatal(err)
			}
			_, lock := os.Lstat(filepath.Join(dir, ".lock"))

			refused := name != "jobs/1"
			asked := supervise.CheckStart(supervise.Options{StateDir: dir, Interface: true})
			err := start(dir, true)
			if err == nil {
				t.Fatal("a daemon that is not enrolled ran")
			}
			if errors.Is(err, ErrStateNotRoots) != refused || errors.Is(asked, ErrStateNotRoots) != refused {
				t.Fatalf("the start = %v, and CheckStart = %v, want a refusal %t", err, asked, refused)
			}
			if !refused {
				if asked != nil {
					t.Errorf("CheckStart = %v", asked)
				}
				return
			}
			if asked.Error() != err.Error() {
				t.Errorf("the start = %v, and CheckStart = %v", err, asked)
			}
			code, fatal := exitcodes.Of(err)
			if other := new(state.OtherOwnerError); errors.As(err, &other) != (name == "") || !fatal || code != exitcodes.Usage {
				t.Errorf("the start = %v, with the code %d, %t", err, code, fatal)
			}
			if _, now := os.Lstat(filepath.Join(dir, ".lock")); errors.Is(lock, os.ErrNotExist) != errors.Is(now, os.ErrNotExist) {
				t.Errorf("the lock file before: %v, and after: %v", lock, now)
			}
			if name != "status.json" && name != "" {
				if data, err := os.ReadFile(filepath.Join(dir, "status.json")); err != nil || string(data) != "{}" {
					t.Errorf("status.json = %q, %v", data, err)
				}
			}
		})
	}

	// What is root's, and is not a plain file by the name of one. A daemon that
	// opened the pipe would wait on it.
	for what, put := range map[string]func(at, theirs string) error{
		"a link to the user's file": func(at, theirs string) error { return os.Symlink(theirs, at) },
		"a link to a file of root's": func(at, theirs string) error {
			return errors.Join(os.WriteFile(at+".real", []byte("{}"), 0o600), os.Symlink(at+".real", at))
		},
		"a pipe": func(at, _ string) error { return unix.Mkfifo(at, 0o600) },
	} {
		for _, name := range []string{"node.json", "status.json", "tailscale"} {
			t.Run("root's "+what+" for "+name, func(t *testing.T) {
				dir, theirs := t.TempDir(), filepath.Join(t.TempDir(), "theirs")
				if err := errors.Join(os.Chmod(dir, 0o711), os.WriteFile(theirs, []byte("{}"), 0o600), os.Lchown(theirs, user, user)); err != nil {
					t.Fatal(err)
				}
				if err := put(filepath.Join(dir, name), theirs); err != nil {
					t.Fatal(err)
				}
				asked := supervise.CheckStart(supervise.Options{StateDir: dir, Interface: true})
				err := start(dir, true)
				var of *state.NotRootsError
				if !errors.As(err, &of) || of.Path != filepath.Join(dir, name) || of.Fault != state.FaultKind || of.UID != 0 {
					t.Fatalf("the start = %v, want it refused for what the thing is", err)
				}
				if code, _ := exitcodes.Of(err); code != exitcodes.Usage || asked == nil || asked.Error() != err.Error() {
					t.Errorf("the start = %v, with the code %d, and CheckStart = %v", err, code, asked)
				}
				if _, err := os.Lstat(filepath.Join(dir, ".lock")); !errors.Is(err, os.ErrNotExist) {
					t.Errorf("the lock file: %v, want none", err)
				}
			})
		}
	}

	// Files of two accounts beside each other: each of the user's is named in
	// turn, and once all is root's the daemon has the directory.
	mixed := t.TempDir()
	if err := errors.Join(os.Chmod(mixed, 0o711), os.MkdirAll(filepath.Join(mixed, "tailscale", "profile-data"), 0o700)); err != nil {
		t.Fatal(err)
	}
	users := []string{"claims.json", "mode.json", "tailscale/profile-data", "tailscale/tailscaled.state"}
	for _, name := range append([]string{"status.json", "netcheck.json", "tailscale/derpmap.cached.json"}, users...) {
		if name != "tailscale/profile-data" {
			if err := os.WriteFile(filepath.Join(mixed, name), []byte("{}"), 0o600); err != nil {
				t.Fatal(err)
			}
		}
	}
	for _, name := range users {
		if err := os.Lchown(filepath.Join(mixed, name), user, user); err != nil {
			t.Fatal(err)
		}
	}
	named := map[string]bool{}
	for range users {
		var of *state.NotRootsError
		if err := start(mixed, true); !errors.As(err, &of) || of.Fault != state.FaultOwner || of.UID != user {
			t.Fatalf("the start on files of two accounts = %v", err)
		}
		named[of.Path] = true
		if err := os.Lchown(of.Path, 0, 0); err != nil {
			t.Fatal(err)
		}
	}
	if err := start(mixed, true); err == nil || errors.Is(err, ErrStateNotRoots) || len(named) != len(users) {
		t.Errorf("the start once all is root's = %v, after %v were named", err, named)
	}

	// A directory that is root's and that others may write in.
	dir := t.TempDir()
	if err := os.Chmod(dir, 0o771); err != nil {
		t.Fatal(err)
	}
	usage := func(err error) bool {
		code, _ := exitcodes.Of(err)
		return code == exitcodes.Usage
	}
	for _, iface := range []bool{true, false} {
		if err := start(dir, iface); !errors.Is(err, state.ErrOpenDir) || !usage(err) {
			t.Errorf("the start on a directory its group may write in = %v, want ErrOpenDir, not to be started again", err)
		}
	}
	if err := supervise.CheckStart(supervise.Options{StateDir: dir, Interface: true}); !errors.Is(err, state.ErrOpenDir) || !usage(err) {
		t.Errorf("CheckStart of a directory its group may write in = %v, want ErrOpenDir, not to be started again", err)
	}

	// Another account's directory may be one that a volume is mounted on later:
	// without an interface the daemon is started again.
	dir = t.TempDir()
	if err := os.Lchown(dir, user, user); err != nil {
		t.Fatal(err)
	}
	err := start(dir, false)
	if code, fatal := exitcodes.Of(err); !errors.As(err, new(*state.OtherOwnerError)) || fatal {
		t.Errorf("the start without an interface on the user's directory = %v, with the code %d, %t", err, code, fatal)
	}

	// Without an interface whose a file is is not asked.
	dir = t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "ingress.json"), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Lchown(filepath.Join(dir, "ingress.json"), user, user); err != nil {
		t.Fatal(err)
	}
	if err := start(dir, false); err == nil || errors.Is(err, ErrStateNotRoots) {
		t.Errorf("the start without an interface = %v, want what a device that is not enrolled is told", err)
	}
}
