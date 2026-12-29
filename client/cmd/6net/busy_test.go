package main

import (
	"encoding/json"
	"encoding/pem"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/state"
)

// occupied is a state directory with a device in it that another program is
// running: the directory's lock is held, as whatever runs a node holds it.
func occupied(t *testing.T, origin string) (dir string, node *state.Store) {
	t.Helper()
	dir = t.TempDir()
	node = &state.Store{Dir: dir}
	mustDo(t, node.SaveNode(state.Node{NodeID: joinedNode, NodeCredential: "cred", Origin: origin}))
	mustDo(t, node.StartClaims(joinedNode, state.Claim{Via: state.ViaEnrollment, EnrollmentID: "enr-1"}))
	running(t, dir)
	return dir, node
}

// A command that would run the device, or change it, in a state directory
// another program holds exits 75 and says the directory is in use. That is
// one answer on every path, and the code a supervisor starts a service
// again on: `6net serve` exited 1 here before.
func TestACommandOnAHeldStateDirectoryExitsTemporary(t *testing.T) {
	for name, args := range map[string][]string{
		"serve":       {"serve", "--userspace"},
		"daemon":      {"daemon", "--userspace"},
		"leave --yes": {"leave", "--yes"},
	} {
		t.Run(name, func(t *testing.T) {
			seen := &events{}
			origin := revokingOrigin(t, seen)
			dir, node := occupied(t, origin.URL)
			m := noService
			m.events = seen

			code, out, stderr := run6net(t, m, append(args, "--state-dir", dir)...)
			if code != 75 || exitcodes.Temporary != 75 {
				t.Errorf("exit %d, want 75: %s%s", code, out, stderr)
			}
			if !strings.Contains(stderr, state.ErrBusy.Error()) {
				t.Errorf("the command did not say the directory is in use:\n%s", stderr)
			}
			if seen.all() != "" {
				t.Errorf("the command did %q in a directory that is held", seen.all())
			}
			if !node.HoldsMachine() {
				t.Error("the identity was deleted in a directory something else holds")
			}
		})
	}
}

// A state directory that is held by something that does not hold its lock
// file: a 6net from before the lock was a file, or any other program that
// has the directory open and has locked it. A command is as busy there as on
// any held directory, exit 75 and nothing done, and it says which case this
// is without saying which of the two programs it is. `status` reads it as
// it reads any other.
func TestACommandOnADirectoryHeldByWhatIsNotACurrent6netExitsTemporaryAndSaysSo(t *testing.T) {
	for name, args := range map[string][]string{
		"serve":       {"serve", "--userspace"},
		"daemon":      {"daemon", "--userspace"},
		"leave --yes": {"leave", "--yes"},
	} {
		t.Run(name, func(t *testing.T) {
			seen := &events{}
			origin := revokingOrigin(t, seen)
			dir := t.TempDir()
			node := &state.Store{Dir: dir}
			mustDo(t, node.SaveNode(state.Node{NodeID: joinedNode, NodeCredential: "cred", Origin: origin.URL}))
			mustDo(t, node.StartClaims(joinedNode, state.Claim{Via: state.ViaEnrollment, EnrollmentID: "enr-1"}))
			runningBefore(t, dir)
			m := noService
			m.events = seen

			code, out, stderr := run6net(t, m, append(args, "--state-dir", dir)...)
			if code != 75 {
				t.Errorf("exit %d, want 75: %s%s", code, out, stderr)
			}
			for _, want := range []string{"is locked while its lock file (.lock) is free", "a 6net from before the lock was a file", "or another program that has the directory open and has locked it"} {
				if !strings.Contains(stderr, want) {
					t.Errorf("the command did not say %q:\n%s", want, stderr)
				}
			}
			if strings.Contains(stderr, state.ErrBusy.Error()) {
				t.Errorf("the command also said another 6net program holds the directory:\n%s", stderr)
			}
			if seen.all() != "" {
				t.Errorf("the command did %q in a directory that is held", seen.all())
			}
			if !node.HoldsMachine() {
				t.Error("the identity was deleted in a directory something else holds")
			}

			code, out, stderr = run6net(t, m, "status", "--state-dir", dir)
			if code != 0 || !strings.Contains(out, joinedNode) {
				t.Errorf("status on that directory: exit %d: %s%s", code, out, stderr)
			}
		})
	}
}

