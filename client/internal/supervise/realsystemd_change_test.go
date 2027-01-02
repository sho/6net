//go:build linux

package supervise

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"
)

// A service whose daemon runs as one account becomes one whose daemon runs as the
// other, from the service user to root and back: the daemon is gone before the
// directory is given, and the one that is started is the other account's, by the
// unit that was written after. Refused on the way, the daemon that was there is
// running again on its own directory. Where the caller's step fails once, the
// service stays down, and the next install starts it.
func TestRealSystemdInstallStopsTheDaemonBeforeItsDirectoryIsGiven(t *testing.T) {
	type kind struct{ staged, refused, stepFails, unenrolled bool }
	for name, c := range map[string]kind{
		"with nothing to stage":        {},
		"with an enrollment":           {staged: true},
		"refused":                      {refused: true},
		"with one, and refused":        {staged: true, refused: true},
		"the step fails once":          {stepFails: true},
		"with one, and the step fails": {staged: true, stepFails: true},
		"with no identity":             {unenrolled: true},
		"with none, and a step":        {unenrolled: true, stepFails: true},
	} {
		for _, root := range []bool{true, false} {
			t.Run(fmt.Sprintf("%s, to root %t", name, root), func(t *testing.T) {
				m := machine(t)
				m.opts.ExpectHeadURL = m.node.HeadURL
				must(t, os.WriteFile(filepath.Join(m.dir, "tailscale/tailscaled.state"), engineState(t), 0o600))
				if c.unenrolled {
					must(t, os.Remove(filepath.Join(m.dir, "node.json")))
					m.opts.AllowUnenrolled = true
				}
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
				first.Interface, first.LookupEnv, first.ReplaceIdentity = !root, environment(nil), false
				first.CheckIngress, first.CheckIPv6 = func(string) error { return nil }, func() error { return nil }
				m.opts.Interface, m.opts.CheckIngress, m.opts.CheckIPv6 = root, first.CheckIngress, first.CheckIPv6
				if err := Install(t.Context(), first, Exec{Stderr: m.said}); err != nil {
					t.Fatalf("the install that came first: %v\n%s", err, m.said)
				}
				await("the daemon that came first")
				m.said.Reset()
				had, user, was := read(t, m.unitPath), uidOf(m.dir), mainPID(t)
				if (user == 0) == root || was == "0" {
					t.Fatalf("the directory is uid %d's and the daemon is process %s: the test set up something else", user, was)
				}

				if !c.staged {
					m.opts.LookupEnv, m.opts.ReplaceIdentity = environment(nil), false
				}
				second := filepath.Join(filepath.Dir(m.dir), "second")
				t.Cleanup(func() { os.Remove(second) })
				gave, called := false, 0
				if c.stepFails {
					m.opts.BeforeStart = func(_ context.Context, at Starting) error {
						called++
						if pid, uid, written := mainPID(t), uidOf(m.dir), read(t, m.unitPath) != had; pid != "0" || uid != at.UID || uid == user || written || !at.Stopped {
							t.Errorf("as the step is called: process %s, the directory uid %d's, the unit written: %t, told %+v", pid, uid, written, at)
						}
						if called == 1 {
							return errors.New("not yet")
						}
						return nil
					}
				}
				runner := &between{before: func(line string) error {
					pid, uid, written := mainPID(t), uidOf(m.dir), read(t, m.unitPath) != had
					t.Logf("at %q: process %s, the directory uid %d's, the unit written: %t", line, pid, uid, written)
					switch {
					case line == m.c.stop:
						if pid != was || uid != user || written {
							t.Errorf("at %q something was changed", line)
						}
						// The service user is given the directory once the
						// identity is discarded, so what refuses one of its
						// installs is there before. It is not the identity,
						// which is read first and refused for itself.
						if c.refused && c.staged && !root {
							must(t, os.Link(filepath.Join(m.dir, "status.json"), second))
						}
					case strings.HasPrefix(line, "give "):
						if pid != "0" || uid != user && called == 0 || written {
							t.Errorf("at %q the daemon is not stopped, or something was changed", line)
						}
						if gave {
							return nil
						}
						gave = true
						must(t, os.Remove(witness))
						if c.refused && (!c.staged || root) {
							lock := filepath.Join(m.dir, lockFile)
							if !root {
								lock = filepath.Join(m.dir, ".watch.lock")
								must(t, os.WriteFile(lock, nil, 0o600))
							}
							must(t, os.Link(lock, second))
						}
					case line == "systemctl daemon-reload" || line == m.c.start:
						if pid != "0" || uid == user || !written {
							t.Errorf("at %q the directory is not given, or the unit is not written", line)
						}
					}
					return nil
				}}
				err := m.install(t, runner)
				if c.stepFails {
					if err == nil || called != 1 {
						t.Fatalf("Install = %v, and the step was called %d times", err, called)
					}
					says(t, err, "io.6net.connector is left stopped, with its unit as it was")
					if got := is(t, "active"); got != "inactive" || read(t, m.unitPath) != had || uidOf(m.dir) == user {
						t.Errorf("the service is %s, the directory uid %d's", got, uidOf(m.dir))
					}
					m.opts.LookupEnv, m.opts.ReplaceIdentity = environment(nil), false
					if err = m.install(t, runner); called != 2 {
						t.Errorf("the step was called %d times, want twice", called)
					}
				}
				if c.refused {
					if !errors.Is(err, ErrUntrustedDirectory) {
						t.Fatalf("Install = %v, want ErrUntrustedDirectory", err)
					}
					says(t, err, "was started again by the unit it had")
				} else if err != nil {
					t.Fatalf("Install: %v", err)
				}
				await("the daemon that was started")

				runs := map[bool]string{true: "", false: account}
				wantUser, wantUID := runs[root], 0
				if !root {
					wantUID = account6net(t)
				}
				if c.refused {
					wantUser, wantUID = runs[!root], user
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
					if at := (&changing{opts: m.opts}).firstNot(t, uint32(wantUID)); at != "" {
						t.Errorf("%s is not uid %d's", at, wantUID)
					}
				}
			})
		}
	}
}

