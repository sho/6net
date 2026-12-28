package status

import (
	"encoding/json"
	"flag"
	"io/fs"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/state"
)

var update = flag.Bool("update", false, "rewrite the golden files from what Render produces")

// The four blocks a person reads. They are byte-exact on purpose: this is the
// one surface of the connector whose whole job is to be read, and a column that
// silently stops lining up is a regression nothing else would catch.
func TestRenderGoldens(t *testing.T) {
	cases := []struct {
		golden   string
		snapshot Snapshot
	}{
		{"direct", live()},
		{"relayed", relayed()},
		{"declared", declared()},
		{"interface", onInterface()},
		{"partial", partial()},
		{"stale", stale()},
		{"joined", joined()},
		{"enrolled", enrolled()},
		{"not_enrolled", notEnrolledSnapshot()},
		{"unreadable", unreadable()},
		{"mixed_paths", mixedPaths()},
		{"older_daemon", olderDaemon()},
		{"no_peers", noPeers()},
		{"unheard", unheard()},
		{"revoked", revoked()},
		{"signed_in_until", signedInUntil()},
		{"sign_in_expired", expiredSignIns()},
		{"no_place", noPlace()},
		{"no_place_sign_in_expired", noPlaceSignInExpired()},
		{"no_place_stale", noPlaceStale()},
		{"stopped_asked", stoppedAsked()},
		{"stopped_failed", stoppedFailed()},
		{"stopped_no_snapshot", stoppedNoSnapshot()},
		{"stopped_partial", stoppedPartial()},
	}

	for _, c := range cases {
		t.Run(c.golden, func(t *testing.T) {
			path := filepath.Join("testdata", c.golden+".txt")
			got := Render(c.snapshot)

			if *update {
				if err := os.WriteFile(path, []byte(got), 0o644); err != nil {
					t.Fatal(err)
				}
				return
			}

			want, err := os.ReadFile(path)
			if err != nil {
				t.Fatal(err)
			}
			if got != string(want) {
				t.Fatalf("Render mismatch for %s\n--- got ---\n%s\n--- want ---\n%s", c.golden, got, want)
			}
		})
	}
}

// A daemon from before the name was written down, or one whose netmap has not
// named it yet, leaves the line out rather than printing an empty one.
func TestRenderLeavesOutANameTheDaemonDidNotWrite(t *testing.T) {
	s := live()
	s.Name = ""
	if got := Render(s); strings.Contains(got, "\nname ") {
		t.Fatalf("a nameless snapshot rendered a name line:\n%s", got)
	}
}

// `--json` prints this same struct, so every field a person can read has to
// survive the trip out and back.
func TestSnapshotJSONRoundTrips(t *testing.T) {
	want := onInterface()

	encoded, err := json.MarshalIndent(want, "", "  ")
	if err != nil {
		t.Fatal(err)
	}

	var got Snapshot
	if err := json.Unmarshal(encoded, &got); err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("round trip = %+v, want %+v\n%s", got, want, encoded)
	}
}

// A machine nobody has enrolled has not failed at anything, so Load answers a
// snapshot rather than an error and the command exits 0 over it.
func TestLoadOnAnEmptyStateDirectoryIsNotEnrolled(t *testing.T) {
	got, err := Load(&state.Store{Dir: t.TempDir()}, now())
	if err != nil {
		t.Fatalf("Load = %v, want a snapshot", err)
	}
	if got.State != NotEnrolled {
		t.Fatalf("State = %q, want %q", got.State, NotEnrolled)
	}
	for _, hint := range []string{"6net join", "--origin"} {
		if !strings.Contains(Render(got), hint) {
			t.Fatalf("the not-enrolled block does not say %q:\n%s", hint, Render(got))
		}
	}
}

