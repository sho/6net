//go:build linux

package main

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/state/statetest"
)

// `leave` and `logout` on a machine systemd runs, over a service that runs the directory
// while another program, which is none of the service's, has a lock on it. Neither could
// take the directory once the service is gone. Each ends with 75: the device is not
// withdrawn, the service runs on, and the identity is kept. With that program gone the
// same command goes to its end.
func TestRealSystemdLeaveAndLogoutStopNothingBesideAnothersLock(t *testing.T) {
	onSystemd(t)
	for name, d := range departures {
		for how, other := range map[string]struct {
			on string
			by statetest.Way
		}{
			"on the directory":               {"", statetest.Once},
			"on the directory, a shared one": {"", statetest.Shares},
			"on the lock file":               {"/.lock", statetest.Once},
		} {
			t.Run(name+", "+how, func(t *testing.T) {
				noServiceYet(t)
				asked, want, kept := d.setup(t)
				daemon := aServiceRuns(t)
				if _, err := state.Unoccupied(serviceDir); err != nil { // Makes the lock file.
					t.Fatal(err)
				}
				beside := statetest.Start(t, statetest.Other{Path: serviceDir + other.on, By: other.by})
				beside.Has(t, 0)

				code, said := d.departs(t)
				if code != 75 || !strings.Contains(said, fmt.Sprintf("process %d", beside.PID)) {
					t.Errorf("%s beside process %d exited %d, want 75 and that process named", name, beside.PID, code)
				}
				if got := asked(); got != "" {
					t.Errorf("%s asked for %q, want nothing asked", name, got)
				}
				if got := serviceProperty(t, "MainPID"); got != fmt.Sprint(daemon) || syscall.Kill(daemon, 0) != nil {
					t.Errorf("the service's process is %s, want %d still", got, daemon)
				}
				if _, err := os.Lstat(serviceUnitAt); err != nil {
					t.Errorf("the unit is gone: %v", err)
				}
				if !kept() {
					t.Error("the identity or the login is gone")
				}
				if t.Failed() {
					return
				}

				beside.Kill()
				if code, _ := d.departs(t); code != 0 {
					t.Fatalf("%s with the other program gone exited %d", name, code)
				}
				wentToItsEnd(t, name, daemon, asked(), want)
			})
		}
	}
}

// The same where the service's own daemon is what has the directory, and nobody else: each
// goes to its end.
func TestRealSystemdLeaveAndLogoutGoOnOverTheServicesOwnLock(t *testing.T) {
	onSystemd(t)
	for name, d := range departures {
		t.Run(name, func(t *testing.T) {
			noServiceYet(t)
			asked, want, _ := d.setup(t)
			mustDo(t, os.WriteFile(filepath.Join(serviceTop, daemonHolds), nil, 0o600))
			daemon := aServiceRuns(t)
			for deadline := time.Now().Add(10 * time.Second); ; time.Sleep(20 * time.Millisecond) {
				all, err := state.LocksOn(serviceDir)
				mustDo(t, err)
				if len(all) == 1 && all[0].PID == daemon && all[0].Directory {
					break
				}
				if time.Now().After(deadline) {
					t.Fatalf("the lock table names %+v, want the daemon, process %d", all, daemon)
				}
			}
			if code, _ := d.departs(t); code != 0 {
				t.Fatalf("%s over the service's own daemon exited %d, want 0", name, code)
			}
			wentToItsEnd(t, name, daemon, asked(), want)
		})
	}
}
