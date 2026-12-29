package supervise

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/state"
)

// usedEnrollment is the refusal err is, as a caller takes it: by its type,
// through whatever it has been wrapped in, a plain failure, and with nothing
// of the enrollment in it but its id.
func usedEnrollment(t *testing.T, err error) *UsedEnrollmentError {
	t.Helper()
	var used *UsedEnrollmentError
	if !errors.As(fmt.Errorf("install: %w", err), &used) {
		t.Fatalf("the refusal is %T (%v), want a *UsedEnrollmentError a caller can take with errors.As", err, err)
	}
	if code, coded := exitcodes.Of(err); coded {
		t.Errorf("the refusal carries exit code %d, and it is a plain failure: trying again changes nothing", code)
	}
	if errors.Is(err, state.ErrBusy) {
		t.Error("the refusal is the busy error")
	}
	for _, secret := range []string{"tskey-auth", "nonce-", "cred"} {
		if strings.Contains(err.Error(), secret) {
			t.Errorf("the refusal says %q, which is of the enrollment's or the identity's secrets:\n%v", secret, err)
		}
	}
	if strings.Contains(err.Error(), "--") {
		t.Errorf("the refusal names a command-line flag, which its reader may not have: %v", err)
	}
	return used
}

// offers puts an enrollment on offer to an install over the identity in
// opts.StateDir, from one of the three places an install reads one, and
// answers its id and the file to delete ("" for the environment).
var offers = map[string]func(t *testing.T, opts *Options) (id, origin, copy string){
	"a file in the person's directory": func(t *testing.T, opts *Options) (string, string, string) {
		opts.LookupEnv = environment(nil)
		seedEnrollment(t, opts.SourceStateDir)
		return enrollment().EnrollmentID, opts.SourceStateDir, filepath.Join(opts.SourceStateDir, "enrollment.json")
	},
	"a file beside the identity": func(t *testing.T, opts *Options) (string, string, string) {
		opts.LookupEnv = environment(nil)
		opts.SourceStateDir = opts.StateDir
		seedEnrollment(t, opts.StateDir)
		return enrollment().EnrollmentID, opts.StateDir, filepath.Join(opts.StateDir, "enrollment.json")
	},
	"the environment": func(t *testing.T, opts *Options) (string, string, string) {
		opts.LookupEnv = environment(minted(t))
		return mintedEnrollment().EnrollmentID, "the OVERLAY_* environment", ""
	},
}

// The sequence this is for. An install staged a person's enrollment, the
// daemon joined on it, and the install failed at its last step, clearing the
// person's copy. The same command again found an identity and what looked
// like a fresh enrollment. Told to replace, it discarded the identity the
// daemon had just earned and staged the used copy, which the control plane
// refuses: the machine was no device at all. Not told to, it refused as a
// choice between two identities, and said to replace or to wait.
//
// The daemon's own record of how its identity came to be held names the
// enrollment by its id. An enrollment on that record is refused by reading,
// before anything is written or stopped, with or without the option, from
// each place an install reads one.
func TestAnInstallRefusesAnEnrollmentThatWasUsedForTheIdentityThatIsThere(t *testing.T) {
	for _, goos := range []string{"linux", "darwin"} {
		for from, offer := range offers {
			for _, replace := range []bool{true, false} {
				t.Run(fmt.Sprintf("%s, %s, replace %t", goos, from, replace), func(t *testing.T) {
					opts, runner := served(t, goos)
					node := exchanged(t, opts.StateDir)
					id, origin, copy := offer(t, &opts)
					opts.ReplaceIdentity = replace
					store := &state.Store{Dir: opts.StateDir}
					if err := store.StartClaims(node.NodeID, state.Claim{Via: state.ViaEnrollment, EnrollmentID: id, At: "2026-09-06T11:00:00Z"}); err != nil {
						t.Fatal(err)
					}
					unit, before := unitText(t, opts), everything(t, opts.StateDir)
					person := everythingOrNone(t, opts.SourceStateDir)

					err := Install(context.Background(), opts, runner)
					used := usedEnrollment(t, err)
					want := UsedEnrollmentError{StateDir: opts.StateDir, NodeID: node.NodeID, EnrollmentID: id, Offered: origin, Copy: copy}
					if *used != want {
						t.Errorf("the refusal carries %+v, want %+v", *used, want)
					}
					remedy := "Unset the OVERLAY_* variables this install was run with, and run the install again"
					if copy != "" {
						remedy = "Delete " + copy + ", and run the install again"
					}
					says(t, err, "the enrollment "+origin+" offers ("+id+") has already been used for the identity that is there",
						opts.StateDir+" holds node "+node.NodeID, "names this enrollment as one the identity was claimed with",
						"Nothing was written, and nothing was stopped", remedy, "keeps the identity")
					if strings.Contains(err.Error(), "may already") {
						t.Errorf("the refusal is unsure of a claim that stands:\n%v", err)
					}
					nothingDone(t, opts, runner, unit, before, node)
					if got := everythingOrNone(t, opts.SourceStateDir); got != person {
						t.Errorf("the person's directory changed:\n%s\nwas:\n%s", got, person)
					}
				})
			}
		}
	}
}

