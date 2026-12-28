package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/accountscli"
	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/sixnet"
)

const bindFailed = "binding the CLI token failed"

// notFoundUntil is the accounts service not seeing the machine in the
// account's network until the nth ask to bind.
func notFoundUntil(n int) func(int) (int, string) {
	return func(try int) (int, string) {
		if try < n {
			return http.StatusNotFound, "not_found"
		}
		return http.StatusOK, ""
	}
}

// loginOnAnAttached runs `6net login --yes` on a machine another tenant
// enrolled, and answers the waits the command made once it had begun to bind.
func loginOnAnAttached(t *testing.T, a *accounts, sleep func(context.Context, time.Duration) error) (code int, out, stderr string, waits []time.Duration, dir string) {
	t.Helper()
	dir, _, _ = onSixnet(t)
	deps := loginDeps(t, &attachSpy{}, false)
	var mu sync.Mutex
	deps.Sleep = func(ctx context.Context, d time.Duration) error {
		a.mu.Lock()
		binding := a.binds > 0
		a.mu.Unlock()
		if !binding {
			return nil
		}
		mu.Lock()
		waits = append(waits, d)
		mu.Unlock()
		if sleep != nil {
			return sleep(ctx, d)
		}
		return nil
	}
	var o, e bytes.Buffer
	code = runWithDeps(t.Context(), []string{"login", "--no-browser", "--yes", "--state-dir", dir, "--accounts-origin", a.URL},
		nil, &o, &e, sixnet.Service.CheckOwner, deps)
	return code, o.String(), e.String(), waits, dir
}

func total(waits []time.Duration) (sum time.Duration) {
	for _, w := range waits {
		sum += w
	}
	return sum
}

// The machine was added, and the account does not see it in its network for
// a moment: the bind is asked again and the person sees a login that worked.
func TestLoginWaitsForTheAccountToSeeAMachineItJustAdded(t *testing.T) {
	for name, c := range map[string]struct {
		seenAt int
		waits  []time.Duration
		says   bool
	}{
		"seen at once":            {seenAt: 1},
		"seen at the second ask":  {seenAt: 2, waits: bindWaits[:1]},
		"seen within two seconds": {seenAt: 3, waits: bindWaits[:2]},
		"seen after two seconds":  {seenAt: 5, waits: bindWaits[:4], says: true},
		"seen at the very last":   {seenAt: len(bindWaits) + 1, waits: bindWaits, says: true},
		// Said when two seconds have been waited and another wait begins.
		"seen as the two seconds pass": {seenAt: 4, waits: bindWaits[:3]},
	} {
		t.Run(name, func(t *testing.T) {
			a := newAccounts(t)
			a.bind = notFoundUntil(c.seenAt)
			code, out, stderr, waits, dir := loginOnAnAttached(t, a, nil)
			if code != 0 {
				t.Fatalf("login = %d: %s", code, stderr)
			}
			if strings.Contains(stderr, bindFailed) || strings.Contains(stderr, "not_found") || strings.Contains(stderr, "404") {
				t.Fatalf("the person was shown an error for a bind that worked: %s", stderr)
			}
			if !strings.Contains(out, "was added to the account") {
				t.Fatalf("the login does not say the machine was added: %s", out)
			}
			if !slices.Equal(waits, c.waits) {
				t.Fatalf("waited %v, want %v", waits, c.waits)
			}
			if a.binds != c.seenAt || a.bound != joinedNode {
				t.Fatalf("asked to bind %d time(s), bound %q: want %d and %q", a.binds, a.bound, c.seenAt, joinedNode)
			}
			if got := strings.Count(stderr, bindWaiting); got != map[bool]int{false: 0, true: 1}[c.says] {
				t.Fatalf("said that it was waiting %d time(s), want said: %t\n%s", got, c.says, stderr)
			}
			if creds, err := (&accountscli.AuthStore{Dir: dir}).Load(); err != nil || creds.NodeID != joinedNode {
				t.Fatalf("the login written down is for %q, %v", creds.NodeID, err)
			}
		})
	}
}

