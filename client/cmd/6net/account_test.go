package main

import (
	"bytes"
	"context"
	"encoding/json"
	"encoding/pem"
	"errors"
	"io"
	"maps"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/accountscli"
	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/sixnet"
)

func testCA(t *testing.T) string {
	t.Helper()
	srv := httptest.NewTLSServer(nil)
	defer srv.Close()
	return string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: srv.Certificate().Raw}))
}

func TestCLILoginFreshDeviceInMemoryJoinAndBind(t *testing.T) {
	caPEM := testCA(t)
	now := time.Date(2026, 12, 17, 12, 0, 0, 0, time.UTC)

	const (
		devCodeSecret = "devcode_secret_xyz"
		tokenSecret   = "6nc_cli_token_secret_xyz"
		preauthSecret = "preauth_secret_xyz"
		nonceSecret   = "nonce_secret_xyz"
		nodeID        = "01950000-0000-7000-8000-000000000099"
	)

	var mu sync.Mutex
	var boundNodeID string
	var enrolKeys []string
	var polls int
	var openedURL string

	var srv *httptest.Server
	srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch r.Method + " " + r.URL.Path {
		case "POST /oauth/device_authorization":
			var body map[string]any
			_ = json.NewDecoder(r.Body).Decode(&body)
			if body["client_id"] != "6net-cli" || body["device_label"] != "my-laptop" {
				t.Errorf("unexpected device_authorization body: %v", body)
			}
			if _, hasNode := body["node_id"]; hasNode {
				t.Errorf("fresh login must not send node_id, got %v", body["node_id"])
			}
			_ = json.NewEncoder(w).Encode(map[string]any{
				"device_code":               devCodeSecret,
				"user_code":                 "BCDF-GHJK",
				"verification_uri":          srv.URL + "/device",
				"verification_uri_complete": srv.URL + "/device?user_code=BCDF-GHJK",
				"expires_in":                600,
				"interval":                  5,
			})
		case "POST /oauth/token":
			mu.Lock()
			polls++
			n := polls
			mu.Unlock()
			if n == 1 {
				w.WriteHeader(http.StatusBadRequest)
				_ = json.NewEncoder(w).Encode(map[string]string{"error": "authorization_pending"})
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]string{
				"access_token": tokenSecret,
				"token_type":   "Bearer",
			})
		case "POST /cli/v1/devices":
			if r.Header.Get("Authorization") != "Bearer "+tokenSecret {
				t.Errorf("missing bearer on POST /cli/v1/devices")
			}
			mu.Lock()
			enrolKeys = append(enrolKeys, r.Header.Get("Idempotency-Key"))
			attempt := len(enrolKeys)
			mu.Unlock()
			if attempt == 1 {
				w.Header().Set("Retry-After", "2")
				w.WriteHeader(http.StatusServiceUnavailable)
				_ = json.NewEncoder(w).Encode(map[string]string{"error": "not_ready"})
				return
			}
			w.WriteHeader(http.StatusCreated)
			_ = json.NewEncoder(w).Encode(map[string]any{
				"version": 1,
				"enrollment": map[string]any{
					"enrollment_id": "enr-100",
					"preauth_key":   preauthSecret,
					"nonce":         nonceSecret,
					"head_url":      "https://head.example",
					"expires_at":    now.Add(10 * time.Minute).Format(time.RFC3339),
					"gateway_addr":  "fd06:6e7:0:1::1",
					"gateway_port":  443,
					"gateway_ca":    caPEM,
				},
				"networks": []map[string]any{
					{"id": "o1", "slug": "ada-m3x8p", "name": "Ada", "prefix": "fd06:6e7:0:3::/64", "pending": false},
					{"id": "o2", "slug": "acme-k7q2x", "name": "Acme", "prefix": "fd06:6e7:0:4::/64", "pending": true},
				},
			})
		case "PUT /cli/v1/device":
			if r.Header.Get("Authorization") != "Bearer "+tokenSecret {
				t.Errorf("missing bearer on PUT /cli/v1/device")
			}
			var body struct {
				NodeID string `json:"node_id"`
			}
			_ = json.NewDecoder(r.Body).Decode(&body)
			mu.Lock()
			boundNodeID = body.NodeID
			mu.Unlock()
			_ = json.NewEncoder(w).Encode(map[string]string{"node_id": body.NodeID})
		default:
			t.Errorf("unexpected request %s %s", r.Method, r.URL.Path)
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer srv.Close()

	stateDir := t.TempDir()
	var joinCalled bool
	deps := accountDeps{
		Now: func() time.Time { return now },
		Sleep: func(_ context.Context, d time.Duration) error {
			now = now.Add(d)
			return nil
		},
		OpenBrowser: func(u string) error {
			openedURL = u
			return nil
		},
		JoinAndExchange: func(_ context.Context, env enroll.Env, store *state.Store) (state.Node, error) {
			joinCalled = true
			if env.PreauthKey != preauthSecret || env.Nonce != nonceSecret || env.Hostname != "my-laptop" || env.Interface {
				t.Errorf("unexpected join env: preauth=%q nonce=%q host=%q iface=%v", env.PreauthKey, env.Nonce, env.Hostname, env.Interface)
			}
			// The join says 6net's own accounts made this identity, which is
			// what `6net logout` later reads before it deletes the key.
			if env.Via != state.ViaLogin {
				t.Errorf("join env via = %q, want %q", env.Via, state.ViaLogin)
			}
			// Verify enrollment.json is NOT written to disk.
			if _, err := os.Stat(filepath.Join(store.Dir, "enrollment.json")); !errors.Is(err, os.ErrNotExist) {
				t.Errorf("enrollment.json must never be written to disk during login")
			}
			node := state.Node{
				NodeID:         nodeID,
				NodeCredential: "cred_secret",
				LastRevision:   state.NoRevision,
				HeadURL:        env.HeadURL,
				Hostname:       env.Hostname,
				GatewayAddr:    env.GatewayAddr.Addr().String(),
				GatewayPort:    int(env.GatewayAddr.Port()),
				CAPEM:          env.GatewayCA,
			}
			if err := store.SaveNode(node); err != nil {
				return state.Node{}, err
			}
			return node, nil
		},
		IsTerminal: func(io.Reader) bool { return false },
		Hostname:   func() (string, error) { return "ignored", nil },
	}

	var out, stderr bytes.Buffer
	code := runWithDeps(t.Context(), []string{"login", "--state-dir", stateDir, "--accounts-origin", srv.URL, "--label", "my-laptop"}, nil, &out, &stderr, sixnet.Service.CheckOwner, deps)
	if code != 0 {
		t.Fatalf("login exited %d\nstdout: %s\nstderr: %s", code, out.String(), stderr.String())
	}
	if !joinCalled {
		t.Fatal("JoinAndExchange was not called")
	}
	if boundNodeID != nodeID {
		t.Fatalf("bound node_id = %q, want %q", boundNodeID, nodeID)
	}
	if len(enrolKeys) != 2 || enrolKeys[0] != enrolKeys[1] {
		t.Fatalf("expected 503 retry to reuse Idempotency-Key, got %v", enrolKeys)
	}
	if openedURL != srv.URL+"/device?user_code=BCDF-GHJK" {
		t.Fatalf("openedURL = %q", openedURL)
	}
	// Verify enrollment.json does NOT exist on disk.
	if _, err := os.Stat(filepath.Join(stateDir, "enrollment.json")); !errors.Is(err, os.ErrNotExist) {
		t.Fatal("enrollment.json exists on disk after login")
	}
	// Verify token file permissions (0600 inside 0700 dir).
	authStore := &accountscli.AuthStore{Dir: stateDir}
	if di, err := os.Stat(authStore.DirPath()); err != nil || di.Mode().Perm() != 0o700 {
		t.Fatalf("accounts dir stat = %v, %v", di, err)
	}
	if fi, err := os.Stat(authStore.Path()); err != nil || fi.Mode().Perm() != 0o600 {
		t.Fatalf("auth file stat = %v, %v", fi, err)
	}
	// Verify zero secrets in stdout/stderr.
	combined := out.String() + stderr.String()
	for _, secret := range []string{devCodeSecret, tokenSecret, preauthSecret, nonceSecret, "cred_secret"} {
		if strings.Contains(combined, secret) {
			t.Fatalf("secret %q leaked into CLI output:\n%s", secret, combined)
		}
	}
	for _, want := range []string{"BCDF-GHJK", "Ada", "ada-m3x8p", "fd06:6e7:0:3::/64", "Acme", "acme-k7q2x"} {
		if !strings.Contains(out.String(), want) {
			t.Fatalf("missing %q in output:\n%s", want, out.String())
		}
	}
}