// A machine that is not enrolled and has no state directory gets one that is the
// daemon's account's, and a daemon that runs on it.
func TestRealSystemdInstallMakesTheDirectoryOfAMachineThatIsNotEnrolled(t *testing.T) {
	for _, root := range []bool{true, false} {
		t.Run(fmt.Sprintf("root's %t", root), func(t *testing.T) {
			m := machine(t)
			if exec.Command("getent", "passwd", "6net").Run() != nil {
				t.Cleanup(func() {
					exec.Command("userdel", "6net").Run()
					exec.Command("groupdel", "6net").Run()
				})
			}
			must(t, os.RemoveAll(m.dir))
			m.opts.Interface, m.opts.CheckIngress, m.opts.CheckIPv6 = root, func(string) error { return nil }, func() error { return nil }
			m.opts.LookupEnv, m.opts.ReplaceIdentity, m.opts.AllowUnenrolled = environment(nil), false, true
			var told []Starting
			m.opts.BeforeStart = func(_ context.Context, at Starting) error {
				told = append(told, at)
				return nil
			}
			if err := m.install(t, &between{}); err != nil {
				t.Fatalf("Install: %v", err)
			}
			want := 0
			if !root {
				want = account6net(t)
			}
			if len(told) != 1 || told[0].UID != want || told[0].From != "" || told[0].Stopped {
				t.Errorf("the step was told %+v, want uid %d's, once, from nobody, with nothing stopped", told, want)
			}
			// The daemon writes its witness once it holds the directory.
			witness := filepath.Join(m.dir, "witness")
			for range 600 {
				if _, err := os.Lstat(witness); err == nil {
					break
				}
				time.Sleep(20 * time.Millisecond)
			}
			for _, path := range []string{m.dir, witness} {
				info, err := os.Lstat(path)
				if err != nil {
					t.Fatalf("%v: %s", err, systemdSays(t))
				}
				if got := int(info.Sys().(*syscall.Stat_t).Uid); got != want {
					t.Errorf("%s is uid %d's, want %d", path, got, want)
				}
			}
			if got := is(t, "active"); got != "active" {
				t.Errorf("the service is %s: %s", got, systemdSays(t))
			}
		})
	}
}

// account6net is the service user's uid on this machine.
func account6net(t *testing.T) int {
	t.Helper()
	a, err := user.Lookup("6net")
	must(t, err)
	uid, err := strconv.Atoi(a.Uid)
	must(t, err)
	return uid
}