// Enrolled but never joined: the material is on disk and no identity has been
// earned with it yet.
func TestLoadReadsAnEnrollmentThatHasNotBeenSpent(t *testing.T) {
	dir := t.TempDir()
	store := &state.Store{Dir: dir}
	if err := store.SaveEnrollment(state.Enrollment{
		EnrollmentID: "enr-1", PreauthKey: "shhh", Nonce: "shhh",
		HeadURL: "https://head.example",
	}); err != nil {
		t.Fatal(err)
	}

	got, err := Load(store, now())
	if err != nil {
		t.Fatal(err)
	}
	if got.State != Enrolled || got.EnrollmentID != "enr-1" {
		t.Fatalf("Snapshot = %+v, want the unspent enrollment", got)
	}
	if !strings.Contains(Render(got), "6net serve") {
		t.Fatalf("the enrolled block does not say what to type:\n%s", Render(got))
	}
}

// An identity with no snapshot beside it is a node that has joined and whose
// daemon is not running — the one state that looks like a failure and is not.
func TestLoadSaysSoWhenThereIsAnIdentityButNoSnapshot(t *testing.T) {
	dir := t.TempDir()
	store := &state.Store{Dir: dir}
	if err := store.SaveNode(state.Node{
		NodeID: "node-1", NodeCredential: "cred", LastRevision: 5,
		HeadURL: "https://head.example", Hostname: "relay-1",
	}); err != nil {
		t.Fatal(err)
	}

	got, err := Load(store, now())
	if err != nil {
		t.Fatal(err)
	}
	if got.State != Joined || got.NodeID != "node-1" || got.Revision != 5 {
		t.Fatalf("Snapshot = %+v, want the stored identity and no snapshot", got)
	}
	if !strings.Contains(Render(got), "the daemon has not written a status yet") {
		t.Fatalf("the joined block does not say the daemon is absent:\n%s", Render(got))
	}
}

// The live door: identity and snapshot both, and the age measured against the
// clock the caller passed rather than the one on the wall.
func TestLoadComposesTheLiveSnapshot(t *testing.T) {
	dir := t.TempDir()
	store := &state.Store{Dir: dir}
	if err := store.SaveNode(state.Node{
		NodeID: "node-1", NodeCredential: "cred", LastRevision: 4,
		HeadURL: "https://head.example", Hostname: "relay-1",
	}); err != nil {
		t.Fatal(err)
	}
	if err := store.SaveStatus(state.Status{
		WrittenAt: now().Add(-12 * time.Second),
		Revision:  5,
		Name:      "relay-1.acme.6net.io",
		Endpoint:  "100.64.0.1:41641",
		Interface: "utun4",
		Organizations: []state.OrgStatus{
			{Org: "acme", Address: "fd06:6e7:0:1::a", Label: "n1"},
		},
	}); err != nil {
		t.Fatal(err)
	}

	got, err := Load(store, now())
	if err != nil {
		t.Fatal(err)
	}
	if got.State != Live {
		t.Fatalf("State = %q, want %q", got.State, Live)
	}
	// The snapshot's revision, not node.json's cursor: the daemon writes the
	// document it just applied, and the cursor is only what a restart resumes
	// from.
	if got.Revision != 5 {
		t.Fatalf("Revision = %d, want the snapshot's 5", got.Revision)
	}
	if got.Age != 12*time.Second || got.Stale {
		t.Fatalf("Age = %v (stale %v), want 12s and fresh", got.Age, got.Stale)
	}
	if got.Interface != "utun4" {
		t.Fatalf("Interface = %q, want the snapshot's utun4", got.Interface)
	}
	if got.Name != "relay-1.acme.6net.io" {
		t.Fatalf("Name = %q, want the snapshot's 6net name", got.Name)
	}
}

// Older than three heartbeats and the daemon is not writing: the block says so
// rather than presenting a stale document as the current one.
func TestLoadFlagsASnapshotOlderThanTheHeartbeats(t *testing.T) {
	dir := t.TempDir()
	store := &state.Store{Dir: dir}
	if err := store.SaveNode(state.Node{
		NodeID: "node-1", NodeCredential: "cred", HeadURL: "https://head.example",
	}); err != nil {
		t.Fatal(err)
	}
	if err := store.SaveStatus(state.Status{
		WrittenAt: now().Add(-StaleAfter - time.Second), Revision: 5,
	}); err != nil {
		t.Fatal(err)
	}

	got, err := Load(store, now())
	if err != nil {
		t.Fatal(err)
	}
	if !got.Stale {
		t.Fatalf("Snapshot = %+v, want it flagged stale", got)
	}
	if !strings.Contains(Render(got), "stale") {
		t.Fatalf("a stale block does not say so:\n%s", Render(got))
	}
}