// The waits grow, and are thirty seconds in all.
func TestTheWaitsForABindGrowToHalfAMinute(t *testing.T) {
	if got := total(bindWaits); got != 30*time.Second {
		t.Fatalf("the waits add up to %v, want 30s", got)
	}
	if !slices.IsSorted(bindWaits) || bindWaits[0] > time.Second {
		t.Fatalf("the waits do not grow from a short one: %v", bindWaits)
	}
}

// The account never sees the machine, as it never does when the device is
// another account's: after the whole wait the person is told what they were
// told before, with the same status.
func TestLoginGivesUpOnAMachineTheAccountNeverSees(t *testing.T) {
	// What a bind that fails says and exits with, taken from a status that
	// is not waited on.
	plain := newAccounts(t)
	plain.bind = func(int) (int, string) { return http.StatusForbidden, "forbidden" }
	wantCode, _, _, _, _ := loginOnAnAttached(t, plain, nil)

	a := newAccounts(t)
	a.bind = func(int) (int, string) { return http.StatusNotFound, "not_found" }
	code, out, stderr, waits, dir := loginOnAnAttached(t, a, nil)
	if code == 0 || code != wantCode {
		t.Fatalf("login = %d, want %d as for any bind that fails: %s", code, wantCode, stderr)
	}
	want := "this machine was added to the account as " + joinedNode + ", but binding the CLI token failed (accounts service answered 404 not_found); run `6net login` again to bind"
	if !strings.Contains(stderr, want) {
		t.Fatalf("login says:\n%s\nwant:\n%s", stderr, want)
	}
	if strings.Contains(out, "Logged in as") {
		t.Fatalf("a login that was not bound was said to have worked: %s", out)
	}
	if !slices.Equal(waits, bindWaits) || a.binds != len(bindWaits)+1 {
		t.Fatalf("asked %d time(s) and waited %v (%v): want %d asks and %v", a.binds, waits, total(waits), len(bindWaits)+1, bindWaits)
	}
	if strings.Count(stderr, bindWaiting) != 1 {
		t.Fatalf("said that it was waiting other than once:\n%s", stderr)
	}
	// As before: the login is kept, unbound, for the next `6net login`.
	if creds, err := (&accountscli.AuthStore{Dir: dir}).Load(); err != nil || creds.NodeID != "" || creds.Token == "" {
		t.Fatalf("the login written down is %q for %q, %v", creds.Token, creds.NodeID, err)
	}
}

// An accounts service that can tell a machine it is still to list from one
// that is another account's answers the first 503 retry, with the wait it
// gives any caller. It is waited on as 404 not_found is: by the same waits,
// one ask to a try, whatever wait the answer names.
func TestLoginWaitsOnAnAccountsServiceThatSaysToAskAgain(t *testing.T) {
	retry := func(int) (int, string) { return http.StatusServiceUnavailable, "retry" }
	for name, c := range map[string]struct {
		bind       func(int) (int, string)
		retryAfter string
		asks       int
		waits      []time.Duration
	}{
		"listed at the second ask": {
			bind: func(n int) (int, string) {
				if n < 2 {
					return retry(n)
				}
				return http.StatusOK, ""
			},
			retryAfter: "2", asks: 2, waits: bindWaits[:1],
		},
		"listed at the fourth, with no wait named": {
			bind: func(n int) (int, string) {
				if n < 4 {
					return retry(n)
				}
				return http.StatusOK, ""
			},
			asks: 4, waits: bindWaits[:3],
		},
		// A long wait named is not waited, nor added to the command's own.
		"listed at the last ask, each answer naming ten seconds": {
			bind: func(n int) (int, string) {
				if n <= len(bindWaits) {
					return retry(n)
				}
				return http.StatusOK, ""
			},
			retryAfter: "10", asks: len(bindWaits) + 1, waits: bindWaits,
		},
		"the two answers in turn": {
			bind: func(n int) (int, string) {
				switch {
				case n > 5:
					return http.StatusOK, ""
				case n%2 == 0:
					return http.StatusNotFound, "not_found"
				}
				return retry(n)
			},
			retryAfter: "2", asks: 6, waits: bindWaits[:5],
		},
	} {
		t.Run(name, func(t *testing.T) {
			a := newAccounts(t)
			a.bind, a.bindRetryAfter = c.bind, c.retryAfter
			code, out, stderr, waits, dir := loginOnAnAttached(t, a, nil)
			if code != 0 || strings.Contains(stderr, bindFailed) || !strings.Contains(out, "was added to the account") {
				t.Fatalf("login = %d: %s\n%s", code, stderr, out)
			}
			// One ask to a try: a try that asked three times, as a bind
			// anywhere else does, would show here as more asks than waits.
			if a.binds != c.asks || !slices.Equal(waits, c.waits) {
				t.Fatalf("asked %d time(s) and waited %v: want %d and %v", a.binds, waits, c.asks, c.waits)
			}
			if creds, err := (&accountscli.AuthStore{Dir: dir}).Load(); err != nil || creds.NodeID != joinedNode {
				t.Fatalf("the login written down is for %q, %v", creds.NodeID, err)
			}
		})
	}
}

