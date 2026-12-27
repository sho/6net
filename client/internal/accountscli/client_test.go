package accountscli

import (
	"context"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"
)

func testGatewayCA(t *testing.T) string {
	t.Helper()
	srv := httptest.NewTLSServer(nil)
	defer srv.Close()
	return string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: srv.Certificate().Raw}))
}

func TestDeviceAuthAndWaitForToken(t *testing.T) {
	var mu sync.Mutex
	var authReq map[string]any
	polls := 0

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/oauth/device_authorization":
			if r.Method != http.MethodPost {
				t.Errorf("unexpected method %s", r.Method)
			}
			var body map[string]any
			_ = json.NewDecoder(r.Body).Decode(&body)
			mu.Lock()
			authReq = body
			mu.Unlock()
			_ = json.NewEncoder(w).Encode(map[string]any{
				"device_code":               "dev_code_secret_1",
				"user_code":                 "BCDF-GHJK",
				"verification_uri":          "https://login.6net.io/device",
				"verification_uri_complete": "https://login.6net.io/device?user_code=BCDF-GHJK",
				"expires_in":                600,
				"interval":                  5,
			})
		case "/oauth/token":
			var body map[string]string
			_ = json.NewDecoder(r.Body).Decode(&body)
			if body["grant_type"] != DeviceCodeGrantType || body["client_id"] != ClientID || body["device_code"] != "dev_code_secret_1" {
				t.Errorf("unexpected token request body: %v", body)
			}
			mu.Lock()
			polls++
			n := polls
			mu.Unlock()
			switch n {
			case 1:
				w.WriteHeader(http.StatusBadRequest)
				_ = json.NewEncoder(w).Encode(map[string]string{"error": "authorization_pending"})
			case 2:
				w.WriteHeader(http.StatusBadRequest)
				_ = json.NewEncoder(w).Encode(map[string]string{"error": "slow_down"})
			default:
				_ = json.NewEncoder(w).Encode(map[string]string{
					"access_token": "6nc_issued_token_abc",
					"token_type":   "Bearer",
				})
			}
		default:
			t.Errorf("unexpected path %s", r.URL.Path)
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer srv.Close()

	now := time.Date(2026, 12, 17, 12, 0, 0, 0, time.UTC)
	var sleeps []time.Duration
	c := &Client{
		BaseURL: srv.URL,
		Now:     func() time.Time { return now },
		Sleep: func(_ context.Context, d time.Duration) error {
			sleeps = append(sleeps, d)
			now = now.Add(d)
			return nil
		},
	}

	auth, err := c.StartDeviceAuth(t.Context(), "workstation", "01950000-0000-7000-8000-000000000042")
	if err != nil {
		t.Fatalf("StartDeviceAuth: %v", err)
	}
	if authReq["client_id"] != ClientID || authReq["device_label"] != "workstation" || authReq["node_id"] != "01950000-0000-7000-8000-000000000042" {
		t.Fatalf("unexpected device_authorization payload: %v", authReq)
	}

	tok, err := c.WaitForToken(t.Context(), auth)
	if err != nil {
		t.Fatalf("WaitForToken: %v", err)
	}
	if tok.AccessToken != "6nc_issued_token_abc" {
		t.Fatalf("unexpected token: %q", tok.AccessToken)
	}
	// Expect 5s (before poll 1), 5s (before poll 2 after pending), 10s (before poll 3 after slow_down +5s).
	wantSleeps := []time.Duration{5 * time.Second, 5 * time.Second, 10 * time.Second}
	if len(sleeps) != len(wantSleeps) {
		t.Fatalf("sleeps = %v, want %v", sleeps, wantSleeps)
	}
	for i := range wantSleeps {
		if sleeps[i] != wantSleeps[i] {
			t.Fatalf("sleep[%d] = %v, want %v", i, sleeps[i], wantSleeps[i])
		}
	}
}