func TestCLILoginAlreadyJoinedRebindsWithoutReenrolling(t *testing.T) {
	const existingNode = "01950000-0000-7000-8000-000000000077"
	var gotNodeID string
	enrolCalled := false

	var srv *httptest.Server
	srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch r.Method + " " + r.URL.Path {
		case "POST /oauth/device_authorization":
			var body map[string]string
			_ = json.NewDecoder(r.Body).Decode(&body)
			gotNodeID = body["node_id"]
			_ = json.NewEncoder(w).Encode(map[string]any{
				"device_code":               "dc_rebind",
				"user_code":                 "WXYZ-BCDF",
				"verification_uri":          srv.URL + "/device",
				"verification_uri_complete": srv.URL + "/device?user_code=WXYZ-BCDF",
				"expires_in":                600,
				"interval":                  1,
			})
		case "POST /oauth/token":
			_ = json.NewEncoder(w).Encode(map[string]string{"access_token": "6nc_rebound_tok", "token_type": "Bearer"})
		case "POST /cli/v1/devices":
			enrolCalled = true
			w.WriteHeader(http.StatusInternalServerError)
		case "GET /cli/v1/me":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"account": map[string]string{"id": "a1", "email": "ada@example.com", "label": "Ada"},
				"token":   map[string]string{"id": "t1", "device_label": "macbook", "node_id": existingNode},
				"orgs": []map[string]any{
					{"id": "o1", "slug": "ada-m3x8p", "name": "Ada", "personal": true, "role": "owner", "prefix": "fd06:6e7:0:3::/64", "status": "in_force", "in_force": true},
				},
			})
		default:
			t.Errorf("unexpected %s %s", r.Method, r.URL.Path)
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer srv.Close()

	stateDir := t.TempDir()
	nodeStore := &state.Store{Dir: stateDir}
	if err := nodeStore.SaveNode(state.Node{NodeID: existingNode, NodeCredential: "existing_cred", HeadURL: "https://head.example", Hostname: "macbook"}); err != nil {
		t.Fatal(err)
	}

	browserOpened := false
	deps := accountDeps{
		Sleep:       func(context.Context, time.Duration) error { return nil },
		OpenBrowser: func(string) error { browserOpened = true; return nil },
		JoinAndExchange: func(context.Context, enroll.Env, *state.Store) (state.Node, error) {
			t.Fatal("JoinAndExchange must not run for already-joined device")
			return state.Node{}, nil
		},
		Hostname: func() (string, error) { return "macbook", nil },
	}

	var out, stderr bytes.Buffer
	code := runWithDeps(t.Context(), []string{"login", "--no-browser", "--state-dir", stateDir, "--accounts-origin", srv.URL}, nil, &out, &stderr, sixnet.Service.CheckOwner, deps)
	if code != 0 {
		t.Fatalf("rebind login failed %d: %s %s", code, out.String(), stderr.String())
	}
	if gotNodeID != existingNode {
		t.Fatalf("device_authorization node_id = %q, want %q", gotNodeID, existingNode)
	}
	if enrolCalled {
		t.Fatal("rebind must not call POST /cli/v1/devices")
	}
	if browserOpened {
		t.Fatal("--no-browser was ignored")
	}
	if !strings.Contains(out.String(), "rebound") || !strings.Contains(out.String(), "ada-m3x8p") {
		t.Fatalf("unexpected output: %s", out.String())
	}
}

func TestCLILoginEnrolmentHeldExitsCleanly(t *testing.T) {
	until := "2026-12-17T13:00:00Z"
	var srv *httptest.Server
	srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/oauth/device_authorization":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"device_code":      "dc",
				"user_code":        "BCDF-GHJK",
				"verification_uri": srv.URL + "/device",
				"expires_in":       600,
				"interval":         1,
			})
		case "/oauth/token":
			_ = json.NewEncoder(w).Encode(map[string]string{"access_token": "6nc_held_tok", "token_type": "Bearer"})
		case "/cli/v1/devices":
			w.Header().Set("Retry-After", "300")
			w.WriteHeader(http.StatusConflict)
			_ = json.NewEncoder(w).Encode(map[string]string{"error": "enrolment_held", "until": until})
		}
	}))
	defer srv.Close()

	deps := accountDeps{
		Sleep:    func(context.Context, time.Duration) error { return nil },
		Hostname: func() (string, error) { return "box", nil },
	}
	var out, stderr bytes.Buffer
	code := runWithDeps(t.Context(), []string{"login", "--no-browser", "--state-dir", t.TempDir(), "--accounts-origin", srv.URL}, nil, &out, &stderr, sixnet.Service.CheckOwner, deps)
	if code != exitcodes.Temporary {
		t.Fatalf("exit code = %d, want %d (Temporary); stderr=%s", code, exitcodes.Temporary, stderr.String())
	}
	if !strings.Contains(stderr.String(), until) || !strings.Contains(stderr.String(), "300s") {
		t.Fatalf("stderr missing hold info: %s", stderr.String())
	}
}

func TestCLIOrgsAndDevices(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer 6nc_auth" {
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/cli/v1/me":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"account": map[string]string{"id": "a1", "email": "ada@example.com", "label": "Ada"},
				"token":   map[string]string{"id": "t1", "device_label": "laptop", "node_id": "n1"},
				"orgs": []map[string]any{
					{"id": "o1", "slug": "ada-m3x8p", "name": "Ada", "personal": true, "role": "owner", "prefix": "fd06:6e7:0:3::/64", "status": "in_force", "in_force": true},
					{"id": "o2", "slug": "acme-k7q2x", "name": "Acme", "personal": false, "role": "member", "prefix": "", "status": "taking_effect", "in_force": false},
				},
			})
		case "/cli/v1/devices":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"devices": []map[string]any{
					{
						"node_id":       "n1",
						"name":          "laptop",
						"this_device":   true,
						"first_seen_at": "2026-12-17T09:00:00Z",
						"last_seen_at":  "2026-12-17T12:00:00Z",
						"removing":      false,
						"addresses":     []map[string]string{{"org_id": "o1", "slug": "ada-m3x8p", "name": "Ada", "address": "fd06:6e7:0:3::2"}},
						"shares":        []map[string]any{{"org_id": "o2", "slug": "acme-k7q2x", "port": 22, "kind": "ssh"}},
					},
					{
						"node_id":       "n2",
						"name":          "server",
						"this_device":   false,
						"first_seen_at": "2026-12-16T09:00:00Z",
						"removing":      true,
						"addresses":     []map[string]string{{"org_id": "o1", "slug": "ada-m3x8p", "name": "Ada", "address": "fd06:6e7:0:3::3"}},
					},
					{
						"node_id":            "n3",
						"name":               "tablet",
						"first_seen_at":      "2026-06-01T09:00:00Z",
						"sign_in_expires_at": "2027-06-15T09:00:00Z",
						"expired":            false,
						"addresses":          []map[string]string{},
					},
					{
						"node_id":            "n4",
						"name":               "old-laptop",
						"first_seen_at":      "2026-01-01T09:00:00Z",
						"sign_in_expires_at": "2026-12-01T09:00:00Z",
						"expired":            true,
						"addresses":          []map[string]string{},
					},
					{
						"node_id":         "n5",
						"name":            "phone",
						"this_device":     false,
						"first_seen_at":   "2026-12-16T10:00:00Z",
						"removing":        false,
						"needs_attention": true,
						"addresses":       []map[string]string{{"org_id": "o1", "slug": "ada-m3x8p", "name": "Ada", "address": "fd06:6e7:0:3::4"}},
					},
				},
			})
		}
	}))
	defer srv.Close()

	stateDir := t.TempDir()
	authStore := &accountscli.AuthStore{Dir: stateDir}
	if err := authStore.Save(accountscli.Credentials{Origin: srv.URL, Token: "6nc_auth"}); err != nil {
		t.Fatal(err)
	}

	var out, stderr bytes.Buffer
	if code := runWithDeps(t.Context(), []string{"orgs", "--state-dir", stateDir}, nil, &out, &stderr, sixnet.Service.CheckOwner, accountDeps{}); code != 0 {
		t.Fatalf("orgs failed %d: %s", code, stderr.String())
	}
	for _, want := range []string{"Ada (personal)", "ada-m3x8p", "owner", "fd06:6e7:0:3::/64", "active", "Acme", "acme-k7q2x", "member", "taking_effect"} {
		if !strings.Contains(out.String(), want) {
			t.Fatalf("orgs output missing %q:\n%s", want, out.String())
		}
	}

	out.Reset()
	stderr.Reset()
	if code := runWithDeps(t.Context(), []string{"devices", "--state-dir", stateDir}, nil, &out, &stderr, sixnet.Service.CheckOwner, accountDeps{}); code != 0 {
		t.Fatalf("devices failed %d: %s", code, stderr.String())
	}
	for _, want := range []string{"laptop", "[this device]", "2026-12-17T12:00:00Z", "fd06:6e7:0:3::2", "acme-k7q2x:22 (ssh)", "server", "[removing]",
		"signed in until: 2027-06-15T09:00:00Z",
		"old-laptop  n4  [sign-in expired]",
		"sign-in expired: 2026-12-01T09:00:00Z; run `6net login` on it to sign in again",
		"phone", "[needs attention: 6net could not remove it]",
	} {
		if !strings.Contains(out.String(), want) {
			t.Fatalf("devices output missing %q:\n%s", want, out.String())
		}
	}
	if strings.Count(out.String(), "needs attention") != 1 {
		t.Fatalf("only the device that could not be removed needs attention:\n%s", out.String())
	}
}

