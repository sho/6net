package main

import (
	"bytes"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/attach"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/sixnet"
)

// `6net join --origin` on a machine that is on 6net already. The origin is
// for a machine that is not: this one keeps the origin it has, whichever it
// is given. A device that joined with `6net login` holds the accounts
// service's, and an organization of another tenant gives its enrolment with
// its own, so naming another is the ordinary case and is not refused. It is
// said, once, before anything is asked, and the origin given goes no further.
func TestJoinOnAJoinedDeviceKeepsTheOriginItHas(t *testing.T) {
	const held, given = "https://login.example", "https://control.example"
	enrollmentFile := func(t *testing.T) string {
		t.Helper()
		path := filepath.Join(t.TempDir(), "enrollment.json")
		raw, err := json.Marshal(map[string]any{"enrollment": map[string]any{
			"enrollment_id": "enr-300", "preauth_key": "preauth_unused", "nonce": attachNonce,
			"head_url": "https://head.example", "expires_at": time.Now().Add(10 * time.Minute).UTC().Format(time.RFC3339),
			"gateway_addr": "fd06:6e7:0:2::1", "gateway_port": 443, "gateway_ca": testCA(t),
		}})
		if err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, raw, 0o600); err != nil {
			t.Fatal(err)
		}
		return path
	}
	// holding is a machine on 6net that holds origin, "" for none.
	holding := func(t *testing.T, origin string) (string, *state.Store, state.Node) {
		t.Helper()
		dir, store, node := onSixnet(t)
		node.Origin = origin
		if err := store.SaveNode(node); err != nil {
			t.Fatal(err)
		}
		return dir, store, node
	}
	deps := func(spy *attachSpy, terminal bool) accountDeps {
		return accountDeps{
			IsTerminal:       func(io.Reader) bool { return terminal },
			Attach:           spy.run,
			ServiceInstalled: func(sixnet.Service) bool { return true },
		}
	}
	owner := func(sixnet.Service) error {
		t.Error("the machine's interface was claimed for an attach")
		return nil
	}
	described := attach.Description{
		NetworkID: "0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d", NetworkName: "Acme Robotics", NetworkSlug: "acme",
		Networks: []attach.Network{{ID: "0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d", Name: "Acme Robotics", Slug: "acme"}},
	}
	const keeps = "This machine keeps the origin it has (" + held + "). The one given (" + given + ") is not used.\n"
	const takes = "This machine takes its origin from 6net. The one given (" + given + ") is not used.\n"

	for name, tc := range map[string]struct {
		held, given string
		// said is the line, "" for none.
		said string
	}{
		"another origin than the one it holds":        {held: held, given: given, said: keeps},
		"the origin it holds":                         {held: held, given: held},
		"the origin it holds, written another way":    {held: held, given: "HTTPS://Login.Example:443/"},
		"an origin, on a machine that holds none yet": {held: "", given: given, said: takes},
	} {
		for _, yes := range []bool{true, false} {
			t.Run(name+map[bool]string{true: ", with --yes", false: ", asked at the terminal"}[yes], func(t *testing.T) {
				dir, store, was := holding(t, tc.held)
				spy := &attachSpy{says: described}
				args := []string{"join", "--origin", tc.given, "--state-dir", dir}
				in := io.Reader(strings.NewReader("yes\n"))
				if yes {
					args, in = append(args, "--yes"), nil
				}
				var out, stderr bytes.Buffer
				code := runWithDeps(t.Context(), append(args, enrollmentFile(t)), in, &out, &stderr, owner, deps(spy, !yes))
				// Not a refusal, whichever origin: the machine is added.
				if code != 0 || spy.count() != 1 {
					t.Fatalf("join = %d after %d attach(es): %s", code, spy.count(), stderr.String())
				}
				text := stderr.String()
				if tc.said == "" {
					if strings.Contains(text, "origin") {
						t.Fatalf("something was said about an origin that is the machine's own: %s", text)
					}
				} else {
					// Once, in full, and before what is asked or agreed to.
					at := strings.Index(text, tc.said)
					if at < 0 || strings.Count(text, "is not used") != 1 {
						t.Fatalf("want %q said once: %s", tc.said, text)
					}
					if described := strings.Index(text, "6net says"); described < at {
						t.Fatalf("the origin was said after what the enrollment is for: %s", text)
					}
					if asked := strings.Index(text, "[y/N]"); !yes && asked < at {
						t.Fatalf("the origin was said after the question: %s", text)
					}
				}
				if asked := strings.Contains(text, "[y/N]"); asked == yes {
					t.Fatalf("asked = %t with --yes %t: %s", asked, yes, text)
				}
				// The origin given goes no further than the line, and the
				// machine holds what it held.
				if got := spy.calls[0].Enrollment.Origin; got != "" {
					t.Fatalf("the enrolment was handed on with the origin %q", got)
				}
				untouched(t, store, was)
				if strings.Contains(out.String()+text, attachNonce) {
					t.Fatalf("the nonce was printed: %s %s", out.String(), text)
				}
			})
		}
	}

	// Nobody to ask and no --yes is still a refusal, as it was, and of that:
	// nothing is used, and the origin is no part of why.
	t.Run("another origin, with nobody to ask and no --yes", func(t *testing.T) {
		dir, store, was := holding(t, held)
		spy := &attachSpy{says: described}
		var out, stderr bytes.Buffer
		code := runWithDeps(t.Context(), []string{"join", "--origin", given, "--state-dir", dir, enrollmentFile(t)}, nil, &out, &stderr, owner, deps(spy, false))
		if code != 2 || spy.asked() != 0 {
			t.Fatalf("join = %d after %d attach(es) begun: %s", code, spy.asked(), stderr.String())
		}
		if !strings.Contains(stderr.String(), "pass --yes to agree") || strings.Contains(stderr.String(), "installation") {
			t.Fatalf("refused for the wrong reason: %s", stderr.String())
		}
		untouched(t, store, was)
	})

	// An origin that is not one is refused as it is for any join.
	t.Run("something that is not an origin", func(t *testing.T) {
		dir, store, was := holding(t, held)
		spy := &attachSpy{says: described}
		var out, stderr bytes.Buffer
		code := runWithDeps(t.Context(), []string{"join", "--origin", "not an origin", "--yes", "--state-dir", dir, enrollmentFile(t)}, nil, &out, &stderr, owner, deps(spy, false))
		if code == 0 || spy.asked() != 0 {
			t.Fatalf("join = %d after %d attach(es) begun: %s", code, spy.asked(), stderr.String())
		}
		untouched(t, store, was)
	})
}