// And one that never lists it is given up on after the same ten asks and
// thirty seconds, with what a bind that fails has always said.
func TestLoginGivesUpOnAnAccountsServiceThatAlwaysSaysToAskAgain(t *testing.T) {
	a := newAccounts(t)
	a.bind = func(int) (int, string) { return http.StatusServiceUnavailable, "retry" }
	a.bindRetryAfter = "2"
	code, out, stderr, waits, dir := loginOnAnAttached(t, a, nil)
	want := "this machine was added to the account as " + joinedNode + ", but binding the CLI token failed (accounts service answered 503 retry"
	if code == 0 || !strings.Contains(stderr, want) || !strings.Contains(stderr, "run `6net login` again to bind") {
		t.Fatalf("login = %d and says:\n%s\nwant:\n%s", code, stderr, want)
	}
	if strings.Contains(out, "Logged in as") {
		t.Fatalf("a login that was not bound was said to have worked: %s", out)
	}
	if a.binds != len(bindWaits)+1 || !slices.Equal(waits, bindWaits) || total(waits) != 30*time.Second {
		t.Fatalf("asked %d time(s) and waited %v (%v): want %d asks and %v", a.binds, waits, total(waits), len(bindWaits)+1, bindWaits)
	}
	if strings.Count(stderr, bindWaiting) != 1 {
		t.Fatalf("said that it was waiting other than once:\n%s", stderr)
	}
	if creds, err := (&accountscli.AuthStore{Dir: dir}).Load(); err != nil || creds.NodeID != "" || creds.Token == "" {
		t.Fatalf("the login written down is %q for %q, %v", creds.Token, creds.NodeID, err)
	}
}

// Only 404 not_found and 503 retry are waited on. Anything else is an answer.
func TestLoginDoesNotAskAgainForAnyOtherAnswer(t *testing.T) {
	for name, c := range map[string]struct {
		status int
		code   string
		says   string
	}{
		"404 with another code":   {http.StatusNotFound, "not_enrolled", "404 not_enrolled"},
		"404 with no code":        {http.StatusNotFound, "", "404"},
		"not_found, another 4xx":  {http.StatusConflict, "not_found", "409 not_found"},
		"not_found, 410":          {http.StatusGone, "not_found", "410 not_found"},
		"bound elsewhere":         {http.StatusConflict, "bound_elsewhere", "409 bound_elsewhere"},
		"forbidden":               {http.StatusForbidden, "forbidden", "owner"},
		"credentials refused":     {http.StatusUnauthorized, "unauthorized", "401 unauthorized"},
		"rate limited":            {http.StatusTooManyRequests, "rate_limited", "rate limited"},
		"a server error":          {http.StatusInternalServerError, "", "500"},
		"unavailable, no retry":   {http.StatusServiceUnavailable, "unavailable", "503 unavailable"},
		"not ready":               {http.StatusServiceUnavailable, "not_ready", "503 not_ready"},
		"retry, another 5xx":      {http.StatusBadGateway, "retry", "502 retry"},
		"retry, a 4xx":            {http.StatusConflict, "retry", "409 retry"},
		"unprocessable not_found": {http.StatusUnprocessableEntity, "not_found", "422 not_found"},
	} {
		t.Run(name, func(t *testing.T) {
			a := newAccounts(t)
			a.bind = func(int) (int, string) { return c.status, c.code }
			code, _, stderr, waits, _ := loginOnAnAttached(t, a, nil)
			if code == 0 || !strings.Contains(stderr, bindFailed) || !strings.Contains(stderr, c.says) {
				t.Fatalf("login = %d, want the bind's failure with %q: %s", code, c.says, stderr)
			}
			if a.binds != 1 || len(waits) != 0 {
				t.Fatalf("asked %d time(s), waited %v: want one ask and no wait", a.binds, waits)
			}
			if strings.Contains(stderr, bindWaiting) {
				t.Fatalf("said that it was waiting: %s", stderr)
			}
		})
	}
}

