package accountscli

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"slices"
	"testing"
	"time"
)

// bindServer answers the nth ask to bind with what answer gives for it: a
// status, an error code when the status is not 200, and a Retry-After.
func bindServer(t *testing.T, answer func(n int) (status int, code, retryAfter string)) (c *Client, asks *int, sleeps *[]time.Duration) {
	t.Helper()
	asks, sleeps = new(int), new([]time.Duration)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method+" "+r.URL.Path != "PUT /cli/v1/device" {
			t.Errorf("asked for %s %s", r.Method, r.URL.Path)
		}
		*asks++
		w.Header().Set("Content-Type", "application/json")
		status, code, retryAfter := answer(*asks)
		if status == http.StatusOK {
			_ = json.NewEncoder(w).Encode(map[string]string{"node_id": "node-1"})
			return
		}
		if retryAfter != "" {
			w.Header().Set("Retry-After", retryAfter)
		}
		w.WriteHeader(status)
		_ = json.NewEncoder(w).Encode(map[string]string{"error": code})
	}))
	t.Cleanup(srv.Close)
	c = &Client{
		BaseURL: srv.URL,
		Token:   "6nc_token",
		Sleep: func(_ context.Context, d time.Duration) error {
			*sleeps = append(*sleeps, d)
			return nil
		},
	}
	return c, asks, sleeps
}

// A bind told to ask again does, three times in all, after the wait each
// answer names: the two seconds it is given when none is named, and never
// more than ten.
func TestBindDeviceAsksAgainWhenItIsToldTo(t *testing.T) {
	retry := http.StatusServiceUnavailable
	for name, c := range map[string]struct {
		answer func(int) (int, string, string)
		asks   int
		sleeps []time.Duration
		status int
	}{
		"bound at once": {
			answer: func(int) (int, string, string) { return http.StatusOK, "", "" },
			asks:   1,
		},
		"bound at the third ask": {
			answer: func(n int) (int, string, string) {
				if n < 3 {
					return retry, "retry", "2"
				}
				return http.StatusOK, "", ""
			},
			asks: 3, sleeps: []time.Duration{2 * time.Second, 2 * time.Second},
		},
		"never, and the third answer is returned": {
			answer: func(int) (int, string, string) { return retry, "retry", "1" },
			asks:   3, sleeps: []time.Duration{time.Second, time.Second}, status: retry,
		},
		"no wait named": {
			answer: func(int) (int, string, string) { return retry, "retry", "" },
			asks:   3, sleeps: []time.Duration{defaultRetryWait, defaultRetryWait}, status: retry,
		},
		"a long wait named": {
			answer: func(int) (int, string, string) { return retry, "retry", "3600" },
			asks:   3, sleeps: []time.Duration{maxEnrolSleepStep, maxEnrolSleepStep}, status: retry,
		},
		"another 503 is an answer": {
			answer: func(int) (int, string, string) { return retry, "not_ready", "2" },
			asks:   1, status: retry,
		},
		"retry with another status is an answer": {
			answer: func(int) (int, string, string) { return http.StatusBadGateway, "retry", "2" },
			asks:   1, status: http.StatusBadGateway,
		},
		"a refusal is an answer": {
			answer: func(int) (int, string, string) { return http.StatusNotFound, "not_found", "" },
			asks:   1, status: http.StatusNotFound,
		},
	} {
		t.Run(name, func(t *testing.T) {
			client, asks, sleeps := bindServer(t, c.answer)
			err := client.BindDevice(t.Context(), "node-1")
			var apiErr *APIError
			switch {
			case c.status == 0 && err != nil:
				t.Fatalf("BindDevice = %v", err)
			case c.status != 0 && (!errors.As(err, &apiErr) || apiErr.StatusCode != c.status):
				t.Fatalf("BindDevice = %v, want the answer with status %d", err, c.status)
			}
			if *asks != c.asks || !slices.Equal(*sleeps, c.sleeps) {
				t.Fatalf("asked %d time(s) and waited %v: want %d and %v", *asks, *sleeps, c.asks, c.sleeps)
			}
		})
	}
}

// A wait that is cancelled ends the asking, with the cancellation.
func TestBindDeviceStopsWhenItsWaitIsCancelled(t *testing.T) {
	client, asks, _ := bindServer(t, func(int) (int, string, string) {
		return http.StatusServiceUnavailable, "retry", "2"
	})
	client.Sleep = func(context.Context, time.Duration) error { return context.Canceled }
	if err := client.BindDevice(t.Context(), "node-1"); !errors.Is(err, context.Canceled) || *asks != 1 {
		t.Fatalf("BindDevice = %v after %d ask(s), want the cancellation after one", err, *asks)
	}
}

// BindDeviceOnce asks once whatever it is answered, and waits for nothing.
func TestBindDeviceOnceAsksOnce(t *testing.T) {
	for name, status := range map[string]int{"told to ask again": http.StatusServiceUnavailable, "bound": http.StatusOK} {
		t.Run(name, func(t *testing.T) {
			client, asks, sleeps := bindServer(t, func(int) (int, string, string) { return status, "retry", "2" })
			err := client.BindDeviceOnce(t.Context(), "node-1")
			var apiErr *APIError
			if status == http.StatusOK && err != nil {
				t.Fatalf("BindDeviceOnce = %v", err)
			}
			if status != http.StatusOK && (!errors.As(err, &apiErr) || apiErr.StatusCode != status || apiErr.Code != "retry" || apiErr.RetryAfter != 2*time.Second) {
				t.Fatalf("BindDeviceOnce = %v, want the 503 retry with its wait", err)
			}
			if *asks != 1 || len(*sleeps) != 0 {
				t.Fatalf("asked %d time(s) and waited %v", *asks, *sleeps)
			}
		})
	}
}