func TestWaitForTokenErrorsAndCancellation(t *testing.T) {
	for _, code := range []string{"access_denied", "expired_token"} {
		t.Run(code, func(t *testing.T) {
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				w.Header().Set("Content-Type", "application/json")
				w.WriteHeader(http.StatusBadRequest)
				_ = json.NewEncoder(w).Encode(map[string]string{"error": code})
			}))
			defer srv.Close()

			c := &Client{
				BaseURL: srv.URL,
				Sleep:   func(context.Context, time.Duration) error { return nil },
			}
			_, err := c.WaitForToken(t.Context(), DeviceAuthResponse{DeviceCode: "dc", Interval: 1, ExpiresIn: 60})
			var apiErr *APIError
			if !errors.As(err, &apiErr) || apiErr.Code != code {
				t.Fatalf("got err %v, want APIError %s", err, code)
			}
		})
	}

	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	c := &Client{BaseURL: "http://127.0.0.1:1"}
	_, err := c.WaitForToken(ctx, DeviceAuthResponse{DeviceCode: "dc", Interval: 5, ExpiresIn: 60})
	if !errors.Is(err, context.Canceled) {
		t.Fatalf("expected context.Canceled, got %v", err)
	}
}

func TestEnrolRetriesSameKeyThenRotatesAfter20s(t *testing.T) {
	caPEM := testGatewayCA(t)
	now := time.Date(2026, 12, 17, 12, 0, 0, 0, time.UTC)

	var keys []string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer 6nc_tok" {
			t.Errorf("missing auth header")
		}
		key := r.Header.Get("Idempotency-Key")
		keys = append(keys, key)
		w.Header().Set("Content-Type", "application/json")

		switch len(keys) {
		case 1:
			w.Header().Set("Retry-After", "5")
			w.WriteHeader(http.StatusServiceUnavailable)
			_ = json.NewEncoder(w).Encode(map[string]string{"error": "not_ready"})
		case 2:
			w.Header().Set("Retry-After", "10")
			w.WriteHeader(http.StatusServiceUnavailable)
			_ = json.NewEncoder(w).Encode(map[string]string{"error": "retry"})
		case 3:
			// After 15s elapsed, another 10s sleep pushes past 20s -> next request must use a NEW key!
			w.Header().Set("Retry-After", "10")
			w.WriteHeader(http.StatusServiceUnavailable)
			_ = json.NewEncoder(w).Encode(map[string]string{"error": "retry"})
		default:
			w.WriteHeader(http.StatusCreated)
			_ = json.NewEncoder(w).Encode(map[string]any{
				"version": 1,
				"enrollment": map[string]any{
					"enrollment_id": "enr-1",
					"preauth_key":   "pk-secret",
					"nonce":         "nonce-secret",
					"head_url":      "https://head.example",
					"expires_at":    now.Add(10 * time.Minute).Format(time.RFC3339),
					"gateway_addr":  "fd06:6e7:0:1::1",
					"gateway_port":  443,
					"gateway_ca":    caPEM,
				},
				"networks": []map[string]any{
					{"id": "net-1", "slug": "ada-m3x8p", "name": "Ada", "prefix": "fd06:6e7:0:3::/64", "pending": false},
				},
			})
		}
	}))
	defer srv.Close()

	c := &Client{
		BaseURL: srv.URL,
		Token:   "6nc_tok",
		Now:     func() time.Time { return now },
		Sleep: func(_ context.Context, d time.Duration) error {
			now = now.Add(d)
			return nil
		},
	}

	resp, err := c.Enrol(t.Context(), "laptop")
	if err != nil {
		t.Fatalf("Enrol: %v", err)
	}
	if resp.Enrollment.EnrollmentID != "enr-1" || len(resp.Networks) != 1 {
		t.Fatalf("unexpected EnrolResponse: %+v", resp)
	}
	if len(keys) != 4 {
		t.Fatalf("expected 4 attempts, got %d (%v)", len(keys), keys)
	}
	if keys[0] != keys[1] || keys[1] != keys[2] {
		t.Fatalf("first 3 attempts within 20s must reuse Idempotency-Key: %v", keys)
	}
	if keys[3] == keys[0] {
		t.Fatalf("4th attempt after >20s must rotate to a new Idempotency-Key: %v", keys)
	}
}

