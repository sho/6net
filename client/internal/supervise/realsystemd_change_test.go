//go:build linux

package supervise

import (
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/state"
)

// A service whose daemon runs as the service user becomes one whose daemon runs
// as root: the daemon is gone before the directory is root's, and the one that
// is started is root's, by the unit that was written after. Refused on the way,
// the service user's daemon is running again on its own directory.
func TestRealSystemdInstallStopsTheServiceUsersDaemonBeforeRootTakesItsDirectory(t *testing.T) {
	for name, c := range map[string]struct{ staged, refused bool }{
		"with nothing to stage": {},
		"with an enrollment":    {staged: true},
		"refused":               {refused: true},
		"with one, and refused": {staged: true, refused: true},
	} {
		t.Run(name, func(t *testing.T) {
			m := machine(t)
			const account = "6net"
			if exec.Command("getent", "passwd", account).Run() != nil {
				t.Cleanup(func() {
					exec.Command("userdel", account).Run()
					exec.Command("groupdel", account).Run()
				})
			}
			witness := filepath.Join(m.dir, "witness")
			uidOf := func(path string) int {
				t.Helper()
				info, err := os.Lstat(path)
				must(t, err)
				return int(info.Sys().(*syscall.Stat_t).Uid)
			}
			// The daemon writes its witness once it holds the directory.
			await := func(which string) {
				t.Helper()
				for range 600 {
					if _, err := os.Lstat(witness); err == nil {
						return
					}
					time.Sleep(20 * time.Millisecond)
				}
				t.Fatalf("%s wrote nothing in its directory: %s", which, systemdSays(t))
			}
			first := m.opts
			first.Interface, first.LookupEnv, first.ReplaceIdentity = false, environment(nil), false
			if err := Install(t.Context(), first, Exec{Stderr: m.said}); err != nil {
				t.Fatalf("the install that came first: %v\n%s", err, m.said)
			}
			await("the daemon that came first")
			m.said.Reset()
			had, user, was := read(t, m.unitPath), uidOf(m.dir), mainPID(t)
			if user == 0 || was == "0" {
				t.Fatalf("the directory is uid %d's and the daemon is process %s: the test set up something else", user, was)
			}

			if !c.staged {
				m.opts.LookupEnv, m.opts.ReplaceIdentity = environment(nil), false
			}
			second := filepath.Join(filepath.Dir(m.dir), "second")
			t.Cleanup(func() { os.Remove(second) })
			runner := &between{before: func(line string) error {
				pid, uid, written := mainPID(t), uidOf(m.dir), read(t, m.unitPath) != had
				t.Logf("at %q: process %s, the directory uid %d's, the unit written: %t", line, pid, uid, written)
				switch {
				case line == m.c.stop:
					if pid != was || uid != user || written {
						t.Errorf("at %q something was changed", line)
					}
				case strings.HasPrefix(line, "give "):
					if pid != "0" || uid != user || written {
						t.Errorf("at %q the daemon is not stopped, or something was changed", line)
					}
					must(t, os.Remove(witness))
					if c.refused {
						must(t, os.Link(filepath.Join(m.dir, "node.json"), second))
					}
				case line == "systemctl daemon-reload" || line == m.c.start:
					if pid != "0" || uid != 0 || !written {
						t.Errorf("at %q the directory is not root's, or the unit is not written", line)
					}
				}
				return nil
			}}
			err := m.install(t, runner)
			if c.refused {
				if !errors.Is(err, ErrUntrustedDirectory) {
					t.Fatalf("Install = %v, want ErrUntrustedDirectory", err)
				}
				says(t, err, "was started again by the unit it had")
			} else if err != nil {
				t.Fatalf("Install: %v", err)
			}
			await("the daemon that was started")

			wantUser, wantUID := "", 0
			if c.refused {
				wantUser, wantUID = account, user
				if read(t, m.unitPath) != had {
					t.Error("the unit was written")
				}
			}
			out, err := exec.Command("systemctl", "show", "--no-pager", "-p", "User", "--", realUnit).Output()
			if got := strings.TrimSpace(string(out)); err != nil || got != "User="+wantUser {
				t.Errorf("systemd runs the service as %q, %v, want User=%s", got, err, wantUser)
			}
			for _, path := range []string{m.dir, witness, filepath.Join(m.dir, lockFile)} {
				if got := uidOf(path); got != wantUID {
					t.Errorf("%s is uid %d's, want %d", path, got, wantUID)
				}
			}
			if got := is(t, "active"); got != "active" {
				t.Errorf("the service is %s: %s", got, systemdSays(t))
			}
			if !c.refused {
				dir, err := os.Open(m.dir)
				must(t, err)
				defer dir.Close()
				if at, uid, err := state.NotRoots(dir, nil); err != nil || at != "" {
					t.Errorf("%s is uid %d's, %v", at, uid, err)
				}
			}
		})
	}
}
