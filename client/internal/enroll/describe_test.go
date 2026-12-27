package enroll

import (
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/exitcodes"
)

const describedNetwork = "00000000-0000-4000-8000-0000000000b2"

// Asking what an enrolment is for is made as an attach is: the nonce and the
// node's own credential, together.
func TestDescribeAsksWithTheNonceAndTheNodesCredential(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body map[string]string
		_ = json.NewDecoder(r.Body).Decode(&body)
		if r.Method != http.MethodPost || r.URL.Path != DescribePath || r.Header.Get("Authorization") != "Bearer "+attachCredential ||
			body["enrollment_id"] != attachEnrollmentID || body["nonce"] != attachNonce {
			t.Errorf("asked %s %s as %q with %v", r.Method, r.URL.Path, r.Header.Get("Authorization"), body)
		}
		_ = json.NewEncoder(w).Encode(map[string]string{
			"network_id": describedNetwork, "network_name": "  Acme Robotics ", "network_slug": "acme",
		})
	}))
	defer server.Close()

	got, err := Describe(t.Context(), server.Client(), server.URL, attachIdentity(), attachEnrollment())
	if err != nil || got != (Description{NetworkID: describedNetwork, NetworkName: "Acme Robotics", NetworkSlug: "acme"}) {
		t.Fatalf("describe = %+v, %v", got, err)
	}
}

func TestDescribeAnswers(t *testing.T) {
	for name, tc := range map[string]struct {
		status int
		body   string
		check  func(t *testing.T, got Description, err error)
	}{
		"a control plane from before the question": {404, `{"error":"not_found"}`, func(t *testing.T, _ Description, err error) {
			if !errors.Is(err, ErrNoDescription) {
				t.Fatalf("= %v, want %v", err, ErrNoDescription)
			}
		}},
		"refused": {403, `{"error":"refused"}`, func(t *testing.T, _ Description, err error) {
			var refused *AttachError
			if code, _ := exitcodes.Of(err); code != exitcodes.EnrollRefused || !errors.As(err, &refused) || refused.Reason != "refused" {
				t.Fatalf("= %v, want a refusal", err)
			}
		}},
		"no answer": {502, "", func(t *testing.T, _ Description, err error) {
			if err == nil || errors.Is(err, ErrNoDescription) {
				t.Fatalf("= %v, want a failure that is not \"cannot be asked\"", err)
			}
		}},
		"a network that is not an identifier": {200, `{"network_id":"acme","network_name":"Acme"}`, func(t *testing.T, _ Description, err error) {
			if err == nil {
				t.Fatal("an answer with no usable network was accepted")
			}
		}},
		"a name that carries the nonce": {200, `{"network_id":"` + describedNetwork + `","network_name":"Acme ` + attachNonce + `","network_slug":"acme"}`, func(t *testing.T, got Description, err error) {
			if err != nil || got.NetworkName != "" || got.NetworkSlug != "acme" {
				t.Fatalf("= %+v, %v, want the name dropped", got, err)
			}
		}},
		"a name with a control character": {200, `{"network_id":"` + describedNetwork + `","network_name":"Acme\u001b[2J"}`, func(t *testing.T, got Description, err error) {
			if err != nil || got.NetworkName != "" {
				t.Fatalf("= %+v, %v, want the name dropped", got, err)
			}
		}},
	} {
		t.Run(name, func(t *testing.T) {
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				w.WriteHeader(tc.status)
				_, _ = io.WriteString(w, tc.body)
			}))
			defer server.Close()
			got, err := Describe(t.Context(), server.Client(), server.URL, attachIdentity(), attachEnrollment())
			tc.check(t, got, err)
			if err != nil && strings.Contains(err.Error(), attachNonce) {
				t.Fatalf("the error carries the nonce: %v", err)
			}
		})
	}
}

// What is copied from a file or an answer into a log, an outcome or the
// record is a UUID that is no part of the nonce, and nothing else.
func TestOnlyAPlainUUIDIsCopied(t *testing.T) {
	const uuid = "0190a1b2-c3d4-7e5f-8a9b-0c1d2e3f4a5b"
	nonce := "prefix-" + uuid + "-suffix"
	for value, want := range map[string]string{
		uuid:                                   uuid,
		strings.ToUpper(uuid):                  strings.ToUpper(uuid),
		"":                                     "",
		"enrollment-2":                         "",
		"the-tenants-word":                     "",
		"the-tenants":                          "",
		uuid + "0":                             "",
		"0190a1b2c3d47e5f8a9b0c1d2e3f4a5b":     "",
		"0190a1b2-c3d4-7e5f-8a9b-0c1d2e3f4a5g": "",
		"0190a1b2-c3d4-7e5f-8a9b_0c1d2e3f4a5b": "",
	} {
		if got := Plain(value, "the-tenants-word"); got != want {
			t.Errorf("Plain(%q) = %q, want %q", value, got, want)
		}
	}
	// A nonce that holds a UUID does not get it out as an identifier.
	if got := Plain(uuid, nonce); got != "" {
		t.Errorf("a UUID that is part of the nonce was passed: %q", got)
	}
}

func TestALabelSharesNothingWithTheNonce(t *testing.T) {
	const nonce = "s3cr3t-nonce-value-0123456789"
	for value, want := range map[string]string{
		"Acme Robotics":              "Acme Robotics",
		"  padded  ":                 "padded",
		"Zürich Büro":                "Zürich Büro",
		"":                           "",
		"two\nlines":                 "",
		"bell\a":                     "",
		strings.Repeat("a", 81):      "",
		"Acme " + nonce:              "",
		"Acme nonce-value-0123":      "",
		"Acme " + nonce[:8] + " Ltd": "",
		"Acme " + nonce[:7] + " Ltd": "Acme " + nonce[:7] + " Ltd",
	} {
		if got := Label(value, nonce); got != want {
			t.Errorf("Label(%q) = %q, want %q", value, got, want)
		}
	}
}