// A clock that went backwards is not a snapshot from the future.
func TestLoadClampsASnapshotWrittenAhead(t *testing.T) {
	dir := t.TempDir()
	store := &state.Store{Dir: dir}
	if err := store.SaveNode(state.Node{
		NodeID: "node-1", NodeCredential: "cred", HeadURL: "https://head.example",
	}); err != nil {
		t.Fatal(err)
	}
	if err := store.SaveStatus(state.Status{WrittenAt: now().Add(time.Hour), Revision: 5}); err != nil {
		t.Fatal(err)
	}

	got, err := Load(store, now())
	if err != nil {
		t.Fatal(err)
	}
	if got.Age != 0 || got.Stale {
		t.Fatalf("Age = %v (stale %v), want 0 and fresh", got.Age, got.Stale)
	}
}

func now() time.Time { return time.Date(2026, 9, 6, 11, 30, 0, 0, time.UTC) }

func live() Snapshot {
	return Snapshot{
		State:      Live,
		Connector:  "0.1.0",
		NodeCapver: 1,
		NodeID:     "node-1",
		Hostname:   "relay-1",
		HeadURL:    "https://head.example",
		Revision:   5,
		Age:        12 * time.Second,
		Name:       "cedar.morgan.acme.6net.io",
		Endpoint:   "100.64.0.1:41641",
		PeerPaths:  []state.PeerPath{{Address: "fd06:6e7:0:1::b", Path: "direct"}},
		Organizations: []state.OrgStatus{
			{Org: "acme", Address: "fd06:6e7:0:1::a", Label: "n1"},
			{Org: "widgets", Address: "fd06:6e7:0:2::a", Label: "n1"},
		},
		Services: []state.ServiceStatus{
			{Kind: "egress", Org: "acme", Port: 8443, State: "approved"},
		},
		Egress: &state.EgressStatus{Org: "acme", Via: "fd06:6e7:0:1::a", Port: 8443},
	}
}

// A sign-in with an expiry ahead.
func signedInUntil() Snapshot {
	s := live()
	s.Organizations[0].SignInExpiresAt = time.Date(2027, 3, 5, 11, 30, 0, 0, time.UTC)
	return s
}

// One organization whose expiry has passed and is still in the last document,
// and one the document said the sign-in had lapsed in.
func expiredSignIns() Snapshot {
	s := live()
	at := time.Date(2026, 9, 6, 11, 0, 0, 0, time.UTC)
	s.Organizations[0].SignInExpiresAt = at
	s.SignInExpired = []state.ExpiredSignIn{
		{Org: "acme", Since: at},
		{Org: "northwind", Since: time.Date(2026, 9, 1, 8, 15, 0, 0, time.UTC)},
	}
	// What the last document said of each organization: only the one the
	// device is still in has a service anybody can reach.
	s.Services = append(s.Services, state.ServiceStatus{Kind: "ssh", Org: "widgets", Port: 22, State: "approved"})
	return s
}

func relayed() Snapshot {
	s := live()
	s.Relayed, s.Endpoint = true, "lhr"
	s.PeerPaths = []state.PeerPath{{Address: "fd06:6e7:0:1::b", Path: "derp", Relay: "lhr"}}
	return s
}

func mixedPaths() Snapshot {
	s := live()
	s.PathsIncomplete = true
	s.PeerPaths = []state.PeerPath{
		{Address: "fd06:6e7:0:1::b", Path: "direct"},
		{Address: "fd06:6e7:0:1::c", Path: "derp", Relay: "lhr"},
		{Address: "fd06:6e7:0:1::d", Path: "peer_relay"},
		{Address: "fd06:6e7:0:1::e", Path: "idle"},
		{Address: "fd06:6e7:0:1::f", Path: "unknown"},
	}
	return s
}

func olderDaemon() Snapshot {
	s := relayed()
	s.PeerPaths = nil
	return s
}

func noPeers() Snapshot {
	s := relayed()
	s.PeerPaths = []state.PeerPath{}
	return s
}

