package status

import (
	"encoding/json"
	"errors"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/overlayhttp"
	"github.com/sho/6net/client/internal/state"
)

func gatewayUnconfirmed() Snapshot {
	s := joined()
	s.State, s.Age, s.Revision = GatewayUnconfirmed, 12*time.Second, state.NoRevision
	return s
}

func gatewayUnconfirmedEnrolled() Snapshot {
	s := enrolled()
	s.State, s.Age = GatewayUnconfirmed, 12*time.Second
	return s
}

func gatewayUnconfirmedStale() Snapshot {
	s := gatewayUnconfirmed()
	s.Age, s.Stale = 4*time.Minute+12*time.Second, true
	return s
}

func gatewayUntrusted() Snapshot {
	s := gatewayUnconfirmed()
	s.GatewayReason = state.GatewayUntrustedCertificate
	return s
}

func gatewayReasonUnknown() Snapshot {
	s := gatewayUnconfirmed()
	s.GatewayReason = "a_later_reason"
	return s
}

func stateUnknown() Snapshot {
	s := joined()
	s.State, s.Age, s.Name = "a_later_state", 12*time.Second, "cedar.morgan.acme.6net.io"
	return s
}

func asStale(s Snapshot) Snapshot {
	s.Stale = true
	return s
}

var (
	anIdentity    = state.Node{NodeID: "node-1", NodeCredential: "cred", Hostname: "relay-1", HeadURL: "https://head.example", LastRevision: state.NoRevision}
	anEnrollment  = state.Enrollment{EnrollmentID: "enr-1", PreauthKey: "shhh", Nonce: "shhh", HeadURL: "https://head.example"}
	takesNone     = &state.EnrollmentsStatus{Reason: state.EnrollmentsNotAnnounced}
	tenSecondsAgo = now().Add(-10 * time.Second)
)

// mark is what a program that waits for the gateway has written at written.
func mark(t *testing.T, store *state.Store, written time.Time, reason string) {
	t.Helper()
	aside, err := store.SetStatusAside()
	if err != nil {
		t.Fatal(err)
	}
	if err := aside.Mark(written, "0.1.0", reason, takesNone); err != nil {
		t.Fatal(err)
	}
}

// The wait for the gateway is read on a machine with an identity, with only an
// enrollment, and with neither, whoever asks.
func TestLoadSaysTheGatewayIsNotConfirmed(t *testing.T) {
	stale := now().Add(-StaleAfter)
	for _, c := range []struct {
		name            string
		node, enrolment bool
		denied          bool
		written         time.Time
		want            Snapshot
	}{
		{"an identity", true, false, false, tenSecondsAgo, Snapshot{State: GatewayUnconfirmed, NodeID: "node-1", HeadURL: "https://head.example", Enrollments: takesNone}},
		{"an identity it may not read", true, false, true, tenSecondsAgo, Snapshot{State: GatewayUnconfirmed, Partial: true, Enrollments: takesNone}},
		{"an identity, and nobody writes", true, false, false, stale, Snapshot{State: GatewayUnconfirmed, NodeID: "node-1", HeadURL: "https://head.example", Stale: true}},
		{"an enrollment", false, true, false, tenSecondsAgo, Snapshot{State: GatewayUnconfirmed, EnrollmentID: "enr-1", HeadURL: "https://head.example", Enrollments: takesNone}},
		{"an enrollment it may not read", false, true, true, tenSecondsAgo, Snapshot{State: GatewayUnconfirmed, Partial: true, Enrollments: takesNone}},
		{"an enrollment, and nobody writes", false, true, false, stale, Snapshot{State: GatewayUnconfirmed, EnrollmentID: "enr-1", HeadURL: "https://head.example", Stale: true}},
		{"neither", false, false, false, tenSecondsAgo, Snapshot{State: GatewayUnconfirmed, Enrollments: takesNone}},
		{"neither, and nobody writes", false, false, false, stale, Snapshot{State: NotEnrolled}},
	} {
		for _, reason := range []string{"", state.GatewayUntrustedCertificate} {
			t.Run(c.name+" "+reason, func(t *testing.T) {
				store := &state.Store{Dir: t.TempDir()}
				if c.node {
					if err := store.SaveNode(anIdentity); err != nil {
						t.Fatal(err)
					}
				}
				if c.enrolment {
					if err := store.SaveEnrollment(anEnrollment); err != nil {
						t.Fatal(err)
					}
				}
				mark(t, store, c.written, reason)
				denying(t, c.denied && c.node, c.denied && c.enrolment)
				got, err := Load(store, now())
				if err != nil {
					t.Fatal(err)
				}
				want := c.want
				if want.State == GatewayUnconfirmed {
					want.GatewayReason, want.Age = reason, now().Sub(c.written)
				}
				if got.State != want.State || got.NodeID != want.NodeID || got.EnrollmentID != want.EnrollmentID || got.HeadURL != want.HeadURL ||
					got.Partial != want.Partial || got.Stale != want.Stale || got.Age != want.Age || got.GatewayReason != want.GatewayReason ||
					!reflect.DeepEqual(got.Enrollments, want.Enrollments) || got.Revision != state.NoRevision {
					t.Errorf("Load = %+v, want %+v", got, want)
				}
				if want.State == NotEnrolled {
					return
				}
				said := overlayhttp.WaitingForGateway
				if reason != "" {
					said = overlayhttp.UntrustedGateway
				}
				if out := Render(got); !strings.Contains(out, said) {
					t.Errorf("status does not say %q:\n%s", said, out)
				}
				wire, err := json.Marshal(got)
				if err != nil || !strings.Contains(string(wire), `"state":"gateway_unconfirmed"`) || strings.Contains(string(wire), "gateway_reason") != (reason != "") {
					t.Errorf("status --json = %s, %v", wire, err)
				}
				var back Snapshot
				if err := json.Unmarshal(wire, &back); err != nil || !reflect.DeepEqual(back, got) {
					t.Errorf("status --json reads back as %+v, %v, want %+v", back, err, got)
				}
			})
		}
	}
}

