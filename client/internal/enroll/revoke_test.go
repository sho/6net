package enroll

import (
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/state"
)

// A withdrawal that was counted out is not a fault in the connection, and the
// person is told what it is and what to do: wait a minute.
func TestRevokeNodeSaysWhenTooManyAreLeaving(t *testing.T) {
	for _, tc := range []struct {
		name   string
		status int
		wait   string
		body   string
		says   []string
		not    []string
	}{
		// The control plane names no time to wait.
		{"counted out", http.StatusTooManyRequests, "", `{"error":"rate_limited"}`,
			[]string{"Too many devices are leaving at once", "Nothing was removed", "again in a minute."},
			[]string{"Check the connection"}},
		// The accounts service does, in seconds.
		{"counted out for a while", http.StatusTooManyRequests, "541", `{"error":"rate_limited"}`,
			[]string{"Too many devices are leaving at once", "again in 10 minutes."},
			[]string{"Check the connection", "a minute"}},
		{"counted out for a moment", http.StatusTooManyRequests, "7", `{"error":"rate_limited"}`,
			[]string{"again in a minute."}, nil},
		{"counted out for no time that can be read", http.StatusTooManyRequests, "Wed, 21 Oct 2026 07:28:00 GMT", `{"error":"rate_limited"}`,
			[]string{"again in a minute."}, nil},
		{"counted out for ever", http.StatusTooManyRequests, "99999999", `{"error":"rate_limited"}`,
			[]string{"again in 60 minutes."}, nil},
		// What a 429 with the answer of a success in it is: still a refusal.
		{"counted out, with a success in the body", http.StatusTooManyRequests, "", `{"status":"revoked"}`,
			[]string{"Too many devices are leaving at once", "Nothing was removed"},
			[]string{"Check the connection"}},
		{"refused", http.StatusUnauthorized, "600", `{"error":"unauthorized"}`,
			[]string{"did not confirm", "Nothing was removed", "Check the connection"},
			[]string{"Too many"}},
		{"unavailable", http.StatusServiceUnavailable, "600", `{"error":"revocation_unavailable"}`,
			[]string{"did not confirm", "Nothing was removed", "Check the connection"},
			[]string{"Too many"}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				w.Header().Set("Content-Type", "application/json")
				if tc.wait != "" {
					w.Header().Set("Retry-After", tc.wait)
				}
				w.WriteHeader(tc.status)
				_, _ = w.Write([]byte(tc.body))
			}))
			defer server.Close()

			store := &state.Store{Dir: t.TempDir()}
			if err := store.SaveNode(state.Node{Origin: server.URL, NodeID: "device", NodeCredential: "a-secret"}); err != nil {
				t.Fatal(err)
			}
			err := RevokeNode(t.Context(), store)
			if err == nil {
				t.Fatal("a withdrawal that was refused was taken for one that was made")
			}
			for _, want := range tc.says {
				if !strings.Contains(err.Error(), want) {
					t.Errorf("the message does not say %q: %v", want, err)
				}
			}
			for _, unwanted := range append(tc.not, "a-secret") {
				if strings.Contains(err.Error(), unwanted) {
					t.Errorf("the message says %q: %v", unwanted, err)
				}
			}
			if _, err := store.LoadNode(); err != nil {
				t.Errorf("the identity is gone after a refusal: %v", err)
			}
		})
	}
}
