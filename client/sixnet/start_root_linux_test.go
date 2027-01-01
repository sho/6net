//go:build linux && directories_root

package sixnet

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"testing"
	"time"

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
			if other := new(state.OtherOwnerError); errors.As(err, &other) != (name == "") || fatal != (name != "") || fatal && code != exitcodes.Usage {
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

	// A directory that is root's and that others may write in.
	dir := t.TempDir()
	if err := os.Chmod(dir, 0o771); err != nil {
		t.Fatal(err)
	}
	if err := start(dir, true); !errors.Is(err, state.ErrOpenDir) {
		t.Errorf("the start on a directory its group may write in = %v, want ErrOpenDir", err)
	}
	if err := supervise.CheckStart(supervise.Options{StateDir: dir, Interface: true}); !errors.Is(err, state.ErrOpenDir) {
		t.Errorf("CheckStart of a directory its group may write in = %v, want ErrOpenDir", err)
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
