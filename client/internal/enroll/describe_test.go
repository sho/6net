package enroll

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"reflect"
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/exitcodes"
)

const (
	describedNetwork = "00000000-0000-4000-8000-0000000000b2"
	describedOther   = "00000000-0000-4000-8000-0000000000b3"
)

// machines is an answer about a machine's enrolment, with the rest of the
// body as given.
func machines(rest string) string {
	return `{"network_id":"` + describedNetwork + `","person":false,"networks":[{"id":"` + describedNetwork + `"}]` + rest + `}`
}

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
		_ = json.NewEncoder(w).Encode(map[string]any{
			"network_id": describedNetwork, "network_name": "  Acme Robotics ", "network_slug": "acme",
			"person": true,
			"networks": []map[string]string{
				{"id": describedNetwork, "name": "  Acme Robotics ", "slug": "acme"},
				{"id": describedOther, "name": "Beta " + attachNonce, "slug": "beta"},
			},
		})
	}))
	defer server.Close()

	got, err := Describe(t.Context(), server.Client(), server.URL, attachIdentity(), attachEnrollment())
	want := Description{
		NetworkID: describedNetwork, NetworkName: "Acme Robotics", NetworkSlug: "acme",
		Person: true,
		Networks: []DescribedNetwork{
			{ID: describedNetwork, Name: "Acme Robotics", Slug: "acme"},
			// Cleaned as the enrolment's own name is.
			{ID: describedOther, Slug: "beta"},
		},
	}
	if err != nil || !reflect.DeepEqual(got, want) {
		t.Fatalf("describe = %+v, %v", got, err)
	}
}

// A description is everything that would be agreed to, or it is not one. An
// answer that leaves any of it out is not read as "only this network".
func TestADescriptionThatLeavesSomethingOutIsNotOne(t *testing.T) {
	home := `{"id":"` + describedNetwork + `"}`
	other := `{"id":"` + describedOther + `"}`
	head := `{"network_id":"` + describedNetwork + `"`
	var long strings.Builder
	for i := 0; i <= maxDescribedNetworks; i++ {
		fmt.Fprintf(&long, `,{"id":"00000000-0000-4000-8000-%012d"}`, i)
	}
	for name, body := range map[string]string{
		"no list of networks":                  head + `,"person":true}`,
		"an empty list":                        head + `,"person":true,"networks":[]}`,
		"no word on whose it is":               head + `,"networks":[` + home + `]}`,
		"a list without the enrolment's own":   head + `,"person":true,"networks":[` + other + `]}`,
		"a network that is not an identifier":  head + `,"person":true,"networks":[` + home + `,{"id":"beta"}]}`,
		"a network that is the nonce":          head + `,"person":true,"networks":[` + home + `,{"id":"` + attachNonce + `"}]}`,
		"a network named twice":                head + `,"person":true,"networks":[` + home + `,` + home + `]}`,
		"a machine's, in more than its own":    head + `,"person":false,"networks":[` + home + `,` + other + `]}`,
		"a list longer than is taken":          head + `,"person":true,"networks":[` + home + long.String() + `]}`,
		"an answer longer than is read":        head + `,"person":true,"networks":[` + home + `],"pad":"` + strings.Repeat("a", maxDescription) + `"}`,
		"an answer that is not an answer":      `<html>` + attachNonce + `</html>`,
		"the enrolment's own is no identifier": `{"network_id":"acme","person":false,"networks":[{"id":"acme"}]}`,
	} {
		t.Run(name, func(t *testing.T) {
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				_, _ = io.WriteString(w, body)
			}))
			defer server.Close()
			got, err := Describe(t.Context(), server.Client(), server.URL, attachIdentity(), attachEnrollment())
			if !errors.Is(err, ErrDescription) || errors.Is(err, ErrNoDescription) {
				t.Fatalf("= %+v, %v, want %v", got, err, ErrDescription)
			}
			if strings.Contains(err.Error(), attachNonce) {
				t.Fatalf("the error carries the nonce: %v", err)
			}
		})
	}

	// The longest list that is taken, and a person in one organisation.
	t.Run("as many networks as are taken", func(t *testing.T) {
		var most strings.Builder
		for i := 1; i < maxDescribedNetworks; i++ {
			fmt.Fprintf(&most, `,{"id":"00000000-0000-4000-8000-%012d","name":"Organisation %d"}`, i, i)
		}
		server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			_, _ = io.WriteString(w, head+`,"person":true,"networks":[`+home+most.String()+`]}`)
		}))
		defer server.Close()
		got, err := Describe(t.Context(), server.Client(), server.URL, attachIdentity(), attachEnrollment())
		if err != nil || len(got.Networks) != maxDescribedNetworks || !got.Person {
			t.Fatalf("= %d network(s), %v", len(got.Networks), err)
		}
	})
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
			// One answer for an enrolment that never was, one that is used
			// up or over, and one that is for something else.
			for _, want := range []string{"cannot be used here", "already have been used", "have expired", "for something else"} {
				if !strings.Contains(err.Error(), want) {
					t.Fatalf("the refusal leaves out %q: %v", want, err)
				}
			}
		}},
		"a closed organisation": {409, `{"error":"organization_closed"}`, func(t *testing.T, _ Description, err error) {
			var refused *AttachError
			if code, _ := exitcodes.Of(err); code != exitcodes.Usage || !errors.As(err, &refused) || refused.Reason != "organization_closed" {
				t.Fatalf("= %v, want organization_closed", err)
			}
			if !strings.Contains(err.Error(), "the organisation this enrolment is for is closed") {
				t.Fatalf("the refusal does not say it is closed: %v", err)
			}
		}},
		"no answer": {502, "", func(t *testing.T, _ Description, err error) {
			if err == nil || errors.Is(err, ErrNoDescription) {
				t.Fatalf("= %v, want a failure that is not \"cannot be asked\"", err)
			}
		}},
		"a machine's enrolment": {200, machines(`,"network_name":"Acme","network_slug":"acme"`), func(t *testing.T, got Description, err error) {
			if err != nil || got.Person || len(got.Networks) != 1 || got.Networks[0].ID != describedNetwork || got.NetworkName != "Acme" {
				t.Fatalf("= %+v, %v", got, err)
			}
		}},
		"a name that carries the nonce": {200, machines(`,"network_name":"Acme ` + attachNonce + `","network_slug":"acme"`), func(t *testing.T, got Description, err error) {
			if err != nil || got.NetworkName != "" || got.NetworkSlug != "acme" {
				t.Fatalf("= %+v, %v, want the name dropped", got, err)
			}
		}},
		"a name with a control character": {200, machines(`,"network_name":"Acme\u001b[2J"`), func(t *testing.T, got Description, err error) {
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
