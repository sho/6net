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
	// ended is the Authorization the token was ended with, and refuseEnd makes
	// the service unable to end one.
	ended     string
	refuseEnd bool
	// fresh is a login from a machine that is not on 6net.
	fresh bool
	// binds counts the asks to bind the login, and bind, when set, is what
	// the service answers the nth of them: a status, and an error code when
	// the status is not 200.
	binds int
	bind  func(n int) (status int, code string)
	// bindRetryAfter, when set, is the Retry-After of a bind that is not
	// answered 200.
	bindRetryAfter string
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
			if !a.fresh && body["node_id"] != joinedNode {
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
				"orgs": []map[string]any{
					{"id": "o1", "slug": "ada-m3x8p", "name": "Ada", "personal": true, "role": "owner", "status": "in_force", "in_force": true},
					{"id": "o2", "slug": "acme", "name": "Acme Robotics", "role": "member", "status": "in_force", "in_force": true},
					{"id": "o3", "slug": "old\rco", "name": "Old\x1b[2JCo", "role": "member", "status": "closed", "in_force": false},
				},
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
			a.binds++
			if a.bind != nil {
				if status, code := a.bind(a.binds); status != http.StatusOK {
					if a.bindRetryAfter != "" {
						w.Header().Set("Retry-After", a.bindRetryAfter)
					}
					w.WriteHeader(status)
					if code != "" {
						_ = json.NewEncoder(w).Encode(map[string]string{"error": code})
					}
					return
				}
			}
			a.bound = body.NodeID
			_ = json.NewEncoder(w).Encode(map[string]string{"node_id": body.NodeID})
		case "DELETE /cli/v1/token":
			if a.refuseEnd {
				w.WriteHeader(http.StatusServiceUnavailable)
				return
			}
			a.ended = r.Header.Get("Authorization")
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
	spent int
	err   error
	// says is what the control plane answers when it is asked what the
	// enrolment is for, and undescribed is one that cannot say.
	says        attach.Description
	undescribed bool
}

// terminalSpy stands in for the terminal a command was typed at.
type terminalSpy struct {
	io.Reader
	wrote  bytes.Buffer
	closed bool
}

func (t *terminalSpy) Write(p []byte) (int, error) { return t.wrote.Write(p) }
func (t *terminalSpy) Close() error                { t.closed = true; return nil }

// run is attach.Run as the command sees it: where the command wants to be
// asked, it is asked before the enrolment is used, and not at all when the
// answer is no.
func (s *attachSpy) run(_ context.Context, opts attach.Options) (attach.Result, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.calls = append(s.calls, opts)
	if opts.Confirm != nil {
		if s.undescribed {
			return attach.Result{}, exitcodes.Wrap(exitcodes.Usage, enroll.ErrNoDescription)
		}
		if err := opts.Confirm(s.says); err != nil {
			return attach.Result{}, err
		}
	}
	if s.err != nil {
		return attach.Result{}, s.err
	}
	s.spent++
	return attach.Result{NodeID: joinedNode, NetworkID: "network-2"}, nil
}

// count is how many enrolments were used.
func (s *attachSpy) count() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.spent
}

// asked is how many times attach was begun at all.
func (s *attachSpy) asked() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return len(s.calls)
}