func TestPathUsesObservationsNotHomeRelay(t *testing.T) {
	for _, tc := range []struct {
		snapshot Snapshot
		want     string
	}{
		{olderDaemon(), "peer paths unavailable — update the Connector"},
		{noPeers(), "no peers observed"},
		{mixedPaths(), "1 direct, 2 relay, 1 idle, 1 unknown (incomplete)"},
		{stale(), "1 direct (stale observations — is the daemon still running?)"},
	} {
		if got := path(tc.snapshot); got != tc.want {
			t.Fatalf("path = %q, want %q", got, tc.want)
		}
	}
	s := live()
	s.Relayed, s.Endpoint = true, "lhr"
	if got := path(s); got != "1 direct" {
		t.Fatalf("home relay overrode the observed path: %s", got)
	}
}

func TestStaleStatusSaysSoOnceIncludingOlderDaemons(t *testing.T) {
	for _, snapshot := range []Snapshot{stale(), olderDaemon()} {
		snapshot.Stale = true
		if got := Render(snapshot); strings.Count(got, "stale") != 1 {
			t.Fatalf("expected one stale notice:\n%s", got)
		}
	}
}

func TestLoadKeepsPeerObservationsWithoutIdentityAccess(t *testing.T) {
	store := &state.Store{Dir: t.TempDir()}
	want := mixedPaths()
	if err := store.SaveStatus(state.Status{
		WrittenAt: now().Add(-2 * time.Minute), PeerPaths: want.PeerPaths,
		PathsIncomplete: true,
	}); err != nil {
		t.Fatal(err)
	}
	denying(t, true, false)
	got, err := Load(store, now())
	if err != nil {
		t.Fatal(err)
	}
	if !got.Stale || !got.Partial || !got.PathsIncomplete || !reflect.DeepEqual(got.PeerPaths, want.PeerPaths) {
		t.Fatalf("lost public observations or freshness: %+v", got)
	}
}

// A service nobody has approved yet: the node advertises it, the mothership
// records it, and nothing is served over it.
func declared() Snapshot {
	s := live()
	s.Services = []state.ServiceStatus{
		{Kind: "egress", Org: "acme", Port: 8443, State: "declared"},
	}
	s.Egress = nil
	return s
}

// A daemon in interface mode: the overlay is on a real device, and the block
// names it so a person can find it in ifconfig.
func onInterface() Snapshot {
	s := live()
	s.Interface = "utun4"
	return s
}

// What a person without sudo reads off a daemon's directory: status.json alone,
// with the identity it cannot open left out and said to be left out.
func partial() Snapshot {
	s := onInterface()
	s.NodeID, s.Hostname, s.HeadURL = "", "", ""
	s.Partial = true
	return s
}

// What a person without sudo reads off a daemon that has written no status
// they can read: nothing but the note.
func unreadable() Snapshot {
	s := notEnrolledSnapshot()
	s.State, s.Partial = Unreadable, true
	return s
}

func stale() Snapshot {
	s := live()
	s.Age, s.Stale = 4*time.Minute+12*time.Second, true
	return s
}

func unheard() Snapshot {
	s := relayed()
	s.Unheard = 5*time.Hour + 31*time.Minute
	return s
}

func revoked() Snapshot {
	s := joined()
	s.State, s.Age, s.Name = Revoked, 3*time.Hour, "cedar.morgan.acme.6net.io"
	return s
}

func noPlace() Snapshot {
	s := joined()
	s.State, s.Age, s.Name, s.Revision = NoPlace, 12*time.Second, "cedar.morgan.acme.6net.io", 7
	return s
}

func noPlaceSignInExpired() Snapshot {
	s := noPlace()
	s.SignInExpired = []state.ExpiredSignIn{
		{Org: "acme", Since: time.Date(2026, 9, 6, 11, 0, 0, 0, time.UTC)},
	}
	return s
}

func noPlaceStale() Snapshot {
	s := noPlace()
	s.Age, s.Stale = 4*time.Minute+12*time.Second, true
	return s
}