func TestEnrolHeldStopsImmediately(t *testing.T) {
	calls := 0
	until := "2026-12-17T12:10:00Z"
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls++
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("Retry-After", "420")
		w.WriteHeader(http.StatusConflict)
		_ = json.NewEncoder(w).Encode(map[string]string{"error": "enrolment_held", "until": until})
	}))
	defer srv.Close()

	c := &Client{
		BaseURL: srv.URL,
		Token:   "6nc_tok",
		Sleep:   func(context.Context, time.Duration) error { t.Fatal("must not sleep on enrolment_held"); return nil },
	}
	_, err := c.Enrol(t.Context(), "laptop")
	var apiErr *APIError
	if !errors.As(err, &apiErr) || apiErr.Code != "enrolment_held" || apiErr.RetryAfter != 420*time.Second || apiErr.Until.Format(time.RFC3339) != until {
		t.Fatalf("unexpected error: %v", err)
	}
	if calls != 1 {
		t.Fatalf("expected 1 call, got %d", calls)
	}
	if !strings.Contains(err.Error(), until) || !strings.Contains(err.Error(), "420s") {
		t.Fatalf("error missing hold details: %q", err.Error())
	}
}

func TestEnrolExpiredMaterialRotatesKey(t *testing.T) {
	caPEM := testGatewayCA(t)
	now := time.Date(2026, 12, 17, 12, 0, 0, 0, time.UTC)

	var keys []string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		keys = append(keys, r.Header.Get("Idempotency-Key"))
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusCreated)
		exp := now.Add(-time.Minute)
		if len(keys) > 1 {
			exp = now.Add(10 * time.Minute)
		}
		_ = json.NewEncoder(w).Encode(map[string]any{
			"version": 1,
			"enrollment": map[string]any{
				"enrollment_id": "enr-exp",
				"preauth_key":   "pk",
				"nonce":         "nn",
				"head_url":      "https://head.example",
				"expires_at":    exp.Format(time.RFC3339),
				"gateway_addr":  "fd06:6e7:0:1::1",
				"gateway_port":  443,
				"gateway_ca":    caPEM,
			},
			"networks": []any{},
		})
	}))
	defer srv.Close()

	c := &Client{BaseURL: srv.URL, Token: "6nc_tok", Now: func() time.Time { return now }}
	resp, err := c.Enrol(t.Context(), "laptop")
	if err != nil {
		t.Fatalf("Enrol: %v", err)
	}
	if resp.Enrollment.EnrollmentID != "enr-exp" {
		t.Fatalf("unexpected resp: %+v", resp)
	}
	if len(keys) != 2 || keys[0] == keys[1] {
		t.Fatalf("expected fresh Idempotency-Key after expired material, got %v", keys)
	}
}

func TestNoRedirectFollow(t *testing.T) {
	targetHit := false
	target := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		targetHit = true
		w.WriteHeader(http.StatusOK)
	}))
	defer target.Close()

	redirector := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, target.URL+"/steal", http.StatusTemporaryRedirect)
	}))
	defer redirector.Close()

	c := &Client{BaseURL: redirector.URL, Token: "6nc_super_secret_bearer"}
	_, err := c.Me(t.Context())
	if err == nil {
		t.Fatal("expected redirect refusal error")
	}
	if targetHit {
		t.Fatal("HTTP client followed redirect and leaked Authorization header!")
	}
	var apiErr *APIError
	if !errors.As(err, &apiErr) || apiErr.Code != "redirect_refused" {
		t.Fatalf("unexpected error: %v", err)
	}
}

