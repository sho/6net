package state

import (
	"bytes"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"
)

const testNonce = "nonce-that-must-not-travel"

func testRequest() AttachRequest {
	return AttachRequest{ID: "0123456789abcdef0123456789abcdef", NodeID: "n1", Via: ViaEnrollment, NotAfter: "2999-01-01T00:01:05Z", Enrollment: Enrollment{
		Origin: "https://control.example", EnrollmentID: "e1", PreauthKey: "preauth-secret", Nonce: testNonce,
		HeadURL: "https://head.example", ExpiresAt: "2999-01-01T00:00:00Z",
		GatewayAddr: "fd06:6e7:0:2::1", GatewayPort: 443, GatewayCA: "the gateway's certificates",
	}}
}

// A handoff carries what a daemon needs to add a node that has its identity,
// and not the rest of the enrolment: the pre-auth key is for a first join.
func TestHandoffLeavesOutWhatAnAttachDoesNotUse(t *testing.T) {
	s := &Store{Dir: t.TempDir()}
	must(t, s.OfferAttach(testRequest()))

	raw, err := os.ReadFile(filepath.Join(s.Dir, attachFile))
	must(t, err)
	// Nor the origin, which is for a first join too: the node keeps its own.
	// A daemon from before this compares one it is handed with the node's
	// and discards the handoff when they differ; handed none, it does not.
	for _, absent := range []string{"preauth-secret", "fd06:6e7:0:2::1", "https://control.example", `"origin"`} {
		if strings.Contains(string(raw), absent) {
			t.Fatalf("the handoff holds %q, which an attach does not use", absent)
		}
	}
	for _, present := range []string{testNonce, `"e1"`, "2999-01-01T00:00:00Z", "2999-01-01T00:01:05Z", "https://head.example", "the gateway's certificates", "443"} {
		if !strings.Contains(string(raw), present) {
			t.Fatalf("the handoff does not hold %q", present)
		}
	}

	got, found, err := s.TakeAttach()
	if err != nil || !found {
		t.Fatalf("take = %t, %v", found, err)
	}
	if got.Enrollment.PreauthKey != "" || got.Enrollment.GatewayAddr != "" || got.Enrollment.Origin != "" {
		t.Fatalf("taken = %+v", got)
	}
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

	want := testRequest()
	want.Enrollment = want.Enrollment.ForAttach()
	got, found, err := s.TakeAttach()
	if err != nil || !found || got != want {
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
			// The umask here may have made it private.
			must(t, os.Chmod(path, 0o644))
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

// Every name a command or a daemon that stopped halfway can have left a nonce
// under: the taken handoff, and an offer under each name an offer is, or was,
// written under before it is left.
func staleNames() []string {
	return []string{attachTakenFile, ".attach.offer", "..attach.offer.1234567", attachOfferPrefix + "7654321"}
}

func TestWhatAStoppedProcessLeftIsDiscarded(t *testing.T) {
	s := &Store{Dir: t.TempDir()}
	long := time.Now().Add(-2 * attachOfferStaleAfter)
	for _, name := range staleNames() {
		must(t, os.WriteFile(filepath.Join(s.Dir, name), []byte(testNonce), 0o600))
		must(t, os.Chtimes(filepath.Join(s.Dir, name), long, long))
	}
	must(t, s.DiscardStaleAttach())
	must(t, s.DiscardStaleAttach())
	assertNoSecretOnDisk(t, s.Dir)
}

// A command that holds the attach lock clears stale offers, and leaves alone
// what a live daemon may be in the middle of reading.
func TestStaleOffersAreDiscardedWithoutTheTakenHandoff(t *testing.T) {
	s := &Store{Dir: t.TempDir()}
	for _, name := range staleNames() {
		must(t, os.WriteFile(filepath.Join(s.Dir, name), []byte(testNonce), 0o600))
	}
	must(t, s.DiscardStaleOffers())
	entries, err := os.ReadDir(s.Dir)
	if err != nil || len(entries) != 1 || entries[0].Name() != attachTakenFile {
		t.Fatalf("left = %v, %v, want only the taken handoff", entries, err)
	}
}

// A daemon does not delete the offer a live command is about to leave: it
// cannot tell whose an offer is except by its age, and a new one is left.
// What an earlier daemon took is no command's, and goes whatever its age.
func TestADaemonLeavesAnOfferThatIsNew(t *testing.T) {
	store := &Store{Dir: t.TempDir()}
	offer := filepath.Join(store.Dir, attachOfferPrefix+"12345")
	taken := filepath.Join(store.Dir, attachTakenFile)
	for _, name := range []string{offer, taken} {
		must(t, os.WriteFile(name, []byte("{}"), 0o600))
	}

	must(t, store.DiscardStaleAttach())
	if _, err := os.Stat(offer); err != nil {
		t.Fatalf("a live command's offer was deleted under it: %v", err)
	}
	if _, err := os.Stat(taken); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("the taken handoff was left: %v", err)
	}

	long := time.Now().Add(-attachOfferStaleAfter - time.Second)
	must(t, os.Chtimes(offer, long, long))
	must(t, store.DiscardStaleAttach())
	if _, err := os.Stat(offer); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("a stopped command's offer was left: %v", err)
	}

	// A command that holds the lock deletes any, new or not.
	must(t, os.WriteFile(offer, []byte("{}"), 0o600))
	must(t, store.DiscardStaleOffers())
	if _, err := os.Stat(offer); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("an offer was left by the command that holds the lock: %v", err)
	}

	// And a state directory that is not there yet has nothing in it.
	must(t, (&Store{Dir: filepath.Join(t.TempDir(), "absent")}).DiscardStaleAttach())
}

