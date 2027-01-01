package accountscli

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/netip"
	"net/url"
	"os"
	"strconv"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/origin"
	"github.com/sho/6net/client/internal/state"
)

const (
	// ClientID is the OAuth device-flow client identifier expected by accounts/.
	ClientID = "6net-cli"

	// DeviceCodeGrantType is the RFC 8628 grant type for polling /oauth/token.
	DeviceCodeGrantType = "urn:ietf:params:oauth:grant-type:device_code"

	defaultHTTPTimeout  = 30 * time.Second
	maxResponseBytes    = 1 << 20
	maxErrorBytes       = 4096
	maxPolicyErrorBytes = 64 * 1024

	defaultPollInterval = 5 * time.Second
	slowDownIncrement   = 5 * time.Second

	enrolRetryWindow    = 20 * time.Second
	maxEnrolKeyWindows  = 2
	maxEnrolSleepStep   = 10 * time.Second
	defaultRetryWait    = 2 * time.Second
	defaultNotReadyWait = 5 * time.Second

	maxLabelRunes = 64
)

// knownErrorCodes is an explicit allowlist of error identifiers that accounts/
// can emit. Unknown text from a proxy or malformed response is discarded so
// echoed secrets can never enter errors or logs.
var knownErrorCodes = map[string]struct{}{
	// OAuth device flow
	"invalid_client":          {},
	"invalid_request":         {},
	"invalid_grant":           {},
	"unsupported_grant_type":  {},
	"authorization_pending":   {},
	"slow_down":               {},
	"access_denied":           {},
	"expired_token":           {},
	"temporarily_unavailable": {},
	"rate_limited":            {},
	// CLI v1
	"unauthorized":            {},
	"device_expired":          {},
	"enrolment_held":          {},
	"not_ready":               {},
	"retry":                   {},
	"no_networks_left_today":  {},
	"too_many_enrolments":     {},
	"invalid_idempotency_key": {},
	"invalid_label":           {},
	"invalid_node":            {},
	"already_joined":          {},
	"too_many_devices":        {},
	"not_enrolled":            {},
	"not_this_enrolment":      {},
	"bound_elsewhere":         {},
	"not_found":               {},
	"invalid_invite":          {},
	"invite_used":             {},
	"invite_expired":          {},
	"wrong_account":           {},
	"org_closed":              {},
	"org_full":                {},
	// Sharing endpoints
	"invalid_port":       {},
	"invalid_kind":       {},
	"kind_not_allowed":   {},
	"port_taken":         {},
	"invalid_org":        {},
	"not_bound":          {},
	"not_joined":         {},
	"no_device":          {},
	"no_address":         {},
	"not_a_member":       {},
	"org_not_ready":      {},
	"device_not_ready":   {},
	"membership_pending": {},
	"removing":           {},
	"conflict":           {},
	"forbidden":          {},
	"unavailable":        {},
	// Policy, tags, and cross-org link endpoints
	"invalid_policy":  {},
	"etag_mismatch":   {},
	"no_prefix":       {},
	"invalid_tag":     {},
	"tag_not_allowed": {},
	"self_link":       {},
	"already_linked":  {},
	// Client-side refusal
	"redirect_refused": {},
}

// PolicyDiagnostic is one validation or inline-test failure from the policy API.
type PolicyDiagnostic struct {
	Path    string `json:"path"`
	Message string `json:"message"`
}

// APIError is a structured, secret-free error returned by the accounts service.
type APIError struct {
	StatusCode  int
	Code        string
	RetryAfter  time.Duration
	Until       time.Time
	Diagnostics []PolicyDiagnostic
}

func (e *APIError) Error() string {
	switch e.Code {
	case "unauthorized":
		return "accounts service rejected credentials (401 unauthorized); run `6net login`"
	case "device_expired":
		return "this device's sign-in has expired; sign in again with `6net login`"
	case "access_denied":
		return "login was denied"
	case "expired_token":
		return "login code expired; run `6net login` again"
	case "enrolment_held":
		return e.formatHold()
	case "redirect_refused":
		return fmt.Sprintf("accounts service returned an unexpected redirect (%d)", e.StatusCode)
	case "already_joined":
		return "this CLI token is already bound to a device"
	case "too_many_devices":
		return "device limit reached for this account; remove an unused device first"
	case "too_many_enrolments":
		return "daily device enrollment limit reached; try again later"
	case "invalid_invite":
		return "invite link is not valid"
	case "invite_used":
		return "invite link has already been used"
	case "invite_expired":
		return "invite link has expired"
	case "wrong_account":
		return "this invite is for a different email address"
	case "org_closed":
		return "organization is closed"
	case "org_full":
		return "organization has reached its member limit"
	case "forbidden":
		return "only an organization owner can perform this action"
	case "tag_not_allowed":
		return "one or more tags are not allowed by the organization's tagOwners policy"
	case "invalid_tag":
		return "invalid tag format (tags must look like tag:name)"
	case "self_link":
		return "an organization cannot link to itself"
	case "already_linked":
		return "a link between these organizations is already open"
	case "etag_mismatch":
		return "policy was modified concurrently (etag mismatch); fetch the latest policy and retry"
	case "invalid_policy":
		if len(e.Diagnostics) > 0 {
			lines := make([]string, 0, len(e.Diagnostics)+1)
			lines = append(lines, "policy validation failed:")
			for _, d := range e.Diagnostics {
				lines = append(lines, fmt.Sprintf("  %s: %s", d.Path, d.Message))
			}
			return strings.Join(lines, "\n")
		}
		return "policy validation failed"
	case "rate_limited":
		if e.RetryAfter > 0 {
			return fmt.Sprintf("rate limited; retry after %ds", int(e.RetryAfter/time.Second))
		}
		return "rate limited; try again later"
	}
	if e.Code != "" {
		return fmt.Sprintf("accounts service answered %d %s", e.StatusCode, e.Code)
	}
	return fmt.Sprintf("accounts service answered %d", e.StatusCode)
}