// everythingOrNone is everything, for a directory that may not be there.
func everythingOrNone(t *testing.T, dir string) string {
	t.Helper()
	if _, err := os.Lstat(dir); os.IsNotExist(err) {
		return "(not there)"
	}
	return everything(t, dir)
}

// A claim written down before its enrollment was presented, which the
// control plane has not been heard to make: the answer may have been lost on
// the way back. It is refused too, and the refusal says what is known, which
// is that the enrollment may have been used.
func TestAnInstallRefusesAnEnrollmentThatMayHaveBeenUsed(t *testing.T) {
	for _, replace := range []bool{true, false} {
		t.Run(fmt.Sprintf("replace %t", replace), func(t *testing.T) {
			opts, runner := served(t, "linux")
			node := exchanged(t, opts.StateDir)
			id, origin, copy := offers["a file in the person's directory"](t, &opts)
			opts.ReplaceIdentity = replace
			store := &state.Store{Dir: opts.StateDir}
			if err := store.StartClaims(node.NodeID, state.Claim{Via: state.ViaLogin}); err != nil {
				t.Fatal(err)
			}
			if inserted, err := store.RecordClaim(node.NodeID, state.Claim{Via: state.ViaEnrollment, EnrollmentID: id}); err != nil || !inserted {
				t.Fatalf("RecordClaim = %t, %v", inserted, err)
			}
			unit, before := unitText(t, opts), everything(t, opts.StateDir)

			err := Install(context.Background(), opts, runner)
			used := usedEnrollment(t, err)
			if want := (UsedEnrollmentError{StateDir: opts.StateDir, NodeID: node.NodeID, EnrollmentID: id, Offered: origin, Copy: copy, Uncertain: true}); *used != want {
				t.Errorf("the refusal carries %+v, want %+v", *used, want)
			}
			says(t, err, "("+id+") may already have been used for the identity that is there",
				"says this enrollment was presented for it, and not whether the control plane took it",
				"Nothing was written, and nothing was stopped", "Delete "+copy)
			for _, more := range []string{"has already been used", "was spent", "names this enrollment as one the identity was claimed with"} {
				if strings.Contains(err.Error(), more) {
					t.Errorf("the refusal says %q, which is more than the record does:\n%v", more, err)
				}
			}
			nothingDone(t, opts, runner, unit, before, node)

			// Once the control plane has said it made the claim, it stands.
			if err := store.ConfirmClaim(node.NodeID, id, "net_01"); err != nil {
				t.Fatal(err)
			}
			err = Install(context.Background(), opts, runner)
			if used := usedEnrollment(t, err); used.Uncertain {
				t.Errorf("a claim the control plane confirmed is still told as one it may have made:\n%v", err)
			}
		})
	}
}

// The record is read for this refusal and for nothing else, and only a
// record that can be read whole, about this node, makes it. Anything else by
// its name is no record, and the install does what it did before there was
// one: refuses as a choice between two identities where it was not told to
// replace, and replaces where it was. The directory is the account's the
// daemon runs as, so what is there may be anything.
func TestWhatIsNoRecordOfAUsedEnrollmentStopsNoInstall(t *testing.T) {
	const id = "enr_env"
	record := func(nodeID string, claims ...state.Claim) string {
		text, err := json.Marshal(map[string]any{"version": 1, "node_id": nodeID, "claims": claims})
		if err != nil {
			panic(err)
		}
		return string(text)
	}
	claim := state.Claim{Via: state.ViaEnrollment, EnrollmentID: id}
	put := func(text string) func(*testing.T, string) {
		return func(t *testing.T, path string) {
			if err := os.WriteFile(path, []byte(text), 0o600); err != nil {
				t.Fatal(err)
			}
		}
	}
	for name, row := range map[string]struct {
		put func(t *testing.T, path string)
		// through is a row whose install, told to replace, is also run to
		// its end.
		through bool
	}{
		"no file":                         {put: func(*testing.T, string) {}, through: true},
		"a record about another node":     {put: put(record("node_other", claim)), through: true},
		"a record of other enrollments":   {put: put(record("node_01", state.Claim{Via: state.ViaEnrollment, EnrollmentID: "enr_before"})), through: true},
		"a file that is not a record":     {put: put(`{"version":1,"node_id":"node_01","claims":[{"via":"enrollment","enrollment_id":"enr_env"`), through: true},
		"a record of a version not known": {put: put(strings.Replace(record("node_01", claim), `"version":1`, `"version":2`, 1))},
		"a claim made in a way not known": {put: put(record("node_01", claim, state.Claim{Via: "handshake", EnrollmentID: "enr_other"}))},
		"a record with no end to it":      {put: put(record("node_01", claim) + strings.Repeat(" ", 2<<20))},
		"a link to a record that names the enrollment": {put: func(t *testing.T, path string) {
			real := filepath.Join(t.TempDir(), "claims.json")
			put(record("node_01", claim))(t, real)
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
			opts, runner, node := replacing(t, "linux")
			row.put(t, filepath.Join(opts.StateDir, "claims.json"))
			opts.ReplaceIdentity = false
			unit, before := unitText(t, opts), everything(t, opts.StateDir)

			answered := make(chan error, 1)
			go func() { answered <- Install(context.Background(), opts, runner) }()
			var err error
			select {
			case err = <-answered:
			case <-time.After(10 * time.Second):
				t.Fatal("the install did not answer: it waits on what is by the record's name")
			}
			var used *UsedEnrollmentError
			if errors.As(err, &used) {
				t.Fatalf("the install was refused for a used enrollment, on no record of one: %v", err)
			}
			if would := wouldReplace(t, err); would.NodeID != node.NodeID {
				t.Errorf("the refusal carries %+v", *would)
			}
			nothingDone(t, opts, runner, unit, before, node)

			if !row.through {
				return
			}
			opts.ReplaceIdentity = true
			if err := Install(context.Background(), opts, runner); err != nil {
				t.Fatalf("the install, told to replace: %v", err)
			}
			if got := loadEnrollment(t, opts.StateDir); got != mintedEnrollment() {
				t.Errorf("staged %+v, want %+v", got, mintedEnrollment())
			}
			if _, err := (&state.Store{Dir: opts.StateDir}).LoadNode(); !state.IsNotEnrolled(err) {
				t.Errorf("the identity was not discarded: %v", err)
			}
		})
	}
}

