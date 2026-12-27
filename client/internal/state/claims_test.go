package state

import (
	"errors"
	"os"
	"path/filepath"
	"testing"
)

func TestOnlyLoginIsAPositiveAnswer(t *testing.T) {
	login := Claim{Via: ViaLogin, EnrollmentID: "e-login"}
	other := Claim{Via: ViaEnrollment, EnrollmentID: "e-org"}

	for name, tc := range map[string]struct {
		prepare func(t *testing.T, s *Store)
		want    bool
	}{
		"no record: an identity from before the record existed": {
			prepare: func(*testing.T, *Store) {},
		},
		"login made it and nothing else was added": {
			prepare: func(t *testing.T, s *Store) { must(t, s.StartClaims("n1", login)) },
			want:    true,
		},
		"login made it and login added it again": {
			prepare: func(t *testing.T, s *Store) {
				must(t, s.StartClaims("n1", login))
				record(t, s, "n1", Claim{Via: ViaLogin, EnrollmentID: "e-login-2"})
			},
			want: true,
		},
		"an enrolment made it": {
			prepare: func(t *testing.T, s *Store) { must(t, s.StartClaims("n1", other)) },
		},
		"login made it and an organization was added": {
			prepare: func(t *testing.T, s *Store) {
				must(t, s.StartClaims("n1", login))
				record(t, s, "n1", other)
			},
		},
		"an enrolment made it and login was added": {
			prepare: func(t *testing.T, s *Store) {
				must(t, s.StartClaims("n1", other))
				record(t, s, "n1", login)
			},
		},
		"login made it and an organization's claim was never confirmed": {
			prepare: func(t *testing.T, s *Store) {
				must(t, s.StartClaims("n1", login))
				record(t, s, "n1", other)
			},
		},
		"nothing recorded what made it, and login was added": {
			prepare: func(t *testing.T, s *Store) { record(t, s, "n1", login) },
		},
		"the record is about another node": {
			prepare: func(t *testing.T, s *Store) { must(t, s.StartClaims("n0", login)) },
		},
		"the record cannot be parsed": {
			prepare: func(t *testing.T, s *Store) {
				must(t, os.WriteFile(filepath.Join(s.Dir, claimsFile), []byte("{not json"), 0o600))
			},
		},
		"the record is a version this program does not read": {
			prepare: func(t *testing.T, s *Store) {
				must(t, os.WriteFile(filepath.Join(s.Dir, claimsFile), []byte(`{"version":2,"node_id":"n1","claims":[{"via":"login"}]}`), 0o600))
			},
		},
		"the record names a kind of claim this program does not know": {
			prepare: func(t *testing.T, s *Store) {
				must(t, os.WriteFile(filepath.Join(s.Dir, claimsFile), []byte(`{"version":1,"node_id":"n1","claims":[{"via":"login"},{"via":"sso"}]}`), 0o600))
			},
		},
		"the record is empty": {
			prepare: func(t *testing.T, s *Store) {
				must(t, os.WriteFile(filepath.Join(s.Dir, claimsFile), []byte(`{"version":1,"node_id":"n1","claims":[]}`), 0o600))
			},
		},
		"the record cannot be opened": {
			prepare: func(t *testing.T, s *Store) {
				must(t, os.Mkdir(filepath.Join(s.Dir, claimsFile), 0o700))
			},
		},
	} {
		t.Run(name, func(t *testing.T) {
			s := &Store{Dir: t.TempDir()}
			tc.prepare(t, s)
			if got := s.OnlyLogin("n1"); got != tc.want {
				t.Fatalf("OnlyLogin = %t, want %t", got, tc.want)
			}
		})
	}
}

// An identity from before the record existed gets a record when it is first
// added to something, and the record says its making is not known.
func TestAClaimOnAnIdentityWithNoRecordBeginsOneOfUnknownOrigin(t *testing.T) {
	s := &Store{Dir: t.TempDir()}
	record(t, s, "n1", Claim{Via: ViaLogin, EnrollmentID: "e1"})

	claims, err := s.LoadClaims("n1")
	if err != nil || len(claims) != 2 || claims[0].Via != ViaUnknown || claims[1].EnrollmentID != "e1" || !claims[1].Uncertain {
		t.Fatalf("claims = %+v, %v, want an unknown origin and the unconfirmed claim", claims, err)
	}
	if s.OnlyLogin("n1") {
		t.Fatal("a login added to an identity of unknown origin reads as the only holder")
	}
}