func (e *APIError) formatHold() string {
	var parts []string
	if !e.Until.IsZero() {
		parts = append(parts, "until "+e.Until.UTC().Format(time.RFC3339))
	}
	if e.RetryAfter > 0 {
		parts = append(parts, fmt.Sprintf("retry after %ds", int(e.RetryAfter/time.Second)))
	}
	if len(parts) == 0 {
		return "device enrollment is temporarily held; try `6net login` again later"
	}
	return fmt.Sprintf("device enrollment is temporarily held (%s); try `6net login` again later", strings.Join(parts, ", "))
}

// Client calls the 6net accounts HTTP API. It never follows redirects so
// bearer credentials can never leak across redirect boundaries.
type Client struct {
	BaseURL    string
	Token      string
	HTTPClient *http.Client
	Now        func() time.Time
	Sleep      func(context.Context, time.Duration) error
}

func noRedirects(*http.Request, []*http.Request) error {
	return http.ErrUseLastResponse
}

func (c *Client) httpClient() *http.Client {
	if c.HTTPClient == nil {
		return &http.Client{
			Timeout:       defaultHTTPTimeout,
			CheckRedirect: noRedirects,
		}
	}
	cp := *c.HTTPClient
	cp.CheckRedirect = noRedirects
	return &cp
}

func (c *Client) now() time.Time {
	if c.Now != nil {
		return c.Now()
	}
	return time.Now()
}

func (c *Client) sleep(ctx context.Context, d time.Duration) error {
	if c.Sleep != nil {
		return c.Sleep(ctx, d)
	}
	if d <= 0 {
		return ctx.Err()
	}
	timer := time.NewTimer(d)
	defer timer.Stop()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-timer.C:
		return nil
	}
}

func (c *Client) doJSON(
	ctx context.Context,
	method, path string,
	requireAuth bool,
	extraHeaders map[string]string,
	reqBody any,
	respBody any,
	expectedStatus int,
) error {
	base, err := origin.Normalize(c.BaseURL)
	if err != nil {
		return err
	}
	if requireAuth && strings.TrimSpace(c.Token) == "" {
		return ErrNotLoggedIn
	}

	var bodyReader io.Reader
	if reqBody != nil {
		raw, err := json.Marshal(reqBody)
		if err != nil {
			return fmt.Errorf("accounts %s %s: encoding request failed", method, path)
		}
		bodyReader = bytes.NewReader(raw)
	}

	req, err := http.NewRequestWithContext(ctx, method, base+path, bodyReader)
	if err != nil {
		return fmt.Errorf("accounts %s %s: building request failed", method, path)
	}
	req.Header.Set("Accept", "application/json")
	if reqBody != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	if requireAuth {
		req.Header.Set("Authorization", "Bearer "+c.Token)
	}
	for k, v := range extraHeaders {
		req.Header.Set(k, v)
	}

	resp, err := c.httpClient().Do(req)
	if err != nil {
		return fmt.Errorf("accounts %s %s: %w", method, path, err)
	}
	defer resp.Body.Close()

	if resp.StatusCode >= 300 && resp.StatusCode < 400 {
		_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, maxErrorBytes))
		return &APIError{StatusCode: resp.StatusCode, Code: "redirect_refused"}
	}

	if resp.StatusCode != expectedStatus {
		return parseAPIError(resp)
	}

	if respBody == nil {
		_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, maxErrorBytes))
		return nil
	}

	raw, err := io.ReadAll(io.LimitReader(resp.Body, maxResponseBytes+1))
	if err != nil {
		return fmt.Errorf("accounts %s %s: reading response failed", method, path)
	}
	if len(raw) > maxResponseBytes {
		return fmt.Errorf("accounts %s %s: response too large", method, path)
	}
	if err := json.Unmarshal(raw, respBody); err != nil {
		return fmt.Errorf("accounts %s %s: invalid JSON response", method, path)
	}
	return nil
}

func parseAPIError(resp *http.Response) *APIError {
	apiErr := &APIError{StatusCode: resp.StatusCode}

	if ra := strings.TrimSpace(resp.Header.Get("Retry-After")); ra != "" {
		if secs, err := strconv.Atoi(ra); err == nil && secs > 0 {
			apiErr.RetryAfter = time.Duration(secs) * time.Second
		}
	}

	raw, _ := io.ReadAll(io.LimitReader(resp.Body, maxPolicyErrorBytes))
	var body struct {
		Error       string             `json:"error"`
		Until       string             `json:"until"`
		Diagnostics []PolicyDiagnostic `json:"diagnostics"`
	}
	if json.Unmarshal(raw, &body) == nil {
		if _, ok := knownErrorCodes[body.Error]; ok {
			apiErr.Code = body.Error
		}
		if apiErr.Code == "invalid_policy" && len(body.Diagnostics) > 0 {
			apiErr.Diagnostics = body.Diagnostics
		}
		if body.Until != "" {
			if parsed, err := time.Parse(time.RFC3339Nano, body.Until); err == nil {
				apiErr.Until = parsed.UTC()
			}
		}
	}
	return apiErr
}

