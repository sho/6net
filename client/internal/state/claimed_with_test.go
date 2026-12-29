package state

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

// ClaimedWith answers yes to one thing: a record it can read whole, as a
// regular file in the directory itself, about the node it is asked of, that
// holds a claim by the enrolment it is asked of. Its reader is root, in the
// directory of the account the daemon runs as, and everything else that
// account can put by the record's name is no record.
func TestClaimedWithAnswersOnlyARecordItCanReadWhole(t *testing.T) {
	record := func(nodeID string, claims ...Claim) string {
		text, err := json.Marshal(claimsDocument{Version: claimsVersion, NodeID: nodeID, Claims: claims})
		if err != nil {
			panic(err)
		}
		return string(text)
	}
	put := func(text string) func(*testing.T, string) {
		return func(t *testing.T, path string) {
			if err := os.WriteFile(path, []byte(text), 0o600); err != nil {
				t.Fatal(err)
			}
		}
	}
	stands := Claim{Via: ViaEnrollment, EnrollmentID: "enr_01", NetworkID: "net_01", At: "2026-09-06T11:00:00Z"}
	may := Claim{Via: ViaEnrollment, EnrollmentID: "enr_01", Uncertain: true}
	first := Claim{Via: ViaLogin, At: "2026-09-01T09:00:00Z"}

	for name, row := range map[string]struct {
		put  func(t *testing.T, path string)
		want *Claim
	}{
		"the claim that made the identity":         {put: put(record("node_01", stands)), want: &stands},
		"a claim made after":                       {put: put(record("node_01", first, stands)), want: &stands},
		"a claim that may have been made":          {put: put(record("node_01", first, may)), want: &may},
		"one that stands after one that may":       {put: put(record("node_01", may, stands)), want: &stands},
		"one that stands before one that may":      {put: put(record("node_01", stands, may)), want: &stands},
		"a record of an identity nobody knows how": {put: put(record("node_01", Claim{Via: ViaUnknown}, stands)), want: &stands},
		"no file":                    {put: func(*testing.T, string) {}},
		"claims by other enrolments": {put: put(record("node_01", first, Claim{Via: ViaEnrollment, EnrollmentID: "enr_02"}))},
		"a claim with no enrolment, as a login makes":  {put: put(record("node_01", first))},
		"a record about another node":                  {put: put(record("node_02", stands))},
		"a record about no node":                       {put: put(record("", stands))},
		"a version this program does not read":         {put: put(strings.Replace(record("node_01", stands), `"version":1`, `"version":2`, 1))},
		"a claim made in a way not known, after it":    {put: put(record("node_01", stands, Claim{Via: "handshake"}))},
		"a record with a field that is not what it is": {put: put(strings.Replace(record("node_01", stands), `"net_01"`, `1`, 1))},
		"a record cut short":                           {put: put(record("node_01", stands)[:60])},
		"an empty file":                                {put: put("")},
		"a record with no end to it":                   {put: put(record("node_01", stands) + strings.Repeat(" ", maxClaims))},
		"a link to a record": {put: func(t *testing.T, path string) {
			real := filepath.Join(t.TempDir(), claimsFile)
			put(record("node_01", stands))(t, real)
			if err := os.Symlink(real, path); err != nil {
				t.Fatal(err)
			}
		}},
		"a directory": {put: func(t *testing.T, path string) {
			if err := os.Mkdir(path, 0o700); err != nil {
				t.Fatal(err)
			}
		}},
		"a pipe nobody writes to": {put: func(t *testing.T, path string) {
			if err := unix.Mkfifo(path, 0o600); err != nil {
				t.Fatal(err)
			}
		}},
	} {
		t.Run(name, func(t *testing.T) {
			store := &Store{Dir: t.TempDir()}
			row.put(t, filepath.Join(store.Dir, claimsFile))
			before, _ := os.ReadDir(store.Dir)

			type answer struct {
				claim Claim
				used  bool
			}
			answered := make(chan answer, 1)
			go func() {
				claim, used := store.ClaimedWith("node_01", "enr_01")
				answered <- answer{claim, used}
			}()
			var got answer
			select {
			case got = <-answered:
			case <-time.After(10 * time.Second):
				t.Fatal("ClaimedWith did not answer: it waits on what is by the record's name")
			}
			switch {
			case row.want == nil && got.used:
				t.Errorf("ClaimedWith = %+v, true, on what is no record of this enrolment for this node", got.claim)
			case row.want != nil && (!got.used || got.claim != *row.want):
				t.Errorf("ClaimedWith = %+v, %t, want %+v", got.claim, got.used, *row.want)
			}
			// Reading writes nothing: no lock file, no record.
			if after, _ := os.ReadDir(store.Dir); len(after) != len(before) {
				t.Errorf("the directory holds %d names after the read, and held %d", len(after), len(before))
			}
		})
	}

	// It asks of a node and an enrolment, and answers no to neither.
	store := &Store{Dir: t.TempDir()}
	put(record("", Claim{Via: ViaEnrollment}))(t, filepath.Join(store.Dir, claimsFile))
	for _, ask := range [][2]string{{"", "enr_01"}, {"node_01", ""}, {"", ""}} {
		if claim, used := store.ClaimedWith(ask[0], ask[1]); used {
			t.Errorf("ClaimedWith(%q, %q) = %+v, true", ask[0], ask[1], claim)
		}
	}
	// A directory that is not there holds no record.
	if _, used := (&Store{Dir: filepath.Join(t.TempDir(), "absent")}).ClaimedWith("node_01", "enr_01"); used {
		t.Error("ClaimedWith answered yes in a directory that is not there")
	}
}

