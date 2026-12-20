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
						{"path": "$.bad", "message": "unsupported field \"bad\""},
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
	if !strings.Contains(errBuf.String(), `$.bad: unsupported field "bad"`) {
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