// --- OAuth Device Authorization ---

// DeviceAuthResponse is the answer from POST /oauth/device_authorization.
// String redacts DeviceCode.
type DeviceAuthResponse struct {
	DeviceCode              string `json:"device_code"`
	UserCode                string `json:"user_code"`
	VerificationURI         string `json:"verification_uri"`
	VerificationURIComplete string `json:"verification_uri_complete"`
	ExpiresIn               int    `json:"expires_in"`
	Interval                int    `json:"interval"`
}

// String redacts DeviceCode so it never reaches logs or error messages.
func (d DeviceAuthResponse) String() string {
	code := "none"
	if d.DeviceCode != "" {
		code = "REDACTED"
	}
	return fmt.Sprintf("device auth (user_code %s, device_code %s, expires_in %ds, interval %ds)", d.UserCode, code, d.ExpiresIn, d.Interval)
}

// TokenResponse is the answer from POST /oauth/token.
// String redacts AccessToken.
type TokenResponse struct {
	AccessToken string `json:"access_token"`
	TokenType   string `json:"token_type"`
}

// String redacts AccessToken so it never reaches logs or error messages.
func (t TokenResponse) String() string {
	tok := "none"
	if t.AccessToken != "" {
		tok = "REDACTED"
	}
	return fmt.Sprintf("oauth token (type %s, access_token %s)", t.TokenType, tok)
}

// StartDeviceAuth initiates an RFC 8628 device authorization login.
func (c *Client) StartDeviceAuth(ctx context.Context, deviceLabel, nodeID string) (DeviceAuthResponse, error) {
	req := struct {
		ClientID    string `json:"client_id"`
		DeviceLabel string `json:"device_label"`
		NodeID      string `json:"node_id,omitempty"`
	}{
		ClientID:    ClientID,
		DeviceLabel: deviceLabel,
		NodeID:      nodeID,
	}
	var resp DeviceAuthResponse
	if err := c.doJSON(ctx, http.MethodPost, "/oauth/device_authorization", false, nil, req, &resp, http.StatusOK); err != nil {
		return DeviceAuthResponse{}, err
	}
	if resp.DeviceCode == "" || resp.UserCode == "" || resp.VerificationURI == "" {
		return DeviceAuthResponse{}, errors.New("accounts service returned incomplete device authorization")
	}
	return resp, nil
}

// PollToken performs a single RFC 8628 token poll request.
func (c *Client) PollToken(ctx context.Context, deviceCode string) (TokenResponse, error) {
	req := struct {
		GrantType  string `json:"grant_type"`
		ClientID   string `json:"client_id"`
		DeviceCode string `json:"device_code"`
	}{
		GrantType:  DeviceCodeGrantType,
		ClientID:   ClientID,
		DeviceCode: deviceCode,
	}
	var resp TokenResponse
	if err := c.doJSON(ctx, http.MethodPost, "/oauth/token", false, nil, req, &resp, http.StatusOK); err != nil {
		return TokenResponse{}, err
	}
	if strings.TrimSpace(resp.AccessToken) == "" {
		return TokenResponse{}, errors.New("accounts service returned an empty access token")
	}
	return resp, nil
}

// PollSettles is how long a poll that was sent still has for its answer once ctx is
// over. The accounts service gives a token once: an approval whose answer nobody
// takes has ended the login this machine had, and given it none.
const PollSettles = 3 * time.Second

// pollToken is PollToken for WaitForToken: once it is sent, its answer is waited for
// PollSettles longer than ctx.
func (c *Client) pollToken(ctx context.Context, deviceCode string) (TokenResponse, error) {
	if err := ctx.Err(); err != nil {
		return TokenResponse{}, err
	}
	polling, end := context.WithCancel(context.WithoutCancel(ctx))
	defer end()
	defer context.AfterFunc(ctx, func() { time.AfterFunc(PollSettles, end) })()
	return c.PollToken(polling, deviceCode)
}

// WaitForToken polls POST /oauth/token until approved, denied, expired, or cancelled.
// It may give a token although ctx is over, where the approval was on its way: the
// caller has a login to keep or to end then.
func (c *Client) WaitForToken(ctx context.Context, auth DeviceAuthResponse) (TokenResponse, error) {
	interval := defaultPollInterval
	if auth.Interval > 0 {
		interval = time.Duration(auth.Interval) * time.Second
	}
	var deadline time.Time
	if auth.ExpiresIn > 0 {
		deadline = c.now().Add(time.Duration(auth.ExpiresIn) * time.Second)
	}

	for {
		if !deadline.IsZero() && !c.now().Before(deadline) {
			return TokenResponse{}, &APIError{StatusCode: http.StatusBadRequest, Code: "expired_token"}
		}
		if err := c.sleep(ctx, interval); err != nil {
			return TokenResponse{}, err
		}
		if !deadline.IsZero() && !c.now().Before(deadline) {
			return TokenResponse{}, &APIError{StatusCode: http.StatusBadRequest, Code: "expired_token"}
		}

		tok, err := c.pollToken(ctx, auth.DeviceCode)
		if err == nil {
			return tok, nil
		}

		var apiErr *APIError
		if errors.As(err, &apiErr) {
			switch apiErr.Code {
			case "authorization_pending":
				continue
			case "slow_down":
				interval += slowDownIncrement
				continue
			}
		}
		return TokenResponse{}, err
	}
}