// An enrollment that is not on the record is as it was: the record of the
// join that made the identity says nothing of a new one.
func TestAnEnrollmentThatIsNotOnTheRecordIsStagedAsBefore(t *testing.T) {
	opts, runner, node := replacing(t, "linux")
	store := &state.Store{Dir: opts.StateDir}
	if err := store.StartClaims(node.NodeID, state.Claim{Via: state.ViaEnrollment, EnrollmentID: "enr_before"}); err != nil {
		t.Fatal(err)
	}
	if err := Install(context.Background(), opts, runner); err != nil {
		t.Fatalf("Install: %v", err)
	}
	if got := loadEnrollment(t, opts.StateDir); got != mintedEnrollment() {
		t.Errorf("staged %+v, want %+v", got, mintedEnrollment())
	}
}

// The record the install reads is the one the daemon writes: a real exchange
// of the minted material, against a control plane that hands an identity
// over, and then an install offered the same material again.
func TestTheRecordAnExchangeWritesIsTheOneAnInstallReads(t *testing.T) {
	control := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		json.NewEncoder(w).Encode(map[string]any{
			"node_id": "0198f0a2-0000-7000-8000-000000000001", "node_credential": "cred-shhh", "runtime_token": "rt-shhh",
		})
	}))
	defer control.Close()

	opts, runner := served(t, "linux")
	vars := minted(t)
	vars[enroll.VarStateDir] = opts.StateDir
	vars[enroll.VarHostname] = "shipyard"
	env, err := enroll.ReadEnv(environment(vars))
	if err != nil {
		t.Fatalf("ReadEnv: %v", err)
	}
	node, err := enroll.Exchange(context.Background(), nil, control.URL, env, &state.Store{Dir: opts.StateDir})
	if err != nil {
		t.Fatalf("Exchange: %v", err)
	}

	opts.LookupEnv = environment(minted(t))
	for _, replace := range []bool{true, false} {
		opts.ReplaceIdentity = replace
		unit, before := unitText(t, opts), everything(t, opts.StateDir)
		err = Install(context.Background(), opts, runner)
		used := usedEnrollment(t, err)
		if used.NodeID != node.NodeID || used.EnrollmentID != env.EnrollmentID || used.Uncertain {
			t.Errorf("replace %t: the refusal carries %+v, want node %s and enrollment %s, as a claim that stands", replace, *used, node.NodeID, env.EnrollmentID)
		}
		if len(runner.calls) != 0 {
			t.Errorf("replace %t: commands were run:\n%v", replace, runner.argv())
		}
		if got := unitText(t, opts); got != unit {
			t.Errorf("replace %t: the unit was written", replace)
		}
		if got := everything(t, opts.StateDir); got != before {
			t.Errorf("replace %t: the state directory changed:\n%s\nwas:\n%s", replace, got, before)
		}
		if got, err := (&state.Store{Dir: opts.StateDir}).LoadNode(); err != nil || got.NodeID != node.NodeID {
			t.Errorf("replace %t: the identity is %+v (%v)", replace, got, err)
		}
	}
}

// What the refusal prints of the enrollment and the node is read from a
// file, a variable and the daemon's directory, and printed on root's
// terminal: the terminal's controls are taken out.
func TestTheRefusalForAUsedEnrollmentPrintsItsNamesSafely(t *testing.T) {
	err := &UsedEnrollmentError{StateDir: "/var/lib/6net", NodeID: "node\x1b[2J_01", EnrollmentID: "enr\x1b]0;x\a_01", Offered: "/home/a/.config/6net", Copy: "/home/a/.config/6net/enrollment.json"}
	if said := err.Error(); strings.ContainsAny(said, "\x1b\a") {
		t.Errorf("the refusal carries the terminal's controls: %q", said)
	}
}