// A daemon that waits for a place is not live: the state says so, with the
// sign-ins that lapsed where that is why, and nothing of a place it does not
// have. It is written again as the daemon waits, so it goes stale as a live
// snapshot does when the daemon is gone. A person without sudo can read it.
func TestLoadSaysTheDeviceHasNoPlace(t *testing.T) {
	store := &state.Store{Dir: t.TempDir()}
	if err := store.SaveNode(state.Node{NodeID: "node-1", NodeCredential: "cred", Hostname: "relay-1"}); err != nil {
		t.Fatal(err)
	}
	lapsed := now().Add(-time.Hour)
	if err := store.SaveStatus(state.Status{
		WrittenAt: now().Add(-2 * time.Hour), Revision: 7, Name: "cedar.morgan.acme.6net.io",
		Addresses:     []string{"fd06:6e7:0:1::a"},
		Organizations: []state.OrgStatus{{Org: "acme", Address: "fd06:6e7:0:1::a", SignInExpiresAt: lapsed}},
		Services:      []state.ServiceStatus{{Kind: "ssh", Org: "acme", Port: 22, State: "approved"}},
	}); err != nil {
		t.Fatal(err)
	}
	if err := store.MarkNoPlace(now().Add(-10*time.Second), "0.1.0"); err != nil {
		t.Fatal(err)
	}

	got, err := Load(store, now())
	if err != nil || got.State != NoPlace || got.Stale || got.Age != 10*time.Second ||
		got.NodeID != "node-1" || got.Revision != 7 || got.Name != "cedar.morgan.acme.6net.io" {
		t.Fatalf("Load = %+v, %v", got, err)
	}
	if len(got.Organizations) != 0 || len(got.Services) != 0 || len(got.PeerPaths) != 0 {
		t.Fatalf("Load = %+v, want nothing of a place it does not have", got)
	}
	if len(got.SignInExpired) != 1 || got.SignInExpired[0].Org != "acme" || !got.SignInExpired[0].Since.Equal(lapsed) {
		t.Fatalf("Load lists the lapse as %+v, want acme since %s", got.SignInExpired, lapsed)
	}

	// Marked again by a daemon that still waits, the lapse is still listed.
	if err := store.MarkNoPlace(now().Add(-5*time.Second), "0.1.0"); err != nil {
		t.Fatal(err)
	}
	if again, err := Load(store, now()); err != nil || again.State != NoPlace || len(again.SignInExpired) != 1 {
		t.Fatalf("Load after a second mark = %+v, %v", again, err)
	}

	if late, err := Load(store, now().Add(StaleAfter)); err != nil || late.State != NoPlace || !late.Stale {
		t.Fatalf("Load %s on = %+v, %v; want it stale", StaleAfter, late, err)
	}

	wire, err := json.Marshal(got)
	if err != nil || !strings.Contains(string(wire), `"state":"no_place"`) {
		t.Fatalf("status --json = %s, %v", wire, err)
	}

	denying(t, true, false)
	if got, err := Load(store, now()); err != nil || got.State != NoPlace || !got.Partial {
		t.Fatalf("Load without sudo = %+v, %v", got, err)
	}
}

// The mark does not age into a stale live snapshot, and a person without sudo
// can read it.
func TestLoadSaysTheDeviceWasRevoked(t *testing.T) {
	store := &state.Store{Dir: t.TempDir()}
	if err := store.SaveNode(state.Node{NodeID: "node-1", NodeCredential: "cred", Hostname: "relay-1"}); err != nil {
		t.Fatal(err)
	}
	if err := store.MarkRevoked(now().Add(-3*time.Hour), "0.1.0"); err != nil {
		t.Fatal(err)
	}
	got, err := Load(store, now())
	if err != nil || got.State != Revoked || got.Stale || got.Age != 3*time.Hour || got.NodeID != "node-1" {
		t.Fatalf("Load = %+v, %v", got, err)
	}
	denying(t, true, false)
	if got, err := Load(store, now()); err != nil || got.State != Revoked || !got.Partial {
		t.Fatalf("Load without sudo = %+v, %v", got, err)
	}
}

func joined() Snapshot {
	return Snapshot{
		State:      Joined,
		Connector:  "0.1.0",
		NodeCapver: 1,
		NodeID:     "node-1",
		Hostname:   "relay-1",
		HeadURL:    "https://head.example",
		Revision:   5,
	}
}