// --- /cli/v1 API Types & Methods ---

type AccountInfo struct {
	ID    string `json:"id"`
	Email string `json:"email"`
	Label string `json:"label"`
}

type TokenInfo struct {
	ID          string `json:"id"`
	DeviceLabel string `json:"device_label"`
	NodeID      string `json:"node_id"`
}

type OrgSummary struct {
	ID       string `json:"id"`
	Slug     string `json:"slug"`
	Name     string `json:"name"`
	Personal bool   `json:"personal"`
	Role     string `json:"role"`
	Prefix   string `json:"prefix"`
	Status   string `json:"status"`
	InForce  bool   `json:"in_force"`
}

type MeResponse struct {
	Account AccountInfo  `json:"account"`
	Token   TokenInfo    `json:"token"`
	Orgs    []OrgSummary `json:"orgs"`
}

// Me calls GET /cli/v1/me.
func (c *Client) Me(ctx context.Context) (MeResponse, error) {
	var resp MeResponse
	if err := c.doJSON(ctx, http.MethodGet, "/cli/v1/me", true, nil, nil, &resp, http.StatusOK); err != nil {
		return MeResponse{}, err
	}
	return resp, nil
}

type EnrolledNetwork struct {
	ID      string `json:"id"`
	Slug    string `json:"slug"`
	Name    string `json:"name"`
	Prefix  string `json:"prefix"`
	Pending bool   `json:"pending"`
}

type EnrolResponse struct {
	Version    int               `json:"version"`
	Enrollment state.Enrollment  `json:"enrollment"`
	Networks   []EnrolledNetwork `json:"networks"`
}

// EnrolOnce makes a single POST /cli/v1/devices call with the given Idempotency-Key.
func (c *Client) EnrolOnce(ctx context.Context, label, idempotencyKey string) (EnrolResponse, error) {
	req := struct {
		Label string `json:"label"`
	}{Label: label}
	headers := map[string]string{
		"Idempotency-Key": idempotencyKey,
	}
	var resp EnrolResponse
	if err := c.doJSON(ctx, http.MethodPost, "/cli/v1/devices", true, headers, req, &resp, http.StatusCreated); err != nil {
		return EnrolResponse{}, err
	}
	return resp, nil
}

// Enrol requests device enrollment, retrying 503 not_ready/retry with the same
// Idempotency-Key for up to 20s and rotating to a fresh key if >20s elapse or
// if returned material is already past expires_at. It stops immediately on 409 enrolment_held.
func (c *Client) Enrol(ctx context.Context, label string) (EnrolResponse, error) {
	for window := 0; window < maxEnrolKeyWindows; window++ {
		key, err := newIdempotencyKey()
		if err != nil {
			return EnrolResponse{}, err
		}
		windowStart := c.now()

		for {
			resp, err := c.EnrolOnce(ctx, label, key)
			if err == nil {
				valErr := ValidateEnrollment(resp.Enrollment, c.now())
				if valErr == nil {
					return resp, nil
				}
				if code, ok := exitcodes.Of(valErr); ok && code == exitcodes.MaterialExpired {
					break // rotate to a fresh Idempotency-Key
				}
				return EnrolResponse{}, valErr
			}

			var apiErr *APIError
			if !errors.As(err, &apiErr) {
				return EnrolResponse{}, err
			}
			if apiErr.StatusCode == http.StatusConflict && apiErr.Code == "enrolment_held" {
				return EnrolResponse{}, apiErr
			}
			if apiErr.StatusCode != http.StatusServiceUnavailable || (apiErr.Code != "not_ready" && apiErr.Code != "retry") {
				return EnrolResponse{}, apiErr
			}

			if c.now().Sub(windowStart) >= enrolRetryWindow {
				break // start again with a new Idempotency-Key
			}

			wait := apiErr.RetryAfter
			if wait <= 0 {
				if apiErr.Code == "not_ready" {
					wait = defaultNotReadyWait
				} else {
					wait = defaultRetryWait
				}
			}
			if wait > maxEnrolSleepStep {
				wait = maxEnrolSleepStep
			}
			if err := c.sleep(ctx, wait); err != nil {
				return EnrolResponse{}, err
			}
			if c.now().Sub(windowStart) >= enrolRetryWindow {
				break // rotate key after exceeding 20s window
			}
		}
	}
	return EnrolResponse{}, exitcodes.Wrap(exitcodes.Temporary, errors.New("enrollment timed out while waiting for the network to be ready; try `6net login` again"))
}

func newIdempotencyKey() (string, error) {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		return "", errors.New("generating idempotency key failed")
	}
	return hex.EncodeToString(b[:]), nil
}

// ValidateEnrollment checks the 8-field enrollment object returned by POST /cli/v1/devices.
func ValidateEnrollment(e state.Enrollment, now time.Time) error {
	if e.EnrollmentID == "" || e.PreauthKey == "" || e.Nonce == "" {
		return errors.New("accounts service returned incomplete enrollment material")
	}
	if _, err := origin.Normalize(e.HeadURL); err != nil {
		return errors.New("accounts service returned an invalid head URL")
	}
	expiry, err := time.Parse(time.RFC3339Nano, e.ExpiresAt)
	if err != nil || !expiry.After(now) {
		return exitcodes.Wrap(exitcodes.MaterialExpired, errors.New("expired or invalid enrollment expiry"))
	}
	if err := state.ValidateGateway(e.GatewayAddr, e.GatewayPort); err != nil {
		return err
	}
	_, _, err = enroll.Gateway(netip.AddrPortFrom(netip.MustParseAddr(e.GatewayAddr), uint16(e.GatewayPort)), e.GatewayCA, false)
	return err
}