func TestSecretRedactionInErrorsAndStrings(t *testing.T) {
	const (
		bearerSecret     = "6nc_SENTINEL_BEARER_9988"
		deviceCodeSecret = "SENTINEL_DEVICE_CODE_7766"
		preauthSecret    = "SENTINEL_PREAUTH_5544"
		nonceSecret      = "SENTINEL_NONCE_3322"
		inviteSecret     = "SENTINEL_INVITE_1100"
	)
	sentinels := []string{bearerSecret, deviceCodeSecret, preauthSecret, nonceSecret, inviteSecret}

	// Malicious server/proxy that echoes every secret it sees into the error JSON and headers.
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("Retry-After", bearerSecret)
		w.WriteHeader(http.StatusBadRequest)
		_ = json.NewEncoder(w).Encode(map[string]string{
			"error": fmt.Sprintf("echo:%s:%s:%s:%s:%s", bearerSecret, deviceCodeSecret, preauthSecret, nonceSecret, inviteSecret),
			"until": deviceCodeSecret,
		})
	}))
	defer srv.Close()

	c := &Client{BaseURL: srv.URL, Token: bearerSecret}

	var outputs []string
	_, err := c.PollToken(t.Context(), deviceCodeSecret)
	outputs = append(outputs, err.Error())
	_, err = c.Me(t.Context())
	outputs = append(outputs, err.Error())
	_, err = c.AcceptInvite(t.Context(), inviteSecret)
	outputs = append(outputs, err.Error())
	_, err = c.EnrolOnce(t.Context(), "laptop", "idem-key")
	outputs = append(outputs, err.Error())

	// Also verify String() methods on secret-bearing structs.
	outputs = append(outputs,
		fmt.Sprint(DeviceAuthResponse{DeviceCode: deviceCodeSecret, UserCode: "BCDF-GHJK"}),
		fmt.Sprint(&DeviceAuthResponse{DeviceCode: deviceCodeSecret, UserCode: "BCDF-GHJK"}),
		fmt.Sprint(TokenResponse{AccessToken: bearerSecret, TokenType: "Bearer"}),
		fmt.Sprint(&TokenResponse{AccessToken: bearerSecret, TokenType: "Bearer"}),
		fmt.Sprint(Credentials{Origin: "https://login.6net.io", Token: bearerSecret}),
		fmt.Sprint(&Credentials{Origin: "https://login.6net.io", Token: bearerSecret}),
	)

	// Also verify ExtractInviteToken error never echoes input.
	_, err = ExtractInviteToken("https://login.6net.io/invites?bad=" + inviteSecret)
	outputs = append(outputs, err.Error())

	for _, out := range outputs {
		for _, secret := range sentinels {
			if strings.Contains(out, secret) {
				t.Fatalf("secret %q leaked into %q", secret, out)
			}
		}
	}
}

func TestExtractInviteToken(t *testing.T) {
	cases := []struct {
		in      string
		want    string
		wantErr bool
	}{
		{in: "https://login.6net.io/invites#t=rawToken123", want: "rawToken123"},
		{in: "  https://login.6net.io/invites#foo=1&t=tok_ABC-99  \n", want: "tok_ABC-99"},
		{in: "#t=fragOnlyToken", want: "fragOnlyToken"},
		{in: "t=kvToken", want: "kvToken"},
		{in: "plainRawTokenXYZ", want: "plainRawTokenXYZ"},
		{in: "", wantErr: true},
		{in: "   \n", wantErr: true},
		{in: "https://login.6net.io/invites", wantErr: true},
		{in: "https://login.6net.io/invites#other=1", wantErr: true},
		{in: "two tokens", wantErr: true},
	}
	for _, tc := range cases {
		got, err := ExtractInviteToken(tc.in)
		if tc.wantErr {
			if err == nil {
				t.Errorf("ExtractInviteToken(%q) = %q, want error", tc.in, got)
			}
			continue
		}
		if err != nil || got != tc.want {
			t.Errorf("ExtractInviteToken(%q) = (%q, %v), want (%q, nil)", tc.in, got, err, tc.want)
		}
	}
}