func enrolled() Snapshot {
	return Snapshot{
		State:        Enrolled,
		Connector:    "0.1.0",
		NodeCapver:   1,
		EnrollmentID: "enr-1",
		HeadURL:      "https://head.example",
		Revision:     state.NoRevision,
	}
}

func notEnrolledSnapshot() Snapshot {
	return Snapshot{
		State:      NotEnrolled,
		Connector:  "0.1.0",
		NodeCapver: 1,
		Revision:   state.NoRevision,
	}
}

// The age goes out as a number of seconds, because a time.Duration marshals as
// nanoseconds and `"age": 12000000000` is not the second this package measures.
func TestSnapshotJSONAgeIsSeconds(t *testing.T) {
	encoded, err := json.Marshal(Snapshot{State: Live, Revision: 3, Age: 12 * time.Second})
	if err != nil {
		t.Fatal(err)
	}

	var fields map[string]json.RawMessage
	if err := json.Unmarshal(encoded, &fields); err != nil {
		t.Fatal(err)
	}
	if got := string(fields["age_seconds"]); got != "12" {
		t.Fatalf("age_seconds = %s, want 12\n%s", got, encoded)
	}
	if _, ok := fields["age"]; ok {
		t.Fatalf("the nanosecond age is still on the wire:\n%s", encoded)
	}
}

// A snapshot nobody has aged yet says nothing about its age, the way every
// other omitempty field on the struct does.
func TestSnapshotJSONOmitsAZeroAge(t *testing.T) {
	encoded, err := json.Marshal(Snapshot{State: Joined, Revision: 3})
	if err != nil {
		t.Fatal(err)
	}

	var fields map[string]json.RawMessage
	if err := json.Unmarshal(encoded, &fields); err != nil {
		t.Fatal(err)
	}
	if _, ok := fields["age_seconds"]; ok {
		t.Fatalf("a zero age was written down:\n%s", encoded)
	}
}

// denying makes the named loader answer as a root-owned 0600 file answers a
// person: fs.ErrPermission. chmod 000 would not do it — root reads through it,
// and CI may run as root.
func denying(t *testing.T, node, enrollment bool) {
	t.Helper()
	previousNode, previousEnrollment := loadNode, loadEnrollment
	t.Cleanup(func() { loadNode, loadEnrollment = previousNode, previousEnrollment })
	if node {
		loadNode = func(*state.Store) (state.Node, error) {
			return state.Node{}, &fs.PathError{Op: "open", Path: "node.json", Err: fs.ErrPermission}
		}
	}
	if enrollment {
		loadEnrollment = func(*state.Store) (state.Enrollment, error) {
			return state.Enrollment{}, &fs.PathError{Op: "open", Path: "enrollment.json", Err: fs.ErrPermission}
		}
	}
}

// A person reading the daemon's directory cannot open node.json, and that is
// not a failure: status.json is theirs to read, and it is most of the answer.
func TestLoadWithAnUnreadableIdentityReadsTheSnapshotAlone(t *testing.T) {
	store := &state.Store{Dir: t.TempDir()}
	if err := store.SaveStatus(state.Status{
		WrittenAt: now().Add(-12 * time.Second), Revision: 5, Interface: "utun4",
	}); err != nil {
		t.Fatal(err)
	}
	denying(t, true, false)

	got, err := Load(store, now())
	if err != nil {
		t.Fatalf("Load: %v", err)
	}
	if got.State != Live || !got.Partial || got.Revision != 5 || got.Interface != "utun4" || got.NodeID != "" {
		t.Fatalf("snapshot = %+v, want a partial live one from status.json", got)
	}
	if !strings.Contains(Render(got), "identity details need sudo") {
		t.Fatalf("render does not say why the identity is missing:\n%s", Render(got))
	}
}

