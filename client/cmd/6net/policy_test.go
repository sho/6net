package main

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/accountscli"
)

func TestPolicyCLIWorkflow(t *testing.T) {
	var savedPolicy *string
	var lastIfMatch string
	etag := "empty"
	rev := 0

	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer 6nc_testtoken" {
			w.WriteHeader(http.StatusUnauthorized)
			_, _ = w.Write([]byte(`{"error":"unauthorized"}`))
			return
		}
		switch {
		case r.Method == http.MethodGet && r.URL.Path == "/cli/v1/orgs/acme/policy":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"policy":   savedPolicy,
				"revision": rev,
				"etag":     etag,
				"org":      map[string]string{"id": "1", "slug": "acme", "name": "Acme"},
			})
		case r.Method == http.MethodPost && r.URL.Path == "/cli/v1/orgs/acme/policy/validate":
			var body map[string]string
			_ = json.NewDecoder(r.Body).Decode(&body)
			if strings.Contains(body["policy"], "bad") {
				w.WriteHeader(http.StatusUnprocessableEntity)
				_ = json.NewEncoder(w).Encode(map[string]any{
					"error": "invalid_policy",
					"diagnostics": []map[string]string{
						{"path": "$.bad", "message": "unsupported field \"bad\"", "code": "invalid"},
					},
				})
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]any{
				"valid":          true,
				"tests_passed":   1,
				"compiled_rules": 2,
			})
		case r.Method == http.MethodPut && r.URL.Path == "/cli/v1/orgs/acme/policy":
			lastIfMatch = r.Header.Get("If-Match")
			if lastIfMatch != "" && lastIfMatch != etag {
				w.WriteHeader(http.StatusConflict)
				_, _ = w.Write([]byte(`{"error":"etag_mismatch"}`))
				return
			}
			var body map[string]string
			_ = json.NewDecoder(r.Body).Decode(&body)
			p := body["policy"]
			savedPolicy = &p
			rev++
			etag = "etag-v1"
			_ = json.NewEncoder(w).Encode(map[string]any{
				"policy":       savedPolicy,
				"revision":     rev,
				"etag":         etag,
				"tests_passed": 1,
				"org":          map[string]string{"id": "1", "slug": "acme", "name": "Acme"},
			})
		case r.Method == http.MethodDelete && r.URL.Path == "/cli/v1/orgs/acme/policy":
			savedPolicy = nil
			rev++
			etag = "empty"
			_ = json.NewEncoder(w).Encode(map[string]any{
				"policy":   nil,
				"revision": rev,
				"etag":     etag,
				"org":      map[string]string{"id": "1", "slug": "acme", "name": "Acme"},
			})
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer srv.Close()

	stateDir := t.TempDir()
	store := &accountscli.AuthStore{Dir: stateDir}
	if err := store.Save(accountscli.Credentials{
		Origin:      srv.URL,
		Token:       "6nc_testtoken",
		DeviceLabel: "laptop",
	}); err != nil {
		t.Fatal(err)
	}

	deps := accountDeps{HTTPClient: srv.Client()}

	// 1. Get empty policy
	var out, errBuf bytes.Buffer
	code := runWithDeps(context.Background(), []string{"policy", "get", "--org", "acme", "--state-dir", stateDir}, strings.NewReader(""), &out, &errBuf, nil, deps)
	if code != 0 {
		t.Fatalf("policy get failed (%d): %s", code, errBuf.String())
	}
	if !strings.Contains(out.String(), "No access policy configured") {
		t.Fatalf("unexpected get output: %q", out.String())
	}

	// 2. Validate invalid policy via stdin prints diagnostics
	out.Reset()
	errBuf.Reset()
	code = runWithDeps(context.Background(), []string{"policy", "validate", "--org", "acme", "--state-dir", stateDir, "-"}, strings.NewReader(`{"bad":1}`), &out, &errBuf, nil, deps)
	if code == 0 {
		t.Fatalf("expected invalid policy validate to fail")
	}
	if !strings.Contains(errBuf.String(), "policy validation failed:\n  $.bad: unsupported field \"bad\"\n") {
		t.Fatalf("expected diagnostic in stderr, got: %q", errBuf.String())
	}

	// 3. Set policy from file with --if-match
	polPath := filepath.Join(t.TempDir(), "policy.hujson")
	raw := "{\n  // allow self\n  \"acls\": []\n}\n"
	if err := os.WriteFile(polPath, []byte(raw), 0o600); err != nil {
		t.Fatal(err)
	}
	out.Reset()
	errBuf.Reset()
	code = runWithDeps(context.Background(), []string{"policy", "set", "--org", "acme", "--if-match", "empty", "--state-dir", stateDir, polPath}, strings.NewReader(""), &out, &errBuf, nil, deps)
	if code != 0 {
		t.Fatalf("policy set failed (%d): %s", code, errBuf.String())
	}
	if lastIfMatch != "empty" {
		t.Fatalf("expected If-Match=empty, got %q", lastIfMatch)
	}
	if !strings.Contains(out.String(), "revision 1, etag etag-v1, 1 tests passed") {
		t.Fatalf("unexpected set output: %q", out.String())
	}

	// 4. Get saved policy returns raw HuJSON
	out.Reset()
	errBuf.Reset()
	code = runWithDeps(context.Background(), []string{"policy", "get", "--org", "acme", "--state-dir", stateDir}, strings.NewReader(""), &out, &errBuf, nil, deps)
	if code != 0 || out.String() != raw {
		t.Fatalf("expected raw policy %q, got code=%d out=%q err=%q", raw, code, out.String(), errBuf.String())
	}

	// 5. Clear policy
	out.Reset()
	errBuf.Reset()
	code = runWithDeps(context.Background(), []string{"policy", "clear", "--org", "acme", "--if-match", "etag-v1", "--state-dir", stateDir}, strings.NewReader(""), &out, &errBuf, nil, deps)
	if code != 0 || !strings.Contains(out.String(), "Policy cleared") {
		t.Fatalf("policy clear failed: code=%d out=%q err=%q", code, out.String(), errBuf.String())
	}
}