// Ctrl-C ends the wait at once: nothing more is asked, and the person is
// told that the machine was added and the login is not bound.
func TestACancelledLoginStopsWaitingToBind(t *testing.T) {
	a := newAccounts(t)
	a.bind = func(int) (int, string) { return http.StatusNotFound, "not_found" }
	code, _, stderr, waits, _ := loginOnAnAttached(t, a, func(context.Context, time.Duration) error {
		return context.Canceled
	})
	if code == 0 || !strings.Contains(stderr, bindFailed) || !strings.Contains(stderr, "context canceled") || !strings.Contains(stderr, "was added to the account") {
		t.Fatalf("login = %d: %s", code, stderr)
	}
	if a.binds != 1 || len(waits) != 1 {
		t.Fatalf("asked %d time(s) and began %d wait(s) after it was cancelled", a.binds, len(waits))
	}
}

// And the wait the command makes itself, with no clock put in its place,
// ends when the command is cancelled and not when the time is up.
func TestTheCommandsOwnWaitEndsWhenItIsCancelled(t *testing.T) {
	ctx, cancel := context.WithCancel(t.Context())
	done := make(chan error, 1)
	began := time.Now()
	go func() { done <- accountDeps{}.sleep(ctx, time.Hour) }()
	cancel()
	select {
	case err := <-done:
		if !errors.Is(err, context.Canceled) {
			t.Fatalf("sleep = %v, want context.Canceled", err)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("the wait went on after the command was cancelled")
	}
	if err := (accountDeps{}).sleep(t.Context(), time.Millisecond); err != nil {
		t.Fatalf("a wait that was not cancelled = %v", err)
	}
	if time.Since(began) > 10*time.Second {
		t.Fatal("the waits took longer than they were for")
	}

	// Through the whole command, with waits of an hour: cancelled a moment
	// after the first answer, which is while it waits for the second ask.
	was := bindWaits
	bindWaits = []time.Duration{time.Hour, time.Hour}
	defer func() { bindWaits = was }()
	a := newAccounts(t)
	a.bind = func(int) (int, string) { return http.StatusNotFound, "not_found" }
	dir, _, _ := onSixnet(t)
	deps := loginDeps(t, &attachSpy{}, false)
	deps.Sleep = nil
	ctx, cancel = context.WithCancel(t.Context())
	defer cancel()
	deps.HTTPClient = &http.Client{Transport: &cancelAfterBind{cancel: cancel, after: 200 * time.Millisecond}}
	var out, stderr bytes.Buffer
	began = time.Now()
	code := runWithDeps(ctx, []string{"login", "--no-browser", "--yes", "--state-dir", dir, "--accounts-origin", a.URL},
		nil, &out, &stderr, sixnet.Service.CheckOwner, deps)
	if code == 0 || !strings.Contains(stderr.String(), bindFailed) || !strings.Contains(stderr.String(), "context canceled") {
		t.Fatalf("login = %d: %s", code, stderr.String())
	}
	if took := time.Since(began); took > time.Minute {
		t.Fatalf("a cancelled login took %v", took)
	}
	if a.binds != 1 {
		t.Fatalf("asked to bind %d time(s), want one and none after the cancel", a.binds)
	}
}

// cancelAfterBind cancels the command a moment after the service has answered
// the first ask to bind, so that it is cancelled while it waits for the next.
type cancelAfterBind struct {
	cancel context.CancelFunc
	after  time.Duration
	once   sync.Once
}

func (c *cancelAfterBind) RoundTrip(r *http.Request) (*http.Response, error) {
	resp, err := http.DefaultTransport.RoundTrip(r)
	if r.Method == http.MethodPut && r.URL.Path == "/cli/v1/device" {
		c.once.Do(func() { time.AfterFunc(c.after, c.cancel) })
	}
	return resp, err
}

// A first join's bind is asked once. The device could not have said anything
// before it had its address, so there is nothing still to come.
func TestAFirstJoinsBindIsNotAskedAgain(t *testing.T) {
	const nodeID = "01950000-0000-7000-8000-000000000099"
	caPEM := testCA(t)
	var mu sync.Mutex
	binds := 0
	var srv *httptest.Server
	srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch r.Method + " " + r.URL.Path {
		case "POST /oauth/device_authorization":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"device_code": "dc", "user_code": "BCDF-GHJK", "verification_uri": srv.URL + "/device", "expires_in": 600, "interval": 1,
			})
		case "POST /oauth/token":
			_ = json.NewEncoder(w).Encode(map[string]string{"access_token": "6nc_tok", "token_type": "Bearer"})
		case "POST /cli/v1/devices":
			w.WriteHeader(http.StatusCreated)
			_ = json.NewEncoder(w).Encode(map[string]any{
				"version": 1,
				"enrollment": map[string]any{
					"enrollment_id": "enr-100", "preauth_key": "preauth", "nonce": "nonce",
					"head_url": "https://head.example", "expires_at": time.Now().Add(10 * time.Minute).UTC().Format(time.RFC3339),
					"gateway_addr": "fd06:6e7:0:1::1", "gateway_port": 443, "gateway_ca": caPEM,
				},
			})
		case "PUT /cli/v1/device":
			mu.Lock()
			binds++
			mu.Unlock()
			w.WriteHeader(http.StatusNotFound)
			_ = json.NewEncoder(w).Encode(map[string]string{"error": "not_found"})
		default:
			t.Errorf("unexpected %s %s", r.Method, r.URL.Path)
			w.WriteHeader(http.StatusInternalServerError)
		}
	}))
	defer srv.Close()

	var waits []time.Duration
	deps := accountDeps{
		Sleep: func(_ context.Context, d time.Duration) error {
			mu.Lock()
			defer mu.Unlock()
			if binds > 0 {
				waits = append(waits, d)
			}
			return nil
		},
		JoinAndExchange: func(_ context.Context, env enroll.Env, store *state.Store) (state.Node, error) {
			node := state.Node{NodeID: nodeID, NodeCredential: "cred", LastRevision: state.NoRevision, HeadURL: env.HeadURL, Hostname: env.Hostname,
				GatewayAddr: env.GatewayAddr.Addr().String(), GatewayPort: int(env.GatewayAddr.Port()), CAPEM: env.GatewayCA}
			return node, store.SaveNode(node)
		},
		IsTerminal: func(io.Reader) bool { return false },
		Hostname:   func() (string, error) { return "laptop", nil },
	}
	var out, stderr bytes.Buffer
	code := runWithDeps(t.Context(), []string{"login", "--no-browser", "--state-dir", t.TempDir(), "--accounts-origin", srv.URL},
		nil, &out, &stderr, sixnet.Service.CheckOwner, deps)
	want := "device joined as " + nodeID + ", but binding the CLI token failed (accounts service answered 404 not_found); run `6net login` again to bind"
	if code == 0 || !strings.Contains(stderr.String(), want) {
		t.Fatalf("login = %d: %s", code, stderr.String())
	}
	if binds != 1 || len(waits) != 0 || strings.Contains(stderr.String(), bindWaiting) {
		t.Fatalf("a first join's bind was asked %d time(s), with waits %v: %s", binds, waits, stderr.String())
	}
}
