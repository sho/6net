package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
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
	"github.com/sho/6net/client/internal/attach"
	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/sixnet"
)

const (
	joinedNode  = "01950000-0000-7000-8000-000000000077"
	attachNonce = "nonce_for_the_second_tenant"
)

// accounts is the accounts service as `6net login` sees it on a machine that
// is on 6net already and is not one of the account's devices: the approval
// leaves the token unbound.
type accounts struct {
	*httptest.Server
	mu    sync.Mutex
	calls []string
	bound string
}

func newAccounts(t *testing.T) *accounts {
	t.Helper()
	a := &accounts{}
	caPEM := testCA(t)
	a.Server = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		a.mu.Lock()
		defer a.mu.Unlock()
		a.calls = append(a.calls, r.Method+" "+r.URL.Path)
		w.Header().Set("Content-Type", "application/json")
		switch r.Method + " " + r.URL.Path {
		case "POST /oauth/device_authorization":
			var body map[string]string
			_ = json.NewDecoder(r.Body).Decode(&body)
			if body["node_id"] != joinedNode {
				t.Errorf("the login did not say which device this is: %q", body["node_id"])
			}
			_ = json.NewEncoder(w).Encode(map[string]any{
				"device_code": "dc", "user_code": "WXYZ-BCDF", "verification_uri": a.URL + "/device", "expires_in": 600, "interval": 1,
			})
		case "POST /oauth/token":
			_ = json.NewEncoder(w).Encode(map[string]string{"access_token": "6nc_tok", "token_type": "Bearer"})
		case "GET /cli/v1/me":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"account": map[string]string{"id": "a1", "email": "ada@example.com"},
				"token":   map[string]string{"id": "t1", "device_label": "macbook", "node_id": a.bound},
			})
		case "POST /cli/v1/devices":
			w.WriteHeader(http.StatusCreated)
			_ = json.NewEncoder(w).Encode(map[string]any{
				"version": 1,
				"enrollment": map[string]any{
					"enrollment_id": "enr-200", "preauth_key": "preauth_unused", "nonce": attachNonce,
					"head_url": "https://head.example", "expires_at": time.Now().Add(10 * time.Minute).UTC().Format(time.RFC3339),
					"gateway_addr": "fd06:6e7:0:3::1", "gateway_port": 443, "gateway_ca": caPEM,
				},
				"networks": []map[string]any{{"id": "o1", "slug": "ada-m3x8p", "name": "Ada", "prefix": "fd06:6e7:0:3::/64"}},
			})
		case "PUT /cli/v1/device":
			var body struct {
				NodeID string `json:"node_id"`
			}
			_ = json.NewDecoder(r.Body).Decode(&body)
			a.bound = body.NodeID
			_ = json.NewEncoder(w).Encode(map[string]string{"node_id": body.NodeID})
		case "DELETE /cli/v1/token":
			w.WriteHeader(http.StatusNoContent)
		default:
			t.Errorf("unexpected %s %s", r.Method, r.URL.Path)
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	t.Cleanup(a.Close)
	return a
}

func (a *accounts) called(call string) bool {
	a.mu.Lock()
	defer a.mu.Unlock()
	return slices.Contains(a.calls, call)
}

// onSixnet is a state directory holding a device another tenant enrolled.
func onSixnet(t *testing.T) (string, *state.Store, state.Node) {
	t.Helper()
	dir := t.TempDir()
	store := &state.Store{Dir: dir}
	node := state.Node{NodeID: joinedNode, NodeCredential: "existing_cred", HeadURL: "https://head.example", Hostname: "macbook",
		GatewayAddr: "fd06:6e7:0:1::1", GatewayPort: 443, LastRevision: 4}
	if err := store.SaveNode(node); err != nil {
		t.Fatal(err)
	}
	if err := store.StartClaims(joinedNode, state.Claim{Via: state.ViaEnrollment, EnrollmentID: "enr-100"}); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(dir, state.TSNetDir), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, state.TSNetDir, "tailscaled.state"), []byte("the node key"), 0o600); err != nil {
		t.Fatal(err)
	}
	return dir, store, node
}