func TestPolicySetSaysWhereItMayBeSaved(t *testing.T) {
	answer := func(status int, body string) http.HandlerFunc {
		return func(w http.ResponseWriter, _ *http.Request) {
			w.WriteHeader(status)
			_, _ = w.Write([]byte(body))
		}
	}
	for name, tc := range map[string]struct {
		handler http.HandlerFunc
		closed  bool
		says    string
		maybe   bool
	}{
		"an answer that says to ask again": {handler: answer(503, `{"error":"retry"}`), says: "503 retry", maybe: true},
		"a 500":                            {handler: answer(500, ""), says: "500", maybe: true},
		"no answer":                        {handler: func(http.ResponseWriter, *http.Request) { panic(http.ErrAbortHandler) }, says: "EOF", maybe: true},
		"an answer cut short":              {handler: answer(200, `{"policy":`), says: "invalid JSON response", maybe: true},
		"a refusal":                        {handler: answer(409, `{"error":"etag_mismatch"}`), says: "etag mismatch"},
		"a service that is not ready":      {handler: answer(503, `{"error":"not_ready"}`), says: "503 not_ready"},
		"a service that is not there":      {handler: answer(200, "{}"), closed: true, says: "refused"},
	} {
		t.Run(name, func(t *testing.T) {
			srv := httptest.NewTLSServer(tc.handler)
			defer srv.Close()
			stateDir := t.TempDir()
			store := &accountscli.AuthStore{Dir: stateDir}
			if err := store.Save(accountscli.Credentials{Origin: srv.URL, Token: "6nc_testtoken", DeviceLabel: "laptop"}); err != nil {
				t.Fatal(err)
			}
			deps := accountDeps{HTTPClient: srv.Client()}
			if tc.closed {
				srv.Close()
			}

			var out, errBuf bytes.Buffer
			args := []string{"policy", "set", "--org", "acme", "--state-dir", stateDir, "-"}
			code := runWithDeps(context.Background(), args, strings.NewReader("{}"), &out, &errBuf, nil, deps)
			if code != 1 || out.Len() != 0 {
				t.Fatalf("code=%d out=%q err=%q", code, out.String(), errBuf.String())
			}
			said := errBuf.String()
			if !strings.Contains(said, tc.says) {
				t.Errorf("does not say %q: %q", tc.says, said)
			}
			maybe := strings.Contains(said, "may have been saved") && strings.Contains(said, "`6net policy get --org acme`")
			if maybe != tc.maybe {
				t.Errorf("says it may be saved: %v, want %v: %q", maybe, tc.maybe, said)
			}
		})
	}
}

