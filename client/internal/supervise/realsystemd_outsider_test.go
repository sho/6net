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

	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/state/statetest"
)

// The service user's directory becomes root's while that account has the directory and
// its lock file open, and tries for both locks: over and over, or with the system to
// give it each as soon as it is free. Root's daemon starts on the directory all the
// same, at the install and at every start after it, and has the directory's own lock
// again once it is free. A 6net that knows no lock file, run by root, is still one it
// does not start beside.
func TestRealSystemdRootsDaemonStartsBesideALockFromBefore(t *testing.T) {
	for _, by := range []statetest.Way{statetest.Again, statetest.Waits} {
		t.Run(string(by), func(t *testing.T) {
			// On /run, where the lock table says which file a lock is on.
			m := machineAt(t, "/run/sixnet-test-outsider")
			must(t, os.WriteFile(filepath.Join(m.dir, "tailscale/tailscaled.state"), engineState(t), 0o600))
			must(t, os.WriteFile(filepath.Join(filepath.Dir(standInRecord), "current"), nil, 0o644))
			if exec.Command("getent", "passwd", "6net").Run() != nil {
				t.Cleanup(func() {
					exec.Command("userdel", "6net").Run()
					exec.Command("groupdel", "6net").Run()
				})
			}
			m.opts.LookupEnv, m.opts.ReplaceIdentity = environment(nil), false
			m.opts.ExpectHeadURL, m.opts.CheckIngress = m.node.HeadURL, func(string) error { return nil }
			first := m.opts
			first.Interface = false
			if err := Install(t.Context(), first, Exec{Stderr: m.said}); err != nil {
				t.Fatalf("the install that came first: %v\n%s", err, m.said)
			}
			// The service user's daemon writes in no record, and a witness once it
			// has the directory.
			for n := 0; ; n++ {
				if _, err := os.Lstat(filepath.Join(m.dir, "witness")); err == nil {
					break
				} else if n == 500 {
					t.Fatalf("the daemon that came first does not run: %s", systemdSays(t))
				}
				time.Sleep(20 * time.Millisecond)
			}
			seen, user := 0, account6net(t)
			lockedBy := func() []state.LockHolder {
				t.Helper()
				all, err := state.LockedBy(m.dir)
				must(t, err)
				return all
			}

			file := filepath.Join(m.dir, state.LockFile)
			open := func() []*os.File {
				var all []*os.File
				for _, path := range []string{m.dir, file} {
					f, err := os.Open(path)
					must(t, err)
					all = append(all, f)
				}
				return all
			}
			was, before := fileAt(file), open()
			var other *statetest.Running
			outside := func(files []*os.File) *statetest.Running {
				r := statetest.Start(t, statetest.Other{UID: user, Files: files, By: by})
				for _, f := range files {
					f.Close()
				}
				return r
			}
			runner := &between{before: func(line string) error {
				if strings.HasPrefix(line, "give ") && other == nil {
					other = outside(before)
				}
				return nil
			}}
			if err := m.install(t, runner); err != nil {
				t.Fatalf("Install: %v\n%s", err, m.said)
			}
			if other == nil || fileAt(file) == was {
				t.Fatal("the lock file is the one that was there")
			}
			// It has both, and the daemon runs.
			other.Has(t, 0)
			runs := func(when string, over int) {
				t.Helper()
				if seen++; seen > 1 {
					seen++ // The last one's stop, and a start.
				}
				if lines := m.record(t, seen); len(lines) != seen || !strings.HasPrefix(lines[seen-1], "start") {
					t.Errorf("%s: the daemon's record is\n%s", when, strings.Join(lines, "\n"))
				}
				pid, holds, passed := mainPID(t), false, false
				for _, h := range lockedBy() {
					holds = holds || strconv.Itoa(h.PID) == pid && !h.Directory
					passed = passed || h.PID == over && h.Directory
				}
				if got := is(t, "active"); got != "active" || !holds || !passed {
					t.Errorf("%s: the service is %s, process %s has the lock file: %t, and process %d the directory: %t", when, got, pid, holds, over, passed)
				}
			}
			runs("at the install", other.PID)
			restart := func() {
				t.Helper()
				if out, err := exec.Command("systemctl", "restart", realUnit).CombinedOutput(); err != nil {
					t.Fatalf("systemctl restart: %v: %s", err, out)
				}
			}
			restart()
			runs("at a restart", other.PID)

			// Once it is gone the daemon has both, and keeps another out of the directory
			// until it is started again itself.
			again, err := os.Open(m.dir)
			must(t, err)
			other.Kill()
			has := func() bool {
				pid := mainPID(t)
				for _, h := range lockedBy() {
					if strconv.Itoa(h.PID) == pid && h.Directory {
						return true
					}
				}
				return false
			}
			for n := 0; !has(); n++ {
				if n == 100 {
					t.Fatalf("the daemon does not have the directory's lock: %+v", lockedBy())
				}
				time.Sleep(100 * time.Millisecond)
			}
			other = outside([]*os.File{again})
			if other.Gets(t, 0, time.Second) {
				t.Error("another has the directory's lock beside the daemon")
			}
			restart()
			other.Has(t, 0)
			runs("at a restart once it had the directory's lock", other.PID)

			// An older 6net, run by root on the directory.
			if out, err := exec.Command("systemctl", "stop", realUnit).CombinedOutput(); err != nil {
				t.Fatalf("systemctl stop: %v: %s", err, out)
			}
			other.Kill()
			older := statetest.Start(t, statetest.Other{Path: m.dir, By: statetest.Once})
			older.Has(t, 0)
			if out, err := exec.Command("systemctl", "start", realUnit).CombinedOutput(); err != nil {
				t.Fatalf("systemctl start: %v: %s", err, out)
			}
			seen += 2
			if lines := m.record(t, seen); !strings.HasPrefix(lines[seen-1], "busy") {
				t.Errorf("beside an older 6net the daemon's record is\n%s", strings.Join(lines, "\n"))
			}
		})
	}
}