// addClaim records a claim that was made and confirmed.
func addClaim(t *testing.T, store *state.Store, claim state.Claim) {
	t.Helper()
	if _, err := store.RecordClaim(joinedNode, claim); err != nil {
		t.Fatal(err)
	}
	mustDo(t, store.ConfirmClaim(joinedNode, claim.EnrollmentID, claim.NetworkID))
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
		ServiceSupervises: func(sixnet.Service) (bool, error) {
			t.Error("the service was looked at")
			return false, nil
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
	if opts.Via != state.ViaLogin || opts.Dir != dir || opts.NodeID != joinedNode || opts.Enrollment.EnrollmentID != "enr-200" || opts.Enrollment.Nonce != attachNonce {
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
	// With --yes what was agreed to is said all the same, and not asked.
	accountTold(t, stderr.String())
	if strings.Contains(stderr.String(), "[y/N]") {
		t.Fatalf("--yes was asked a question: %s", stderr.String())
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
			if spy.asked() != 0 || a.called("POST /cli/v1/devices") || a.called("PUT /cli/v1/device") {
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
	// And, before it asks, which organizations the machine would be put in
	// and that it goes on to follow the account.
	question, _, asked := strings.Cut(stderr.String(), "[y/N]")
	if !asked {
		t.Fatalf("nothing was asked: %s", stderr.String())
	}
	accountTold(t, question)
	if spy.count() != 1 || a.bound != joinedNode {
		t.Fatalf("attached %d time(s), bound to %q", spy.count(), a.bound)
	}
	untouched(t, store, was)
}

// accountTold is what a person is told before a machine is added to an
// account: each of the account's organizations by name, that only open ones
// get the machine now, and that it goes on to follow the account.
func accountTold(t *testing.T, text string) {
	t.Helper()
	for _, want := range []string{
		joinedNode, "ada@example.com", `"macbook"`,
		"every\norganization the account belongs to that is open",
		"Ada (personal) (ada-m3x8p)  [active]", "Acme Robotics (acme)  [active]", "[closed]",
		"follows those memberships", "nothing asks here again", "joined later", "closed today and is reopened",
		"sees it there", "administrators", "keeps its key",
	} {
		if !strings.Contains(text, want) {
			t.Fatalf("what was said before agreeing leaves out %q: %s", want, text)
		}
	}
	if strings.ContainsAny(text, "\x1b\r") {
		t.Fatalf("a control character reached the terminal: %q", text)
	}
}

// A state directory that is another account's, as when the command is run as
// root where 6net runs as a service user: the login is not written there, no
// enrolment is made, nobody is asked, and the login that was just approved is
// ended.
func TestLoginInAnotherAccountsStateDirectoryWritesNothing(t *testing.T) {
	a := newAccounts(t)
	dir, store, was := onSixnet(t)
	before, err := os.ReadDir(dir)
	if err != nil {
		t.Fatal(err)
	}
	spy := &attachSpy{}
	deps := loginDeps(t, spy, true)
	deps.Owned = func(dir string) error {
		return exitcodes.Wrap(exitcodes.Usage, errors.New("this machine's 6net state belongs to another account. Nothing was added and nothing was used"))
	}

	var out, stderr bytes.Buffer
	code := runWithDeps(t.Context(), []string{"login", "--no-browser", "--state-dir", dir, "--accounts-origin", a.URL},
		strings.NewReader("y\n"), &out, &stderr, sixnet.Service.CheckOwner, deps)
	if code != exitcodes.Usage || !strings.Contains(stderr.String(), "belongs to another account") || !strings.Contains(stderr.String(), "the new login was ended") {
		t.Fatalf("login = %d, want %d saying whose the directory is: %s", code, exitcodes.Usage, stderr.String())
	}
	if strings.Contains(stderr.String(), "[y/N]") {
		t.Fatalf("a question was asked about a machine this command cannot add: %s", stderr.String())
	}
	if spy.asked() != 0 || a.called("POST /cli/v1/devices") || a.called("PUT /cli/v1/device") {
		t.Fatalf("something was attached or enrolled: %v", a.calls)
	}
	if !a.called("DELETE /cli/v1/token") {
		t.Fatalf("the login was left behind: %v", a.calls)
	}
	after, err := os.ReadDir(dir)
	if err != nil || len(after) != len(before) {
		t.Fatalf("the directory holds %d file(s), had %d: something was written to another account's directory", len(after), len(before))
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

// enrollmentFile is another organization's enrolment, in a private file.
func enrollmentFile(t *testing.T) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "enrollment.json")
	raw, err := json.Marshal(map[string]any{"enrollment": map[string]any{
		"enrollment_id": "0190d3c8-0000-7000-8000-000000000300", "preauth_key": "preauth_unused", "nonce": attachNonce,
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

// 6net's accounts first, then tenant one: `6net join` with another
// organization's enrolment adds a joined device to it and joins nothing.
func TestJoinOnAJoinedDeviceAttachesAndOnlyWithAgreement(t *testing.T) {

	deps := func(t *testing.T, spy *attachSpy, terminal bool) accountDeps {
		return accountDeps{
			IsTerminal: func(io.Reader) bool { return terminal },
			Attach:     spy.run,
			// An installed service is exactly when a device is joined, and it
			// must not turn the attach away.
			ServiceInstalled: func(sixnet.Service) bool { return true },
			// The installed service is this state directory's, and root is asking.
			ServiceSupervises: func(sixnet.Service) (bool, error) { return true, nil },
			Euid:              func() int { return 0 },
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

	const betaNetwork, unnamedNetwork = "1b2c3d4e-5f6a-4b7c-8d9e-0f1a2b3c4d5e", "2c3d4e5f-6a7b-4c8d-9e0f-1a2b3c4d5e6f"
	// A person's enrolment: the machine goes wherever the person belongs.
	acme := attach.Description{
		NetworkID: "0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d", NetworkName: "Acme Robotics", NetworkSlug: "acme",
		Person: true,
		Networks: []attach.Network{
			{ID: "0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d", Name: "Acme Robotics", Slug: "acme"},
			{ID: betaNetwork, Name: "Beta Works", Slug: "beta"},
			{ID: unnamedNetwork},
		},
	}
	// What a person is told before they agree, in 6net's words and not the
	// enrolment's: every organization the machine would be in, that it goes
	// on to follow the person, and what each organization gets.
	told := func(t *testing.T, text string) {
		t.Helper()
		for _, want := range []string{
			joinedNode, "6net says", "a person's", "Acme Robotics", "acme", acme.NetworkID,
			"Beta Works", "beta", betaNetwork, "gives no name for", unnamedNetwork,
			"every\norganization they belong to that is open", "follows those memberships", "nothing asks here again",
			"joined later", "closed today and is reopened",
			"sees it there", "administrators", "keeps its key",
		} {
			if !strings.Contains(text, want) {
				t.Fatalf("what was said before agreeing leaves out %q: %s", want, text)
			}
		}
	}

	t.Run("with --yes, and it is said what was agreed to", func(t *testing.T) {
		dir, store, was := onSixnet(t)
		spy := &attachSpy{says: acme}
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
		if opts.Via != state.ViaEnrollment || opts.NodeID != joinedNode || opts.Enrollment.EnrollmentID != "0190d3c8-0000-7000-8000-000000000300" || opts.Enrollment.Origin != "" {
			t.Fatalf("attach was asked for the wrong thing: via %q node %q enrolment %s", opts.Via, opts.NodeID, opts.Enrollment)
		}
		untouched(t, store, was)
		told(t, stderr.String())
		if strings.Contains(stderr.String(), "[y/N]") {
			t.Fatalf("--yes was asked a question: %s", stderr.String())
		}
		if !strings.Contains(out.String(), "network-2") || strings.Contains(out.String()+stderr.String(), attachNonce) {
			t.Fatalf("output: %s %s", out.String(), stderr.String())
		}
	})

	t.Run("a person agrees at the terminal, knowing which organization", func(t *testing.T) {
		dir, store, was := onSixnet(t)
		spy := &attachSpy{says: acme}
		var out, stderr bytes.Buffer
		code := runWithDeps(t.Context(), []string{"join", "--origin", "https://control.example", "--state-dir", dir, enrollmentFile(t)},
			strings.NewReader("yes\n"), &out, &stderr, owner, deps(t, spy, true))
		if code != 0 || spy.count() != 1 {
			t.Fatalf("join = %d after %d attach(es): %s", code, spy.count(), stderr.String())
		}
		told(t, stderr.String())
		if !strings.Contains(stderr.String(), "[y/N]") {
			t.Fatalf("the question: %s", stderr.String())
		}
		untouched(t, store, was)
	})

	// A machine's enrolment is for its one network, and it is said to be.
	t.Run("a machine's enrolment is said to be for one organization and no other", func(t *testing.T) {
		dir, store, was := onSixnet(t)
		spy := &attachSpy{says: attach.Description{
			NetworkID: acme.NetworkID, NetworkName: "Acme Robotics", NetworkSlug: "acme",
			Networks: []attach.Network{{ID: acme.NetworkID, Name: "Acme Robotics", Slug: "acme"}},
		}}
		var out, stderr bytes.Buffer
		code := runWithDeps(t.Context(), []string{"join", "--origin", "https://control.example", "--state-dir", dir, enrollmentFile(t)},
			strings.NewReader("yes\n"), &out, &stderr, owner, deps(t, spy, true))
		if code != 0 || spy.count() != 1 {
			t.Fatalf("join = %d after %d attach(es): %s", code, spy.count(), stderr.String())
		}
		for _, want := range []string{"a machine's", "Acme Robotics", acme.NetworkID, "and in no other", "sees it there", "[y/N]"} {
			if !strings.Contains(stderr.String(), want) {
				t.Fatalf("the question leaves out %q: %s", want, stderr.String())
			}
		}
		for _, absent := range []string{"follows", "joined later", "reopened", "a person's"} {
			if strings.Contains(stderr.String(), absent) {
				t.Fatalf("a machine's enrolment was said to be a person's (%q): %s", absent, stderr.String())
			}
		}
		untouched(t, store, was)
	})

	// A 6net that cannot say what the enrolment grants: the command stops
	// there, and nobody is asked a question they could not answer.
	t.Run("a 6net that cannot say what the enrolment grants is not asked about", func(t *testing.T) {
		dir, store, was := onSixnet(t)
		spy := &attachSpy{undescribed: true}
		var out, stderr bytes.Buffer
		code := runWithDeps(t.Context(), []string{"join", "--origin", "https://control.example", "--state-dir", dir, enrollmentFile(t)},
			strings.NewReader("y\n"), &out, &stderr, owner, deps(t, spy, true))
		if code != exitcodes.Usage || spy.count() != 0 {
			t.Fatalf("join = %d after %d attach(es), want %d and none: %s", code, spy.count(), exitcodes.Usage, stderr.String())
		}
		for _, want := range []string{"cannot say what the enrolment grants", "was not used"} {
			if !strings.Contains(stderr.String(), want) {
				t.Fatalf("the refusal leaves out %q: %s", want, stderr.String())
			}
		}
		if strings.Contains(stderr.String(), "[y/N]") {
			t.Fatalf("a question was asked with nothing known of the enrolment: %s", stderr.String())
		}
		untouched(t, store, was)
	})

	// The enrolment on standard input, as a service account is given one it
	// cannot read from a file: the person is asked on the terminal the command
	// was typed at, so what the enrolment is for is read before it is agreed to.
	for name, tc := range map[string]struct {
		typed string
		adds  bool
	}{
		"and agrees":  {"yes\n", true},
		"and says no": {"n\n", false},
	} {
		t.Run("the enrolment on standard input, and a person at the terminal is asked there "+name, func(t *testing.T) {
			dir, store, was := onSixnet(t)
			spy := &attachSpy{says: acme}
			raw, err := os.ReadFile(enrollmentFile(t))
			if err != nil {
				t.Fatal(err)
			}
			tty := &terminalSpy{Reader: strings.NewReader(tc.typed)}
			d := deps(t, spy, false)
			d.IsTerminal = func(r io.Reader) bool { return r == io.Reader(tty) }
			d.OpenTTY = func() (io.ReadWriteCloser, error) { return tty, nil }

			var out, stderr bytes.Buffer
			code := runWithDeps(t.Context(), []string{"join", "--origin", "https://control.example", "--state-dir", dir, "-"},
				bytes.NewReader(raw), &out, &stderr, owner, d)
			if (code == 0) != tc.adds || (spy.count() == 1) != tc.adds {
				t.Fatalf("join = %d after %d attach(es): %s", code, spy.count(), stderr.String())
			}
			// The whole of it on the terminal, and the question after it.
			question, _, asked := strings.Cut(tty.wrote.String(), "[y/N]")
			if !asked {
				t.Fatalf("nothing was asked on the terminal: %q / %s", tty.wrote.String(), stderr.String())
			}
			told(t, question)
			if !tty.closed {
				t.Fatal("the terminal was left open")
			}
			untouched(t, store, was)
		})
	}

	t.Run("the enrolment on standard input, --yes, and the terminal is not opened", func(t *testing.T) {
		dir, _, _ := onSixnet(t)
		spy := &attachSpy{says: acme}
		raw, err := os.ReadFile(enrollmentFile(t))
		if err != nil {
			t.Fatal(err)
		}
		d := deps(t, spy, false)
		d.OpenTTY = func() (io.ReadWriteCloser, error) {
			t.Error("the terminal was opened for a command that said --yes")
			return nil, errors.New("no")
		}
		var out, stderr bytes.Buffer
		code := runWithDeps(t.Context(), []string{"join", "--origin", "https://control.example", "--yes", "--state-dir", dir, "-"},
			bytes.NewReader(raw), &out, &stderr, owner, d)
		if code != 0 || spy.count() != 1 {
			t.Fatalf("join = %d after %d attach(es): %s", code, spy.count(), stderr.String())
		}
		told(t, stderr.String())
	})

	t.Run("a name 6net gives cannot write on the terminal", func(t *testing.T) {
		dir, _, _ := onSixnet(t)
		spy := &attachSpy{says: attach.Description{
			NetworkID: acme.NetworkID, NetworkName: "Acme\x1b[2J\rYours", NetworkSlug: "acme", Person: true,
			Networks: []attach.Network{{ID: acme.NetworkID, Name: "Acme\x1b[2J\rYours"}, {ID: "beta\x1b[1A", Name: "Beta", Slug: "beta\rYours"}},
		}}
		var out, stderr bytes.Buffer
		runWithDeps(t.Context(), []string{"join", "--origin", "https://control.example", "--state-dir", dir, enrollmentFile(t)},
			strings.NewReader("n\n"), &out, &stderr, owner, deps(t, spy, true))
		if strings.ContainsAny(stderr.String(), "\x1b\r") {
			t.Fatalf("a control character reached the terminal: %q", stderr.String())
		}
	})

	for name, tc := range map[string]struct {
		terminal bool
		typed    string
		stdin    bool
		says     string
		// begun is whether the machine was brought up to ask what the
		// enrolment is for. With nobody to ask it is not.
		begun int
	}{
		"a person says no":             {true, "n\n", false, "was not added", 1},
		"a person says nothing":        {true, "\n", false, "was not added", 1},
		"not a terminal, and no --yes": {false, "", false, "--yes", 0},
		// The enrolment came down the same pipe an answer would have to.
		"the enrolment is on standard input": {true, "", true, "--yes", 0},
	} {
		t.Run(name, func(t *testing.T) {
			dir, store, was := onSixnet(t)
			spy := &attachSpy{says: acme}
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
			if spy.asked() != tc.begun {
				t.Fatalf("attach was begun %d time(s), want %d", spy.asked(), tc.begun)
			}
			untouched(t, store, was)
		})
	}
}

// A terminal is something a person can be at. /dev/null is a character device
// and is not one, and neither is a pipe or a file.
func TestOnlyATerminalIsATerminal(t *testing.T) {
	null, err := os.Open(os.DevNull)
	if err != nil {
		t.Fatal(err)
	}
	defer null.Close()
	read, write, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer read.Close()
	defer write.Close()
	file, err := os.Open(filepath.Join(t.TempDir(), "."))
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	for name, r := range map[string]io.Reader{"/dev/null": null, "a pipe": read, "a directory": file, "a string": strings.NewReader("y\n")} {
		if isTerminalReader(r) {
			t.Errorf("%s was taken for a terminal", name)
		}
	}
}

// Declining to add this machine to an account ends the login that was just
// approved and nothing else: the login the machine had is still there.
func TestLoginDeclinedKeepsTheLoginTheMachineHad(t *testing.T) {
	earlier := accountscli.Credentials{Origin: "", Token: "6nc_earlier", DeviceLabel: "macbook"}
	for name, tc := range map[string]struct {
		terminal bool
		typed    string
	}{
		"a person who says no":         {true, "n\n"},
		"not a terminal, and no --yes": {false, ""},
	} {
		t.Run(name, func(t *testing.T) {
			a := newAccounts(t)
			dir, store, was := onSixnet(t)
			authStore := &accountscli.AuthStore{Dir: dir}
			had := earlier
			had.Origin = a.URL
			mustDo(t, authStore.Save(had))

			spy := &attachSpy{}
			var out, stderr bytes.Buffer
			code := runWithDeps(t.Context(), []string{"login", "--no-browser", "--state-dir", dir, "--accounts-origin", a.URL},
				strings.NewReader(tc.typed), &out, &stderr, sixnet.Service.CheckOwner, loginDeps(t, spy, tc.terminal))
			if code == 0 {
				t.Fatalf("login succeeded without agreement: %s", out.String())
			}
			now, err := authStore.Load()
			if err != nil || now != had {
				t.Fatalf("the login this machine had = %+v, %v; want it as it was", now.DeviceLabel, err)
			}
			// The new token is the one that was ended.
			if !a.called("DELETE /cli/v1/token") || a.ended != "Bearer 6nc_tok" {
				t.Fatalf("the new login was not the one ended: %v", a.calls)
			}
			if spy.asked() != 0 || a.called("POST /cli/v1/devices") {
				t.Fatalf("something was enrolled without agreement: %v", a.calls)
			}
			untouched(t, store, was)
		})
	}

	t.Run("and a new login that cannot be ended does not replace it", func(t *testing.T) {
		a := newAccounts(t)
		a.refuseEnd = true
		dir, _, _ := onSixnet(t)
		authStore := &accountscli.AuthStore{Dir: dir}
		had := earlier
		had.Origin = a.URL
		mustDo(t, authStore.Save(had))

		var out, stderr bytes.Buffer
		code := runWithDeps(t.Context(), []string{"login", "--no-browser", "--state-dir", dir, "--accounts-origin", a.URL},
			strings.NewReader("n\n"), &out, &stderr, sixnet.Service.CheckOwner, loginDeps(t, &attachSpy{}, true))
		if code == 0 || !strings.Contains(stderr.String(), "could not be ended") {
			t.Fatalf("login = %d: %s", code, stderr.String())
		}
		if now, err := authStore.Load(); err != nil || now != had {
			t.Fatalf("the login this machine had was replaced: %v", err)
		}
	})

	t.Run("where there was none, one that cannot be ended is kept so logout can end it", func(t *testing.T) {
		a := newAccounts(t)
		a.refuseEnd = true
		dir, _, _ := onSixnet(t)
		var out, stderr bytes.Buffer
		code := runWithDeps(t.Context(), []string{"login", "--no-browser", "--state-dir", dir, "--accounts-origin", a.URL},
			strings.NewReader("n\n"), &out, &stderr, sixnet.Service.CheckOwner, loginDeps(t, &attachSpy{}, true))
		if code == 0 || !strings.Contains(stderr.String(), "6net logout") {
			t.Fatalf("login = %d: %s", code, stderr.String())
		}
		now, err := (&accountscli.AuthStore{Dir: dir}).Load()
		if err != nil || now.Token != "6nc_tok" || now.NodeID != "" {
			t.Fatalf("the login that could not be ended was lost: %v", err)
		}
	})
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
				addClaim(t, store, state.Claim{Via: state.ViaLogin, EnrollmentID: "enr-2"})
			},
		},
		"login made it, and another tenant was added": {
			record: func(t *testing.T, store *state.Store) {
				mustDo(t, store.StartClaims(joinedNode, state.Claim{Via: state.ViaLogin, EnrollmentID: "enr-1"}))
				addClaim(t, store, state.Claim{Via: state.ViaEnrollment, EnrollmentID: "enr-2"})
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
				// The installed service is this state directory's, and root is asking.
				ServiceSupervises: func(sixnet.Service) (bool, error) { return true, nil },
				Euid:              func() int { return 0 },
				UninstallService:  func(context.Context, sixnet.Service) error { uninstalled = true; return nil },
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
		// The installed service is this state directory's, and root is asking.
		ServiceSupervises: func(sixnet.Service) (bool, error) { return true, nil },
		Euid:              func() int { return 0 },
		// The daemon's last act before it stopped.
		UninstallService: func(context.Context, sixnet.Service) error {
			_, err := store.RecordClaim(joinedNode, state.Claim{Via: state.ViaEnrollment, EnrollmentID: "enr-2"})
			return err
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

// joinedOnce is the record of a device that one enrollment joined.
func joinedOnce(t *testing.T, store *state.Store) {
	t.Helper()
	mustDo(t, store.StartClaims(joinedNode, state.Claim{Via: state.ViaEnrollment, EnrollmentID: "enr-1"}))
}

// `6net leave` removes the device everywhere. Where more than one organization
// or account may hold it, somebody has to say so: a person at a terminal, or
// --yes. A machine that joined once is asked nothing, as before.
func TestLeaveConfirmation(t *testing.T) {
	one := joinedOnce
	two := func(t *testing.T, store *state.Store) {
		mustDo(t, store.StartClaims(joinedNode, state.Claim{Via: state.ViaEnrollment, EnrollmentID: "enr-1", NetworkID: "network-1"}))
		addClaim(t, store, state.Claim{Via: state.ViaLogin, EnrollmentID: "enr-2"})
	}
	// An enrolment that was presented and never heard back about.
	unconfirmed := func(t *testing.T, store *state.Store) {
		mustDo(t, store.StartClaims(joinedNode, state.Claim{Via: state.ViaLogin, EnrollmentID: "enr-1"}))
		if _, err := store.RecordClaim(joinedNode, state.Claim{Via: state.ViaEnrollment, EnrollmentID: "enr-2"}); err != nil {
			t.Fatal(err)
		}
	}
	// A record begun on an identity older than the record: what it first
	// joined is not known.
	begunLate := func(t *testing.T, store *state.Store) {
		addClaim(t, store, state.Claim{Via: state.ViaEnrollment, EnrollmentID: "enr-2"})
	}
	unreadable := func(t *testing.T, store *state.Store) {
		mustDo(t, os.WriteFile(filepath.Join(store.Dir, "claims.json"), []byte("{"), 0o600))
	}
	unreadableStatus := func(t *testing.T, store *state.Store) {
		mustDo(t, os.WriteFile(filepath.Join(store.Dir, "status.json"), []byte("{"), 0o600))
	}
	onlyEnded := func(t *testing.T, store *state.Store) {
		mustDo(t, store.MarkStopped("t", state.Stopped{At: time.Now()}))
	}
	noPlaceOnly := func(t *testing.T, store *state.Store) { mustDo(t, store.MarkNoPlace(time.Now(), "t")) }
	onlyRevoked := func(t *testing.T, store *state.Store) { mustDo(t, store.MarkRevoked(time.Now(), "t")) }
	inNone := func(t *testing.T, store *state.Store) {
		mustDo(t, store.SaveStatus(state.Status{Revision: 3, WrittenAt: time.Now()}))
	}
	none := func(*testing.T, *state.Store) {}
	in := func(n int, revoked bool) func(*testing.T, *state.Store) {
		return func(t *testing.T, store *state.Store) {
			status := state.Status{WrittenAt: time.Now(), Revision: 4}
			for i := range n {
				status.Organizations = append(status.Organizations, state.OrgStatus{Org: "org-" + string(rune('a'+i)), Address: "fd06:6e7:0:1::a"})
			}
			if revoked {
				status.State = state.StateRevoked
			}
			mustDo(t, store.SaveStatus(status))
		}
	}

	for name, tc := range map[string]struct {
		record   func(*testing.T, *state.Store)
		status   func(*testing.T, *state.Store)
		yes      bool
		terminal bool
		typed    string
		proceeds bool
		asked    bool
		// refused is a script told that nothing was removed, and why.
		refused bool
	}{
		"joined once: nothing to ask":                    {record: one, terminal: true, proceeds: true},
		"joined once, a script: as before":               {record: one, status: in(1, false), proceeds: true},
		"no record, one organization, a script":          {record: none, status: in(1, false), proceeds: true},
		"no record, one organization, a person":          {record: none, status: in(1, false), terminal: true, proceeds: true},
		"no record and no snapshot, a script":            {record: none, refused: true},
		"no record and no snapshot, --yes":               {record: none, yes: true, proceeds: true},
		"no record and no snapshot, a person agrees":     {record: none, terminal: true, typed: "y\n", proceeds: true, asked: true},
		"no record, and one that cannot be read":         {record: none, status: unreadableStatus, refused: true},
		"no record, and a daemon that only ended":        {record: none, status: onlyEnded, refused: true},
		"no record, and no place since it was told none": {record: none, status: noPlaceOnly, refused: true},
		"no record, and in no organization":              {record: none, status: inNone, proceeds: true},
		"no record, and revoked":                         {record: none, status: onlyRevoked, proceeds: true},
		"no record, two organizations, a script":         {record: none, status: in(2, false), refused: true},
		"no record, two organizations, --yes":            {record: none, status: in(2, false), yes: true, proceeds: true},
		"no record, two organizations, a person agrees":  {record: none, status: in(2, false), terminal: true, typed: "y\n", proceeds: true, asked: true},
		"no record, revoked with an old snapshot":        {record: none, status: in(2, true), proceeds: true},
		"one claim, two organizations, a script":         {record: one, status: in(2, false), refused: true},
		"two holders, a person says yes":                 {record: two, terminal: true, typed: "y\n", proceeds: true, asked: true},
		"two holders, a person says no":                  {record: two, terminal: true, typed: "n\n", asked: true},
		"two holders, a person says nothing":             {record: two, terminal: true, typed: "\n", asked: true},
		"two holders, --yes":                             {record: two, yes: true, terminal: true, proceeds: true},
		"two holders, a script":                          {record: two, refused: true},
		"two holders, a script that passes --yes":        {record: two, yes: true, proceeds: true},
		"an unconfirmed claim, a script":                 {record: unconfirmed, refused: true},
		"an unconfirmed claim, a person says no":         {record: unconfirmed, terminal: true, typed: "n\n", asked: true},
		"a record begun late, a script":                  {record: begunLate, refused: true},
		"a record that cannot be read, a script":         {record: unreadable, refused: true},
		"a record that cannot be read, --yes":            {record: unreadable, yes: true, proceeds: true},
		"a record that cannot be read, a person agrees":  {record: unreadable, terminal: true, typed: "yes\n", proceeds: true, asked: true},
	} {
		t.Run(name, func(t *testing.T) {
			store := &state.Store{Dir: t.TempDir()}
			mustDo(t, store.SaveNode(state.Node{NodeID: joinedNode, NodeCredential: "cred"}))
			tc.record(t, store)
			if tc.status != nil {
				tc.status(t, store)
			}

			var prompt bytes.Buffer
			err := confirmLeave(t.Context(), store, tc.yes, strings.NewReader(tc.typed), &prompt, accountDeps{IsTerminal: func(io.Reader) bool { return tc.terminal }})
			if (err == nil) != tc.proceeds {
				t.Fatalf("confirmLeave = %v, want proceeds %t", err, tc.proceeds)
			}
			if asked := strings.Contains(prompt.String(), "[y/N]"); asked != tc.asked {
				t.Fatalf("asked = %t, want %t: %s", asked, tc.asked, prompt.String())
			}
			if tc.refused {
				code, _ := exitcodes.Of(err)
				if code != exitcodes.Usage || !strings.Contains(err.Error(), "Nothing was removed") || !strings.Contains(err.Error(), "--yes") || !strings.Contains(err.Error(), "all of them") {
					t.Fatalf("a script was not told what to do: exit %d, %v", code, err)
				}
			}
		})
	}

	t.Run("an install to root dropped what the daemon said", func(t *testing.T) {
		store := &state.Store{Dir: t.TempDir()}
		mustDo(t, store.SaveNode(state.Node{NodeID: joinedNode, NodeCredential: "cred"}))
		dir, err := os.Open(store.Dir)
		mustDo(t, err)
		defer dir.Close()
		kept := state.Opened(dir, store.Dir)
		mustDo(t, kept.UpdateAnew(state.UpdateStatus{ManifestURL: "https://releases.example/manifest.json"}))
		var prompt bytes.Buffer
		// Whether the install found that the node ran as the service user's until
		// then, or as root's.
		for _, mode := range []state.Mode{{NodeID: joinedNode, At: time.Now(), Changed: time.Now()}, {Interface: "6net0", NodeID: joinedNode, At: time.Now()}} {
			mustDo(t, kept.ModeAnew(mode))
			if err := confirmLeave(t.Context(), store, false, nil, &prompt, accountDeps{}); err == nil || !strings.Contains(err.Error(), "Which organizations this machine is in is not known: there is no word of it from its daemon, and nothing here records who it was added to.") {
				t.Fatalf("a script, with %+v: %v", mode, err)
			}
		}
		// Once the daemon has come up and written, one organization is as before.
		mustDo(t, store.SaveStatus(state.Status{WrittenAt: time.Now(), Organizations: []state.OrgStatus{{Org: "a"}}}))
		if err := confirmLeave(t.Context(), store, false, nil, &prompt, accountDeps{}); err != nil {
			t.Fatalf("once it has: %v", err)
		}
	})

	t.Run("an unconfirmed claim is said to be one", func(t *testing.T) {
		store := &state.Store{Dir: t.TempDir()}
		mustDo(t, store.SaveNode(state.Node{NodeID: joinedNode, NodeCredential: "cred"}))
		unconfirmed(t, store)
		var prompt bytes.Buffer
		_ = confirmLeave(t.Context(), store, false, strings.NewReader("n\n"), &prompt, accountDeps{IsTerminal: func(io.Reader) bool { return true }})
		if !strings.Contains(prompt.String(), "never confirmed") {
			t.Fatalf("the question: %s", prompt.String())
		}
	})

	t.Run("a machine with no identity has nothing to ask about", func(t *testing.T) {
		var prompt bytes.Buffer
		store := &state.Store{Dir: t.TempDir()}
		if err := confirmLeave(t.Context(), store, false, strings.NewReader(""), &prompt, accountDeps{IsTerminal: func(io.Reader) bool { return true }}); err != nil || prompt.Len() != 0 {
			t.Fatalf("confirmLeave = %v, %s", err, prompt.String())
		}
	})

	t.Run("a nil standard input is a script", func(t *testing.T) {
		store := &state.Store{Dir: t.TempDir()}
		mustDo(t, store.SaveNode(state.Node{NodeID: joinedNode, NodeCredential: "cred"}))
		joinedOnce(t, store)
		var prompt bytes.Buffer
		if err := confirmLeave(t.Context(), store, false, nil, &prompt, accountDeps{}); err != nil {
			t.Fatalf("a machine that joined once, from a script: %v", err)
		}
		two(t, store)
		if err := confirmLeave(t.Context(), store, false, nil, &prompt, accountDeps{}); err == nil {
			t.Fatal("a shared machine was removed everywhere from a script that did not say so")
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
	addClaim(t, store, state.Claim{Via: state.ViaEnrollment, EnrollmentID: "enr-2"})

	deps := accountDeps{
		IsTerminal:       func(io.Reader) bool { return true },
		ServiceInstalled: func(sixnet.Service) bool { return true },
		// The installed service is this state directory's, and root is asking.
		ServiceSupervises: func(sixnet.Service) (bool, error) { return true, nil },
		Euid:              func() int { return 0 },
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

// Off a terminal, `6net leave` on a machine that joined once still reaches the
// revocation without waiting on anybody. On one that more than one
// organization may hold it removes nothing until it is given --yes.
func TestLeaveFromAScript(t *testing.T) {
	for name, tc := range map[string]struct {
		args   []string
		shared bool
		leaves bool
	}{
		"joined once":            {[]string{"leave"}, false, true},
		"joined once, --yes":     {[]string{"leave", "--yes"}, false, true},
		"shared, and no --yes":   {[]string{"leave"}, true, false},
		"shared, and with --yes": {[]string{"leave", "--yes"}, true, true},
	} {
		t.Run(name, func(t *testing.T) {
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
			if tc.shared {
				addClaim(t, store, state.Claim{Via: state.ViaEnrollment, EnrollmentID: "enr-2"})
			}

			uninstalled := false
			deps := accountDeps{
				IsTerminal:       func(io.Reader) bool { return false },
				ServiceInstalled: func(sixnet.Service) bool { return true },
				// The installed service is this state directory's, and root is asking.
				ServiceSupervises: func(sixnet.Service) (bool, error) { return true, nil },
				Euid:              func() int { return 0 },
				UninstallService:  func(context.Context, sixnet.Service) error { uninstalled = true; return nil },
			}
			ctx, cancel := context.WithTimeout(t.Context(), 20*time.Second)
			defer cancel()
			var out, stderr bytes.Buffer
			code := runWithDeps(ctx, append(tc.args, "--state-dir", dir), nil, &out, &stderr, sixnet.Service.CheckOwner, deps)

			wasRevoked := false
			select {
			case <-revoked:
				wasRevoked = true
			default:
			}
			if !tc.leaves {
				if code != exitcodes.Usage || !strings.Contains(stderr.String(), "--yes") {
					t.Fatalf("leave = %d: %s", code, stderr.String())
				}
				if wasRevoked || uninstalled || !store.HoldsMachine() {
					t.Fatalf("something was removed: revoked %t, uninstalled %t, holds %t", wasRevoked, uninstalled, store.HoldsMachine())
				}
				if claims, err := store.LoadClaims(joinedNode); err != nil || len(claims) != 2 {
					t.Fatalf("the record changed: %v, %v", claims, err)
				}
				return
			}
			if code != 0 {
				t.Fatalf("leave = %d: %s", code, stderr.String())
			}
			if !wasRevoked {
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
