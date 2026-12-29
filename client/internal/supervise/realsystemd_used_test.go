//go:build linux

package supervise

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/state"
)

// On a real systemd, with the daemon running on its identity and its record
// naming the enrollment the install is offered: told to replace, the install
// refuses before it stops the daemon or writes anything, and the daemon goes
// on as the process it was. Not told to, the same. With nothing on offer the
// same command is a reinstall that keeps the identity and the daemon.
func TestRealSystemdInstallRefusesAUsedEnrollmentUnderARunningDaemon(t *testing.T) {
	m := machine(t).served(t, false)
	id := mintedEnrollment().EnrollmentID
	if err := (&state.Store{Dir: m.dir}).StartClaims(m.node.NodeID, state.Claim{Via: state.ViaEnrollment, EnrollmentID: id, At: "2026-09-06T11:00:00Z"}); err != nil {
		t.Fatal(err)
	}
	unit, err := os.ReadFile(m.unitPath)
	if err != nil {
		t.Fatal(err)
	}
	before, daemon := everything(t, m.dir), mainPID(t)
	if daemon == "0" || daemon == "" {
		t.Fatalf("the service has no process: %s", systemdSays(t))
	}

	untouched := func(t *testing.T, runner *between) {
		t.Helper()
		if len(runner.lines) != 0 {
			t.Errorf("commands were run:\n%v", runner.lines)
		}
		if got, err := os.ReadFile(m.unitPath); err != nil || string(got) != string(unit) {
			t.Errorf("the unit was written: %v", err)
		}
		if got := everything(t, m.dir); got != before {
			t.Errorf("the state directory changed:\n%s\nwas:\n%s", got, before)
		}
		whole(t, m.dir, m.node)
		if got := mainPID(t); got != daemon {
			t.Errorf("the service's process is %s, and was %s: the daemon was stopped or started", got, daemon)
		}
		if state := is(t, "active"); state != "active" {
			t.Errorf("the service is %s: %s", state, systemdSays(t))
		}
		m.recorded(t, "start [] "+identity)
	}

	for _, replace := range []bool{true, false} {
		m.opts.ReplaceIdentity = replace
		runner := &between{}
		err := m.install(t, runner)
		used := usedEnrollment(t, err)
		if want := (UsedEnrollmentError{StateDir: m.dir, NodeID: m.node.NodeID, EnrollmentID: id, Offered: "the OVERLAY_* environment"}); *used != want {
			t.Errorf("replace %t: the refusal carries %+v, want %+v", replace, *used, want)
		}
		says(t, err, "Nothing was written, and nothing was stopped", "Unset the OVERLAY_* variables")
		plainFailure(t, err)
		untouched(t, runner)
	}

	// What the refusal says to do: with the variables unset, the install has
	// nothing on offer.
	m.opts.LookupEnv, m.opts.ReplaceIdentity = environment(nil), true
	runner := &between{}
	if err := m.install(t, runner); err != nil {
		t.Fatalf("the install with nothing on offer: %v", err)
	}
	whole(t, m.dir, m.node)
	if got := mainPID(t); got != daemon {
		t.Errorf("the service's process is %s, and was %s: a reinstall that changed nothing restarted the daemon", got, daemon)
	}
	m.recorded(t, "start [] "+identity)
}

// The same on a daemon that earns its identity with the enrollment while the
// install runs, after the install has read the directory. The install finds
// it once the daemon is stopped and the directory held: it discards nothing,
// stages nothing, and the daemon is running again on that identity.
func TestRealSystemdInstallRefusesAnEnrollmentThatWasUsedWhileItRan(t *testing.T) {
	for _, replace := range []bool{true, false} {
		t.Run(fmt.Sprintf("replace %t", replace), func(t *testing.T) {
			m := machine(t).served(t, false)
			store := &state.Store{Dir: m.dir}
			// The daemon runs, and has not joined.
			if err := store.ClearNode(); err != nil {
				t.Fatal(err)
			}
			m.opts.ReplaceIdentity = replace
			id := mintedEnrollment().EnrollmentID
			before := ""
			runner := &between{before: func(line string) error {
				if line == m.c.stop {
					if err := store.StartClaims(m.node.NodeID, state.Claim{Via: state.ViaEnrollment, EnrollmentID: id}); err != nil {
						t.Fatal(err)
					}
					if err := store.SaveNode(m.node); err != nil {
						t.Fatal(err)
					}
					before = everything(t, m.dir)
				}
				return nil
			}}
			err := m.install(t, runner)
			used := usedEnrollment(t, err)
			if want := (UsedEnrollmentError{StateDir: m.dir, NodeID: m.node.NodeID, EnrollmentID: id, Offered: "the OVERLAY_* environment", Late: true}); *used != want {
				t.Errorf("the refusal carries %+v, want %+v", *used, want)
			}
			plainFailure(t, err)
			says(t, err, "the identity of node "+m.node.NodeID+" is whole", "was started again on the identity it had", "Unset the OVERLAY_* variables")
			if last := runner.lines[len(runner.lines)-1]; last != m.c.resume {
				t.Errorf("the last command was %q, want %q", last, m.c.resume)
			}
			m.record(t, 3)
			if state := is(t, "active"); state != "active" {
				t.Errorf("the service is %s: %s", state, systemdSays(t))
			}
			whole(t, m.dir, m.node)
			// The witness is what the daemon that was started wrote.
			if got := strings.Replace(everything(t, m.dir), "\n"+m.dir+"/witness", "", 1); got != strings.Replace(before, "\n"+m.dir+"/witness", "", 1) {
				t.Errorf("the state directory changed:\n%s\nwas:\n%s", got, before)
			}
		})
	}
}