// untouched wants the device to be exactly what it was: the same identity and
// the same node key, with nothing staged to join on.
func untouched(t *testing.T, store *state.Store, was state.Node) {
	t.Helper()
	now, err := store.LoadNode()
	if err != nil || now != was {
		t.Fatalf("the identity changed: %v, %v", now, err)
	}
	key, err := os.ReadFile(filepath.Join(store.Dir, state.TSNetDir, "tailscaled.state"))
	if err != nil || string(key) != "the node key" {
		t.Fatalf("the node key changed: %v", err)
	}
	if _, err := store.LoadEnrollment(); !state.IsNoEnrollment(err) {
		t.Fatalf("an enrolment was staged on a device that is already joined: %v", err)
	}
}

type attachSpy struct {
	mu    sync.Mutex
	calls []attach.Options
	err   error
}

func (s *attachSpy) run(_ context.Context, opts attach.Options) (attach.Result, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.calls = append(s.calls, opts)
	if s.err != nil {
		return attach.Result{}, s.err
	}
	return attach.Result{NodeID: joinedNode, NetworkID: "network-2"}, nil
}

func (s *attachSpy) count() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return len(s.calls)
}

func loginDeps(t *testing.T, spy *attachSpy, terminal bool) accountDeps {
	return accountDeps{
		Sleep: func(context.Context, time.Duration) error { return nil },
		JoinAndExchange: func(context.Context, enroll.Env, *state.Store) (state.Node, error) {
			t.Error("a device that is on 6net already was joined again")
			return state.Node{}, errors.New("no")
		},
		Hostname:   func() (string, error) { return "macbook", nil },
		IsTerminal: func(io.Reader) bool { return terminal },
		Attach:     spy.run,
		ServiceInstalled: func(sixnet.Service) bool {
			t.Error("the service was looked at")
			return false
		},
	}
}

// Tenant one first, then 6net's own accounts: `6net login` on a device another
// tenant enrolled adds it to the account as the device it is.
func TestLoginAddsADeviceThatIsOnSixnetAlready(t *testing.T) {
	a := newAccounts(t)
	dir, store, was := onSixnet(t)
	spy := &attachSpy{}

	var out, stderr bytes.Buffer
	code := runWithDeps(t.Context(), []string{"login", "--no-browser", "--yes", "--state-dir", dir, "--accounts-origin", a.URL},
		nil, &out, &stderr, sixnet.Service.CheckOwner, loginDeps(t, spy, false))
	if code != 0 {
		t.Fatalf("login failed %d: %s %s", code, out.String(), stderr.String())
	}

	if spy.count() != 1 {
		t.Fatalf("attached %d time(s)", spy.count())
	}
	opts := spy.calls[0]
	if opts.Via != state.ViaLogin || opts.Dir != dir || opts.Enrollment.EnrollmentID != "enr-200" || opts.Enrollment.Nonce != attachNonce {
		t.Fatalf("attach was asked for the wrong thing: via %q dir %q enrolment %s", opts.Via, opts.Dir, opts.Enrollment)
	}
	if a.bound != joinedNode {
		t.Fatalf("the login was bound to %q, want this device", a.bound)
	}
	creds, err := (&accountscli.AuthStore{Dir: dir}).Load()
	if err != nil || creds.NodeID != joinedNode {
		t.Fatalf("saved login = %v, %v", creds, err)
	}
	untouched(t, store, was)
	if !strings.Contains(out.String(), "keeps what it already belonged to") || !strings.Contains(out.String(), "ada-m3x8p") {
		t.Fatalf("output: %s", out.String())
	}
	for _, text := range []string{out.String(), stderr.String()} {
		if strings.Contains(text, attachNonce) || strings.Contains(text, "preauth_unused") || strings.Contains(text, "6nc_tok") {
			t.Fatalf("a secret was printed: %s", text)
		}
	}
}