func TestCLIAcceptRefusesCLIArgsAndReadsStdin(t *testing.T) {
	const secretInvite = "INVITE_SECRET_NEVER_ECHO_999"
	var receivedToken string

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost || r.URL.Path != "/cli/v1/invites/accept" {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		var body struct {
			Token string `json:"token"`
		}
		_ = json.NewDecoder(r.Body).Decode(&body)
		receivedToken = body.Token
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(map[string]any{
			"result":   "joined",
			"in_force": true,
			"org":      map[string]string{"id": "o2", "slug": "acme-k7q2x", "name": "Acme"},
		})
	}))
	defer srv.Close()

	stateDir := t.TempDir()
	authStore := &accountscli.AuthStore{Dir: stateDir}
	if err := authStore.Save(accountscli.Credentials{Origin: srv.URL, Token: "6nc_auth"}); err != nil {
		t.Fatal(err)
	}

	// 1. Refuse positional invite link / token argument WITHOUT echoing the secret.
	for _, badArgs := range [][]string{
		{"accept", "--state-dir", stateDir, "https://login.6net.io/invites#t=" + secretInvite},
		{"accept", "--state-dir", stateDir, "--", secretInvite},
		{"accept", "--state-dir", stateDir, "--token=" + secretInvite},
	} {
		var out, stderr bytes.Buffer
		code := runWithDeps(t.Context(), badArgs, nil, &out, &stderr, sixnet.Service.CheckOwner, accountDeps{})
		if code != exitcodes.Usage {
			t.Fatalf("args %v: exit = %d, want Usage (%d)", badArgs, code, exitcodes.Usage)
		}
		combined := out.String() + stderr.String()
		if strings.Contains(combined, secretInvite) {
			t.Fatalf("invite secret echoed in error for %v: %s", badArgs, combined)
		}
	}
	if receivedToken != "" {
		t.Fatal("server was called despite rejected CLI argument")
	}

	// 2. Accept invite URL via stdin.
	var out, stderr bytes.Buffer
	code := runWithDeps(t.Context(), []string{"accept", "--state-dir", stateDir}, strings.NewReader("https://login.6net.io/invites#t="+secretInvite+"\n"), &out, &stderr, sixnet.Service.CheckOwner, accountDeps{})
	if code != 0 {
		t.Fatalf("accept from stdin failed %d: %s", code, stderr.String())
	}
	if receivedToken != secretInvite {
		t.Fatalf("received token = %q, want %q", receivedToken, secretInvite)
	}
	if !strings.Contains(out.String(), "Joined Acme (acme-k7q2x).") {
		t.Fatalf("unexpected accept output: %q", out.String())
	}
	if strings.Contains(out.String()+stderr.String(), secretInvite) {
		t.Fatal("invite token leaked into output")
	}
}

// Whoever joins is told what becomes of their devices: at a terminal before they
// paste the link, and once they have joined. A member already is told nothing of
// it, since nothing changed.
func TestAcceptSaysWhatBecomesOfThePersonsDevices(t *testing.T) {
	const before = "All your devices join the organization with you, except any you keep out of it or that it has taken out.\n" +
		"To leave one out first, open the invite link in a browser instead.\n" +
		"Paste invite link or token: "
	const after = "All your devices come in with you, except any you keep out of Acme or that Acme has taken out. If its owners let devices in themselves, each of yours waits for that.\n" +
		"You can keep a device out later, on the device's own page at "
	for name, c := range map[string]struct {
		result            string
		inForce, terminal bool
		want              string
		says              bool
	}{
		"joined, at a terminal":     {"joined", true, true, "Joined Acme (acme-k7q2x).\n", true},
		"joined, from a pipe":       {"joined", true, false, "Joined Acme (acme-k7q2x).\n", true},
		"joined, not in force yet":  {"joined", false, false, "Joined Acme (acme-k7q2x) (taking effect).\n", true},
		"a member, at a terminal":   {"already_member", true, true, "Already a member of Acme (acme-k7q2x).\n", false},
		"a member, and from a pipe": {"already_member", true, false, "Already a member of Acme (acme-k7q2x).\n", false},
	} {
		t.Run(name, func(t *testing.T) {
			var stderr bytes.Buffer
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				_ = json.NewEncoder(w).Encode(map[string]any{
					"result": c.result, "in_force": c.inForce,
					"org": map[string]string{"id": "o2", "slug": "acme-k7q2x", "name": "Acme"},
				})
			}))
			defer srv.Close()
			stateDir := t.TempDir()
			if err := (&accountscli.AuthStore{Dir: stateDir}).Save(accountscli.Credentials{Origin: srv.URL, Token: "6nc_auth"}); err != nil {
				t.Fatal(err)
			}

			prompt, want := "", c.want
			if c.terminal {
				prompt = before
			}
			if c.says {
				want += after + srv.URL + "\n"
			}
			// What was said before the link is read is what the person had seen.
			seen := ""
			link := readerFunc(func(p []byte) (int, error) {
				seen = stderr.String()
				return copy(p, "https://login.6net.io/invites#t=6ni_invite\n"), io.EOF
			})
			var out bytes.Buffer
			err := cmdAccept(t.Context(), sixnet.ProductConfig{StateDir: stateDir}, "", link, &out, &stderr,
				accountDeps{IsTerminal: func(io.Reader) bool { return c.terminal }})
			if err != nil {
				t.Fatal(err)
			}
			if seen != prompt || stderr.String() != prompt {
				t.Errorf("before the link was pasted the person was told %q, and in all %q, want %q", seen, stderr.String(), prompt)
			}
			if out.String() != want {
				t.Errorf("the person was told %q, want %q", out.String(), want)
			}
		})
	}
}

