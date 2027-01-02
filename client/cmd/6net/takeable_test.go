package main

import (
	"errors"
	"fmt"
	"os"
	"runtime"
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/supervise"
	"github.com/sho/6net/client/sixnet"
)

// Before the service that runs the directory is stopped for a leave or a logout, it is
// asked whether another program has the directory, which neither could take then. One
// that is known to ends the command with 75 before anything is asked of the account or
// of the control plane. What is not known does not: the lock is asked at the end.
func TestLeaveAndLogoutAskWhetherAnotherProgramHasTheDirectory(t *testing.T) {
	busy := exitcodes.Wrap(exitcodes.Temporary, fmt.Errorf("the directory: %w. Process 777 has it", state.ErrBusy))
	commands := map[string]struct {
		// does is what the command does in order, with a service that runs the
		// directory, when it goes to its end.
		does, says string
		setup      func(t *testing.T, seen *events) (dir string)
	}{
		"leave": {"uninstall, revoke /overlay/self/revoke", "the installed service was not stopped", func(t *testing.T, seen *events) string {
			dir := t.TempDir()
			store := &state.Store{Dir: dir}
			mustDo(t, store.SaveNode(state.Node{NodeID: joinedNode, NodeCredential: "cred", Origin: revokingOrigin(t, seen).URL}))
			mustDo(t, store.StartClaims(joinedNode, state.Claim{Via: state.ViaEnrollment, EnrollmentID: "enr-1"}))
			return dir
		}},
		"logout": {"DELETE /cli/v1/device, uninstall", "Nothing was removed, here or from your account", func(t *testing.T, seen *events) string {
			dir, _, _ := signedIn(t, (&account{seen: seen, removes: joinedNode}).server(t).URL)
			return dir
		}},
	}
	for name, c := range commands {
		for how, tc := range map[string]struct {
			machine machine
			another error
			refused bool
			asked   int
		}{
			"another has it":                      {thisDirectory, busy, true, 1},
			"nobody has it":                       {thisDirectory, nil, false, 1},
			"it is not known":                     {thisDirectory, supervise.ErrTakeableUnknown, false, 1},
			"it cannot be asked":                  {thisDirectory, errors.New("no answer"), false, 1},
			"the service is of another directory": {otherDirectory, busy, false, 0},
			"no service is installed":             {noService, busy, false, 0},
		} {
			t.Run(name+", "+how, func(t *testing.T) {
				seen := &events{}
				dir := c.setup(t, seen)
				there, err := os.Stat(dir)
				mustDo(t, err)
				asked := 0
				m := tc.machine
				m.events = seen
				m.another = func(held os.FileInfo) error {
					asked++
					if held == nil || !os.SameFile(held, there) || seen.all() != "" {
						t.Errorf("asked about %v after %q, want the directory that was opened, before anything", held, seen.all())
					}
					return tc.another
				}
				code, _, stderr := run6net(t, m, name, "--state-dir", dir)

				want, left := c.does, 0
				if tc.asked == 0 {
					want = strings.TrimSuffix(strings.TrimPrefix(want, "uninstall, "), ", uninstall")
				}
				if tc.refused {
					want, left = "", 75
				}
				if code != left || seen.all() != want || asked != tc.asked {
					t.Fatalf("%s = %d, did %q, asked %d times, want %d, %q and %d: %s", name, code, seen.all(), asked, left, want, tc.asked, stderr)
				}
				if (&state.Store{Dir: dir}).HoldsMachine() != tc.refused {
					t.Errorf("the identity is there: %t", !tc.refused)
				}
				if tc.refused && (!strings.Contains(stderr, c.says) || !strings.Contains(stderr, "Process 777 has it")) {
					t.Errorf("%s did not say %q, and who has it: %s", name, c.says, stderr)
				}
			})
		}
	}
}

// A logout that an earlier one began, with the account's answer written down, is refused
// in the same way, and says what the account did.
func TestLogoutThatHasOnlyToFinishStopsNoServiceBesideAnother(t *testing.T) {
	seen := &events{}
	dir, node, auth := signedIn(t, (&account{seen: seen}).server(t).URL)
	creds, err := auth.Load()
	mustDo(t, err)
	creds.RemovedNodeID = joinedNode
	mustDo(t, auth.Save(creds))
	m := thisDirectory
	m.events, m.another = seen, func(os.FileInfo) error { return exitcodes.Wrap(exitcodes.Temporary, state.ErrBusy) }
	code, _, stderr := run6net(t, m, "logout", "--state-dir", dir)
	if code != 75 || seen.all() != "" || !node.HoldsMachine() || !loggedIn(auth) {
		t.Fatalf("logout = %d, did %q: %s", code, seen.all(), stderr)
	}
	if !strings.Contains(stderr, "Your account removed this device when logout was last run, and nothing was removed on this machine") {
		t.Errorf("logout did not say what the account did: %s", stderr)
	}
	if !strings.Contains(stderr, "Run `6net logout` again once that other program has stopped") {
		t.Errorf("logout did not say what has to stop: %s", stderr)
	}
}