// BindDevice calls PUT /cli/v1/device to bind this CLI token to nodeID. An
// answer of 503 retry is asked again after the wait it names, three asks in
// all.
func (c *Client) BindDevice(ctx context.Context, nodeID string) error {
	const maxAttempts = 3
	for attempt := 0; attempt < maxAttempts; attempt++ {
		err := c.BindDeviceOnce(ctx, nodeID)
		if err == nil {
			return nil
		}
		var apiErr *APIError
		if errors.As(err, &apiErr) && apiErr.StatusCode == http.StatusServiceUnavailable && apiErr.Code == "retry" && attempt+1 < maxAttempts {
			wait := apiErr.RetryAfter
			if wait <= 0 {
				wait = defaultRetryWait
			}
			if wait > maxEnrolSleepStep {
				wait = maxEnrolSleepStep
			}
			if sleepErr := c.sleep(ctx, wait); sleepErr != nil {
				return sleepErr
			}
			continue
		}
		return err
	}
	return nil
}

// BindDeviceOnce is BindDevice asked a single time, whatever the answer: for
// a caller that asks again by times of its own.
func (c *Client) BindDeviceOnce(ctx context.Context, nodeID string) error {
	req := struct {
		NodeID string `json:"node_id"`
	}{NodeID: nodeID}
	var resp struct {
		NodeID string `json:"node_id"`
	}
	return c.doJSON(ctx, http.MethodPut, "/cli/v1/device", true, nil, req, &resp, http.StatusOK)
}

type DeviceAddress struct {
	OrgID   string `json:"org_id"`
	Slug    string `json:"slug"`
	Name    string `json:"name"`
	Address string `json:"address"`
}

type DeviceShare struct {
	OrgID string `json:"org_id"`
	Slug  string `json:"slug"`
	Port  int    `json:"port"`
	Kind  string `json:"kind"`
}

type Device struct {
	NodeID      string          `json:"node_id"`
	Name        string          `json:"name"`
	ThisDevice  bool            `json:"this_device"`
	FirstSeenAt string          `json:"first_seen_at"`
	LastSeenAt  string          `json:"last_seen_at,omitempty"`
	Removing    bool            `json:"removing"`
	Addresses   []DeviceAddress `json:"addresses"`
	Shares      []DeviceShare   `json:"shares,omitempty"`

	// SignInExpiresAt is when the device's sign-in lapses, and empty where it
	// never does. Expired is the accounts service's word that it has: `6net
	// login` on that device renews it.
	SignInExpiresAt string `json:"sign_in_expires_at,omitempty"`
	Expired         bool   `json:"expired,omitempty"`

	// NeedsAttention is a device 6net tried to remove and could not. It is
	// still on 6net. An accounts service from before it said so leaves it false.
	NeedsAttention bool `json:"needs_attention"`
}

// Devices calls GET /cli/v1/devices.
func (c *Client) Devices(ctx context.Context) ([]Device, error) {
	var resp struct {
		Devices []Device `json:"devices"`
	}
	if err := c.doJSON(ctx, http.MethodGet, "/cli/v1/devices", true, nil, nil, &resp, http.StatusOK); err != nil {
		return nil, err
	}
	return resp.Devices, nil
}

type OrgRef struct {
	ID   string `json:"id"`
	Slug string `json:"slug"`
	Name string `json:"name"`
}

type AcceptInviteResponse struct {
	Result  string `json:"result"`
	InForce bool   `json:"in_force"`
	Org     OrgRef `json:"org"`

	// Devices is how each of the person's devices stands in the organization
	// once they have joined, in the order to show them. Nil is that the service
	// did not say, as one from before it could does not, and an empty list that
	// it knows of no devices of theirs. It can lack one that joined 6net only a
	// moment ago.
	Devices Arrivals `json:"devices"`
}

// Arrival is how one device stands in an organization its person has just joined.
type Arrival struct {
	NodeID     string `json:"node_id"`
	Name       string `json:"name"`
	ThisDevice bool   `json:"this_device"`
	// State is one of the Arrival constants. Any other word is to be read as
	// ArrivalUnknown.
	State string `json:"state"`
}

const (
	ArrivalKeptOut  = "kept_out"  // its person keeps it out
	ArrivalExpired  = "expired"   // it has its place, and its sign-in has expired
	ArrivalIn       = "in"        // it is in
	ArrivalTakenOut = "taken_out" // an owner took it out, and it stays out until one lets it in
	ArrivalWaiting  = "waiting"   // it waits for an owner to let it in
	ArrivalNotYet   = "not_yet"   // it has not finished joining 6net, or its place is still to be made
	ArrivalUnknown  = "unknown"   // the service could not tell
)

// Arrivals is a list of them. The person has joined by the time it is read, so
// one that cannot be read is no error: it is a list the service did not give.
type Arrivals []Arrival

func (a *Arrivals) UnmarshalJSON(raw []byte) error {
	var list []Arrival
	if json.Unmarshal(raw, &list) != nil {
		list = nil
	}
	*a = list
	return nil
}