func TestClaimsRecord(t *testing.T) {
	s := &Store{Dir: t.TempDir()}
	must(t, s.StartClaims("n1", Claim{Via: ViaLogin, EnrollmentID: "e1"}))

	// Written down before it is known to stand, once, and said to be this
	// call's only the first time.
	if inserted, err := s.RecordClaim("n1", Claim{Via: ViaEnrollment, EnrollmentID: "e2"}); err != nil || !inserted {
		t.Fatalf("RecordClaim = %t, %v, want inserted", inserted, err)
	}
	if inserted, err := s.RecordClaim("n1", Claim{Via: ViaEnrollment, EnrollmentID: "e2"}); err != nil || inserted {
		t.Fatalf("RecordClaim again = %t, %v, want not inserted", inserted, err)
	}
	claims, err := s.LoadClaims("n1")
	if err != nil || len(claims) != 2 || !claims[1].Uncertain || claims[0].Uncertain {
		t.Fatalf("claims = %+v, %v, want the enrolment once, unconfirmed", claims, err)
	}

	must(t, s.ConfirmClaim("n1", "e2", "net-2"))
	claims, err = s.LoadClaims("n1")
	if err != nil || len(claims) != 2 || claims[1].NetworkID != "net-2" || claims[1].Uncertain {
		t.Fatalf("claims = %+v, %v, want the enrolment confirmed, with its network", claims, err)
	}
	info, err := os.Stat(filepath.Join(s.Dir, claimsFile))
	if err != nil || info.Mode().Perm() != 0o600 {
		t.Fatalf("claims file mode = %v, %v, want 0600", info.Mode().Perm(), err)
	}

	// Only a claim that was never confirmed is taken back. One that stands is
	// not, and the one that made the identity never is.
	must(t, s.DropClaim("n1", "e2"))
	must(t, s.DropClaim("n1", "e1"))
	record(t, s, "n1", Claim{Via: ViaEnrollment, EnrollmentID: "e3"})
	must(t, s.DropClaim("n1", "e3"))
	claims, err = s.LoadClaims("n1")
	if err != nil || len(claims) != 2 || claims[0].EnrollmentID != "e1" || claims[1].EnrollmentID != "e2" {
		t.Fatalf("claims = %+v, %v, want the first and the confirmed one", claims, err)
	}

	// The record goes with the identity, so the next one does not inherit it.
	must(t, s.SaveNode(Node{NodeID: "n1", NodeCredential: "c"}))
	must(t, s.ClearIdentity())
	if _, err := os.Stat(filepath.Join(s.Dir, claimsFile)); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("the record outlived the identity: %v", err)
	}
}

// A record that cannot be read is not written over, and the claim is not
// said to be recorded.
func TestAClaimIsNotRecordedOverARecordThatCannotBeRead(t *testing.T) {
	s := &Store{Dir: t.TempDir()}
	unread := []byte(`{"version":2,"node_id":"n1","claims":[{"via":"login"}]}`)
	must(t, os.WriteFile(filepath.Join(s.Dir, claimsFile), unread, 0o600))

	if inserted, err := s.RecordClaim("n1", Claim{Via: ViaEnrollment, EnrollmentID: "e2"}); err == nil || inserted {
		t.Fatalf("RecordClaim = %t, %v, want an error", inserted, err)
	}
	if kept, err := os.ReadFile(filepath.Join(s.Dir, claimsFile)); err != nil || string(kept) != string(unread) {
		t.Fatalf("the record was written over: %q, %v", kept, err)
	}
}

// The record is on disk, and so is its name, before RecordClaim returns.
func TestTheClaimsRecordIsWrittenToDisk(t *testing.T) {
	s := &Store{Dir: t.TempDir()}
	var synced []string
	s.onSync = func(what string) { synced = append(synced, what) }
	must(t, s.StartClaims("n1", Claim{Via: ViaLogin, EnrollmentID: "e1"}))
	if len(synced) != 2 || synced[0] != "file" || synced[1] != "dir" {
		t.Fatalf("synced = %v, want the file and then its directory", synced)
	}
}

func record(t *testing.T, s *Store, nodeID string, claim Claim) {
	t.Helper()
	if _, err := s.RecordClaim(nodeID, claim); err != nil {
		t.Fatal(err)
	}
}

func must(t *testing.T, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}