// One that began as one that keeps the key, and finds after the account has answered that
// the device is the account's alone, asks before it stops the service.
func TestLogoutThatComesToDeleteTheKeyAsksWhoHasTheDirectory(t *testing.T) {
	for name, tc := range map[string]struct {
		another error
		does    string
		code    int
	}{
		"another has it":  {exitcodes.Wrap(exitcodes.Temporary, state.ErrBusy), "DELETE /cli/v1/device", 75},
		"nobody has it":   {nil, "DELETE /cli/v1/device, uninstall", 0},
		"it is not known": {supervise.ErrTakeableUnknown, "DELETE /cli/v1/device, uninstall", 0},
	} {
		t.Run(name, func(t *testing.T) {
			seen := &events{}
			var node *state.Store
			answers := &account{seen: seen, removes: joinedNode, during: func() { mustDo(t, node.DropClaim(joinedNode, "enr-2")) }}
			dir, store, auth := signedIn(t, answers.server(t).URL)
			node = store
			_, err := node.RecordClaim(joinedNode, state.Claim{Via: state.ViaEnrollment, EnrollmentID: "enr-2"})
			mustDo(t, err)
			m, asked := thisDirectory, 0
			m.events, m.another = seen, func(os.FileInfo) error { asked++; return tc.another }
			code, _, stderr := run6net(t, m, "logout", "--state-dir", dir)
			if code != tc.code || seen.all() != tc.does || asked != 1 || node.HoldsMachine() != (code != 0) || loggedIn(auth) != (code != 0) {
				t.Fatalf("logout = %d, did %q, asked %d times: %s", code, seen.all(), asked, stderr)
			}
			if code == 0 {
				return
			}
			for _, want := range []string{"Device " + joinedNode + " was removed from your account, and nothing was removed on this machine", "once that other program has stopped"} {
				if !strings.Contains(stderr, want) {
					t.Errorf("logout did not say %q: %s", want, stderr)
				}
			}
			// Run again with that program gone, it finishes.
			m.another = nil
			if code, _, stderr := run6net(t, m, "logout", "--state-dir", dir); code != 0 || node.HoldsMachine() || loggedIn(auth) {
				t.Errorf("the next logout = %d: %s", code, stderr)
			}
		})
	}
}

// One that keeps the key stops no service, and has nothing to ask.
func TestLogoutThatKeepsTheKeyDoesNotAskWhoHasTheDirectory(t *testing.T) {
	seen := &events{}
	dir, node, auth := signedIn(t, (&account{seen: seen, removes: joinedNode}).server(t).URL)
	addClaim(t, node, state.Claim{Via: state.ViaEnrollment, EnrollmentID: "enr-2"})
	m := thisDirectory
	m.events, m.another = seen, func(os.FileInfo) error { return exitcodes.Wrap(exitcodes.Temporary, state.ErrBusy) }
	if code, _, stderr := run6net(t, m, "logout", "--state-dir", dir); code != 0 || seen.all() != "DELETE /cli/v1/device" || !node.HoldsMachine() || loggedIn(auth) {
		t.Errorf("logout = %d, did %q: %s", code, seen.all(), stderr)
	}
}

// A command that was handed no service asks this machine's.
func TestACommandAsksThisMachineWhoHasTheDirectory(t *testing.T) {
	was := thisMachine.takeable
	t.Cleanup(func() { thisMachine.takeable = was })
	thisMachine.takeable = realMachine.takeable
	dir := t.TempDir()
	running(t, dir)
	want := state.ErrHeldHere
	if runtime.GOOS != "linux" {
		want = errors.ErrUnsupported
	}
	if err := (accountDeps{}).serviceTakeable(t.Context(), sixnet.Service{Product: sixnet.ProductConfig{StateDir: dir}}); !errors.Is(err, want) {
		t.Errorf("serviceTakeable = %v, want %v", err, want)
	}
}
