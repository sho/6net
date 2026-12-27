package state

import (
	"bytes"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

const testNonce = "nonce-that-must-not-travel"

func testRequest() AttachRequest {
	return AttachRequest{ID: "0123456789abcdef0123456789abcdef", Via: ViaEnrollment, Enrollment: Enrollment{
		EnrollmentID: "e1", PreauthKey: "preauth-secret", Nonce: testNonce, HeadURL: "https://head.example", ExpiresAt: "2999-01-01T00:00:00Z",
	}}
}

func TestHandoffIsPrivateWholeAndTakenOnce(t *testing.T) {
	s := &Store{Dir: t.TempDir()}
	must(t, s.OfferAttach(testRequest()))

	info, err := os.Stat(filepath.Join(s.Dir, attachFile))
	if err != nil || info.Mode().Perm() != 0o600 {
		t.Fatalf("handoff mode = %v, %v, want 0600", info.Mode().Perm(), err)
	}
	dir, err := os.Stat(s.Dir)
	if err != nil || dir.Mode().Perm()&0o066 != 0 {
		t.Fatalf("state directory mode = %v, %v: readable or writable by others", dir.Mode().Perm(), err)
	}
	// A second offer never replaces the first.
	second := testRequest()
	second.ID = "ffffffffffffffffffffffffffffffff"
	if err := s.OfferAttach(second); !errors.Is(err, ErrAttachPending) {
		t.Fatalf("second offer = %v, want %v", err, ErrAttachPending)
	}

	got, found, err := s.TakeAttach()
	if err != nil || !found || got != testRequest() {
		t.Fatalf("take = %+v, %t, %v", got, found, err)
	}
	// Deleted by the time it is returned, so it cannot be presented twice.
	if _, found, err := s.TakeAttach(); found || err != nil {
		t.Fatalf("second take = %t, %v, want nothing", found, err)
	}
	if withdrawn, err := s.WithdrawAttach(); withdrawn || err != nil {
		t.Fatalf("withdraw after take = %t, %v, want false", withdrawn, err)
	}
	assertNoSecretOnDisk(t, s.Dir)
}

func TestHandoffWithdrawnBeforeItIsTakenIsNeverPresented(t *testing.T) {
	s := &Store{Dir: t.TempDir()}
	must(t, s.OfferAttach(testRequest()))
	if withdrawn, err := s.WithdrawAttach(); !withdrawn || err != nil {
		t.Fatalf("withdraw = %t, %v, want true", withdrawn, err)
	}
	if _, found, err := s.TakeAttach(); found || err != nil {
		t.Fatalf("take after withdraw = %t, %v", found, err)
	}
	assertNoSecretOnDisk(t, s.Dir)
}

func TestHandoffThatIsNotAPrivateFileIsDeletedUnread(t *testing.T) {
	for name, plant := range map[string]func(t *testing.T, path string){
		"readable by others": func(t *testing.T, path string) {
			must(t, os.WriteFile(path, []byte(`{"id":"x","via":"enrollment","enrollment":{"nonce":"`+testNonce+`"}}`), 0o644))
		},
		"a symlink": func(t *testing.T, path string) {
			target := filepath.Join(t.TempDir(), "elsewhere.json")
			must(t, os.WriteFile(target, []byte(`{"id":"x"}`), 0o600))
			must(t, os.Symlink(target, path))
		},
		"not JSON": func(t *testing.T, path string) {
			must(t, os.WriteFile(path, []byte(testNonce), 0o600))
		},
	} {
		t.Run(name, func(t *testing.T) {
			s := &Store{Dir: t.TempDir()}
			plant(t, filepath.Join(s.Dir, attachFile))
			_, found, err := s.TakeAttach()
			if found || err == nil {
				t.Fatalf("take = %t, %v, want a refusal", found, err)
			}
			if strings.Contains(err.Error(), testNonce) {
				t.Fatalf("the refusal quotes the file: %v", err)
			}
			assertNoSecretOnDisk(t, s.Dir)
		})
	}
}

func TestWhatAStoppedProcessLeftIsDiscarded(t *testing.T) {
	s := &Store{Dir: t.TempDir()}
	must(t, os.WriteFile(filepath.Join(s.Dir, attachTakenFile), []byte(testNonce), 0o600))
	must(t, os.WriteFile(filepath.Join(s.Dir, attachOfferFile), []byte(testNonce), 0o600))
	must(t, s.DiscardStaleAttach())
	must(t, s.DiscardStaleAttach())
	assertNoSecretOnDisk(t, s.Dir)
}

func TestAttachOutcomeRoundTrip(t *testing.T) {
	s := &Store{Dir: t.TempDir()}
	if _, err := s.LoadAttachOutcome(); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("no outcome = %v", err)
	}
	want := AttachOutcome{ID: "a", EnrollmentID: "e1", Result: AttachAttached, NodeID: "n1", NetworkID: "net", At: "2026-12-28T00:00:00Z"}
	must(t, s.SaveAttachOutcome(want))
	got, err := s.LoadAttachOutcome()
	if err != nil || got != want {
		t.Fatalf("outcome = %+v, %v", got, err)
	}
	must(t, s.ClearAttachOutcome())
	must(t, s.ClearAttachOutcome())
}

func TestAttachRequestDoesNotPrintItsSecrets(t *testing.T) {
	for _, format := range []string{"%v", "%+v", "%s"} {
		var out bytes.Buffer
		request := testRequest()
		for _, value := range []any{request, &request} {
			out.Reset()
			fmt.Fprintf(&out, format, value)
			if strings.Contains(out.String(), testNonce) || strings.Contains(out.String(), "preauth-secret") {
				t.Fatalf("%s prints a secret: %s", format, out.String())
			}
		}
	}
}

// assertNoSecretOnDisk reads every file left in dir and wants the nonce in none.
func assertNoSecretOnDisk(t *testing.T, dir string) {
	t.Helper()
	entries, err := os.ReadDir(dir)
	if err != nil {
		t.Fatal(err)
	}
	for _, entry := range entries {
		raw, err := os.ReadFile(filepath.Join(dir, entry.Name()))
		if err != nil {
			continue
		}
		if bytes.Contains(raw, []byte(testNonce)) {
			t.Fatalf("%s still holds the nonce", entry.Name())
		}
	}
}