// The record the writers make is the one it reads: begun at a join, added to
// before an enrolment is presented, confirmed, and taken back.
func TestClaimedWithReadsWhatTheWritersWrite(t *testing.T) {
	store := &Store{Dir: t.TempDir()}
	if err := store.StartClaims("node_01", Claim{Via: ViaEnrollment, EnrollmentID: "enr_01", At: "2026-09-06T11:00:00Z"}); err != nil {
		t.Fatal(err)
	}
	if claim, used := store.ClaimedWith("node_01", "enr_01"); !used || claim.Uncertain {
		t.Errorf("after the join: ClaimedWith = %+v, %t", claim, used)
	}
	if inserted, err := store.RecordClaim("node_01", Claim{Via: ViaEnrollment, EnrollmentID: "enr_02"}); err != nil || !inserted {
		t.Fatalf("RecordClaim = %t, %v", inserted, err)
	}
	if claim, used := store.ClaimedWith("node_01", "enr_02"); !used || !claim.Uncertain {
		t.Errorf("before the answer: ClaimedWith = %+v, %t, want a claim that may have been made", claim, used)
	}
	if err := store.ConfirmClaim("node_01", "enr_02", "net_02"); err != nil {
		t.Fatal(err)
	}
	if claim, used := store.ClaimedWith("node_01", "enr_02"); !used || claim.Uncertain {
		t.Errorf("after the answer: ClaimedWith = %+v, %t, want a claim that stands", claim, used)
	}
	// A claim the control plane refused is taken back, and one it made is not.
	if inserted, err := store.RecordClaim("node_01", Claim{Via: ViaEnrollment, EnrollmentID: "enr_03"}); err != nil || !inserted {
		t.Fatalf("RecordClaim = %t, %v", inserted, err)
	}
	for _, id := range []string{"enr_02", "enr_03"} {
		if err := store.DropClaim("node_01", id); err != nil {
			t.Fatal(err)
		}
	}
	if claim, used := store.ClaimedWith("node_01", "enr_03"); used {
		t.Errorf("after the claim was taken back: ClaimedWith = %+v, true", claim)
	}
	for _, id := range []string{"enr_01", "enr_02"} {
		if _, used := store.ClaimedWith("node_01", id); !used {
			t.Errorf("the claim by %s went with the one that was taken back", id)
		}
	}
}
