//go:build linux

package supervise

import (
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/state"
)

// tableNames reports whether the system's lock table names the process as
// holding the directory.
func tableNames(t *testing.T, pid, dir string) bool {
	t.Helper()
	info, err := os.Stat(dir)
	if err != nil {
		t.Fatal(err)
	}
	return tableHas(t, pid, info)
}

// tableHas is tableNames for a directory in hand, whatever name leads to it
// now.
func tableHas(t *testing.T, pid string, info os.FileInfo) bool {
	t.Helper()
	n, err := strconv.Atoi(pid)
	if err != nil {
		t.Fatalf("%q is no process", pid)
	}
	for _, held := range state.HeldDirectories() {
		if held.PID == n && os.SameFile(held.Info, info) {
			return true
		}
	}
	return false
}

// A daemon holds the lock on its state directory for as long as it runs,
// and a directory put where the daemon's was does not have it. Each row
// puts another device's directory under the name the service's unit gives,
// while the daemon runs on: by every name, there and in the daemon's own
// root, the service is then that other directory's, and a `leave` of it
// would stop a daemon that is running the first device. The lock on the
// directory in hand is free, the system's lock table names the daemon as
// holding another, and that is the refusal.
//
// The directories are under /run, a file system of its own on a machine
// with systemd: on a container's layered root the table may report another
// device for a file than the one it is locked by, and then names nobody.
func TestRealSystemdRefusesAServiceWhoseDaemonHoldsAnotherDirectory(t *testing.T) {
	const (
		a     = "/run/sixnet-test-lock-a/6net"
		b     = "/run/sixnet-test-lock-b/6net"
		moved = "/run/sixnet-test-lock-moved"
	)
	run := func(t *testing.T, args ...string) {
		t.Helper()
		if out, err := exec.Command(args[0], args[1:]...).CombinedOutput(); err != nil {
			t.Fatalf("%s: %v: %s", strings.Join(args, " "), err, out)
		}
	}
	hold := func(t *testing.T, dir string) (*state.Store, os.FileInfo) {
		t.Helper()
		held, err := state.Hold(dir)
		if err != nil {
			t.Fatalf("holding %s: %v", dir, err)
		}
		t.Cleanup(func() { held.Close() })
		info, err := held.Info()
		if err != nil {
			t.Fatal(err)
		}
		return held, info
	}

	for _, row := range []struct {
		name string
		// before is what the command does before the directories change
		// places, and swap changes them. Either answers the directory the
		// command holds, by the name it was given.
		before func(t *testing.T) (*state.Store, os.FileInfo, string)
		swap   func(t *testing.T) (*state.Store, os.FileInfo, string)
		// shared has the mount the directories are on shared before the
		// service starts, as systemd leaves /run on a machine it started:
		// what is mounted on it afterwards then reaches a service that has
		// mounts of its own.
		shared bool
		// holds is how the refusal names the directory the daemon holds.
		holds string
	}{
		{
			name: "moved away, and another moved under its name while a person is asked",
			before: func(t *testing.T) (*state.Store, os.FileInfo, string) {
				held, info := hold(t, b)
				return held, info, b
			},
			swap: func(t *testing.T) (*state.Store, os.FileInfo, string) {
				run(t, "mv", a, moved)
				run(t, "mv", b, a)
				return nil, nil, ""
			},
			holds: "as holding " + moved,
		},
		{
			name: "moved away, and another copied under its name",
			swap: func(t *testing.T) (*state.Store, os.FileInfo, string) {
				run(t, "mv", a, moved)
				run(t, "cp", "-a", b, a)
				held, info := hold(t, a)
				return held, info, a
			},
			holds: "as holding " + moved,
		},
		{
			name:   "another bound over it, on a mount the daemon sees",
			holds:  "as holding the directory that was at " + a + " before another was mounted there",
			shared: true,
			swap: func(t *testing.T) (*state.Store, os.FileInfo, string) {
				run(t, "mount", "--bind", b, a)
				t.Cleanup(func() { exec.Command("umount", a).Run() })
				held, info := hold(t, a)
				return held, info, a
			},
		},
	} {
		t.Run(row.name, func(t *testing.T) {
			unitPath := realSystemd(t)
			putProgram(t, "/usr/local/bin/6net")
			fresh(t, a)
			fresh(t, b)
			if _, err := os.Lstat(moved); err == nil {
				t.Fatalf("%s is there already", moved)
			}
			t.Cleanup(func() {
				stopped(t, a, b, moved)
				exec.Command("umount", a).Run()
				os.Remove(unitPath)
				reload(t)
				os.RemoveAll(moved)
			})
			for dir, id := range map[string]string{a: "a", b: "b"} {
				write(t, filepath.Join(dir, "node.json"), id+"\n")
			}
			if row.shared && !isShared(t, "/run") {
				run(t, "mount", "--make-shared", "/run")
				t.Cleanup(func() { exec.Command("mount", "--make-private", "/run").Run() })
			}
			o := rendered(t, unitPath, a)
			if where, argv := started(t, a, b); where != a {
				t.Fatalf("the daemon was started on %q with %q", where, argv)
			}
			if state := is(t, "active"); state != "active" {
				t.Fatalf("the service is %s: %s", state, systemdSays(t))
			}
			daemon := systemdSays(t)
			if !tableNames(t, mainPID(t), a) {
				t.Skipf("the system's lock table does not name the daemon (process %s) as holding %s here, and the names are all there is", mainPID(t), a)
			}
			process := mainPID(t)
			ask := func(dir string, held *state.Store, info os.FileInfo, probe bool) (bool, error) {
				asked := o
				asked.StateDir, asked.Held = dir, info
				if probe {
					asked.Free = held.Free
				}
				return RunsStateDir(asked)
			}

			// The control: the service's own directory, held, with its
			// daemon on it.
			own, ownInfo := hold(t, a)
			if runs, err := ask(a, own, ownInfo, true); err != nil || !runs {
				t.Fatalf("the service's own directory, with its daemon holding it: %t, %v", runs, err)
			}
			own.Close()

			var held *state.Store
			var info os.FileInfo
			var named string
			if row.before != nil {
				held, info, named = row.before(t)
			}
			if h, i, n := row.swap(t); h != nil {
				held, info, named = h, i, n
			}

			// By every name the service is the held directory's.
			if runs, err := ask(named, held, info, false); err != nil || !runs {
				t.Fatalf("by the names alone: %t, %v (the test set up nothing)", runs, err)
			}
			began := time.Now()
			runs, err := ask(named, held, info, true)
			t.Logf("with the lock asked about, after %s: runs %t, %v", time.Since(began).Round(10*time.Millisecond), runs, err)
			if runs || !errors.Is(err, ErrDaemonElsewhere) {
				t.Fatalf("the daemon holds another directory than the one in hand: %t, %v, want ErrDaemonElsewhere", runs, err)
			}
			for _, said := range []string{"names process " + process + ", which is that service's, " + row.holds, "Nothing was stopped"} {
				if !strings.Contains(err.Error(), said) {
					t.Errorf("the refusal does not say %q:\n%v", said, err)
				}
			}
			// Nothing was stopped, and the daemon is the one that was running.
			if after := systemdSays(t); after != daemon {
				t.Errorf("the service was %s and is %s", daemon, after)
			}

			// Restarted, the daemon is on the directory its unit's name
			// leads to now. A file named `late` has it take the lock a
			// second after it starts, as a daemon that systemd has only
			// just started has not taken it yet: nothing holds the
			// directory then and nothing shows the daemon on another, so
			// it is the directory's service at once, and again once it
			// holds it.
			write(t, filepath.Join(a, "late"), "")
			run(t, "systemctl", "restart", realUnit)
			if state := is(t, "active"); state != "active" {
				t.Fatalf("the service is %s after a restart", state)
			}
			began = time.Now()
			runs, err = ask(named, held, info, true)
			t.Logf("after a restart, with the lock asked about, after %s: runs %t, %v", time.Since(began).Round(10*time.Millisecond), runs, err)
			if err != nil || !runs {
				t.Errorf("after a restart, before the daemon has its directory: %t, %v", runs, err)
			}
			for i := 0; i < 300 && !tableHas(t, mainPID(t), info); i++ {
				time.Sleep(20 * time.Millisecond)
			}
			if !tableHas(t, mainPID(t), info) {
				t.Fatalf("the daemon did not take %s in 6s: %s", named, systemdSays(t))
			}
			if runs, err := ask(named, held, info, true); err != nil || !runs {
				t.Errorf("after a restart, with the daemon holding the directory in hand: %t, %v", runs, err)
			}
		})
	}
}

// isShared reports whether what is mounted on the mount at a path reaches
// the other mount namespaces that have it: the kernel's list marks such a
// mount `shared:`.
func isShared(t *testing.T, at string) bool {
	t.Helper()
	list, err := os.ReadFile("/proc/self/mountinfo")
	if err != nil {
		t.Fatal(err)
	}
	shared := false
	for _, line := range strings.Split(string(list), "\n") {
		// The last mount at the path is the one in use.
		if fields := strings.Fields(line); len(fields) > 6 && fields[4] == at {
			shared = false
			for _, field := range fields[6:] {
				if field == "-" {
					break
				}
				if strings.HasPrefix(field, "shared:") {
					shared = true
				}
			}
		}
	}
	return shared
}