// A command that only reads has changed nothing, and says that it can be run
// again where the service says so. One that changes something says that it may
// have, and what to do about it, wherever the answer does not tell.
func TestPolicyTagAndLinkSayWhatAFailureLeaves(t *testing.T) {
	const read = "\nNothing was changed. Run the same command again in a moment\n"
	reads := [][]string{
		{"policy", "get"},
		{"policy", "validate", "-"},
		{"link", "list"},
	}
	writes := []struct {
		args []string
		says string
	}{
		{[]string{"policy", "clear"},
			"\nThe policy may have been cleared. Before you clear it again, see what is there: `6net policy get --org acme`\n"},
		{[]string{"tag", "set", "node-1", "tag:db"},
			"\nThe tags on node node-1 may have been set. It is safe to run the same command again: the node then has these tags and no others\n"},
		{[]string{"tag", "clear", "node-1"},
			"\nThe tags on node node-1 may have been cleared. It is safe to run the same command again: the node then has no tags\n"},
		{[]string{"link", "offer", "partner"},
			"\nThe link may have been offered. Before you offer it again, see what is there: `6net link list --org acme`\n" +
				"If it shows an outgoing link to partner that is pending and that no other owner offered, its token cannot be shown again: " +
				"revoke it with `6net link revoke --org acme <link-id>`, then offer the link again\n"},
		{[]string{"link", "accept"},
			"\nThe link may have been accepted, and a token is accepted only once. Before you try it again, see what is there: `6net link list --org acme`\n" +
				"An incoming link that was accepted is active\n"},
		{[]string{"link", "revoke", "link-2"},
			"\nThe link may have been revoked. Before you revoke it again, see what is there: `6net link list --org acme`\n" +
				"A link that was revoked is not in the list\n"},
	}
	// The status 0 is no answer at all.
	for name, c := range map[string]struct {
		status      int
		body, first string
		again       bool // a read says that it can be run again
		maybe       bool // a change says that it may have been made
	}{
		"to ask again": {503, `{"error":"retry"}`, "503 retry", true, true},
		"a 500":        {500, "", "500", false, true},
		"no answer":    {0, "", "EOF", false, true},
		"a refusal":    {403, `{"error":"forbidden"}`, "", false, false},
		"not ready":    {503, `{"error":"not_ready"}`, "503 not_ready", false, false},
	} {
		t.Run(name, func(t *testing.T) {
			srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				if c.status == 0 {
					panic(http.ErrAbortHandler)
				}
				w.WriteHeader(c.status)
				_, _ = w.Write([]byte(c.body))
			}))
			defer srv.Close()
			stateDir := t.TempDir()
			store := &accountscli.AuthStore{Dir: stateDir}
			if err := store.Save(accountscli.Credentials{Origin: srv.URL, Token: "6nc_testtoken", DeviceLabel: "laptop"}); err != nil {
				t.Fatal(err)
			}
			// check runs a command and wants its error to be one line, and then
			// exactly what is said of what it left.
			check := func(args []string, left string) {
				t.Helper()
				var out, errBuf bytes.Buffer
				args = append(args[:2:2], append([]string{"--org", "acme", "--state-dir", stateDir}, args[2:]...)...)
				code := runWithDeps(t.Context(), args, strings.NewReader("6nl_token\n"), &out, &errBuf, nil, accountDeps{HTTPClient: srv.Client()})
				if code != 1 || out.Len() != 0 {
					t.Errorf("%v: code=%d out=%q err=%q", args[:2], code, out.String(), errBuf.String())
				}
				first, rest, _ := strings.Cut(errBuf.String(), "\n")
				if !strings.Contains(first, c.first) {
					t.Errorf("%v: does not say %q: %q", args[:2], c.first, first)
				}
				if want := strings.TrimPrefix(left, "\n"); rest != want {
					t.Errorf("%v: says of what it left %q, want %q", args[:2], rest, want)
				}
			}
			for _, args := range reads {
				if c.again {
					check(args, read)
				} else {
					check(args, "")
				}
			}
			for _, w := range writes {
				if c.maybe {
					check(w.args, w.says)
				} else {
					check(w.args, "")
				}
			}
		})
	}
}