// Attaching needs a person's agreement at this machine. Without it nothing is
// enrolled, nothing is attached, and the login is undone.
func TestLoginDoesNotAddADeviceWithoutAgreement(t *testing.T) {
	for name, tc := range map[string]struct {
		terminal bool
		typed    string
		code     int
		says     string
	}{
		"not a terminal, and no --yes": {false, "", exitcodes.Usage, "--yes"},
		"a person who says no":         {true, "n\n", 1, "was not added"},
		"a person who says nothing":    {true, "\n", 1, "was not added"},
		"a person who is not there":    {true, "", 1, "was not added"},
	} {
		t.Run(name, func(t *testing.T) {
			a := newAccounts(t)
			dir, store, was := onSixnet(t)
			spy := &attachSpy{}

			var out, stderr bytes.Buffer
			code := runWithDeps(t.Context(), []string{"login", "--no-browser", "--state-dir", dir, "--accounts-origin", a.URL},
				strings.NewReader(tc.typed), &out, &stderr, sixnet.Service.CheckOwner, loginDeps(t, spy, tc.terminal))
			if code != tc.code || !strings.Contains(stderr.String(), tc.says) {
				t.Fatalf("login = %d, want %d saying %q: %s", code, tc.code, tc.says, stderr.String())
			}
			if spy.count() != 0 || a.called("POST /cli/v1/devices") || a.called("PUT /cli/v1/device") {
				t.Fatalf("something was attached or enrolled without agreement: %v", a.calls)
			}
			if !a.called("DELETE /cli/v1/token") {
				t.Fatalf("the login was left behind: %v", a.calls)
			}
			if _, err := (&accountscli.AuthStore{Dir: dir}).Load(); !errors.Is(err, accountscli.ErrNotLoggedIn) {
				t.Fatalf("a login nobody agreed to was kept: %v", err)
			}
			untouched(t, store, was)
		})
	}
}

func TestLoginAsksAndAPersonAgrees(t *testing.T) {
	a := newAccounts(t)
	dir, store, was := onSixnet(t)
	spy := &attachSpy{}

	var out, stderr bytes.Buffer
	code := runWithDeps(t.Context(), []string{"login", "--no-browser", "--state-dir", dir, "--accounts-origin", a.URL},
		strings.NewReader("y\n"), &out, &stderr, sixnet.Service.CheckOwner, loginDeps(t, spy, true))
	if code != 0 {
		t.Fatalf("login failed %d: %s", code, stderr.String())
	}
	// The question names the device and the account, and says what stays.
	for _, want := range []string{joinedNode, "ada@example.com", "keeps its key", "[y/N]"} {
		if !strings.Contains(stderr.String(), want) {
			t.Fatalf("the question does not say %q: %s", want, stderr.String())
		}
	}
	if spy.count() != 1 || a.bound != joinedNode {
		t.Fatalf("attached %d time(s), bound to %q", spy.count(), a.bound)
	}
	untouched(t, store, was)
}

func TestLoginThatCouldNotAttachBindsNothing(t *testing.T) {
	a := newAccounts(t)
	dir, store, was := onSixnet(t)
	spy := &attachSpy{err: exitcodes.Wrap(exitcodes.EnrollRefused, &enroll.AttachError{StatusCode: 403, Reason: "refused"})}

	var out, stderr bytes.Buffer
	code := runWithDeps(t.Context(), []string{"login", "--no-browser", "--yes", "--state-dir", dir, "--accounts-origin", a.URL},
		nil, &out, &stderr, sixnet.Service.CheckOwner, loginDeps(t, spy, false))
	if code != exitcodes.EnrollRefused {
		t.Fatalf("login = %d, want %d: %s", code, exitcodes.EnrollRefused, stderr.String())
	}
	if a.called("PUT /cli/v1/device") {
		t.Fatal("a login was bound to a device that was not added to the account")
	}
	untouched(t, store, was)
}

