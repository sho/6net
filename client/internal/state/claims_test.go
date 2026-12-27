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
				must(t, s.AddClaim("n1", Claim{Via: ViaLogin, EnrollmentID: "e-login-2"}))
			},
			want: true,
		},
		"an enrolment made it": {
			prepare: func(t *testing.T, s *Store) { must(t, s.StartClaims("n1", other)) },
		},
		"login made it and an organization was added": {
			prepare: func(t *testing.T, s *Store) {
				must(t, s.StartClaims("n1", login))
				must(t, s.AddClaim("n1", other))
			},
		},
		"an enrolment made it and login was added": {
			prepare: func(t *testing.T, s *Store) {
				must(t, s.StartClaims("n1", other))
				must(t, s.AddClaim("n1", login))
			},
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

func TestAClaimIsNeverAddedToAnIdentityWithNoRecord(t *testing.T) {
	s := &Store{Dir: t.TempDir()}
	must(t, s.AddClaim("n1", Claim{Via: ViaLogin, EnrollmentID: "e1"}))
	if _, err := s.LoadClaims("n1"); !errors.Is(err, ErrNoClaims) {
		t.Fatalf("a record was begun with a claim that did not make the identity: %v", err)
	}
	if s.OnlyLogin("n1") {
		t.Fatal("a login added to an identity of unknown origin reads as the only holder")
	}
}

func TestClaimsRecord(t *testing.T) {
	s := &Store{Dir: t.TempDir()}
	must(t, s.StartClaims("n1", Claim{Via: ViaLogin, EnrollmentID: "e1"}))
	must(t, s.AddClaim("n1", Claim{Via: ViaEnrollment, EnrollmentID: "e2"}))
	must(t, s.AddClaim("n1", Claim{Via: ViaEnrollment, EnrollmentID: "e2"}))
	must(t, s.SetClaimNetwork("n1", "e2", "net-2"))

	claims, err := s.LoadClaims("n1")
	if err != nil {
		t.Fatal(err)
	}
	if len(claims) != 2 || claims[1].NetworkID != "net-2" {
		t.Fatalf("claims = %+v, want the enrolment once, with its network", claims)
	}
	info, err := os.Stat(filepath.Join(s.Dir, claimsFile))
	if err != nil || info.Mode().Perm() != 0o600 {
		t.Fatalf("claims file mode = %v, %v, want 0600", info.Mode().Perm(), err)
	}

	// A refused claim is taken back. The one that made the identity is not.
	must(t, s.DropClaim("n1", "e2"))
	must(t, s.DropClaim("n1", "e1"))
	claims, err = s.LoadClaims("n1")
	if err != nil || len(claims) != 1 || claims[0].EnrollmentID != "e1" {
		t.Fatalf("claims = %+v, %v, want only the first", claims, err)
	}

	// The record goes with the identity, so the next one does not inherit it.
	must(t, s.SaveNode(Node{NodeID: "n1", NodeCredential: "c"}))
	must(t, s.ClearIdentity())
	if _, err := os.Stat(filepath.Join(s.Dir, claimsFile)); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("the record outlived the identity: %v", err)
	}
}

func must(t *testing.T, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}