func TestPolicyWarningsAndTagsAndLinksCLI(t *testing.T) {
	var acceptedToken string
	var lastTags []string

	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.Method == http.MethodPost && r.URL.Path == "/cli/v1/orgs/acme/policy/validate":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"valid":          true,
				"tests_passed":   0,
				"compiled_rules": 1,
				"warnings": []map[string]string{
					{"path": "$.groups.group:empty", "code": "empty_group", "message": "group:empty has no members"},
				},
			})
		case r.Method == http.MethodPut && r.URL.Path == "/cli/v1/orgs/acme/nodes/node-1/tags":
			var body struct {
				Tags []string `json:"tags"`
			}
			_ = json.NewDecoder(r.Body).Decode(&body)
			lastTags = body.Tags
			_ = json.NewEncoder(w).Encode(map[string]any{
				"node_id":    "node-1",
				"network_id": "net-1",
				"tags":       body.Tags,
				"org":        map[string]string{"id": "1", "slug": "acme", "name": "Acme"},
			})
		case r.Method == http.MethodGet && r.URL.Path == "/cli/v1/orgs/acme/links":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"outgoing": []map[string]any{
					{
						"id":       "link-1",
						"status":   "active",
						"provider": map[string]string{"id": "1", "slug": "acme", "name": "Acme"},
						"consumer": map[string]string{"id": "2", "slug": "partner", "name": "Partner"},
					},
				},
				"incoming": []map[string]any{},
				"org":      map[string]string{"id": "1", "slug": "acme", "name": "Acme"},
			})
		case r.Method == http.MethodPost && r.URL.Path == "/cli/v1/orgs/acme/links":
			w.WriteHeader(http.StatusCreated)
			_ = json.NewEncoder(w).Encode(map[string]any{
				"link": map[string]any{
					"id":       "link-2",
					"status":   "pending",
					"provider": map[string]string{"id": "1", "slug": "acme", "name": "Acme"},
					"consumer": map[string]string{"id": "2", "slug": "partner", "name": "Partner"},
				},
				"token": "6nl_secret_token",
			})
		case r.Method == http.MethodPost && r.URL.Path == "/cli/v1/orgs/partner/links/accept":
			var body map[string]string
			_ = json.NewDecoder(r.Body).Decode(&body)
			acceptedToken = body["token"]
			_ = json.NewEncoder(w).Encode(map[string]any{
				"id":       "link-2",
				"status":   "active",
				"provider": map[string]string{"id": "1", "slug": "acme", "name": "Acme"},
				"consumer": map[string]string{"id": "2", "slug": "partner", "name": "Partner"},
			})
		case r.Method == http.MethodDelete && r.URL.Path == "/cli/v1/orgs/acme/links/link-2":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"id":       "link-2",
				"status":   "revoked",
				"provider": map[string]string{"id": "1", "slug": "acme", "name": "Acme"},
				"consumer": map[string]string{"id": "2", "slug": "partner", "name": "Partner"},
			})
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer srv.Close()

	stateDir := t.TempDir()
	store := &accountscli.AuthStore{Dir: stateDir}
	if err := store.Save(accountscli.Credentials{
		Origin:      srv.URL,
		Token:       "6nc_testtoken",
		DeviceLabel: "laptop",
	}); err != nil {
		t.Fatal(err)
	}
	deps := accountDeps{HTTPClient: srv.Client()}

	// 1. Policy validate prints warnings to stderr
	var out, errBuf bytes.Buffer
	code := runWithDeps(context.Background(), []string{"policy", "validate", "--org", "acme", "--state-dir", stateDir, "-"}, strings.NewReader(`{}`), &out, &errBuf, nil, deps)
	if code != 0 {
		t.Fatalf("policy validate failed: %s", errBuf.String())
	}
	if !strings.Contains(errBuf.String(), "warning [empty_group] $.groups.group:empty: group:empty has no members") {
		t.Fatalf("expected warning on stderr, got %q", errBuf.String())
	}

	// 2. Tag set & clear
	out.Reset()
	errBuf.Reset()
	code = runWithDeps(context.Background(), []string{"tag", "set", "--org", "acme", "--state-dir", stateDir, "node-1", "tag:db", "tag:prod"}, strings.NewReader(""), &out, &errBuf, nil, deps)
	if code != 0 || len(lastTags) != 2 || !strings.Contains(out.String(), "tag:db, tag:prod") {
		t.Fatalf("tag set failed: code=%d tags=%v out=%q err=%q", code, lastTags, out.String(), errBuf.String())
	}

	out.Reset()
	errBuf.Reset()
	code = runWithDeps(context.Background(), []string{"tag", "clear", "--org", "acme", "--state-dir", stateDir, "node-1"}, strings.NewReader(""), &out, &errBuf, nil, deps)
	if code != 0 || len(lastTags) != 0 || !strings.Contains(out.String(), "Cleared tags") {
		t.Fatalf("tag clear failed: code=%d tags=%v out=%q err=%q", code, lastTags, out.String(), errBuf.String())
	}

	// 3. Link list
	out.Reset()
	errBuf.Reset()
	code = runWithDeps(context.Background(), []string{"link", "list", "--org", "acme", "--state-dir", stateDir}, strings.NewReader(""), &out, &errBuf, nil, deps)
	if code != 0 || !strings.Contains(out.String(), "outgoing") || !strings.Contains(out.String(), "partner") {
		t.Fatalf("link list failed: code=%d out=%q err=%q", code, out.String(), errBuf.String())
	}

	// 4. Link offer
	out.Reset()
	errBuf.Reset()
	code = runWithDeps(context.Background(), []string{"link", "offer", "--org", "acme", "--state-dir", stateDir, "partner"}, strings.NewReader(""), &out, &errBuf, nil, deps)
	if code != 0 || !strings.Contains(out.String(), "6nl_secret_token") {
		t.Fatalf("link offer failed: code=%d out=%q err=%q", code, out.String(), errBuf.String())
	}

	// 5. Link accept refuses positional token argument
	out.Reset()
	errBuf.Reset()
	code = runWithDeps(context.Background(), []string{"link", "accept", "--org", "partner", "--state-dir", stateDir, "6nl_secret_token"}, strings.NewReader(""), &out, &errBuf, nil, deps)
	if code == 0 || !strings.Contains(errBuf.String(), "command-line argument") {
		t.Fatalf("expected positional token refusal, got code=%d err=%q", code, errBuf.String())
	}

	// 6. Link accept reads token from stdin
	out.Reset()
	errBuf.Reset()
	code = runWithDeps(context.Background(), []string{"link", "accept", "--org", "partner", "--state-dir", stateDir}, strings.NewReader("6nl_secret_token\n"), &out, &errBuf, nil, deps)
	if code != 0 || acceptedToken != "6nl_secret_token" || !strings.Contains(out.String(), "Linked acme -> partner") {
		t.Fatalf("link accept failed: code=%d token=%q out=%q err=%q", code, acceptedToken, out.String(), errBuf.String())
	}

	// 7. Link revoke
	out.Reset()
	errBuf.Reset()
	code = runWithDeps(context.Background(), []string{"link", "revoke", "--org", "acme", "--state-dir", stateDir, "link-2"}, strings.NewReader(""), &out, &errBuf, nil, deps)
	if code != 0 || !strings.Contains(out.String(), "Revoked link link-2") {
		t.Fatalf("link revoke failed: code=%d out=%q err=%q", code, out.String(), errBuf.String())
	}
}
