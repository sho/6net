package state

import (
	"slices"
	"testing"
	"time"
)

// The mark of a device with no place keeps who the device is still held by:
// the organizations it was in, each with its sign-in's time, and not the
// address it had in any. It keeps them through every later write of the
// mark, and a status that says the device was revoked gives it none.
func TestTheMarkOfNoPlaceKeepsTheOrganizationsTheDeviceWasIn(t *testing.T) {
	now := time.Now().UTC().Truncate(time.Second)
	past, ahead := now.Add(-time.Hour), now.Add(time.Hour)
	live := Status{
		WrittenAt: now.Add(-time.Minute), Revision: 7, Name: "laptop.acme.6net.io",
		Addresses: []string{"fd06:6e7:0:1::a", "fd06:6e7:0:2::a"},
		Organizations: []OrgStatus{
			{Org: "acme", Address: "fd06:6e7:0:1::a", SignInExpiresAt: past},
			{Org: "widgets", Address: "fd06:6e7:0:2::a", SignInExpiresAt: ahead},
			{Org: "plain", Address: "fd06:6e7:0:3::a"},
		},
		SignInExpired: []ExpiredSignIn{{Org: "gone", Since: past}},
		Services:      []ServiceStatus{{Kind: "egress", Org: "acme", Port: 1, State: "approved"}},
	}

	store := &Store{Dir: t.TempDir()}
	if err := store.SaveNode(Node{NodeID: "node-1", NodeCredential: "cred"}); err != nil {
		t.Fatal(err)
	}
	if err := store.SaveStatus(live); err != nil {
		t.Fatal(err)
	}

	for write := 1; write <= 3; write++ {
		at := now.Add(time.Duration(write) * 30 * time.Second)
		if err := store.MarkNoPlace(at, "0.4.0"); err != nil {
			t.Fatal(err)
		}
		got, err := store.LoadStatus()
		if err != nil || got.State != StateNoPlace || !got.WrittenAt.Equal(at) {
			t.Fatalf("write %d: %+v, %v", write, got, err)
		}
		if len(got.Organizations) != 0 || len(got.Addresses) != 0 || len(got.Services) != 0 {
			t.Fatalf("write %d says the device has a place: %+v", write, got)
		}
		if got.Revision != 7 || got.Name != "laptop.acme.6net.io" {
			t.Fatalf("write %d lost the revision or the name: %+v", write, got)
		}
		if len(got.Had) != 3 || got.Had[0].Org != "acme" || !got.Had[0].SignInExpiresAt.Equal(past) ||
			got.Had[1].Org != "widgets" || !got.Had[1].SignInExpiresAt.Equal(ahead) ||
			got.Had[2] != (HadOrg{Org: "plain"}) {
			t.Fatalf("write %d: had = %+v, want the three it was in with their times", write, got.Had)
		}
		var lapsed []string
		for _, in := range got.SignInExpired {
			lapsed = append(lapsed, in.Org)
		}
		if !slices.Equal(lapsed, []string{"acme", "gone"}) {
			t.Fatalf("write %d: lapsed in %v, want acme and gone", write, lapsed)
		}
		if holders := got.Holders(); !slices.Equal(holders, []string{"acme", "widgets", "plain", "gone"}) {
			t.Fatalf("write %d: held by %v, want all four, each once", write, holders)
		}
	}

	// Past the second sign-in's time it has lapsed too, by the same mark.
	if err := store.MarkNoPlace(ahead.Add(time.Minute), "0.4.0"); err != nil {
		t.Fatal(err)
	}
	got, err := store.LoadStatus()
	if err != nil {
		t.Fatal(err)
	}
	var lapsed []string
	for _, in := range got.SignInExpired {
		lapsed = append(lapsed, in.Org)
	}
	if !slices.Equal(lapsed, []string{"acme", "widgets", "gone"}) || len(got.Had) != 3 {
		t.Fatalf("past the second sign-in's time: lapsed in %v, had %+v", lapsed, got.Had)
	}

	// A device that was revoked is nobody's, whatever it was in.
	if err := store.MarkRevoked(now, "0.4.0"); err != nil {
		t.Fatal(err)
	}
	if err := store.MarkNoPlace(now.Add(time.Minute), "0.4.0"); err != nil {
		t.Fatal(err)
	}
	got, err = store.LoadStatus()
	if err != nil || got.State != StateNoPlace || len(got.Had) != 0 || len(got.SignInExpired) != 0 || len(got.Holders()) != 0 {
		t.Fatalf("a mark over a revocation = %+v, %v; want nothing carried over", got, err)
	}
}

// Who holds a device, as its last status has it: every organization it is in
// and every one a lapsed sign-in has taken it out of, each once. Nobody, once
// it is revoked.
func TestHolders(t *testing.T) {
	now := time.Now()
	for name, c := range map[string]struct {
		status Status
		want   []string
	}{
		"nothing written":      {Status{}, nil},
		"in one":               {Status{Organizations: []OrgStatus{{Org: "acme"}}}, []string{"acme"}},
		"in one, out of one":   {Status{Organizations: []OrgStatus{{Org: "acme"}}, SignInExpired: []ExpiredSignIn{{Org: "widgets", Since: now}}}, []string{"acme", "widgets"}},
		"out of two":           {Status{SignInExpired: []ExpiredSignIn{{Org: "acme", Since: now}, {Org: "widgets", Since: now}}}, []string{"acme", "widgets"}},
		"listed twice":         {Status{Organizations: []OrgStatus{{Org: "acme"}, {Org: "acme"}}, SignInExpired: []ExpiredSignIn{{Org: "acme", Since: now}}}, []string{"acme"}},
		"no place, was in two": {Status{State: StateNoPlace, Had: []HadOrg{{Org: "acme"}, {Org: "widgets"}}, SignInExpired: []ExpiredSignIn{{Org: "acme", Since: now}}}, []string{"acme", "widgets"}},
		"revoked":              {Status{State: StateRevoked, Organizations: []OrgStatus{{Org: "acme"}, {Org: "widgets"}}}, nil},
	} {
		if got := c.status.Holders(); !slices.Equal(got, c.want) {
			t.Errorf("%s: held by %v, want %v", name, got, c.want)
		}
	}
}