// Whoever joins is told how each of their devices stands, where the accounts
// service says it: one line each, in its order. Where it does not say, the
// person is told what holds for all of them.
func TestAcceptSaysHowEachDeviceStands(t *testing.T) {
	type object = map[string]any
	const (
		list = "Your devices, as they stand now. One that joined 6net only a moment ago may not be listed.\n"
		all  = "All your devices come in with you, except any you keep out of Acme or that Acme has taken out. If its owners let devices in themselves, each of yours waits for that.\n"
	)
	one := func(state any) []object {
		return []object{{"node_id": "n1", "name": "laptop", "this_device": false, "state": state}}
	}
	for name, c := range map[string]struct {
		answer object
		want   string
	}{
		"kept out":  {object{"devices": one("kept_out")}, list + "  laptop: you keep it out of Acme.\n"},
		"expired":   {object{"devices": one("expired")}, list + "  laptop: its sign-in has expired. Sign in on it again.\n"},
		"in":        {object{"devices": one("in")}, list + "  laptop: it is in Acme.\n"},
		"taken out": {object{"devices": one("taken_out")}, list + "  laptop: an owner of Acme took it out. It stays out until an owner lets it in.\n"},
		"waiting":   {object{"devices": one("waiting")}, list + "  laptop: it waits for an owner of Acme to let it in.\n"},
		"not yet": {object{"devices": one("not_yet")},
			list + "  laptop: it is not in Acme yet. It has not finished joining 6net, or its place there is still being made.\n"},
		"unknown":                   {object{"devices": one("unknown")}, list + "  laptop: 6net could not tell how it stands in Acme.\n"},
		"a word of a later service": {object{"devices": one("resting")}, list + "  laptop: 6net could not tell how it stands in Acme.\n"},
		"no word":                   {object{"devices": []object{{"node_id": "n1", "name": "laptop"}}}, list + "  laptop: 6net could not tell how it stands in Acme.\n"},
		"several, one of them this one, one with no name, and one that would write to the terminal": {
			object{"devices": []object{
				{"node_id": "n9", "name": "phone", "this_device": false, "state": "waiting"},
				{"node_id": "n2", "name": nil, "this_device": false, "state": "in"},
				{"node_id": "n1", "name": "laptop", "this_device": true, "state": "in"},
				{"node_id": "n3", "name": "a\x1b[2Jb\nc", "this_device": false, "state": "kept_out"},
			}},
			list + "  phone: it waits for an owner of Acme to let it in.\n" +
				"  n2: it is in Acme.\n" +
				"  laptop (this device): it is in Acme.\n" +
				"  a\uFFFD[2Jb\uFFFDc: you keep it out of Acme.\n",
		},
		"two with one name, and a third with another": {
			object{"devices": []object{
				{"node_id": "n1", "name": "laptop", "this_device": true, "state": "in"},
				{"node_id": "n2", "name": "phone", "this_device": false, "state": "in"},
				{"node_id": "n3\x1b", "name": "laptop", "this_device": false, "state": "waiting"},
			}},
			list + "  laptop (id n1, this device): it is in Acme.\n" +
				"  phone: it is in Acme.\n" +
				"  laptop (id n3\uFFFD): it waits for an owner of Acme to let it in.\n",
		},
		"two with no name": {
			object{"devices": []object{
				{"node_id": "n1", "name": nil, "this_device": true, "state": "in"},
				{"node_id": "n2", "name": nil, "this_device": false, "state": "in"},
			}},
			list + "  n1 (this device): it is in Acme.\n  n2: it is in Acme.\n",
		},
		"not in force yet": {
			object{"in_force": false, "devices": []object{
				{"node_id": "n1", "name": "laptop", "this_device": true, "state": "unknown"},
				{"node_id": "n2", "name": "phone", "this_device": false, "state": "kept_out"},
			}},
			list + "  laptop (this device): 6net could not tell how it stands in Acme.\n  phone: you keep it out of Acme.\n",
		},
		"no devices":                 {object{"devices": []object{}}, "6net knows of no devices of yours.\n"},
		"an older service":           {object{}, all},
		"no list":                    {object{"devices": nil}, all},
		"a list that cannot be read": {object{"devices": one(7)}, all},
		"something else":             {object{"devices": "none"}, all},
		"a member already":           {object{"result": "already_member", "devices": one("in")}, ""},
	} {
		t.Run(name, func(t *testing.T) {
			answer := object{"result": "joined", "in_force": true, "org": object{"id": "o2", "slug": "acme-k7q2x", "name": "Acme"}}
			maps.Copy(answer, c.answer)
			var asked object
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				_ = json.NewDecoder(r.Body).Decode(&asked)
				_ = json.NewEncoder(w).Encode(answer)
			}))
			defer srv.Close()
			stateDir := t.TempDir()
			if err := (&accountscli.AuthStore{Dir: stateDir}).Save(accountscli.Credentials{Origin: srv.URL, Token: "6nc_auth"}); err != nil {
				t.Fatal(err)
			}
			want := "Joined Acme (acme-k7q2x).\n"
			switch {
			case answer["result"] == "already_member":
				want = "Already a member of Acme (acme-k7q2x).\n"
			case answer["in_force"] == false:
				want = "Joined Acme (acme-k7q2x) (taking effect).\n"
			}
			if want += c.want; c.want != "" {
				want += "You can keep a device out later, on the device's own page at " + srv.URL + "\n"
			}
			var out, stderr bytes.Buffer
			if code := runWithDeps(t.Context(), []string{"accept", "--state-dir", stateDir}, strings.NewReader("6ni_invite\n"), &out, &stderr, sixnet.Service.CheckOwner, accountDeps{}); code != 0 {
				t.Fatalf("exit %d: %s", code, stderr.String())
			}
			if out.String() != want || stderr.String() != "" {
				t.Errorf("the person was told %q, and %q as an error, want %q", out.String(), stderr.String(), want)
			}
			if len(asked) != 2 || asked["token"] != "6ni_invite" || asked["with_devices"] != true {
				t.Errorf("the service was asked %v, want the token and with_devices", asked)
			}
		})
	}
}

type readerFunc func([]byte) (int, error)

func (f readerFunc) Read(p []byte) (int, error) { return f(p) }

func TestCLIShareAndUnshareExactMessagesAndValidation(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch r.Method + " " + r.URL.Path {
		case "PUT /cli/v1/device/shares":
			var body struct {
				Org  string `json:"org"`
				Port int    `json:"port"`
				Kind string `json:"kind"`
			}
			_ = json.NewDecoder(r.Body).Decode(&body)
			_ = json.NewEncoder(w).Encode(map[string]any{
				"org":            map[string]string{"id": "o2", "slug": body.Org, "name": "Acme"},
				"node_id":        "n1",
				"port":           body.Port,
				"kind":           body.Kind,
				"gateway_access": body.Kind == "api",
				"in_force":       true,
			})
		case "DELETE /cli/v1/device/shares":
			var body struct {
				Org  string `json:"org"`
				Port int    `json:"port"`
			}
			_ = json.NewDecoder(r.Body).Decode(&body)
			_ = json.NewEncoder(w).Encode(map[string]any{
				"org":      map[string]string{"id": "o2", "slug": body.Org, "name": "Acme"},
				"node_id":  "n1",
				"port":     body.Port,
				"in_force": true,
			})
		}
	}))
	defer srv.Close()

	stateDir := t.TempDir()
	authStore := &accountscli.AuthStore{Dir: stateDir}
	if err := authStore.Save(accountscli.Credentials{Origin: srv.URL, Token: "6nc_auth"}); err != nil {
		t.Fatal(err)
	}

	// Exact Section 4 messages for ssh, desk, and api (both positional-first and flags-first).
	cases := []struct {
		args []string
		want string
	}{
		{
			args: []string{"share", "22", "--org", "acme-k7q2x", "--kind", "ssh", "--state-dir", stateDir},
			want: "Port 22 is open to your other devices in Acme. Acme's other members and 6net's gateway cannot reach it.\n",
		},
		{
			args: []string{"share", "--state-dir", stateDir, "--org", "acme-k7q2x", "--kind", "desk", "3389"},
			want: "Port 3389 is open to your other devices in Acme. Acme's other members and 6net's gateway cannot reach it.\n",
		},
		{
			args: []string{"share", "8080", "--org", "acme-k7q2x", "--kind", "api", "--state-dir", stateDir},
			want: "Port 8080 is open to your other devices in Acme, and to 6net's gateway. Acme's other members cannot reach it.\n",
		},
		{
			args: []string{"unshare", "22", "--org", "acme-k7q2x", "--state-dir", stateDir},
			want: "Port 22 is no longer shared in Acme.\n",
		},
	}
	for _, tc := range cases {
		var out, stderr bytes.Buffer
		code := runWithDeps(t.Context(), tc.args, nil, &out, &stderr, sixnet.Service.CheckOwner, accountDeps{})
		if code != 0 {
			t.Fatalf("args %v failed %d: %s", tc.args, code, stderr.String())
		}
		if out.String() != tc.want {
			t.Fatalf("args %v:\ngot:  %q\nwant: %q", tc.args, out.String(), tc.want)
		}
	}

	// Validation refusals: missing --org, --org all, missing/bad --kind, bad port.
	badCases := [][]string{
		{"share", "22", "--kind", "ssh", "--state-dir", stateDir},
		{"share", "22", "--org", "all", "--kind", "ssh", "--state-dir", stateDir},
		{"share", "22", "--org", "acme-k7q2x", "--state-dir", stateDir},
		{"share", "22", "--org", "acme-k7q2x", "--kind", "http", "--state-dir", stateDir},
		{"share", "0", "--org", "acme-k7q2x", "--kind", "ssh", "--state-dir", stateDir},
		{"share", "70000", "--org", "acme-k7q2x", "--kind", "ssh", "--state-dir", stateDir},
		{"unshare", "22", "--state-dir", stateDir},
		{"unshare", "22", "--org", "all", "--state-dir", stateDir},
	}
	for _, args := range badCases {
		var out, stderr bytes.Buffer
		if code := runWithDeps(t.Context(), args, nil, &out, &stderr, sixnet.Service.CheckOwner, accountDeps{}); code != exitcodes.Usage {
			t.Fatalf("expected Usage exit for %v, got %d (stderr=%s)", args, code, stderr.String())
		}
	}
}

