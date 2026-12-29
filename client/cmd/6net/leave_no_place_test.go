package main

import (
	"bytes"
	"context"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/version"
	"github.com/sho/6net/client/sixnet"
)

// One sign-in can put a device in two organizations, and the record of who it
// was added to then holds one claim. What says the device is shared is the
// daemon's last status. A lapsed sign-in takes the device out of an
// organization and removes nothing, and so does losing its last place: the
// device is still each one's. So `6net leave` from a script goes on being
// refused without --yes while the sign-in has lapsed in both, after the
// daemon was started again and wrote that it waits for a place, and while a
// running daemon lists one organization as lapsed.
func TestLeaveStillAsksAboutASharedDeviceThatIsOutOfItsOrganizations(t *testing.T) {
	now := time.Now().UTC().Truncate(time.Second)
	past := now.Add(-time.Hour)
	both := state.Status{
		WrittenAt: now.Add(-time.Minute), Revision: 4, Connector: version.Connector,
		Organizations: []state.OrgStatus{
			{Org: "acme", Address: "fd06:6e7:0:1::a", SignInExpiresAt: past},
			{Org: "widgets", Address: "fd06:6e7:0:2::a", SignInExpiresAt: past},
		},
	}

	for name, c := range map[string]struct {
		status state.Status
		// waits is a daemon that was started again and found no place.
		waits  bool
		shared bool
		says   string
	}{
		"the sign-in has lapsed in both, by the clock": {
			status: both, shared: true, says: "is in 2 organizations",
		},
		"and the daemon was started again and waits for a place": {
			status: both, waits: true, shared: true, says: "belongs to 2 organizations, and is out of 2 of them for now",
		},
		"a running daemon whose document lists one of two as lapsed": {
			status: state.Status{
				WrittenAt: now, Revision: 5, Connector: version.Connector,
				Organizations: []state.OrgStatus{{Org: "acme", Address: "fd06:6e7:0:1::a"}},
				SignInExpired: []state.ExpiredSignIn{{Org: "widgets", Since: past}},
			},
			shared: true, says: "belongs to 2 organizations, and is out of 1 of them for now",
		},
		"a device with no place that was in one organization": {
			status: state.Status{
				WrittenAt: now.Add(-time.Minute), Revision: 4, Connector: version.Connector,
				Organizations: []state.OrgStatus{{Org: "acme", Address: "fd06:6e7:0:1::a", SignInExpiresAt: past}},
			},
			waits: true,
		},
	} {
		// And with the daemon stopped, by its own account, after any of
		// that: its last word is added to the status and takes nothing from
		// it, so the count is the same.
		for stop, word := range map[string]*state.Stopped{
			"":                                  nil,
			", and the daemon was told to stop": {At: now.Add(time.Minute), Reason: state.StoppedAsked},
			", and the daemon ended with 75":    {At: now.Add(time.Minute), Reason: state.StoppedFailed, ExitCode: 75},
		} {
			t.Run(name+stop, func(t *testing.T) {
				revoked := make(chan struct{}, 1)
				origin := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
					if r.URL.Path == "/overlay/self/revoke" {
						revoked <- struct{}{}
					}
					_, _ = io.WriteString(w, `{"status":"revoked"}`)
				}))
				defer origin.Close()

				dir := t.TempDir()
				store := &state.Store{Dir: dir}
				mustDo(t, store.SaveNode(state.Node{NodeID: joinedNode, NodeCredential: "cred", Origin: origin.URL}))
				mustDo(t, store.StartClaims(joinedNode, state.Claim{Via: state.ViaLogin, EnrollmentID: "enr-1"}))
				mustDo(t, store.SaveStatus(c.status))
				if c.waits {
					// What the daemon writes when it starts and is given no
					// address, and again every thirty seconds.
					mustDo(t, store.MarkNoPlace(now, version.Connector))
					mustDo(t, store.MarkNoPlace(now.Add(30*time.Second), version.Connector))
					if last, err := store.LoadStatus(); err != nil || last.State != state.StateNoPlace || len(last.Organizations) != 0 {
						t.Fatalf("the mark = %+v, %v", last, err)
					}
				}
				if word != nil {
					mustDo(t, store.MarkStopped(version.Connector, *word))
					if last, err := store.LoadStatus(); err != nil || last.Stopped == nil || *last.Stopped != *word {
						t.Fatalf("the last word = %+v, %v", last, err)
					}
				}

				uninstalled := false
				deps := accountDeps{
					IsTerminal:        func(io.Reader) bool { return false },
					ServiceInstalled:  func(sixnet.Service) bool { return true },
					ServiceSupervises: func(sixnet.Service) (bool, error) { return true, nil },
					Euid:              func() int { return 0 },
					UninstallService:  func(context.Context, sixnet.Service) error { uninstalled = true; return nil },
				}
				leave := func(args ...string) (int, string) {
					ctx, cancel := context.WithTimeout(t.Context(), 20*time.Second)
					defer cancel()
					var out, stderr bytes.Buffer
					code := runWithDeps(ctx, append(args, "--state-dir", dir), nil, &out, &stderr, sixnet.Service.CheckOwner, deps)
					return code, stderr.String()
				}
				gone := func() bool {
					select {
					case <-revoked:
						return true
					default:
						return false
					}
				}

				code, said := leave("leave")
				if !c.shared {
					// One organization and one claim: a device that joined once.
					if code != 0 || !gone() || !uninstalled || store.HoldsMachine() {
						t.Fatalf("leave = %d (revoked, uninstalled %t, holds %t): %s", code, uninstalled, store.HoldsMachine(), said)
					}
					return
				}
				if code != exitcodes.Usage || !strings.Contains(said, "--yes") || !strings.Contains(said, "Nothing was removed") {
					t.Fatalf("leave from a script = %d: %s\nwant it refused until it is given --yes", code, said)
				}
				if !strings.Contains(said, c.says) {
					t.Fatalf("leave said %q, want it to say %q", said, c.says)
				}
				if gone() || uninstalled || !store.HoldsMachine() {
					t.Fatalf("something was removed: uninstalled %t, holds %t", uninstalled, store.HoldsMachine())
				}

				// Told to, it leaves.
				if code, said := leave("leave", "--yes"); code != 0 || !gone() || store.HoldsMachine() {
					t.Fatalf("leave --yes = %d, holds %t: %s", code, store.HoldsMachine(), said)
				}
			})
		}
	}
}