func TestShareUnshareDevicesAndLogoutWireContract(t *testing.T) {
	var seen []string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer 6nc_wire" {
			t.Errorf("missing bearer on %s %s", r.Method, r.URL.Path)
		}
		seen = append(seen, r.Method+" "+r.URL.Path)
		w.Header().Set("Content-Type", "application/json")
		switch r.Method + " " + r.URL.Path {
		case "PUT /cli/v1/device/shares":
			var body struct {
				Org  string `json:"org"`
				Port int    `json:"port"`
				Kind string `json:"kind"`
			}
			if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
				t.Fatal(err)
			}
			if body.Org != "acme-k7q2x" || body.Port != 22 || body.Kind != "ssh" {
				t.Errorf("unexpected share body: %+v", body)
			}
			_ = json.NewEncoder(w).Encode(map[string]any{
				"org":            map[string]string{"id": "o1", "slug": "acme-k7q2x", "name": "Acme"},
				"node_id":        "n1",
				"port":           22,
				"kind":           "ssh",
				"gateway_access": false,
				"in_force":       true,
			})
		case "DELETE /cli/v1/device/shares":
			var body struct {
				Org  string `json:"org"`
				Port int    `json:"port"`
			}
			if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
				t.Fatal(err)
			}
			if body.Org != "acme-k7q2x" || body.Port != 22 {
				t.Errorf("unexpected unshare body: %+v", body)
			}
			_ = json.NewEncoder(w).Encode(map[string]any{
				"org":      map[string]string{"id": "o1", "slug": "acme-k7q2x", "name": "Acme"},
				"node_id":  "n1",
				"port":     22,
				"in_force": true,
			})
		case "GET /cli/v1/devices":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"devices": []map[string]any{
					{
						"node_id":       "n1",
						"name":          "laptop",
						"this_device":   true,
						"first_seen_at": "2026-12-17T10:00:00Z",
						"last_seen_at":  "2026-12-17T12:00:00Z",
						"removing":      false,
						"addresses":     []map[string]string{{"org_id": "o1", "slug": "acme-k7q2x", "name": "Acme", "address": "fd06:6e7:0:4::2"}},
						"shares":        []map[string]any{{"org_id": "o1", "slug": "acme-k7q2x", "port": 22, "kind": "ssh"}},
					},
				},
			})
		case "DELETE /cli/v1/device":
			_ = json.NewEncoder(w).Encode(map[string]any{"removed": "n1", "in_force": true})
		case "DELETE /cli/v1/token":
			w.WriteHeader(http.StatusNoContent)
		default:
			t.Errorf("unexpected %s %s", r.Method, r.URL.Path)
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer srv.Close()

	c := &Client{BaseURL: srv.URL, Token: "6nc_wire"}
	sResp, err := c.SharePort(t.Context(), "acme-k7q2x", 22, "ssh")
	if err != nil || sResp.Org.Name != "Acme" || sResp.GatewayAccess || !sResp.InForce {
		t.Fatalf("SharePort: %+v, %v", sResp, err)
	}
	uResp, err := c.UnsharePort(t.Context(), "acme-k7q2x", 22)
	if err != nil || uResp.Port != 22 || !uResp.InForce {
		t.Fatalf("UnsharePort: %+v, %v", uResp, err)
	}
	devs, err := c.Devices(t.Context())
	if err != nil || len(devs) != 1 || len(devs[0].Shares) != 1 || devs[0].Shares[0].Port != 22 {
		t.Fatalf("Devices: %+v, %v", devs, err)
	}
	remResp, err := c.RemoveDevice(t.Context())
	if err != nil || remResp.Removed != "n1" || !remResp.InForce {
		t.Fatalf("RemoveDevice: %+v, %v", remResp, err)
	}
	if err := c.EndToken(t.Context()); err != nil {
		t.Fatalf("EndToken: %v", err)
	}
	if len(seen) != 5 {
		t.Fatalf("expected 5 calls, got %v", seen)
	}
}