// Where the accounts service could not find out what it has to know first, the
// person is told what that leaves, and to run the command again. Any other
// answer is not worded so.
func TestShareAndUnshareSayWhatAnAnswerToAskAgainLeaves(t *testing.T) {
	const again = "(accounts service answered 503 retry)\nRun the same command again in a moment\n"
	share, unshare := []string{"share", "22", "--kind", "ssh"}, []string{"unshare", "22"}
	for name, c := range map[string]struct {
		args   []string
		status int
		code   string
		want   string
	}{
		"share": {share, 503, "retry",
			"6net: could not share port 22 in acme-k7q2x: 6net could not find out whether this device has an address there, and changed nothing " + again},
		"unshare": {unshare, 503, "retry",
			"6net: port 22 may still be open in acme-k7q2x: 6net could not find out what is open there, and changed nothing " + again},
		"share, not ready":             {share, 503, "not_ready", "6net: accounts service answered 503 not_ready\n"},
		"unshare, not ready":           {unshare, 503, "not_ready", "6net: accounts service answered 503 not_ready\n"},
		"unshare, with another status": {unshare, 502, "retry", "6net: accounts service answered 502 retry\n"},
	} {
		t.Run(name, func(t *testing.T) {
			asked := 0
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				asked++
				w.Header().Set("Retry-After", "2")
				w.WriteHeader(c.status)
				_ = json.NewEncoder(w).Encode(map[string]string{"error": c.code})
			}))
			defer srv.Close()
			stateDir := t.TempDir()
			if err := (&accountscli.AuthStore{Dir: stateDir}).Save(accountscli.Credentials{Origin: srv.URL, Token: "6nc_auth"}); err != nil {
				t.Fatal(err)
			}
			var out, stderr bytes.Buffer
			args := append(slices.Clone(c.args), "--org", "acme-k7q2x", "--state-dir", stateDir)
			code := runWithDeps(t.Context(), args, nil, &out, &stderr, sixnet.Service.CheckOwner, accountDeps{})
			if code == 0 || out.Len() > 0 || stderr.String() != c.want {
				t.Errorf("exit %d, said %q and %q, want an error alone, %q", code, out.String(), stderr.String(), c.want)
			}
			if asked != 1 {
				t.Errorf("the service was asked %d times, want once", asked)
			}
		})
	}
}