// Told to replace, with no identity there yet: a daemon that begins to join
// with the enrollment on offer while the install runs keeps what the join has
// kept, and is started again to go on from it.
func TestRealSystemdInstallKeepsAJoinThatBeganWhileItRan(t *testing.T) {
	m := machine(t).served(t, false)
	store := &state.Store{Dir: m.dir}
	if err := store.ClearNode(); err != nil {
		t.Fatal(err)
	}
	if err := os.RemoveAll(filepath.Join(m.dir, state.TSNetDir)); err != nil {
		t.Fatal(err)
	}
	m.opts.ReplaceIdentity = true
	kept := filepath.Join(m.dir, state.TSNetDir, "tailscaled.state")
	runner := &between{before: func(line string) error {
		if line == m.c.stop {
			if err := store.SaveEnrollment(mintedEnrollment()); err != nil {
				t.Fatal(err)
			}
			if err := os.MkdirAll(filepath.Dir(kept), 0o700); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(kept, []byte("node-key"), 0o600); err != nil {
				t.Fatal(err)
			}
		}
		return nil
	}}
	err := m.install(t, runner)
	if !errors.Is(err, ErrJoinBegun) {
		t.Fatalf("Install = %v, want ErrJoinBegun", err)
	}
	plainFailure(t, err)
	says(t, err, "Nothing in "+m.dir+" was changed.", "was started again on what the directory held")
	if last := runner.lines[len(runner.lines)-1]; last != m.c.resume {
		t.Errorf("the last command was %q, want %q", last, m.c.resume)
	}
	m.record(t, 3)
	if state := is(t, "active"); state != "active" {
		t.Errorf("the service is %s: %s", state, systemdSays(t))
	}
	if got, err := os.ReadFile(kept); err != nil || string(got) != "node-key" {
		t.Errorf("what the join kept reads %q, %v", got, err)
	}
	if e, err := store.LoadEnrollment(); err != nil || e.EnrollmentID != mintedEnrollment().EnrollmentID {
		t.Errorf("what is staged is %q, %v", e.EnrollmentID, err)
	}
}

// Not told to replace: a daemon that earns its identity with another
// enrollment while the install runs keeps it. The install finds it once the
// daemon is stopped and the directory held, stages nothing beside it, and the
// daemon is running again on it.
func TestRealSystemdInstallLeavesAnIdentityEarnedWithAnotherEnrollment(t *testing.T) {
	m := machine(t).served(t, false)
	store := &state.Store{Dir: m.dir}
	// The daemon runs, and has not joined.
	if err := store.ClearNode(); err != nil {
		t.Fatal(err)
	}
	m.opts.ReplaceIdentity = false
	before := ""
	runner := &between{before: func(line string) error {
		if line == m.c.stop {
			if err := store.StartClaims(m.node.NodeID, state.Claim{Via: state.ViaEnrollment, EnrollmentID: "enr_before"}); err != nil {
				t.Fatal(err)
			}
			if err := store.SaveNode(m.node); err != nil {
				t.Fatal(err)
			}
			before = everything(t, m.dir)
		}
		return nil
	}}
	err := m.install(t, runner)
	would := wouldReplace(t, err)
	if !would.Late || would.StateDir != m.dir || would.NodeID != m.node.NodeID || would.Offered != "the OVERLAY_* environment" {
		t.Errorf("the refusal carries %+v, want a late one for node %s in %s", *would, m.node.NodeID, m.dir)
	}
	plainFailure(t, err)
	says(t, err, "the identity of node "+m.node.NodeID+" is whole", "was started again on the identity it had", "run the install again with no enrollment on offer")
	if last := runner.lines[len(runner.lines)-1]; last != m.c.resume {
		t.Errorf("the last command was %q, want %q", last, m.c.resume)
	}
	m.record(t, 3)
	if state := is(t, "active"); state != "active" {
		t.Errorf("the service is %s: %s", state, systemdSays(t))
	}
	whole(t, m.dir, m.node)
	if _, err := store.LoadEnrollment(); !state.IsNoEnrollment(err) {
		t.Errorf("an enrollment beside the identity: %v", err)
	}
	// The witness is what the daemon that was started wrote.
	if got := strings.Replace(everything(t, m.dir), "\n"+m.dir+"/witness", "", 1); got != strings.Replace(before, "\n"+m.dir+"/witness", "", 1) {
		t.Errorf("the state directory changed:\n%s\nwas:\n%s", got, before)
	}
}