// An identity that cannot be read and no snapshot beside it says nothing
// about whether the node joined, so it is not reported as Joined: the status
// could not be read, and the render says so.
func TestLoadWithAnUnreadableIdentityAndNoSnapshotIsUnreadable(t *testing.T) {
	denying(t, true, false)

	got, err := Load(&state.Store{Dir: t.TempDir()}, now())
	if err != nil {
		t.Fatalf("Load: %v", err)
	}
	if got.State != Unreadable || !got.Partial || got.Revision != state.NoRevision {
		t.Fatalf("snapshot = %+v, want a partial unreadable one", got)
	}
	if !strings.Contains(Render(got), "note       the daemon's status could not be read") {
		t.Fatalf("render does not say the status could not be read:\n%s", Render(got))
	}
}

// The same when status.json is there and this account may not read it.
func TestLoadWithAnUnreadableIdentityAndAnUnreadableSnapshotIsUnreadable(t *testing.T) {
	denying(t, true, false)
	previous := loadStatus
	loadStatus = func(*state.Store) (state.Status, error) {
		return state.Status{}, &fs.PathError{Op: "open", Path: "status.json", Err: fs.ErrPermission}
	}
	t.Cleanup(func() { loadStatus = previous })

	got, err := Load(&state.Store{Dir: t.TempDir()}, now())
	if err != nil {
		t.Fatalf("Load: %v", err)
	}
	if got.State != Unreadable || !got.Partial {
		t.Fatalf("snapshot = %+v, want a partial unreadable one", got)
	}
}

// The same for an enrollment the person cannot open: it is there, unspent.
func TestLoadWithAnUnreadableEnrollmentIsEnrolled(t *testing.T) {
	denying(t, false, true)

	got, err := Load(&state.Store{Dir: t.TempDir()}, now())
	if err != nil {
		t.Fatalf("Load: %v", err)
	}
	if got.State != Enrolled || !got.Partial || got.EnrollmentID != "" {
		t.Fatalf("snapshot = %+v, want a partial enrolled one", got)
	}
	if !strings.Contains(Render(got), "identity details need sudo") {
		t.Fatalf("render does not say why the enrollment is missing:\n%s", Render(got))
	}
}

// --json says the snapshot is partial, and only when it is.
func TestSnapshotJSONCarriesPartial(t *testing.T) {
	encoded, err := json.Marshal(partial())
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(encoded), `"partial":true`) {
		t.Fatalf("partial missing from %s", encoded)
	}
	var got Snapshot
	if err := json.Unmarshal(encoded, &got); err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(got, partial()) {
		t.Fatalf("round trip = %+v, want %+v", got, partial())
	}

	whole, err := json.Marshal(live())
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(whole), "partial") {
		t.Fatalf("a whole snapshot mentions partial: %s", whole)
	}
}

// A fresh snapshot from a daemon whose heartbeats nobody takes is a node that
// looks well and that nothing can reach. Status says so, and for how long.
func TestLoadSaysTheMothershipHasNotHeardThisNode(t *testing.T) {
	store := &state.Store{Dir: t.TempDir()}
	if err := store.SaveNode(state.Node{
		NodeID: "node-1", NodeCredential: "cred", HeadURL: "https://head.example",
	}); err != nil {
		t.Fatal(err)
	}
	if err := store.SaveStatus(state.Status{
		WrittenAt: now().Add(-10 * time.Second), Revision: 5,
		UnheardSince: now().Add(-5*time.Hour - 31*time.Minute),
	}); err != nil {
		t.Fatal(err)
	}

	got, err := Load(store, now())
	if err != nil {
		t.Fatal(err)
	}
	if got.Stale {
		t.Fatalf("Snapshot = %+v, want it fresh: the daemon is running", got)
	}
	if want := 5*time.Hour + 31*time.Minute; got.Unheard != want {
		t.Fatalf("Unheard = %v, want %v", got.Unheard, want)
	}
	if block := Render(got); !strings.Contains(block, "no heartbeat taken for 5h31m0s") {
		t.Fatalf("the block does not say the node is unheard:\n%s", block)
	}
}

// One lost beat is a slow network, as it is for a snapshot's own age.
func TestLoadSaysNothingOfAFewLostHeartbeats(t *testing.T) {
	store := &state.Store{Dir: t.TempDir()}
	if err := store.SaveNode(state.Node{
		NodeID: "node-1", NodeCredential: "cred", HeadURL: "https://head.example",
	}); err != nil {
		t.Fatal(err)
	}
	if err := store.SaveStatus(state.Status{
		WrittenAt: now().Add(-10 * time.Second), Revision: 5,
		UnheardSince: now().Add(-StaleAfter + time.Second),
	}); err != nil {
		t.Fatal(err)
	}

	got, err := Load(store, now())
	if err != nil {
		t.Fatal(err)
	}
	if got.Unheard != 0 {
		t.Fatalf("Unheard = %v, want none before %v", got.Unheard, StaleAfter)
	}
}