func TestCLILogoutSafetyContract(t *testing.T) {
	t.Run("retains credentials and node state if server fails", func(t *testing.T) {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.WriteHeader(http.StatusInternalServerError)
		}))
		defer srv.Close()

		stateDir := t.TempDir()
		authStore := &accountscli.AuthStore{Dir: stateDir}
		nodeStore := &state.Store{Dir: stateDir}
		if err := authStore.Save(accountscli.Credentials{Origin: srv.URL, Token: "6nc_keep", NodeID: "n1"}); err != nil {
			t.Fatal(err)
		}
		if err := nodeStore.SaveNode(state.Node{NodeID: "n1", NodeCredential: "node_cred"}); err != nil {
			t.Fatal(err)
		}
		if err := os.MkdirAll(filepath.Join(stateDir, state.TSNetDir), 0o700); err != nil {
			t.Fatal(err)
		}

		var out, stderr bytes.Buffer
		code := runWithDeps(t.Context(), []string{"logout", "--state-dir", stateDir}, nil, &out, &stderr, sixnet.Service.CheckOwner, accountDeps{})
		if code == 0 {
			t.Fatal("expected non-zero exit when server fails")
		}
		// Both auth.json and node.json + tailscale/ MUST still exist!
		if _, err := authStore.Load(); err != nil {
			t.Fatalf("auth credentials were deleted despite server error: %v", err)
		}
		if _, err := nodeStore.LoadNode(); err != nil {
			t.Fatalf("node identity was deleted despite server error: %v", err)
		}
		if _, err := os.Stat(filepath.Join(stateDir, state.TSNetDir)); err != nil {
			t.Fatalf("tsnet state was deleted despite server error: %v", err)
		}
	})

	t.Run("joined device calls DELETE /cli/v1/device and clears everything after confirmation", func(t *testing.T) {
		var method, path string
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			method, path = r.Method, r.URL.Path
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(map[string]any{"removed": "n1", "in_force": true})
		}))
		defer srv.Close()

		stateDir := t.TempDir()
		authStore := &accountscli.AuthStore{Dir: stateDir}
		nodeStore := &state.Store{Dir: stateDir}
		if err := authStore.Save(accountscli.Credentials{Origin: srv.URL, Token: "6nc_del", NodeID: "n1"}); err != nil {
			t.Fatal(err)
		}
		if err := nodeStore.SaveNode(state.Node{NodeID: "n1", NodeCredential: "node_cred"}); err != nil {
			t.Fatal(err)
		}
		// `6net login` made this identity, which is what lets logout delete it.
		if err := nodeStore.StartClaims("n1", state.Claim{Via: state.ViaLogin}); err != nil {
			t.Fatal(err)
		}
		if err := os.MkdirAll(filepath.Join(stateDir, state.TSNetDir), 0o700); err != nil {
			t.Fatal(err)
		}

		var out, stderr bytes.Buffer
		code := runWithDeps(t.Context(), []string{"logout", "--state-dir", stateDir}, nil, &out, &stderr, sixnet.Service.CheckOwner, accountDeps{})
		if code != 0 {
			t.Fatalf("logout failed %d: %s", code, stderr.String())
		}
		if method != http.MethodDelete || path != "/cli/v1/device" {
			t.Fatalf("called %s %s, want DELETE /cli/v1/device", method, path)
		}
		if _, err := authStore.Load(); !errors.Is(err, accountscli.ErrNotLoggedIn) {
			t.Fatalf("auth still present: %v", err)
		}
		if nodeStore.HoldsMachine() {
			t.Fatal("node state still present after confirmed logout")
		}
	})

	t.Run("unbound token calls DELETE /cli/v1/token and clears auth", func(t *testing.T) {
		var method, path string
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			method, path = r.Method, r.URL.Path
			w.WriteHeader(http.StatusNoContent)
		}))
		defer srv.Close()

		stateDir := t.TempDir()
		authStore := &accountscli.AuthStore{Dir: stateDir}
		if err := authStore.Save(accountscli.Credentials{Origin: srv.URL, Token: "6nc_unbound"}); err != nil {
			t.Fatal(err)
		}

		var out, stderr bytes.Buffer
		code := runWithDeps(t.Context(), []string{"logout", "--state-dir", stateDir}, nil, &out, &stderr, sixnet.Service.CheckOwner, accountDeps{})
		if code != 0 {
			t.Fatalf("unbound logout failed %d: %s", code, stderr.String())
		}
		if method != http.MethodDelete || path != "/cli/v1/token" {
			t.Fatalf("called %s %s, want DELETE /cli/v1/token", method, path)
		}
		if _, err := authStore.Load(); !errors.Is(err, accountscli.ErrNotLoggedIn) {
			t.Fatalf("auth still present: %v", err)
		}
	})

	t.Run("B1 path A: foreign node.json with unbound token keeps node and tailscale on removed null", func(t *testing.T) {
		var method, path string
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			method, path = r.Method, r.URL.Path
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(map[string]any{"removed": nil, "in_force": true})
		}))
		defer srv.Close()

		stateDir := t.TempDir()
		authStore := &accountscli.AuthStore{Dir: stateDir}
		nodeStore := &state.Store{Dir: stateDir}
		if err := authStore.Save(accountscli.Credentials{Origin: srv.URL, Token: "6nc_foreign_unbound"}); err != nil {
			t.Fatal(err)
		}
		if err := nodeStore.SaveNode(state.Node{NodeID: "foreign-node-1", NodeCredential: "foreign_cred"}); err != nil {
			t.Fatal(err)
		}
		tsSentinel := filepath.Join(stateDir, state.TSNetDir, "tailscaled.state")
		if err := os.MkdirAll(filepath.Dir(tsSentinel), 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(tsSentinel, []byte("keep-me"), 0o600); err != nil {
			t.Fatal(err)
		}

		uninstallCalled := false
		deps := accountDeps{
			ServiceInstalled: func(sixnet.Service) bool { return true },
			// The installed service is this state directory's, and root is asking.
			ServiceSupervises: func(sixnet.Service) (bool, error) { return true, nil },
			Euid:              func() int { return 0 },
			UninstallService: func(context.Context, sixnet.Service) error {
				uninstallCalled = true
				return nil
			},
		}

		var out, stderr bytes.Buffer
		code := runWithDeps(t.Context(), []string{"logout", "--state-dir", stateDir}, nil, &out, &stderr, sixnet.Service.CheckOwner, deps)
		if code != 0 {
			t.Fatalf("logout failed %d: %s", code, stderr.String())
		}
		if method != http.MethodDelete || path != "/cli/v1/device" {
			t.Fatalf("called %s %s, want DELETE /cli/v1/device", method, path)
		}
		if uninstallCalled {
			t.Fatal("svc.Uninstall must NOT be called when server returned removed: null")
		}
		if _, err := authStore.Load(); !errors.Is(err, accountscli.ErrNotLoggedIn) {
			t.Fatalf("CLI token should be cleared, got: %v", err)
		}
		gotNode, err := nodeStore.LoadNode()
		if err != nil || gotNode.NodeID != "foreign-node-1" {
			t.Fatalf("foreign node.json must survive, got (%+v, %v)", gotNode, err)
		}
		if _, err := os.Stat(tsSentinel); err != nil {
			t.Fatalf("tailscale/ state must survive: %v", err)
		}
		if strings.Contains(out.String(), "This device has been removed") {
			t.Fatalf("misleading removal message: %q", out.String())
		}
		if !strings.Contains(out.String(), "was not removed") {
			t.Fatalf("expected message stating device was not removed, got: %q", out.String())
		}
	})

	t.Run("B1 path B: failed bind after Join+Exchange then logout keeps node.json and tailscale intact", func(t *testing.T) {
		caPEM := testCA(t)
		now := time.Date(2026, 12, 17, 12, 0, 0, 0, time.UTC)
		const joinedNodeID = "01950000-0000-7000-8000-0000000000bb"

		var srv *httptest.Server
		srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Content-Type", "application/json")
			switch r.Method + " " + r.URL.Path {
			case "POST /oauth/device_authorization":
				_ = json.NewEncoder(w).Encode(map[string]any{
					"device_code":      "dc_bindfail",
					"user_code":        "BCDF-GHJK",
					"verification_uri": srv.URL + "/device",
					"expires_in":       600,
					"interval":         1,
				})
			case "POST /oauth/token":
				_ = json.NewEncoder(w).Encode(map[string]string{"access_token": "6nc_bindfail_tok", "token_type": "Bearer"})
			case "POST /cli/v1/devices":
				w.WriteHeader(http.StatusCreated)
				_ = json.NewEncoder(w).Encode(map[string]any{
					"version": 1,
					"enrollment": map[string]any{
						"enrollment_id": "enr-bf",
						"preauth_key":   "pk-bf",
						"nonce":         "nn-bf",
						"head_url":      "https://head.example",
						"expires_at":    now.Add(10 * time.Minute).Format(time.RFC3339),
						"gateway_addr":  "fd06:6e7:0:1::1",
						"gateway_port":  443,
						"gateway_ca":    caPEM,
					},
					"networks": []any{},
				})
			case "PUT /cli/v1/device":
				w.WriteHeader(http.StatusInternalServerError)
			case "DELETE /cli/v1/device":
				// Token was never bound on the server, so DELETE ends token only and returns removed: null.
				_ = json.NewEncoder(w).Encode(map[string]any{"removed": nil, "in_force": true})
			default:
				t.Errorf("unexpected %s %s", r.Method, r.URL.Path)
				w.WriteHeader(http.StatusNotFound)
			}
		}))
		defer srv.Close()

		stateDir := t.TempDir()
		tsSentinel := filepath.Join(stateDir, state.TSNetDir, "tsnet.state")
		loginDeps := accountDeps{
			Now:   func() time.Time { return now },
			Sleep: func(context.Context, time.Duration) error { return nil },
			JoinAndExchange: func(_ context.Context, env enroll.Env, store *state.Store) (state.Node, error) {
				if err := os.MkdirAll(filepath.Dir(tsSentinel), 0o700); err != nil {
					return state.Node{}, err
				}
				if err := os.WriteFile(tsSentinel, []byte("tsnet-key"), 0o600); err != nil {
					return state.Node{}, err
				}
				node := state.Node{
					NodeID:         joinedNodeID,
					NodeCredential: "cred-bf",
					LastRevision:   state.NoRevision,
					HeadURL:        env.HeadURL,
					Hostname:       env.Hostname,
				}
				if err := store.SaveNode(node); err != nil {
					return state.Node{}, err
				}
				return node, nil
			},
			Hostname: func() (string, error) { return "box", nil },
		}

		var out, stderr bytes.Buffer
		if code := runWithDeps(t.Context(), []string{"login", "--no-browser", "--state-dir", stateDir, "--accounts-origin", srv.URL}, nil, &out, &stderr, sixnet.Service.CheckOwner, loginDeps); code == 0 {
			t.Fatal("expected login to fail when PUT /cli/v1/device fails")
		}

		uninstallCalled := false
		logoutDeps := accountDeps{
			ServiceInstalled: func(sixnet.Service) bool { return true },
			// The installed service is this state directory's, and root is asking.
			ServiceSupervises: func(sixnet.Service) (bool, error) { return true, nil },
			Euid:              func() int { return 0 },
			UninstallService: func(context.Context, sixnet.Service) error {
				uninstallCalled = true
				return nil
			},
		}
		out.Reset()
		stderr.Reset()
		if code := runWithDeps(t.Context(), []string{"logout", "--state-dir", stateDir}, nil, &out, &stderr, sixnet.Service.CheckOwner, logoutDeps); code != 0 {
			t.Fatalf("logout failed %d: %s", code, stderr.String())
		}
		if uninstallCalled {
			t.Fatal("svc.Uninstall must not run when bind failed and server returned removed: null")
		}
		authStore := &accountscli.AuthStore{Dir: stateDir}
		nodeStore := &state.Store{Dir: stateDir}
		if _, err := authStore.Load(); !errors.Is(err, accountscli.ErrNotLoggedIn) {
			t.Fatalf("CLI token should be cleared, got: %v", err)
		}
		gotNode, err := nodeStore.LoadNode()
		if err != nil || gotNode.NodeID != joinedNodeID {
			t.Fatalf("node.json must remain intact after unbound logout, got (%+v, %v)", gotNode, err)
		}
		if _, err := os.Stat(tsSentinel); err != nil {
			t.Fatalf("tailscale/ state must remain intact: %v", err)
		}
	})

	t.Run("B1 mismatched removed node ID keeps local node.json and does not uninstall service", func(t *testing.T) {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(map[string]any{"removed": "different-node-id", "in_force": true})
		}))
		defer srv.Close()

		stateDir := t.TempDir()
		authStore := &accountscli.AuthStore{Dir: stateDir}
		nodeStore := &state.Store{Dir: stateDir}
		if err := authStore.Save(accountscli.Credentials{Origin: srv.URL, Token: "6nc_mis", NodeID: "different-node-id"}); err != nil {
			t.Fatal(err)
		}
		if err := nodeStore.SaveNode(state.Node{NodeID: "local-node-id", NodeCredential: "local_cred"}); err != nil {
			t.Fatal(err)
		}
		if err := os.MkdirAll(filepath.Join(stateDir, state.TSNetDir), 0o700); err != nil {
			t.Fatal(err)
		}

		uninstallCalled := false
		deps := accountDeps{
			ServiceInstalled: func(sixnet.Service) bool { return true },
			// The installed service is this state directory's, and root is asking.
			ServiceSupervises: func(sixnet.Service) (bool, error) { return true, nil },
			Euid:              func() int { return 0 },
			UninstallService: func(context.Context, sixnet.Service) error {
				uninstallCalled = true
				return nil
			},
		}
		var out, stderr bytes.Buffer
		if code := runWithDeps(t.Context(), []string{"logout", "--state-dir", stateDir}, nil, &out, &stderr, sixnet.Service.CheckOwner, deps); code != 0 {
			t.Fatalf("logout failed %d: %s", code, stderr.String())
		}
		if uninstallCalled {
			t.Fatal("svc.Uninstall must not run when removed node ID does not match local node.json")
		}
		if _, err := authStore.Load(); !errors.Is(err, accountscli.ErrNotLoggedIn) {
			t.Fatalf("CLI token should be cleared, got: %v", err)
		}
		if got, err := nodeStore.LoadNode(); err != nil || got.NodeID != "local-node-id" {
			t.Fatalf("local node.json must remain intact, got (%+v, %v)", got, err)
		}
		if _, err := os.Stat(filepath.Join(stateDir, state.TSNetDir)); err != nil {
			t.Fatalf("tailscale/ must remain intact: %v", err)
		}
	})
}