// AcceptInvite calls POST /cli/v1/invites/accept with the extracted invite token,
// and asks how each of the person's devices stands there afterwards.
func (c *Client) AcceptInvite(ctx context.Context, inviteToken string) (AcceptInviteResponse, error) {
	req := struct {
		Token       string `json:"token"`
		WithDevices bool   `json:"with_devices"`
	}{Token: inviteToken, WithDevices: true}
	var resp AcceptInviteResponse
	if err := c.doJSON(ctx, http.MethodPost, "/cli/v1/invites/accept", true, nil, req, &resp, http.StatusOK); err != nil {
		return AcceptInviteResponse{}, err
	}
	return resp, nil
}

type ShareResponse struct {
	Org           OrgRef `json:"org"`
	NodeID        string `json:"node_id"`
	Port          int    `json:"port"`
	Kind          string `json:"kind"`
	GatewayAccess bool   `json:"gateway_access"`
	InForce       bool   `json:"in_force"`
}

// SharePort calls PUT /cli/v1/device/shares.
func (c *Client) SharePort(ctx context.Context, orgSlug string, port int, kind string) (ShareResponse, error) {
	req := struct {
		Org  string `json:"org"`
		Port int    `json:"port"`
		Kind string `json:"kind"`
	}{
		Org:  orgSlug,
		Port: port,
		Kind: kind,
	}
	var resp ShareResponse
	if err := c.doJSON(ctx, http.MethodPut, "/cli/v1/device/shares", true, nil, req, &resp, http.StatusOK); err != nil {
		return ShareResponse{}, err
	}
	return resp, nil
}

type UnshareResponse struct {
	Org     OrgRef `json:"org"`
	NodeID  string `json:"node_id"`
	Port    int    `json:"port"`
	InForce bool   `json:"in_force"`
}

// UnsharePort calls DELETE /cli/v1/device/shares.
func (c *Client) UnsharePort(ctx context.Context, orgSlug string, port int) (UnshareResponse, error) {
	req := struct {
		Org  string `json:"org"`
		Port int    `json:"port"`
	}{
		Org:  orgSlug,
		Port: port,
	}
	var resp UnshareResponse
	if err := c.doJSON(ctx, http.MethodDelete, "/cli/v1/device/shares", true, nil, req, &resp, http.StatusOK); err != nil {
		return UnshareResponse{}, err
	}
	return resp, nil
}

type RemoveDeviceResponse struct {
	Removed string `json:"removed"`
	InForce bool   `json:"in_force"`
}

// RemoveDevice calls DELETE /cli/v1/device to revoke this device across all
// organizations and end this CLI token.
func (c *Client) RemoveDevice(ctx context.Context) (RemoveDeviceResponse, error) {
	var resp RemoveDeviceResponse
	if err := c.doJSON(ctx, http.MethodDelete, "/cli/v1/device", true, nil, nil, &resp, http.StatusOK); err != nil {
		return RemoveDeviceResponse{}, err
	}
	return resp, nil
}

// EndToken calls DELETE /cli/v1/token to revoke an unbound CLI token.
func (c *Client) EndToken(ctx context.Context) error {
	return c.doJSON(ctx, http.MethodDelete, "/cli/v1/token", true, nil, nil, nil, http.StatusNoContent)
}

// --- Access Policy ---

// PolicyOrgRef identifies the organization on a policy response.
type PolicyOrgRef struct {
	ID   string `json:"id"`
	Slug string `json:"slug"`
	Name string `json:"name"`
}

// PolicyWarning is a non-fatal lint warning from the policy API.
type PolicyWarning struct {
	Path    string `json:"path"`
	Code    string `json:"code"`
	Message string `json:"message"`
}

// PolicyResponse is returned by GET/PUT/DELETE /cli/v1/orgs/:slug/policy.
type PolicyResponse struct {
	Policy      *string         `json:"policy"`
	Revision    int             `json:"revision"`
	ETag        string          `json:"etag"`
	UpdatedAt   *string         `json:"updated_at"`
	TestsPassed *int            `json:"tests_passed,omitempty"`
	Warnings    []PolicyWarning `json:"warnings,omitempty"`
	Org         PolicyOrgRef    `json:"org"`
}

// PolicyValidateResponse is returned by POST /cli/v1/orgs/:slug/policy/validate.
type PolicyValidateResponse struct {
	Valid         bool            `json:"valid"`
	TestsPassed   int             `json:"tests_passed"`
	CompiledRules int             `json:"compiled_rules"`
	Warnings      []PolicyWarning `json:"warnings,omitempty"`
}

// GetPolicy calls GET /cli/v1/orgs/:slug/policy.
func (c *Client) GetPolicy(ctx context.Context, orgSlug string) (PolicyResponse, error) {
	var resp PolicyResponse
	path := "/cli/v1/orgs/" + url.PathEscape(orgSlug) + "/policy"
	if err := c.doJSON(ctx, http.MethodGet, path, true, nil, nil, &resp, http.StatusOK); err != nil {
		return PolicyResponse{}, err
	}
	return resp, nil
}

// ValidatePolicy calls POST /cli/v1/orgs/:slug/policy/validate.
func (c *Client) ValidatePolicy(ctx context.Context, orgSlug, rawPolicy string) (PolicyValidateResponse, error) {
	var resp PolicyValidateResponse
	path := "/cli/v1/orgs/" + url.PathEscape(orgSlug) + "/policy/validate"
	body := map[string]string{"policy": rawPolicy}
	if err := c.doJSON(ctx, http.MethodPost, path, true, nil, body, &resp, http.StatusOK); err != nil {
		return PolicyValidateResponse{}, err
	}
	return resp, nil
}