// An enrolment left for a daemon goes when the identity goes: it was agreed
// to for that node, and is not left for the next one this directory holds.
func TestAHandoffGoesWithTheIdentity(t *testing.T) {
	s := &Store{Dir: t.TempDir()}
	must(t, s.SaveNode(Node{NodeID: "n1", NodeCredential: "c"}))
	must(t, s.OfferAttach(testRequest()))
	for _, name := range staleNames() {
		must(t, os.WriteFile(filepath.Join(s.Dir, name), []byte(testNonce), 0o600))
	}
	must(t, s.SaveAttachOutcome(AttachOutcome{ID: "a", Result: AttachAttached}))

	must(t, s.ClearIdentity())

	if _, found, err := s.TakeAttach(); found || err != nil {
		t.Fatalf("take after the identity went = %t, %v, want nothing", found, err)
	}
	if _, err := s.LoadAttachOutcome(); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("the outcome outlived the identity: %v", err)
	}
	assertNoSecretOnDisk(t, s.Dir)
}

// One command at a time has the place in the queue for the daemon.
func TestTheAttachLockIsHeldByOneCommand(t *testing.T) {
	s := &Store{Dir: t.TempDir()}
	release, err := s.LockAttach()
	must(t, err)
	if _, err := s.LockAttach(); !errors.Is(err, ErrAttachBusy) {
		t.Fatalf("second lock = %v, want %v", err, ErrAttachBusy)
	}
	release()
	again, err := s.LockAttach()
	must(t, err)
	again()
}

func TestAttachOutcomeRoundTrip(t *testing.T) {
	s := &Store{Dir: t.TempDir()}
	if _, err := s.LoadAttachOutcome(); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("no outcome = %v", err)
	}
	want := AttachOutcome{
		ID: "a", EnrollmentID: "e1", Result: AttachDescribed, NodeID: "n1", NetworkID: "net", At: "2026-12-28T00:00:00Z",
		Person: true, Networks: []AttachNetwork{{ID: "net", Name: "Acme", Slug: "acme"}, {ID: "net2"}},
	}
	must(t, s.SaveAttachOutcome(want))
	got, err := s.LoadAttachOutcome()
	if err != nil || !reflect.DeepEqual(got, want) {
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

// What is no private file is said to be deleted where it was. A directory with something
// in it is not: it stays by the name it was taken by, and the error says that one.
func TestWhatIsNoPrivateFileIsSaidToBeWhereItIs(t *testing.T) {
	for name, full := range map[string]bool{"an empty directory": false, "a directory with something in it": true} {
		t.Run(name, func(t *testing.T) {
			s := &Store{Dir: t.TempDir()}
			waits, taken := filepath.Join(s.Dir, attachFile), filepath.Join(s.Dir, attachTakenFile)
			must(t, os.Mkdir(waits, 0o700))
			if full {
				must(t, os.WriteFile(filepath.Join(waits, "x"), nil, 0o600))
			}
			_, found, err := s.TakeAttach()
			if found || err == nil {
				t.Fatalf("take = %t, %v, want a refusal", found, err)
			}
			if _, there := os.Lstat(filepath.Join(taken, "x")); full != (there == nil) {
				t.Errorf("what was in it: %v", there)
			}
			deleted := strings.Contains(err.Error(), "it was deleted unread")
			if kept := strings.Contains(err.Error(), "could not be deleted: ") && strings.Contains(err.Error(), taken); deleted == full || kept != full {
				t.Errorf("take = %v, and it is there: %t", err, full)
			}
		})
	}
}

// What was taken and cannot be deleted is said, and the offers of stopped commands
// are deleted all the same.
func TestWhatWasTakenDoesNotKeepStaleOffers(t *testing.T) {
	s := &Store{Dir: t.TempDir()}
	must(t, os.MkdirAll(filepath.Join(s.Dir, attachTakenFile, "x"), 0o700))
	offer := filepath.Join(s.Dir, attachOfferPrefix+"1")
	must(t, os.WriteFile(offer, []byte("{}"), 0o600))
	old := time.Now().Add(-2 * attachOfferStaleAfter)
	must(t, os.Chtimes(offer, old, old))
	if err := s.DiscardStaleAttach(); err == nil {
		t.Error("nothing was said of what was taken and is still there")
	}
	if _, err := os.Lstat(offer); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("the offer of a command that stopped is still there: %v", err)
	}
}