func TestCLILogoutServiceUninstallOrdering(t *testing.T) {
	t.Run("does not uninstall when no saved login exists", func(t *testing.T) {
		for _, withStandaloneNode := range []bool{false, true} {
			stateDir := t.TempDir()
			if withStandaloneNode {
				nodeStore := &state.Store{Dir: stateDir}
				if err := nodeStore.SaveNode(state.Node{NodeID: "standalone-1", NodeCredential: "cred"}); err != nil {
					t.Fatal(err)
				}
			}
			uninstallCalled := false
			deps := accountDeps{
				ServiceInstalled: func(sixnet.Service) bool { return true },
				// The installed service is this state directory's, and root is asking.
				ServiceSupervises: func(sixnet.Service) (bool, error) { return true, nil },
				Euid:              func() int { return 0 },
				UninstallService: func(context.Context, sixnet.Service) error {
					uninstallCalled = true
					return nil
				},
			}
			var out, stderr bytes.Buffer
			code := runWithDeps(t.Context(), []string{"logout", "--state-dir", stateDir}, nil, &out, &stderr, sixnet.Service.CheckOwner, deps)
			if withStandaloneNode && code == 0 {
				t.Fatal("expected non-zero exit when standalone node exists without account login")
			}
			if !withStandaloneNode && code != 0 {
				t.Fatalf("expected 0 when already logged out, got %d: %s", code, stderr.String())
			}
			if uninstallCalled {
				t.Fatalf("svc.Uninstall was called with no saved login (standalone=%v)", withStandaloneNode)
			}
		}
	})

	t.Run("does not uninstall when --accounts-origin is invalid or mismatches saved origin", func(t *testing.T) {
		serverHit := false
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			serverHit = true
			w.WriteHeader(http.StatusOK)
		}))
		defer srv.Close()

		stateDir := t.TempDir()
		authStore := &accountscli.AuthStore{Dir: stateDir}
		if err := authStore.Save(accountscli.Credentials{Origin: srv.URL, Token: "6nc_tok", NodeID: "n1"}); err != nil {
			t.Fatal(err)
		}
		nodeStore := &state.Store{Dir: stateDir}
		if err := nodeStore.SaveNode(state.Node{NodeID: "n1", NodeCredential: "cred"}); err != nil {
			t.Fatal(err)
		}

		for _, badOrigin := range []string{"http://not-loopback.example", "https://wrong-origin.example"} {
			uninstallCalled := false
			deps := accountDeps{
				ServiceInstalled: func(sixnet.Service) bool { return true },
				// The installed service is this state directory's, and root is asking.
				ServiceSupervises: func(sixnet.Service) (bool, error) { return true, nil },
				Euid:              func() int { return 0 },
				UninstallService: func(context.Context, sixnet.Service) error {
					uninstallCalled = true
					return nil
				},
			}
			var out, stderr bytes.Buffer
			code := runWithDeps(t.Context(), []string{"logout", "--state-dir", stateDir, "--accounts-origin", badOrigin}, nil, &out, &stderr, sixnet.Service.CheckOwner, deps)
			if code != exitcodes.Usage {
				t.Fatalf("origin %q: exit = %d, want Usage (%d); stderr=%s", badOrigin, code, exitcodes.Usage, stderr.String())
			}
			if uninstallCalled {
				t.Fatalf("origin %q: svc.Uninstall was called despite invalid/mismatched origin", badOrigin)
			}
			if serverHit {
				t.Fatalf("origin %q: server was contacted despite invalid/mismatched origin", badOrigin)
			}
		}
	})

	t.Run("does not uninstall when server DELETE fails (500 or 401)", func(t *testing.T) {
		for _, status := range []int{http.StatusInternalServerError, http.StatusUnauthorized} {
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				w.Header().Set("Content-Type", "application/json")
				w.WriteHeader(status)
				if status == http.StatusUnauthorized {
					_ = json.NewEncoder(w).Encode(map[string]string{"error": "unauthorized"})
				}
			}))
			stateDir := t.TempDir()
			authStore := &accountscli.AuthStore{Dir: stateDir}
			nodeStore := &state.Store{Dir: stateDir}
			if err := authStore.Save(accountscli.Credentials{Origin: srv.URL, Token: "6nc_fail", NodeID: "n1"}); err != nil {
				t.Fatal(err)
			}
			if err := nodeStore.SaveNode(state.Node{NodeID: "n1", NodeCredential: "cred"}); err != nil {
				t.Fatal(err)
			}

			uninstallCalled := false
			deps := accountDeps{
				ServiceInstalled: func(sixnet.Service) bool { return true },
				// The installed service is this state directory's, and root is asking.
				ServiceSupervises: func(sixnet.Service) (bool, error) { return true, nil },
				Euid:              func() int { return 0 },
				UninstallService: func(context.Context, sixnet.Service) error {
					uninstallCalled = true
					return nil
				},
			}
			var out, stderr bytes.Buffer
			code := runWithDeps(t.Context(), []string{"logout", "--state-dir", stateDir}, nil, &out, &stderr, sixnet.Service.CheckOwner, deps)
			srv.Close()
			if code == 0 {
				t.Fatalf("status %d: expected non-zero exit", status)
			}
			if uninstallCalled {
				t.Fatalf("status %d: svc.Uninstall must not be called when server DELETE fails", status)
			}
		}
	})

	t.Run("does not uninstall when ending an unbound token with no local node", func(t *testing.T) {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.Method != http.MethodDelete || r.URL.Path != "/cli/v1/token" {
				t.Errorf("unexpected %s %s", r.Method, r.URL.Path)
			}
			w.WriteHeader(http.StatusNoContent)
		}))
		defer srv.Close()

		stateDir := t.TempDir()
		authStore := &accountscli.AuthStore{Dir: stateDir}
		if err := authStore.Save(accountscli.Credentials{Origin: srv.URL, Token: "6nc_only_tok"}); err != nil {
			t.Fatal(err)
		}

		uninstallCalled := false
		deps := accountDeps{
			ServiceInstalled: func(sixnet.Service) bool { return true },
			// The installed service is this state directory's, and root is asking.
			ServiceSupervises: func(sixnet.Service) (bool, error) { return true, nil },
			Euid:              func() int { return 0 },
			UninstallService: func(context.Context, sixnet.Service) error {
				uninstallCalled = true
				return nil
			},
		}
		var out, stderr bytes.Buffer
		if code := runWithDeps(t.Context(), []string{"logout", "--state-dir", stateDir}, nil, &out, &stderr, sixnet.Service.CheckOwner, deps); code != 0 {
			t.Fatalf("logout failed %d: %s", code, stderr.String())
		}
		if uninstallCalled {
			t.Fatal("svc.Uninstall must not be called for unbound token logout")
		}
	})

	t.Run("uninstalls strictly AFTER DELETE /cli/v1/device confirms matching local node ID", func(t *testing.T) {
		stateDir := t.TempDir()
		authStore := &accountscli.AuthStore{Dir: stateDir}
		nodeStore := &state.Store{Dir: stateDir}
		if err := authStore.Save(accountscli.Credentials{Origin: "https://placeholder.example", Token: "6nc_del", NodeID: "n1"}); err != nil {
			t.Fatal(err)
		}
		if err := nodeStore.SaveNode(state.Node{NodeID: "n1", NodeCredential: "node_cred"}); err != nil {
			t.Fatal(err)
		}
		if err := os.MkdirAll(filepath.Join(stateDir, state.TSNetDir), 0o700); err != nil {
			t.Fatal(err)
		}

		// Hold an exclusive flock simulating a running daemon; UninstallService
		// releases it, proving logout contacts the server and uninstalls BEFORE
		// acquiring exclusiveStateDir.
		daemonLock := running(t, stateDir)

		var mu sync.Mutex
		var events []string
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			mu.Lock()
			events = append(events, "server:"+r.Method+" "+r.URL.Path)
			mu.Unlock()
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(map[string]any{"removed": "n1", "in_force": true})
		}))
		defer srv.Close()

		if err := authStore.Save(accountscli.Credentials{Origin: srv.URL, Token: "6nc_del", NodeID: "n1"}); err != nil {
			t.Fatal(err)
		}
		// `6net login` made this identity, which is what lets logout delete it.
		if err := nodeStore.StartClaims("n1", state.Claim{Via: state.ViaLogin}); err != nil {
			t.Fatal(err)
		}

		deps := accountDeps{
			ServiceInstalled: func(sixnet.Service) bool { return true },
			// The installed service is this state directory's, and root is asking.
			ServiceSupervises: func(sixnet.Service) (bool, error) { return true, nil },
			Euid:              func() int { return 0 },
			UninstallService: func(context.Context, sixnet.Service) error {
				mu.Lock()
				events = append(events, "svc:uninstall")
				mu.Unlock()
				// Node state must still exist when UninstallService runs (cleanup happens after).
				if _, err := nodeStore.LoadNode(); err != nil {
					t.Errorf("node.json was cleared before svc.Uninstall: %v", err)
				}
				return daemonLock.Close()
			},
		}

		var out, stderr bytes.Buffer
		if code := runWithDeps(t.Context(), []string{"logout", "--state-dir", stateDir}, nil, &out, &stderr, sixnet.Service.CheckOwner, deps); code != 0 {
			t.Fatalf("logout failed %d: %s", code, stderr.String())
		}

		want := []string{"server:DELETE /cli/v1/device", "svc:uninstall"}
		if len(events) != len(want) || events[0] != want[0] || events[1] != want[1] {
			t.Fatalf("event order = %v, want %v", events, want)
		}
		if _, err := authStore.Load(); !errors.Is(err, accountscli.ErrNotLoggedIn) {
			t.Fatalf("auth still present: %v", err)
		}
		if nodeStore.HoldsMachine() {
			t.Fatal("node state still present after confirmed removal")
		}
	})
}