// Root's daemon runs beside another's lock on the directory. An install that would stop
// it is refused and stops nothing, and one that leaves it running passes. Who asks
// whether the directory can be taken is told of the other, and not of the daemon.
func TestRealSystemdAnInstallStopsNoDaemonBesideAnothersLock(t *testing.T) {
	// On /run, where the lock table says which file a lock is on.
	m := machineAt(t, "/run/sixnet-test-outsider")
	must(t, os.WriteFile(filepath.Join(m.dir, "tailscale/tailscaled.state"), engineState(t), 0o600))
	must(t, os.WriteFile(filepath.Join(filepath.Dir(standInRecord), "current"), nil, 0o644))
	if exec.Command("getent", "passwd", "6net").Run() != nil {
		t.Cleanup(func() {
			exec.Command("userdel", "6net").Run()
			exec.Command("groupdel", "6net").Run()
		})
	}
	m.opts.LookupEnv, m.opts.ReplaceIdentity = environment(nil), false
	m.opts.ExpectHeadURL, m.opts.CheckIngress = m.node.HeadURL, func(string) error { return nil }
	if err := m.install(t, &between{}); err != nil {
		t.Fatalf("the install that came first: %v", err)
	}
	m.record(t, 1)
	// What holds the directory is the daemon alone, and then another beside it.
	if all, err := state.LockedBy(m.dir); err != nil || len(all) != 1 || strconv.Itoa(all[0].PID) != mainPID(t) || !all[0].Directory {
		t.Fatalf("the lock table names %+v, %v, want the daemon, process %s", all, err, mainPID(t))
	}
	takeableAs(t, CheckTakeable(t.Context(), m.opts), nil)
	dir, err := os.Open(m.dir)
	must(t, err)
	other := statetest.Start(t, statetest.Other{UID: 52311, Files: []*os.File{dir}, By: statetest.Waits})
	dir.Close()
	time.Sleep(200 * time.Millisecond) // It waits for the lock by now, so it is the next to have it.
	if out, err := exec.Command("systemctl", "restart", realUnit).CombinedOutput(); err != nil {
		t.Fatalf("systemctl restart: %v: %s", err, out)
	}
	other.Has(t, 0)
	record := strings.Join(m.record(t, 3), "\n")
	runs := mainPID(t)
	stays := func(when string) {
		t.Helper()
		if got := strings.Join(m.record(t, 3), "\n"); got != record || !strings.HasPrefix(got[strings.LastIndex(got, "\n")+1:], "start") {
			t.Errorf("%s: the daemon's record is\n%s\nand was\n%s", when, got, record)
		}
		if got := is(t, "active"); got != "active" || mainPID(t) != runs {
			t.Errorf("%s: the service is %s, process %s, and was process %s", when, got, mainPID(t), runs)
		}
	}
	stays("beside the lock")
	takeableAs(t, CheckTakeable(t.Context(), m.opts), state.ErrBusy, "process "+strconv.Itoa(other.PID))

	back := *m
	back.opts.Interface = false
	before := everything(t, m.dir)
	err = back.install(t, &between{})
	if code, _ := exitcodes.Of(err); !errors.Is(err, state.ErrBusy) || code != exitcodes.Temporary {
		t.Fatalf("an install for the service user = %v (%d), want it busy and %d", err, code, exitcodes.Temporary)
	}
	says(t, err, "process "+strconv.Itoa(other.PID))
	if everything(t, m.dir) != before {
		t.Error("the state directory changed")
	}
	stays("after an install for the service user")

	if err := m.install(t, &between{}); err != nil {
		t.Errorf("an install for root: %v", err)
	}
	stays("after an install for root")

	if out, err := exec.Command("systemctl", "stop", realUnit).CombinedOutput(); err != nil {
		t.Fatalf("systemctl stop: %v: %s", err, out)
	}
	takeableAs(t, CheckTakeable(t.Context(), m.opts), state.ErrBusy, "process "+strconv.Itoa(other.PID))
	other.Kill()
	takeableAs(t, CheckTakeable(t.Context(), m.opts), nil)
}