// Without an identity no other word in the file says anything, whether this
// connector knows it or not, and neither does one whose daemon said it stopped.
func TestWithoutAnIdentityOnlyThatWordIsRead(t *testing.T) {
	stopped := &state.Stopped{At: tenSecondsAgo, Reason: state.StoppedAsked}
	for name, last := range map[string]state.Status{
		"no word":          {},
		"no place":         {State: state.StateNoPlace},
		"revoked":          {State: state.StateRevoked},
		"a later word":     {State: "a_later_state"},
		"another spelling": {State: "Gateway_Unconfirmed"},
		"it stopped":       {State: state.StateGatewayUnconfirmed, Stopped: stopped},
	} {
		for want, enrolment := range map[State]bool{Enrolled: true, NotEnrolled: false} {
			t.Run(name+" "+string(want), func(t *testing.T) {
				store := &state.Store{Dir: t.TempDir()}
				if enrolment {
					if err := store.SaveEnrollment(anEnrollment); err != nil {
						t.Fatal(err)
					}
				}
				last.WrittenAt, last.Name = tenSecondsAgo, "cedar.acme.6net.io"
				if err := store.SaveStatus(last); err != nil {
					t.Fatal(err)
				}
				got, err := Load(store, now())
				if err != nil || got.State != want || got.Age != 0 || got.Name != "" || got.GatewayReason != "" {
					t.Errorf("Load = %+v, %v, want %s alone", got, err, want)
				}
			})
		}
	}
}

// A status file that cannot be read takes nothing from what an enrollment says.
func TestAnEnrollmentIsReadWithoutTheStatus(t *testing.T) {
	store := &state.Store{Dir: t.TempDir()}
	if err := store.SaveEnrollment(anEnrollment); err != nil {
		t.Fatal(err)
	}
	previous := loadStatus
	loadStatus = func(*state.Store) (state.Status, error) { return state.Status{}, errors.New("unreadable") }
	t.Cleanup(func() { loadStatus = previous })
	if got, err := Load(store, now()); err != nil || got.State != Enrolled || got.EnrollmentID != "enr-1" {
		t.Errorf("Load = %+v, %v", got, err)
	}
}

// Every word that a status file may hold is read as it is here. One this connector
// does not know is answered as it is written, for a daemon that runs and is not
// usable yet.
func TestTheWordsOfAStatusFile(t *testing.T) {
	for word, want := range map[string]State{
		"":                            Live,
		state.StateNoPlace:            NoPlace,
		state.StateRevoked:            Revoked,
		state.StateGatewayUnconfirmed: GatewayUnconfirmed,
		"a_later_state":               "a_later_state",
		// The answers Load comes to by itself. A file that holds one is a
		// daemon's that says nothing.
		string(NotEnrolled): Live,
		string(Enrolled):    Live,
		string(Joined):      Live,
		string(Live):        Live,
		string(Stopped):     Live,
		string(Unreadable):  Live,
	} {
		for _, old := range []time.Duration{10 * time.Second, StaleAfter} {
			t.Run(word+" "+old.String(), func(t *testing.T) {
				store := &state.Store{Dir: t.TempDir()}
				if err := store.SaveNode(anIdentity); err != nil {
					t.Fatal(err)
				}
				if err := store.SaveStatus(state.Status{WrittenAt: now().Add(-old), State: word, Connector: "9.0.0", Revision: 3}); err != nil {
					t.Fatal(err)
				}
				got, err := Load(store, now())
				if err != nil || got.State != want || got.Age != old {
					t.Fatalf("Load = %+v, %v, want %s", got, err, want)
				}
				if stale := old >= StaleAfter && want != Revoked; got.Stale != stale {
					t.Errorf("stale is %t, want %t", got.Stale, stale)
				}
				if word != "a_later_state" {
					return
				}
				wire, err := json.Marshal(got)
				if err != nil || !strings.Contains(string(wire), `"state":"a_later_state"`) {
					t.Errorf("status --json = %s, %v", wire, err)
				}
			})
		}
	}
}

// What a file holds goes to a person's terminal cleaned.
func TestALaterWordIsPrintedCleaned(t *testing.T) {
	word, reason := stateUnknown(), gatewayReasonUnknown()
	word.State, reason.GatewayReason = "a\x1b[2J", "a\x1b[2J"
	for _, s := range []Snapshot{word, reason} {
		if out := Render(s); strings.Contains(out, "\x1b") {
			t.Errorf("an escape went to the terminal:\n%q", out)
		}
	}
}