func TestCLILoginRefusesLeftoverStateAndCategoryCLabel(t *testing.T) {
	t.Run("refuses leftover tailscale/ directory before starting OAuth", func(t *testing.T) {
		serverHit := false
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			serverHit = true
			w.WriteHeader(http.StatusInternalServerError)
		}))
		defer srv.Close()

		stateDir := t.TempDir()
		if err := os.MkdirAll(filepath.Join(stateDir, state.TSNetDir), 0o700); err != nil {
			t.Fatal(err)
		}

		joinCalled := false
		deps := accountDeps{
			JoinAndExchange: func(context.Context, enroll.Env, *state.Store) (state.Node, error) {
				joinCalled = true
				return state.Node{}, nil
			},
			Hostname: func() (string, error) { return "box", nil },
		}

		var out, stderr bytes.Buffer
		code := runWithDeps(t.Context(), []string{"login", "--no-browser", "--state-dir", stateDir, "--accounts-origin", srv.URL}, nil, &out, &stderr, sixnet.Service.CheckOwner, deps)
		if code == 0 {
			t.Fatal("expected login to refuse leftover tailscale/ directory")
		}
		if serverHit || joinCalled {
			t.Fatalf("login must refuse before OAuth/Join (serverHit=%v, joinCalled=%v)", serverHit, joinCalled)
		}
		if !strings.Contains(stderr.String(), "leftover") {
			t.Fatalf("expected clear recovery message in stderr, got: %s", stderr.String())
		}
	})

	t.Run("refuses staged enrollment.json before starting OAuth", func(t *testing.T) {
		serverHit := false
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			serverHit = true
			w.WriteHeader(http.StatusInternalServerError)
		}))
		defer srv.Close()

		stateDir := t.TempDir()
		store := &state.Store{Dir: stateDir}
		if err := store.SaveEnrollment(state.Enrollment{
			EnrollmentID: "enr-staged",
			PreauthKey:   "pk-staged",
			Nonce:        "nn-staged",
			HeadURL:      "https://head.example",
		}); err != nil {
			t.Fatal(err)
		}

		var out, stderr bytes.Buffer
		code := runWithDeps(t.Context(), []string{"login", "--no-browser", "--state-dir", stateDir, "--accounts-origin", srv.URL}, nil, &out, &stderr, sixnet.Service.CheckOwner, accountDeps{
			Hostname: func() (string, error) { return "box", nil },
		})
		if code == 0 {
			t.Fatal("expected login to refuse staged enrollment.json")
		}
		if serverHit {
			t.Fatal("login must refuse staged enrollment before contacting server")
		}
		if !strings.Contains(stderr.String(), "staged enrollment") {
			t.Fatalf("expected staged enrollment recovery message, got: %s", stderr.String())
		}
	})

	t.Run("refuses device label containing Unicode format character U+200E", func(t *testing.T) {
		serverHit := false
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			serverHit = true
			w.WriteHeader(http.StatusInternalServerError)
		}))
		defer srv.Close()

		var out, stderr bytes.Buffer
		code := runWithDeps(t.Context(), []string{"login", "--no-browser", "--state-dir", t.TempDir(), "--accounts-origin", srv.URL, "--label", "laptop\u200e1"}, nil, &out, &stderr, sixnet.Service.CheckOwner, accountDeps{})
		if code != exitcodes.Usage {
			t.Fatalf("exit = %d, want Usage (%d); stderr=%s", code, exitcodes.Usage, stderr.String())
		}
		if serverHit {
			t.Fatal("server should not be contacted for invalid device label")
		}
	})
}

func TestCLIAccountHelpAndTerminalSanitization(t *testing.T) {
	for _, cmd := range []string{"login", "orgs", "accept", "devices", "share", "unshare", "logout"} {
		var out, stderr bytes.Buffer
		if code := run(t.Context(), []string{cmd, "--help"}, nil, &out, &stderr); code != 0 {
			t.Fatalf("%s --help exited %d: %s", cmd, code, stderr.String())
		}
		if !strings.Contains(out.String(), "6net "+cmd) {
			t.Fatalf("%s --help output missing header: %s", cmd, out.String())
		}
	}

	// Verify ANSI/control chars in org name are sanitized in share output.
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(map[string]any{
			"org":            map[string]string{"id": "o1", "slug": "acme-k7q2x", "name": "Acme\x1b[31mEvil\nLine"},
			"node_id":        "n1",
			"port":           22,
			"kind":           "ssh",
			"gateway_access": false,
			"in_force":       true,
		})
	}))
	defer srv.Close()

	stateDir := t.TempDir()
	authStore := &accountscli.AuthStore{Dir: stateDir}
	if err := authStore.Save(accountscli.Credentials{Origin: srv.URL, Token: "6nc_auth"}); err != nil {
		t.Fatal(err)
	}
	var out, stderr bytes.Buffer
	code := runWithDeps(t.Context(), []string{"share", "22", "--org", "acme-k7q2x", "--kind", "ssh", "--state-dir", stateDir}, nil, &out, &stderr, sixnet.Service.CheckOwner, accountDeps{})
	if code != 0 {
		t.Fatalf("share failed %d: %s", code, stderr.String())
	}
	if strings.Contains(out.String(), "\x1b") || strings.Count(out.String(), "\n") != 1 {
		t.Fatalf("unsanitized terminal output: %q", out.String())
	}
}
