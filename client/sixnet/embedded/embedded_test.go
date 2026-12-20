package embedded_test

import (
	"encoding/json"
	"errors"
	"strings"
	"testing"

	"github.com/sho/6net/client/sixnet/embedded"
	"github.com/sho/6net/client/sixnet/exitcodes"
	"github.com/sho/6net/client/sixnet/state"
)

func TestDecodeEnrollmentAndSecretRedaction(t *testing.T) {
	inner := state.Enrollment{
		Origin:       "https://untrusted.example",
		EnrollmentID: "enr-1",
		PreauthKey:   "secret-preauth-key",
		Nonce:        "secret-nonce",
		HeadURL:      "https://head.example",
		GatewayAddr:  "fd06:6e7:0:1::1",
		GatewayPort:  443,
	}
	raw, err := json.Marshal(inner)
	if err != nil {
		t.Fatal(err)
	}

	for _, wire := range []string{
		string(raw),
		`{"enrollment":` + string(raw) + `,"extra":"ignored"}`,
	} {
		got, err := embedded.DecodeEnrollment([]byte(wire))
		if err != nil {
			t.Fatalf("DecodeEnrollment(%s): %v", wire, err)
		}
		// Untrusted origin embedded in JSON must be stripped.
		if got.Origin != "" {
			t.Fatalf("expected untrusted origin to be stripped, got %q", got.Origin)
		}
		if got.PreauthKey != inner.PreauthKey || got.Nonce != inner.Nonce || got.EnrollmentID != inner.EnrollmentID {
			t.Fatalf("unexpected decoded enrollment: %+v", got)
		}
	}

	for _, bad := range []string{
		`not json secret-preauth-key`,
		`{"enrollment":{"preauth_key":123,"nonce":"secret-nonce"}}`,
		`{"nonce":"secret-nonce"}`,
		strings.Repeat("secret-preauth-key", 5000),
	} {
		if _, err := embedded.DecodeEnrollment([]byte(bad)); err == nil || strings.Contains(err.Error(), "secret") {
			t.Fatalf("expected redacted error, got %v", err)
		}
	}
}

func TestRejoinAndJoinValidationErrors(t *testing.T) {
	// Missing StateDir
	if _, _, err := embedded.Rejoin(t.Context(), embedded.Options{}); err == nil {
		t.Fatal("expected error for missing StateDir")
	}

	// Empty StateDir -> state.ErrNotEnrolled
	if _, _, err := embedded.Rejoin(t.Context(), embedded.Options{StateDir: t.TempDir()}); !state.IsNotEnrolled(err) {
		t.Fatalf("expected state.ErrNotEnrolled, got %v", err)
	}

	// Incomplete enrollment -> exitcodes.Usage
	_, _, err := embedded.Join(t.Context(), state.Enrollment{PreauthKey: "key"}, embedded.Options{StateDir: t.TempDir()})
	if code, fatal := exitcodes.Of(err); !fatal || code != exitcodes.Usage {
		t.Fatalf("expected Usage for incomplete enrollment, got code=%d fatal=%v err=%v", code, fatal, err)
	}

	// Verify route/range helpers and sentinel errors are exported cleanly.
	if !embedded.OverlayRange().IsValid() {
		t.Fatal("expected valid OverlayRange")
	}
	embedded.HintDefaultRoute("en0")
	if embedded.ErrNoGrant == nil || embedded.ErrNoIdentity == nil || embedded.ErrRejoinRefused == nil {
		t.Fatal("expected non-nil sentinel errors")
	}
	if errors.Is(embedded.ErrNoGrant, embedded.ErrNoIdentity) {
		t.Fatal("expected distinct sentinel errors")
	}
}