func TestSnapshotJSONSaysHowLongUnheardInSeconds(t *testing.T) {
	encoded, err := json.Marshal(Snapshot{State: Live, Revision: 3, Unheard: 2 * time.Minute})
	if err != nil {
		t.Fatal(err)
	}

	var back Snapshot
	if err := json.Unmarshal(encoded, &back); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(encoded), `"unheard_seconds":120`) || back.Unheard != 2*time.Minute {
		t.Fatalf("unheard did not travel as seconds and back: %s -> %v", encoded, back.Unheard)
	}
}

// A device in one organization is sent no document once its sign-in lapses
// there, so the expiry in the last one is compared with the clock.
func TestLoadSaysWhereTheSignInHasExpired(t *testing.T) {
	store := &state.Store{Dir: t.TempDir()}
	if err := store.SaveNode(state.Node{NodeID: "node-1", NodeCredential: "cred"}); err != nil {
		t.Fatal(err)
	}
	passed, ahead := now().Add(-time.Minute), now().Add(time.Minute)
	listed := now().Add(-48 * time.Hour)
	if err := store.SaveStatus(state.Status{
		WrittenAt: now().Add(-12 * time.Second),
		Revision:  5,
		Organizations: []state.OrgStatus{
			{Org: "acme", Address: "fd06:6e7:0:1::a", SignInExpiresAt: passed},
			{Org: "widgets", Address: "fd06:6e7:0:2::a", SignInExpiresAt: ahead},
			{Org: "plain", Address: "fd06:6e7:0:3::a"},
		},
		SignInExpired: []state.ExpiredSignIn{{Org: "northwind", Since: listed}, {Org: "acme", Since: listed}},
	}); err != nil {
		t.Fatal(err)
	}

	got, err := Load(store, now())
	if err != nil {
		t.Fatal(err)
	}
	if len(got.SignInExpired) != 2 ||
		got.SignInExpired[0].Org != "acme" || !got.SignInExpired[0].Since.Equal(passed) ||
		got.SignInExpired[1].Org != "northwind" || !got.SignInExpired[1].Since.Equal(listed) {
		t.Fatalf("SignInExpired = %+v, want acme by the clock and northwind as listed, each once", got.SignInExpired)
	}

	block := Render(got)
	for _, want := range []string{
		"acme     fd06:6e7:0:1::a/80    sign-in expired",
		"widgets  fd06:6e7:0:2::a/80    signed in until 2026-09-06 11:31 UTC",
		"northwind  since 2026-09-04 11:30 UTC",
		"6net login",
	} {
		if !strings.Contains(block, want) {
			t.Fatalf("status is missing %q:\n%s", want, block)
		}
	}

	// The moment before, the clock says nothing: only what the document listed.
	before, err := Load(store, passed.Add(-time.Second))
	if err != nil {
		t.Fatal(err)
	}
	if len(before.SignInExpired) != 2 ||
		before.SignInExpired[0].Org != "northwind" || before.SignInExpired[1].Org != "acme" ||
		!before.SignInExpired[1].Since.Equal(listed) {
		t.Fatalf("SignInExpired before the expiry = %+v", before.SignInExpired)
	}

	// And a snapshot with no expiry in it says nothing of one.
	if err := store.SaveStatus(state.Status{
		WrittenAt: now(), Revision: 5,
		Organizations: []state.OrgStatus{{Org: "plain", Address: "fd06:6e7:0:3::a"}},
	}); err != nil {
		t.Fatal(err)
	}
	plain, err := Load(store, now())
	if err != nil {
		t.Fatal(err)
	}
	if plain.SignInExpired != nil || strings.Contains(Render(plain), "sign") {
		t.Fatalf("a device with no expiry was told of one:\n%s", Render(plain))
	}
}