// 6net's accounts first, then tenant one: `6net join` with another
// organization's enrolment adds a joined device to it and joins nothing.
func TestJoinOnAJoinedDeviceAttachesAndOnlyWithAgreement(t *testing.T) {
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
	deps := func(t *testing.T, spy *attachSpy, terminal bool) accountDeps {
		return accountDeps{
			IsTerminal: func(io.Reader) bool { return terminal },
			Attach:     spy.run,
			// An installed service is exactly when a device is joined, and it
			// must not turn the attach away.
			ServiceInstalled: func(sixnet.Service) bool { return true },
			UninstallService: func(context.Context, sixnet.Service) error {
				t.Error("the service was uninstalled")
				return nil
			},
		}
	}
	owner := func(sixnet.Service) error {
		t.Error("the machine's interface was claimed for an attach")
		return nil
	}

	t.Run("with --yes", func(t *testing.T) {
		dir, store, was := onSixnet(t)
		spy := &attachSpy{}
		var out, stderr bytes.Buffer
		code := runWithDeps(t.Context(), []string{"join", "--origin", "https://control.example", "--yes", "--state-dir", dir, enrollmentFile(t)},
			nil, &out, &stderr, owner, deps(t, spy, false))
		if code != 0 {
			t.Fatalf("join failed %d: %s", code, stderr.String())
		}
		if spy.count() != 1 {
			t.Fatalf("attached %d time(s)", spy.count())
		}
		opts := spy.calls[0]
		if opts.Via != state.ViaEnrollment || opts.Enrollment.EnrollmentID != "enr-300" || opts.Enrollment.Origin != "https://control.example" {
			t.Fatalf("attach was asked for the wrong thing: via %q enrolment %s", opts.Via, opts.Enrollment)
		}
		untouched(t, store, was)
		if !strings.Contains(out.String(), "network-2") || strings.Contains(out.String()+stderr.String(), attachNonce) {
			t.Fatalf("output: %s %s", out.String(), stderr.String())
		}
	})

	t.Run("a person agrees at the terminal", func(t *testing.T) {
		dir, store, was := onSixnet(t)
		spy := &attachSpy{}
		var out, stderr bytes.Buffer
		code := runWithDeps(t.Context(), []string{"join", "--origin", "https://control.example", "--state-dir", dir, enrollmentFile(t)},
			strings.NewReader("yes\n"), &out, &stderr, owner, deps(t, spy, true))
		if code != 0 || spy.count() != 1 {
			t.Fatalf("join = %d after %d attach(es): %s", code, spy.count(), stderr.String())
		}
		if !strings.Contains(stderr.String(), joinedNode) || !strings.Contains(stderr.String(), "[y/N]") {
			t.Fatalf("the question: %s", stderr.String())
		}
		untouched(t, store, was)
	})

	for name, tc := range map[string]struct {
		terminal bool
		typed    string
		stdin    bool
		says     string
	}{
		"a person says no":             {true, "n\n", false, "was not added"},
		"not a terminal, and no --yes": {false, "", false, "--yes"},
		// The enrolment came down the same pipe an answer would have to.
		"the enrolment is on standard input": {true, "", true, "--yes"},
	} {
		t.Run(name, func(t *testing.T) {
			dir, store, was := onSixnet(t)
			spy := &attachSpy{}
			path := enrollmentFile(t)
			var in io.Reader = strings.NewReader(tc.typed)
			if tc.stdin {
				raw, err := os.ReadFile(path)
				if err != nil {
					t.Fatal(err)
				}
				in, path = bytes.NewReader(raw), "-"
			}
			var out, stderr bytes.Buffer
			code := runWithDeps(t.Context(), []string{"join", "--origin", "https://control.example", "--state-dir", dir, path},
				in, &out, &stderr, owner, deps(t, spy, tc.terminal))
			if code == 0 || spy.count() != 0 || !strings.Contains(stderr.String(), tc.says) {
				t.Fatalf("join = %d after %d attach(es), want a refusal saying %q: %s", code, spy.count(), tc.says, stderr.String())
			}
			untouched(t, store, was)
		})
	}
}