// SetPolicy calls PUT /cli/v1/orgs/:slug/policy with an optional If-Match ETag.
func (c *Client) SetPolicy(ctx context.Context, orgSlug, rawPolicy, ifMatch string) (PolicyResponse, error) {
	var resp PolicyResponse
	path := "/cli/v1/orgs/" + url.PathEscape(orgSlug) + "/policy"
	headers := map[string]string{
		"Idempotency-Key": newRandomKey("pol"),
	}
	if strings.TrimSpace(ifMatch) != "" {
		headers["If-Match"] = strings.TrimSpace(ifMatch)
	}
	body := map[string]string{"policy": rawPolicy}
	if err := c.doJSON(ctx, http.MethodPut, path, true, headers, body, &resp, http.StatusOK); err != nil {
		return PolicyResponse{}, err
	}
	return resp, nil
}

// ClearPolicy calls DELETE /cli/v1/orgs/:slug/policy with an optional If-Match ETag.
func (c *Client) ClearPolicy(ctx context.Context, orgSlug, ifMatch string) (PolicyResponse, error) {
	var resp PolicyResponse
	path := "/cli/v1/orgs/" + url.PathEscape(orgSlug) + "/policy"
	headers := map[string]string{
		"Idempotency-Key": newRandomKey("pol"),
	}
	if strings.TrimSpace(ifMatch) != "" {
		headers["If-Match"] = strings.TrimSpace(ifMatch)
	}
	if err := c.doJSON(ctx, http.MethodDelete, path, true, headers, nil, &resp, http.StatusOK); err != nil {
		return PolicyResponse{}, err
	}
	return resp, nil
}

// --- Node Tags & Cross-Org Links ---

// NodeTagsResponse is returned by PUT /cli/v1/orgs/:slug/nodes/:node_id/tags.
type NodeTagsResponse struct {
	NodeID    string       `json:"node_id"`
	NetworkID string       `json:"network_id"`
	Tags      []string     `json:"tags"`
	Org       PolicyOrgRef `json:"org"`
}

// SetNodeTags calls PUT /cli/v1/orgs/:slug/nodes/:node_id/tags.
func (c *Client) SetNodeTags(ctx context.Context, orgSlug, nodeID string, tags []string) (NodeTagsResponse, error) {
	var resp NodeTagsResponse
	path := "/cli/v1/orgs/" + url.PathEscape(orgSlug) + "/nodes/" + url.PathEscape(nodeID) + "/tags"
	headers := map[string]string{
		"Idempotency-Key": newRandomKey("tag"),
	}
	if tags == nil {
		tags = []string{}
	}
	body := map[string]any{"tags": tags}
	if err := c.doJSON(ctx, http.MethodPut, path, true, headers, body, &resp, http.StatusOK); err != nil {
		return NodeTagsResponse{}, err
	}
	return resp, nil
}

// OrgLink describes a bilateral cross-organization link.
type OrgLink struct {
	ID         string       `json:"id"`
	Status     string       `json:"status"`
	Provider   PolicyOrgRef `json:"provider"`
	Consumer   PolicyOrgRef `json:"consumer"`
	OfferedAt  *string      `json:"offered_at,omitempty"`
	AcceptedAt *string      `json:"accepted_at,omitempty"`
	RevokedAt  *string      `json:"revoked_at,omitempty"`
}

// OrgLinksResponse is returned by GET /cli/v1/orgs/:slug/links.
type OrgLinksResponse struct {
	Outgoing []OrgLink    `json:"outgoing"`
	Incoming []OrgLink    `json:"incoming"`
	Org      PolicyOrgRef `json:"org"`
}

// OfferLinkResponse is returned by POST /cli/v1/orgs/:slug/links.
// String redacts Token.
type OfferLinkResponse struct {
	Link  OrgLink `json:"link"`
	Token string  `json:"token"`
}

// String redacts Token so it never leaks into logs or errors.
func (o OfferLinkResponse) String() string {
	tok := "none"
	if o.Token != "" {
		tok = "REDACTED"
	}
	return fmt.Sprintf("org link offer (id %s, token %s)", o.Link.ID, tok)
}

// ListLinks calls GET /cli/v1/orgs/:slug/links.
func (c *Client) ListLinks(ctx context.Context, orgSlug string) (OrgLinksResponse, error) {
	var resp OrgLinksResponse
	path := "/cli/v1/orgs/" + url.PathEscape(orgSlug) + "/links"
	if err := c.doJSON(ctx, http.MethodGet, path, true, nil, nil, &resp, http.StatusOK); err != nil {
		return OrgLinksResponse{}, err
	}
	return resp, nil
}

// OfferLink calls POST /cli/v1/orgs/:slug/links.
func (c *Client) OfferLink(ctx context.Context, orgSlug, consumerSlug string) (OfferLinkResponse, error) {
	var resp OfferLinkResponse
	path := "/cli/v1/orgs/" + url.PathEscape(orgSlug) + "/links"
	headers := map[string]string{
		"Idempotency-Key": newRandomKey("lnk"),
	}
	body := map[string]string{"consumer_slug": strings.TrimSpace(consumerSlug)}
	if err := c.doJSON(ctx, http.MethodPost, path, true, headers, body, &resp, http.StatusCreated); err != nil {
		return OfferLinkResponse{}, err
	}
	return resp, nil
}