// What only reads a state directory takes no lock and is refused by none:
// `6net status` answers for a device another program is running.
func TestStatusReadsAStateDirectoryThatIsHeld(t *testing.T) {
	seen := &events{}
	origin := revokingOrigin(t, seen)
	dir, _ := occupied(t, origin.URL)
	m := noService
	m.events = seen

	for _, args := range [][]string{{"status"}, {"status", "--json"}} {
		code, out, stderr := run6net(t, m, append(args, "--state-dir", dir)...)
		if strings.Contains(stderr, state.ErrBusy.Error()) || code == exitcodes.Temporary {
			t.Errorf("%v was refused by the lock: exit %d: %s%s", args, code, out, stderr)
		}
		if !strings.Contains(out, joinedNode) {
			t.Errorf("%v did not answer for the device (exit %d):\n%s%s", args, code, out, stderr)
		}
	}
	free := t.TempDir()
	mustDo(t, (&state.Store{Dir: free}).SaveNode(state.Node{NodeID: joinedNode, NodeCredential: "cred", Origin: origin.URL}))
	heldCode, heldOut, _ := run6net(t, m, "status", "--state-dir", dir)
	freeCode, freeOut, _ := run6net(t, m, "status", "--state-dir", free)
	if heldCode != freeCode || heldOut != freeOut {
		t.Errorf("status of a held directory is exit %d:\n%s\nand of the same device in a free one, exit %d:\n%s", heldCode, heldOut, freeCode, freeOut)
	}
}

// An enrollment is not staged into a state directory another program
// holds: `6net join --stage`, and a first `6net join`, exit 75 and stage
// nothing.
func TestStagingAnEnrollmentInAHeldStateDirectoryExitsTemporary(t *testing.T) {
	server := httptest.NewTLSServer(http.NotFoundHandler())
	defer server.Close()
	raw, err := json.Marshal(map[string]any{"enrollment": state.Enrollment{
		EnrollmentID: "id", PreauthKey: "secret-key", Nonce: "secret-nonce", Origin: "https://ignored.example",
		ExpiresAt: time.Now().Add(time.Hour).Format(time.RFC3339), HeadURL: "https://head.example",
		GatewayAddr: "fd06:6e7:0:1::1", GatewayPort: 443, GatewayCA: string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: server.Certificate().Raw})),
	}, "replaced": []string{}})
	mustDo(t, err)
	path := filepath.Join(t.TempDir(), "enrollment")
	mustDo(t, os.WriteFile(path, raw, 0o600))

	for name, args := range map[string][]string{
		"join --stage": {"join", "--origin", "https://control.example", "--stage", "--file", path},
		"a first join": {"join", "--origin", "https://control.example", "--userspace", "--file", path},
	} {
		t.Run(name, func(t *testing.T) {
			dir := t.TempDir()
			running(t, dir)

			code, out, stderr := run6net(t, noService, append(args, "--state-dir", dir)...)
			if code != 75 {
				t.Errorf("exit %d, want 75: %s%s", code, out, stderr)
			}
			if !strings.Contains(stderr, state.ErrBusy.Error()) {
				t.Errorf("the command did not say the directory is in use:\n%s", stderr)
			}
			// The lock file is the holder's, and is all there is.
			if entries, err := os.ReadDir(dir); err != nil || len(entries) != 1 || entries[0].Name() != ".lock" {
				t.Errorf("something was written in a directory that is held: %v, %v", entries, err)
			}
		})
	}
}