// Logging out of the account lets go of the account's claim. Whether the
// device's key goes too depends on what the machine's own record says, and
// the key is deleted only when that record says login is all there ever was.
func TestLogoutKeepsADeviceAnotherTenantMayHold(t *testing.T) {
	for name, tc := range map[string]struct {
		record func(t *testing.T, store *state.Store)
		wiped  bool
	}{
		"login made the identity and nothing was added": {
			record: func(t *testing.T, store *state.Store) {
				mustDo(t, store.StartClaims(joinedNode, state.Claim{Via: state.ViaLogin, EnrollmentID: "enr-1"}))
			},
			wiped: true,
		},
		"an identity from before the record existed": {
			record: func(*testing.T, *state.Store) {},
		},
		"another tenant enrolled it, and login was added": {
			record: func(t *testing.T, store *state.Store) {
				mustDo(t, store.StartClaims(joinedNode, state.Claim{Via: state.ViaEnrollment, EnrollmentID: "enr-1"}))
				mustDo(t, store.AddClaim(joinedNode, state.Claim{Via: state.ViaLogin, EnrollmentID: "enr-2"}))
			},
		},
		"login made it, and another tenant was added": {
			record: func(t *testing.T, store *state.Store) {
				mustDo(t, store.StartClaims(joinedNode, state.Claim{Via: state.ViaLogin, EnrollmentID: "enr-1"}))
				mustDo(t, store.AddClaim(joinedNode, state.Claim{Via: state.ViaEnrollment, EnrollmentID: "enr-2"}))
			},
		},
		"a record that cannot be read": {
			record: func(t *testing.T, store *state.Store) {
				mustDo(t, os.WriteFile(filepath.Join(store.Dir, "claims.json"), []byte("{"), 0o600))
			},
		},
		"a record about another node": {
			record: func(t *testing.T, store *state.Store) {
				mustDo(t, store.StartClaims("some-earlier-node", state.Claim{Via: state.ViaLogin}))
			},
		},
	} {
		t.Run(name, func(t *testing.T) {
			var calls []string
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				calls = append(calls, r.Method+" "+r.URL.Path)
				w.Header().Set("Content-Type", "application/json")
				_ = json.NewEncoder(w).Encode(map[string]any{"removed": joinedNode, "in_force": true})
			}))
			defer srv.Close()

			dir := t.TempDir()
			store := &state.Store{Dir: dir}
			authStore := &accountscli.AuthStore{Dir: dir}
			mustDo(t, authStore.Save(accountscli.Credentials{Origin: srv.URL, Token: "6nc_tok", NodeID: joinedNode}))
			mustDo(t, store.SaveNode(state.Node{NodeID: joinedNode, NodeCredential: "cred"}))
			mustDo(t, os.MkdirAll(filepath.Join(dir, state.TSNetDir), 0o700))
			tc.record(t, store)

			uninstalled := false
			deps := accountDeps{
				ServiceInstalled: func(sixnet.Service) bool { return true },
				UninstallService: func(context.Context, sixnet.Service) error { uninstalled = true; return nil },
			}
			var out, stderr bytes.Buffer
			code := runWithDeps(t.Context(), []string{"logout", "--state-dir", dir}, nil, &out, &stderr, sixnet.Service.CheckOwner, deps)
			if code != 0 {
				t.Fatalf("logout failed %d: %s", code, stderr.String())
			}
			// Either way the account lets go, and only the account.
			if !slices.Equal(calls, []string{"DELETE /cli/v1/device"}) {
				t.Fatalf("calls = %v", calls)
			}
			if _, err := authStore.Load(); !errors.Is(err, accountscli.ErrNotLoggedIn) {
				t.Fatalf("the login was kept: %v", err)
			}

			_, nodeErr := store.LoadNode()
			_, keyErr := os.Stat(filepath.Join(dir, state.TSNetDir))
			if tc.wiped {
				if nodeErr == nil || keyErr == nil || !uninstalled {
					t.Fatalf("a device only login held was kept: node %v, key %v, uninstalled %t", nodeErr, keyErr, uninstalled)
				}
				return
			}
			if nodeErr != nil || keyErr != nil {
				t.Fatalf("the key of a device another tenant may hold was deleted: node %v, key %v", nodeErr, keyErr)
			}
			if uninstalled {
				t.Fatal("the service of a device another tenant may hold was removed")
			}
			if !strings.Contains(out.String(), "6net leave") || !strings.Contains(out.String(), "everywhere") {
				t.Fatalf("the person was not told how to remove the machine everywhere: %s", out.String())
			}
		})
	}
}

