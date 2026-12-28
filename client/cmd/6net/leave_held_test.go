package main

import (
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/state"
)

// `leave` looks at the identity, stops and removes the service, and then
// withdraws the device, and the service may take seconds to stop. A state
// directory renamed away in that time, with another put where it was named,
// is not the one that was looked at: the other device is not withdrawn and
// its directory is not emptied, and the one that was looked at keeps its key.
func TestLeaveDoesNothingToADirectoryPutInPlaceWhileTheServiceWasStopping(t *testing.T) {
	const nodeA, nodeB = "01950000-0000-7000-8000-00000000000a", "01950000-0000-7000-8000-00000000000b"
	type result struct {
		code                int
		stderr              string
		asked               []string
		dir, moved, service string
	}
	// leave runs `6net leave --yes` on a directory holding nodeA whose
	// service is this directory's, and does change while it stops.
	leave := func(t *testing.T, claims int, change func(dir, moved, origin string)) result {
		t.Helper()
		r := result{}
		seen := &events{}
		origin := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
			body, _ := io.ReadAll(req.Body)
			for _, id := range []string{nodeA, nodeB} {
				if strings.Contains(string(body), id) {
					r.asked = append(r.asked, id)
				}
			}
			_, _ = io.WriteString(w, `{"status":"revoked"}`)
		}))
		t.Cleanup(origin.Close)
		base := t.TempDir()
		r.dir, r.moved = filepath.Join(base, "6net"), filepath.Join(base, "6net.moved")
		mustDo(t, os.Mkdir(r.dir, 0o700))
		store := &state.Store{Dir: r.dir}
		mustDo(t, store.SaveNode(state.Node{NodeID: nodeA, NodeCredential: "cred-a", Origin: origin.URL}))
		for i := range claims {
			claim := state.Claim{Via: state.ViaEnrollment, EnrollmentID: "enr-" + string(rune('1'+i))}
			if i == 0 {
				mustDo(t, store.StartClaims(nodeA, claim))
			} else if _, err := store.RecordClaim(nodeA, claim); err != nil {
				t.Fatal(err)
			}
		}
		mustDo(t, os.Mkdir(filepath.Join(r.dir, state.TSNetDir), 0o700))
		mustDo(t, os.WriteFile(filepath.Join(r.dir, state.TSNetDir, "tailscaled.state"), []byte("key a"), 0o600))

		m := thisDirectory
		m.events = seen
		m.removesUnit = true
		m.whileStopping = func() { change(r.dir, r.moved, origin.URL) }
		r.code, _, r.stderr = run6net(t, m, "leave", "--yes", "--state-dir", r.dir)
		r.service = seen.all()
		return r
	}
	another := func(t *testing.T, dir, origin string) {
		t.Helper()
		mustDo(t, os.Mkdir(dir, 0o700))
		other := &state.Store{Dir: dir}
		mustDo(t, other.SaveNode(state.Node{NodeID: nodeB, NodeCredential: "cred-b", Origin: origin}))
		mustDo(t, os.Mkdir(filepath.Join(dir, state.TSNetDir), 0o700))
		mustDo(t, os.WriteFile(filepath.Join(dir, state.TSNetDir, "tailscaled.state"), []byte("key b"), 0o600))
	}
	holds := func(t *testing.T, dir, id, key string) {
		t.Helper()
		node, err := (&state.Store{Dir: dir}).LoadNode()
		got, keyErr := os.ReadFile(filepath.Join(dir, state.TSNetDir, "tailscaled.state"))
		if err != nil || node.NodeID != id || keyErr != nil || string(got) != key {
			t.Errorf("%s does not hold %s whole: %+v, %v, key %q, %v", dir, id, node, err, got, keyErr)
		}
	}

	t.Run("renamed away, and another directory with another device put there", func(t *testing.T) {
		r := leave(t, 2, func(dir, moved, origin string) {
			mustDo(t, os.Rename(dir, moved))
			another(t, dir, origin)
		})
		if r.code == 0 {
			t.Fatalf("leave = 0: %s", r.stderr)
		}
		if len(r.asked) != 0 {
			t.Errorf("the control plane was asked to withdraw %v", r.asked)
		}
		holds(t, r.dir, nodeB, "key b")
		holds(t, r.moved, nodeA, "key a")
		for _, want := range []string{r.dir, "was replaced by another directory", "service had been stopped and removed", "identity was kept"} {
			if !strings.Contains(r.stderr, want) {
				t.Errorf("leave does not say %q:\n%s", want, r.stderr)
			}
		}
		if strings.Contains(r.stderr, "Nothing was removed") || strings.Contains(r.stderr, "nothing was removed") {
			t.Errorf("the service was removed, and leave says that nothing was:\n%s", r.stderr)
		}
		if r.service != "uninstall" {
			t.Errorf("the service: %q", r.service)
		}
	})

	t.Run("another device written into the same directory", func(t *testing.T) {
		r := leave(t, 1, func(dir, _, origin string) {
			mustDo(t, (&state.Store{Dir: dir}).SaveNode(state.Node{NodeID: nodeB, NodeCredential: "cred-b", Origin: origin}))
		})
		if r.code == 0 || len(r.asked) != 0 {
			t.Fatalf("leave = %d, asked %v: %s", r.code, r.asked, r.stderr)
		}
		if node, err := (&state.Store{Dir: r.dir}).LoadNode(); err != nil || node.NodeID != nodeB {
			t.Errorf("the device that was written there is gone: %+v, %v", node, err)
		}
		for _, want := range []string{"is not the one that was there when this command began", nodeA, nodeB} {
			if !strings.Contains(r.stderr, want) {
				t.Errorf("leave does not say %q:\n%s", want, r.stderr)
			}
		}
	})

	t.Run("left where it was", func(t *testing.T) {
		r := leave(t, 2, func(string, string, string) {})
		if r.code != 0 || len(r.asked) != 1 || r.asked[0] != nodeA {
			t.Fatalf("leave = %d, asked %v: %s", r.code, r.asked, r.stderr)
		}
		if (&state.Store{Dir: r.dir}).HoldsMachine() {
			t.Error("the device's key was kept")
		}
	})
}