func TestValidateAndSanitizeLabelUnicodeCategoryC(t *testing.T) {
	invalid := []string{
		"laptop\u200e1", // LRM (Cf)
		"laptop\u200f1", // RLM (Cf)
		"laptop\u202e1", // RLO (Cf)
		"laptop\u200b1", // ZWSP (Cf)
		"laptop\x001",   // NUL (Cc)
		"laptop\x1b1",   // ESC (Cc)
		"laptop\ue0001", // Private Use (Co)
	}
	for _, raw := range invalid {
		if got, err := ValidateLabel(raw); err == nil {
			t.Errorf("ValidateLabel(%q) = %q, want error for category C rune", raw, got)
		}
	}

	got, err := ValidateLabel("  café-laptop 1  ")
	if err != nil || got != "café-laptop 1" {
		t.Fatalf("ValidateLabel valid = (%q, %v)", got, err)
	}

	if clean := SanitizeDefaultLabel("host\u200e\u202e\x07name"); clean != "hostname" {
		t.Fatalf("SanitizeDefaultLabel = %q, want %q", clean, "hostname")
	}
	if clean := SanitizeDefaultLabel("\u200e\u200b"); clean != "device" {
		t.Fatalf("SanitizeDefaultLabel all-Cf = %q, want %q", clean, "device")
	}
}

func TestSharePortAllowlistedErrorCodes(t *testing.T) {
	cases := []struct {
		status int
		code   string
	}{
		{status: http.StatusConflict, code: "port_taken"},
		{status: http.StatusUnprocessableEntity, code: "kind_not_allowed"},
	}
	for _, tc := range cases {
		t.Run(tc.code, func(t *testing.T) {
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				w.Header().Set("Content-Type", "application/json")
				w.WriteHeader(tc.status)
				_ = json.NewEncoder(w).Encode(map[string]string{"error": tc.code})
			}))
			defer srv.Close()

			c := &Client{BaseURL: srv.URL, Token: "6nc_tok"}
			_, err := c.SharePort(t.Context(), "acme-k7q2x", 22, "ssh")
			var apiErr *APIError
			if !errors.As(err, &apiErr) || apiErr.StatusCode != tc.status || apiErr.Code != tc.code {
				t.Fatalf("SharePort err = %v, want APIError{%d, %s}", err, tc.status, tc.code)
			}
		})
	}
}

// A lapsed sign-in is its own refusal, and says what ends it. The device list
// carries when each device's lapses.
func TestDeviceExpiredRefusalAndTheDeviceListsExpiry(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		if r.Header.Get("Authorization") == "Bearer 6nc_lapsed" {
			w.WriteHeader(http.StatusUnauthorized)
			_ = json.NewEncoder(w).Encode(map[string]string{"error": "device_expired"})
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"devices": []map[string]any{
			{"node_id": "n1", "name": "laptop", "sign_in_expires_at": "2027-06-26T10:00:00.000000Z", "expired": false},
			{"node_id": "n2", "name": "old", "sign_in_expires_at": "2026-12-01T10:00:00.000000Z", "expired": true},
			{"node_id": "n3", "name": "earlier", "sign_in_expires_at": nil, "expired": false},
		}})
	}))
	defer srv.Close()

	lapsed := &Client{BaseURL: srv.URL, Token: "6nc_lapsed"}
	for name, call := range map[string]func() error{
		"me":      func() error { _, err := lapsed.Me(t.Context()); return err },
		"devices": func() error { _, err := lapsed.Devices(t.Context()); return err },
		"remove":  func() error { _, err := lapsed.RemoveDevice(t.Context()); return err },
	} {
		err := call()
		var refused *APIError
		if !errors.As(err, &refused) || refused.StatusCode != 401 || refused.Code != "device_expired" {
			t.Fatalf("%s: err = %v, want 401 device_expired", name, err)
		}
		if got := err.Error(); !strings.Contains(got, "sign in again with `6net login`") || strings.Contains(got, "6nc_") {
			t.Fatalf("%s: message = %q", name, got)
		}
	}

	devices, err := (&Client{BaseURL: srv.URL, Token: "6nc_live"}).Devices(t.Context())
	if err != nil {
		t.Fatal(err)
	}
	if len(devices) != 3 ||
		devices[0].SignInExpiresAt != "2027-06-26T10:00:00.000000Z" || devices[0].Expired ||
		!devices[1].Expired || devices[2].SignInExpiresAt != "" || devices[2].Expired {
		t.Fatalf("devices = %+v", devices)
	}
}