// A record that changed between the first look and the lock is believed at
// the lock: a daemon may have been adding an organization meanwhile.
func TestLogoutAsksAgainOnceNothingElseCanWrite(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(map[string]any{"removed": joinedNode, "in_force": true})
	}))
	defer srv.Close()

	dir := t.TempDir()
	store := &state.Store{Dir: dir}
	mustDo(t, (&accountscli.AuthStore{Dir: dir}).Save(accountscli.Credentials{Origin: srv.URL, Token: "6nc_tok", NodeID: joinedNode}))
	mustDo(t, store.SaveNode(state.Node{NodeID: joinedNode, NodeCredential: "cred"}))
	mustDo(t, store.StartClaims(joinedNode, state.Claim{Via: state.ViaLogin, EnrollmentID: "enr-1"}))

	deps := accountDeps{
		ServiceInstalled: func(sixnet.Service) bool { return true },
		// The daemon's last act before it stopped.
		UninstallService: func(context.Context, sixnet.Service) error {
			return store.AddClaim(joinedNode, state.Claim{Via: state.ViaEnrollment, EnrollmentID: "enr-2"})
		},
	}
	var out, stderr bytes.Buffer
	if code := runWithDeps(t.Context(), []string{"logout", "--state-dir", dir}, nil, &out, &stderr, sixnet.Service.CheckOwner, deps); code != 0 {
		t.Fatalf("logout failed %d: %s", code, stderr.String())
	}
	if _, err := store.LoadNode(); err != nil {
		t.Fatalf("the key of a device an organization had just been given was deleted: %v", err)
	}
	if !strings.Contains(out.String(), "6net install") {
		t.Fatalf("the person was not told the service is gone: %s", out.String())
	}
}

// `6net leave` removes the device everywhere, as it always has. It asks first
// only when a person is there to answer and more than one holder may exist.
func TestLeaveConfirmation(t *testing.T) {
	one := func(t *testing.T, store *state.Store) {
		mustDo(t, store.StartClaims(joinedNode, state.Claim{Via: state.ViaEnrollment, EnrollmentID: "enr-1"}))
	}
	two := func(t *testing.T, store *state.Store) {
		mustDo(t, store.StartClaims(joinedNode, state.Claim{Via: state.ViaEnrollment, EnrollmentID: "enr-1", NetworkID: "network-1"}))
		mustDo(t, store.AddClaim(joinedNode, state.Claim{Via: state.ViaLogin, EnrollmentID: "enr-2"}))
	}
	none := func(*testing.T, *state.Store) {}

	for name, tc := range map[string]struct {
		record   func(*testing.T, *state.Store)
		yes      bool
		terminal bool
		typed    string
		proceeds bool
		asked    bool
		told     bool
	}{
		"joined once: nothing to ask":                       {record: one, terminal: true, proceeds: true},
		"two holders, a person says yes":                    {record: two, terminal: true, typed: "y\n", proceeds: true, asked: true},
		"two holders, a person says no":                     {record: two, terminal: true, typed: "n\n", asked: true},
		"two holders, a person says nothing":                {record: two, terminal: true, typed: "\n", asked: true},
		"two holders, --yes":                                {record: two, yes: true, terminal: true, proceeds: true},
		"two holders, a script: as before, and told":        {record: two, proceeds: true, told: true},
		"no record, a person says no":                       {record: none, terminal: true, typed: "no\n", asked: true},
		"no record, a script: as before, and told":          {record: none, proceeds: true, told: true},
		"no record, a script that passes --yes: not a word": {record: none, yes: true, proceeds: true},
		"no record, a script with standard input closed":    {record: none, typed: "", proceeds: true, told: true},
	} {
		t.Run(name, func(t *testing.T) {
			store := &state.Store{Dir: t.TempDir()}
			mustDo(t, store.SaveNode(state.Node{NodeID: joinedNode, NodeCredential: "cred"}))
			tc.record(t, store)

			var prompt bytes.Buffer
			err := confirmLeave(store, tc.yes, strings.NewReader(tc.typed), &prompt, accountDeps{IsTerminal: func(io.Reader) bool { return tc.terminal }})
			if (err == nil) != tc.proceeds {
				t.Fatalf("confirmLeave = %v, want proceeds %t", err, tc.proceeds)
			}
			if asked := strings.Contains(prompt.String(), "[y/N]"); asked != tc.asked {
				t.Fatalf("asked = %t, want %t: %s", asked, tc.asked, prompt.String())
			}
			if told := !tc.asked && strings.Contains(prompt.String(), "all of them"); told != tc.told {
				t.Fatalf("told = %t, want %t: %s", told, tc.told, prompt.String())
			}
		})
	}

	t.Run("a machine with no identity has nothing to ask about", func(t *testing.T) {
		var prompt bytes.Buffer
		store := &state.Store{Dir: t.TempDir()}
		if err := confirmLeave(store, false, strings.NewReader(""), &prompt, accountDeps{IsTerminal: func(io.Reader) bool { return true }}); err != nil || prompt.Len() != 0 {
			t.Fatalf("confirmLeave = %v, %s", err, prompt.String())
		}
	})

	t.Run("a nil standard input is a script", func(t *testing.T) {
		store := &state.Store{Dir: t.TempDir()}
		mustDo(t, store.SaveNode(state.Node{NodeID: joinedNode, NodeCredential: "cred"}))
		var prompt bytes.Buffer
		if err := confirmLeave(store, false, nil, &prompt, accountDeps{}); err != nil {
			t.Fatalf("confirmLeave = %v", err)
		}
	})
}