// AcceptLink calls POST /cli/v1/orgs/:slug/links/accept.
func (c *Client) AcceptLink(ctx context.Context, orgSlug, token string) (OrgLink, error) {
	var resp OrgLink
	path := "/cli/v1/orgs/" + url.PathEscape(orgSlug) + "/links/accept"
	headers := map[string]string{
		"Idempotency-Key": newRandomKey("lnk"),
	}
	body := map[string]string{"token": strings.TrimSpace(token)}
	if err := c.doJSON(ctx, http.MethodPost, path, true, headers, body, &resp, http.StatusOK); err != nil {
		return OrgLink{}, err
	}
	return resp, nil
}

// RevokeLink calls DELETE /cli/v1/orgs/:slug/links/:link_id.
func (c *Client) RevokeLink(ctx context.Context, orgSlug, linkID string) (OrgLink, error) {
	var resp OrgLink
	path := "/cli/v1/orgs/" + url.PathEscape(orgSlug) + "/links/" + url.PathEscape(linkID)
	headers := map[string]string{
		"Idempotency-Key": newRandomKey("lnk"),
	}
	if err := c.doJSON(ctx, http.MethodDelete, path, true, headers, nil, &resp, http.StatusOK); err != nil {
		return OrgLink{}, err
	}
	return resp, nil
}

func newRandomKey(prefix string) string {
	var b [16]byte
	_, _ = rand.Read(b[:])
	return prefix + ":" + hex.EncodeToString(b[:])
}

// --- Input Validation Helpers ---

// ValidateLabel checks a device label against accounts/ rules (1..64 runes,
// trimmed, valid UTF-8, no Unicode category C characters).
func ValidateLabel(raw string) (string, error) {
	if !utf8.ValidString(raw) {
		return "", errors.New("device label must be valid UTF-8")
	}
	label := strings.TrimSpace(raw)
	count := utf8.RuneCountInString(label)
	if count < 1 || count > maxLabelRunes {
		return "", errors.New("device label must be between 1 and 64 characters")
	}
	for _, r := range label {
		if unicode.In(r, unicode.C) {
			return "", errors.New("device label must not contain control or format characters")
		}
	}
	return label, nil
}

// SanitizeDefaultLabel cleans a hostname into a valid accounts/ device label.
func SanitizeDefaultLabel(raw string) string {
	clean := strings.Map(func(r rune) rune {
		if unicode.In(r, unicode.C) {
			return -1
		}
		return r
	}, strings.TrimSpace(raw))
	if runes := []rune(clean); len(runes) > maxLabelRunes {
		clean = string(runes[:maxLabelRunes])
	}
	clean = strings.TrimSpace(clean)
	if clean == "" {
		return "device"
	}
	return clean
}

// DefaultLabel returns a sanitized default label based on os.Hostname.
func DefaultLabel() string {
	host, _ := os.Hostname()
	return SanitizeDefaultLabel(host)
}

// ExtractInviteToken extracts the raw invite token from either a full
// /invites#t=<token> link, a #t=<token> fragment, or a raw token string.
// Errors never echo the input so invite tokens cannot leak.
func ExtractInviteToken(input string) (string, error) {
	s := strings.TrimSpace(input)
	if s == "" {
		return "", errors.New("no invite link or token provided")
	}
	if strings.ContainsAny(s, " \t\r\n") {
		return "", errors.New("invite link or token must be a single line without spaces")
	}

	var token string
	switch {
	case strings.Contains(s, "://") || strings.Contains(s, "#"):
		u, err := url.Parse(s)
		if err != nil {
			return "", errors.New("invalid invite link")
		}
		if u.Fragment == "" {
			return "", errors.New("invite link is missing its #t= token")
		}
		vals, err := url.ParseQuery(u.Fragment)
		if err != nil {
			return "", errors.New("invite link has an invalid fragment")
		}
		token = strings.TrimSpace(vals.Get("t"))
		if token == "" {
			return "", errors.New("invite link is missing its #t= token")
		}
	case strings.HasPrefix(s, "t="):
		vals, err := url.ParseQuery(s)
		if err != nil {
			return "", errors.New("invalid invite token")
		}
		token = strings.TrimSpace(vals.Get("t"))
	default:
		token = s
	}

	if token == "" {
		return "", errors.New("invite token is empty")
	}
	for _, r := range token {
		if unicode.IsControl(r) || unicode.IsSpace(r) {
			return "", errors.New("invite token contains invalid characters")
		}
	}
	return token, nil
}

// ValidatePort parses and checks a TCP/UDP port in 1..65535.
func ValidatePort(raw string) (int, error) {
	p, err := strconv.Atoi(strings.TrimSpace(raw))
	if err != nil || p < 1 || p > 65535 {
		return 0, errors.New("port must be an integer between 1 and 65535")
	}
	return p, nil
}

// ValidateShareKind checks that kind is one of ssh, desk, or api.
func ValidateShareKind(kind string) error {
	switch kind {
	case "ssh", "desk", "api":
		return nil
	default:
		return errors.New("share --kind must be one of ssh, desk, or api")
	}
}

// ValidateShareOrg checks that an explicit organization slug was provided (no default, no "all").
func ValidateShareOrg(org string) (string, error) {
	slug := strings.TrimSpace(org)
	if slug == "" || strings.EqualFold(slug, "all") {
		return "", errors.New(`--org is required and must name one organization slug (no default and no "all")`)
	}
	for _, r := range slug {
		if unicode.IsControl(r) || unicode.IsSpace(r) {
			return "", errors.New("invalid organization slug")
		}
	}
	return slug, nil
}
