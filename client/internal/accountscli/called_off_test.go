package accountscli

import (
	"context"
	"errors"
	"io"
	"net/http"
	"strings"
	"testing"
	"testing/synctest"
	"time"
)

// poll answers each request as the accounts service would a poll.
type poll func(r *http.Request) (status int, body string, err error)

func (p poll) RoundTrip(r *http.Request) (*http.Response, error) {
	status, body, err := p(r)
	if err != nil {
		return nil, err
	}
	return &http.Response{
		StatusCode: status, Header: http.Header{"Content-Type": {"application/json"}},
		Body: io.NopCloser(strings.NewReader(body)), Request: r,
	}, nil
}

// A token is given once. A poll that was sent as its caller gave up is waited for, a
// little, and none is sent after it.
func TestAPollThatWasSentIsWaitedForALittle(t *testing.T) {
	const token, pending = `{"access_token":"6nc_tok"}`, `{"error":"authorization_pending"}`
	for _, tc := range []struct {
		name   string
		status int
		body   string
		takes  time.Duration // from the caller's giving up
		waits  time.Duration
		token  string
	}{
		{"approved", http.StatusOK, token, 2 * time.Second, 2 * time.Second, "6nc_tok"},
		{"not approved yet", http.StatusBadRequest, pending, 2 * time.Second, 2 * time.Second, ""},
		{"no answer", http.StatusOK, token, time.Hour, 3 * time.Second, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				ctx, giveUp := context.WithCancel(t.Context())
				defer giveUp()
				polls := 0
				c := &Client{BaseURL: "https://accounts.example", HTTPClient: &http.Client{Transport: poll(func(r *http.Request) (int, string, error) {
					polls++
					giveUp()
					select {
					case <-time.After(tc.takes):
						return tc.status, tc.body, nil
					case <-r.Context().Done():
						return 0, "", r.Context().Err()
					}
				})}}
				started := time.Now()
				tok, err := c.WaitForToken(ctx, DeviceAuthResponse{DeviceCode: "dc", Interval: 1, ExpiresIn: 600})
				if waited := time.Since(started) - time.Second; waited != tc.waits {
					t.Errorf("waited %s after its caller gave up, want %s", waited, tc.waits)
				}
				if tok.AccessToken != tc.token || (tc.token == "") != errors.Is(err, context.Canceled) {
					t.Errorf("got %q and %v, want %q", tok.AccessToken, err, tc.token)
				}
				if polls != 1 {
					t.Errorf("polled %d times, want once", polls)
				}
			})
		})
	}
}

// A poll has no limit of its own while its caller waits, and is not sent for one that
// gave up before it.
func TestAPollIsItsCallersUntilItGivesUp(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		ctx, giveUp := context.WithCancel(t.Context())
		defer giveUp()
		polls := 0
		c := &Client{BaseURL: "https://accounts.example", HTTPClient: &http.Client{Transport: poll(func(r *http.Request) (int, string, error) {
			polls++
			select {
			case <-time.After(20 * time.Second):
				return http.StatusOK, `{"access_token":"6nc_tok"}`, nil
			case <-r.Context().Done():
				return 0, "", r.Context().Err()
			}
		})}}
		auth := DeviceAuthResponse{DeviceCode: "dc", Interval: 1, ExpiresIn: 600}
		if tok, err := c.WaitForToken(ctx, auth); err != nil || tok.AccessToken != "6nc_tok" {
			t.Errorf("a slow answer: %q and %v", tok.AccessToken, err)
		}
		c.Sleep = func(context.Context, time.Duration) error { giveUp(); return nil }
		if _, err := c.WaitForToken(ctx, auth); !errors.Is(err, context.Canceled) || polls != 1 {
			t.Errorf("given up before the poll: %v, and %d polls, want 1", err, polls)
		}
	})
}