// A person who says no to leave has changed nothing: the service is still
// installed and the identity is still there.
func TestLeaveDeclinedTouchesNothing(t *testing.T) {
	dir := t.TempDir()
	store := &state.Store{Dir: dir}
	mustDo(t, store.SaveNode(state.Node{NodeID: joinedNode, NodeCredential: "cred", Origin: "https://control.example"}))
	mustDo(t, store.StartClaims(joinedNode, state.Claim{Via: state.ViaLogin, EnrollmentID: "enr-1"}))
	mustDo(t, store.AddClaim(joinedNode, state.Claim{Via: state.ViaEnrollment, EnrollmentID: "enr-2"}))

	deps := accountDeps{
		IsTerminal:       func(io.Reader) bool { return true },
		ServiceInstalled: func(sixnet.Service) bool { return true },
		UninstallService: func(context.Context, sixnet.Service) error {
			t.Error("the service was removed after the person said no")
			return nil
		},
	}
	var out, stderr bytes.Buffer
	code := runWithDeps(t.Context(), []string{"leave", "--state-dir", dir}, strings.NewReader("n\n"), &out, &stderr, sixnet.Service.CheckOwner, deps)
	if code == 0 || !strings.Contains(stderr.String(), "nothing was removed") {
		t.Fatalf("leave = %d: %s", code, stderr.String())
	}
	if _, err := store.LoadNode(); err != nil {
		t.Fatalf("the identity went: %v", err)
	}
}

// What an uninstall script runs today is `6net leave`, with no flag, off a
// terminal. It still reaches the revocation without waiting on anybody, and
// --yes is accepted for one that wants to say so.
func TestLeaveFromAScriptDoesNotWait(t *testing.T) {
	for _, args := range [][]string{{"leave"}, {"leave", "--yes"}} {
		t.Run(strings.Join(args, " "), func(t *testing.T) {
			revoked := make(chan struct{}, 1)
			origin := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.URL.Path == "/overlay/self/revoke" {
					revoked <- struct{}{}
				}
				_, _ = io.WriteString(w, `{"status":"revoked"}`)
			}))
			defer origin.Close()

			dir := t.TempDir()
			store := &state.Store{Dir: dir}
			mustDo(t, store.SaveNode(state.Node{NodeID: joinedNode, NodeCredential: "cred", Origin: origin.URL}))
			mustDo(t, store.StartClaims(joinedNode, state.Claim{Via: state.ViaLogin, EnrollmentID: "enr-1"}))
			mustDo(t, store.AddClaim(joinedNode, state.Claim{Via: state.ViaEnrollment, EnrollmentID: "enr-2"}))

			uninstalled := false
			deps := accountDeps{
				IsTerminal:       func(io.Reader) bool { return false },
				ServiceInstalled: func(sixnet.Service) bool { return true },
				UninstallService: func(context.Context, sixnet.Service) error { uninstalled = true; return nil },
			}
			ctx, cancel := context.WithTimeout(t.Context(), 20*time.Second)
			defer cancel()
			var out, stderr bytes.Buffer
			code := runWithDeps(ctx, append(args, "--state-dir", dir), nil, &out, &stderr, sixnet.Service.CheckOwner, deps)
			if code != 0 {
				t.Fatalf("leave = %d: %s", code, stderr.String())
			}
			select {
			case <-revoked:
			default:
				t.Fatal("the device was not revoked")
			}
			if !uninstalled || store.HoldsMachine() {
				t.Fatalf("leave left something: uninstalled %t, holds %t", uninstalled, store.HoldsMachine())
			}
			if _, err := store.LoadClaims(joinedNode); !errors.Is(err, state.ErrNoClaims) {
				t.Fatalf("the record outlived the identity: %v", err)
			}
		})
	}
}

func mustDo(t *testing.T, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}
