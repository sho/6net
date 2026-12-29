package supervise

import (
	"context"
	"errors"
	"fmt"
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

// outdated is the refusal err is, as a caller takes it: by its type, through
// whatever it has been wrapped in, a plain failure, with nothing of the
// enrollment in it but its id.
func outdated(t *testing.T, err error) *OutdatedEnrollmentError {
	t.Helper()
	var out *OutdatedEnrollmentError
	if !errors.As(fmt.Errorf("install: %w", err), &out) {
		t.Fatalf("the refusal is %T (%v), want an *OutdatedEnrollmentError a caller can take with errors.As", err, err)
	}
	if code, coded := exitcodes.Of(err); coded {
		t.Errorf("the refusal carries exit code %d, and it is a plain failure: trying again changes nothing", code)
	}
	for _, secret := range []string{"tskey-auth", "nonce-", "cred"} {
		if strings.Contains(err.Error(), secret) {
			t.Errorf("the refusal says %q, which is of the enrollment's or the identity's secrets:\n%v", secret, err)
		}
	}
	if strings.Contains(err.Error(), "--") {
		t.Errorf("the refusal names a command-line flag, which its reader may not have: %v", err)
	}
	return out
}

// The unattended recipe, run and run again. Its variables carry no date, so
// the first install dates the material ten minutes out, and each later run of
// the same command keeps the date on the staged copy, for as long as that copy
// is there. Once that date has passed the install refuses, by reading, and
// says to mint another.
func TestTheSameCommandAgainDoesNotDateAnEnrollmentTenMinutesMore(t *testing.T) {
	for _, goos := range []string{"linux", "darwin"} {
		t.Run(goos, func(t *testing.T) {
			opts := options(t, goos)
			opts.LookupEnv = environment(minted(t))
			clock := now
			opts.Now = func() time.Time { return clock }

			for _, later := range []time.Duration{0, 4 * time.Minute, 9*time.Minute - time.Second} {
				clock = now.Add(later)
				if err := Install(context.Background(), opts, &fakeRunner{}); err != nil {
					t.Fatalf("the install, %s after the first: %v", later, err)
				}
				if got := loadEnrollment(t, opts.StateDir); got != mintedEnrollment() {
					t.Fatalf("%s after the first install, staged %+v, want %+v: the date the first install gave", later, got, mintedEnrollment())
				}
			}

			// In the first date's last minute the install refuses as it does
			// any enrollment that is about to run out, and says where a date
			// nobody gave it is from.
			clock = now.Add(9 * time.Minute)
			runner := &fakeRunner{}
			unit, before := unitText(t, opts), everything(t, opts.StateDir)
			err := Install(context.Background(), opts, runner)
			says(t, err, "the enrollment from the OVERLAY_* environment runs out at 2026-09-06T11:10:00Z (the date on the copy of it that is staged in "+opts.StateDir+": "+enroll.VarExpiresAt+" is not set",
				"which is less than 1m0s from now", "Nothing was written, and nothing was stopped")
			if len(runner.calls) != 0 || unitText(t, opts) != unit || everything(t, opts.StateDir) != before {
				t.Errorf("the refused install ran %v, or wrote the unit or the state directory", runner.argv())
			}

			for _, later := range []time.Duration{10 * time.Minute, time.Hour} {
				clock = now.Add(later)
				runner := &fakeRunner{}
				unit, before := unitText(t, opts), everything(t, opts.StateDir)
				err := Install(context.Background(), opts, runner)
				refusal := outdated(t, err)
				if want := (OutdatedEnrollmentError{StateDir: opts.StateDir, EnrollmentID: "enr_env", ExpiredAt: "2026-09-06T11:10:00Z"}); *refusal != want {
					t.Errorf("%s after: the refusal carries %+v, want %+v", later, *refusal, want)
				}
				says(t, err, "the enrollment the OVERLAY_* environment offers (enr_env) is staged in "+opts.StateDir+" already",
					"the date on that copy, 2026-09-06T11:10:00Z, has passed", enroll.VarExpiresAt+" is not set",
					"Nothing was written, and nothing was stopped", "Mint a new enrollment for this machine")
				if len(runner.calls) != 0 {
					t.Errorf("%s after: commands were run:\n%v", later, runner.argv())
				}
				if got := unitText(t, opts); got != unit {
					t.Errorf("%s after: the unit was written", later)
				}
				if got := everything(t, opts.StateDir); got != before {
					t.Errorf("%s after: the state directory changed:\n%s\nwas:\n%s", later, got, before)
				}
			}

			// Another enrollment has no date here, and gets its ten minutes.
			vars := minted(t)
			vars[enroll.VarEnrollmentID] = "enr_next"
			opts.LookupEnv = environment(vars)
			if err := Install(context.Background(), opts, &fakeRunner{}); err != nil {
				t.Fatalf("the install of another enrollment: %v", err)
			}
			want := mintedEnrollment()
			want.EnrollmentID, want.ExpiresAt = "enr_next", "2026-09-06T12:10:00Z"
			if got := loadEnrollment(t, opts.StateDir); got != want {
				t.Errorf("staged %+v, want %+v", got, want)
			}
		})
	}
}

// Only a staged copy of the same enrollment, read as a file in the daemon's
// directory, with a date that can be read, is a first date, and it never
// dates the material later than reading it now would. Anything else by the
// staged copy's name is none: the install dates the material ten minutes
// from now and stages it over what is there.
func TestWhatIsNoFirstDateLeavesAnEnrollmentItsTenMinutes(t *testing.T) {
	copyOf := func(change func(*state.Enrollment)) func(*testing.T, string) {
		return func(t *testing.T, dir string) {
			e := mintedEnrollment()
			change(&e)
			save(t, dir, e)
		}
	}
	for name, put := range map[string]func(t *testing.T, dir string){
		"nothing staged": func(*testing.T, string) {},
		"another enrollment, out of date": copyOf(func(e *state.Enrollment) {
			e.EnrollmentID, e.ExpiresAt = "enr_before", "2026-09-06T10:00:00Z"
		}),
		"the same, with a date that is not one":            copyOf(func(e *state.Enrollment) { e.ExpiresAt = "soon" }),
		"the same, with no date":                           copyOf(func(e *state.Enrollment) { e.ExpiresAt = "" }),
		"the same, dated later than it would be dated now": copyOf(func(e *state.Enrollment) { e.ExpiresAt = "2026-09-06T23:00:00Z" }),
		"the same, dated as it would be dated now":         copyOf(func(e *state.Enrollment) { e.ExpiresAt = "2026-09-06T11:40:00Z" }),
		"a link to a copy of the same, out of date": func(t *testing.T, dir string) {
			elsewhere := t.TempDir()
			copyOf(func(e *state.Enrollment) { e.ExpiresAt = "2026-09-06T10:00:00Z" })(t, elsewhere)
			if err := os.MkdirAll(dir, 0o700); err != nil {
				t.Fatal(err)
			}
			if err := os.Symlink(filepath.Join(elsewhere, "enrollment.json"), filepath.Join(dir, "enrollment.json")); err != nil {
				t.Fatal(err)
			}
		},
		"a pipe nobody writes to": func(t *testing.T, dir string) {
			if err := os.MkdirAll(dir, 0o700); err != nil {
				t.Fatal(err)
			}
			if err := unix.Mkfifo(filepath.Join(dir, "enrollment.json"), 0o600); err != nil {
				t.Fatal(err)
			}
		},
	} {
		t.Run(name, func(t *testing.T) {
			opts := options(t, "linux")
			opts.LookupEnv = environment(minted(t))
			opts.Now = func() time.Time { return now.Add(30 * time.Minute) }
			put(t, opts.StateDir)

			answered := make(chan error, 1)
			go func() { answered <- Install(context.Background(), opts, &fakeRunner{}) }()
			select {
			case err := <-answered:
				if err != nil {
					t.Fatalf("Install: %v", err)
				}
			case <-time.After(10 * time.Second):
				t.Fatal("the install did not answer: it waits on what is by the staged copy's name")
			}
			want := mintedEnrollment()
			want.ExpiresAt = "2026-09-06T11:40:00Z"
			if got := loadEnrollment(t, opts.StateDir); got != want {
				t.Errorf("staged %+v, want %+v", got, want)
			}
			if info, err := os.Lstat(filepath.Join(opts.StateDir, "enrollment.json")); err != nil || !info.Mode().IsRegular() {
				t.Errorf("what is staged is not a file: %v, %v", info, err)
			}
		})
	}
}

// A date the mint gave is the mint's, and is carried through whatever is
// staged: the first-date rule is for material that came with none.
func TestADateTheEnvironmentCarriesIsNotChangedForAFirstDate(t *testing.T) {
	for name, first := range map[string]string{"a first date that has passed": "2026-09-06T10:00:00Z", "a first date still to come": "2026-09-06T11:02:00Z"} {
		t.Run(name, func(t *testing.T) {
			opts := options(t, "linux")
			vars := minted(t)
			vars[enroll.VarExpiresAt] = "2026-09-06T11:07:00Z"
			opts.LookupEnv = environment(vars)
			staged := mintedEnrollment()
			staged.ExpiresAt = first
			save(t, opts.StateDir, staged)

			if err := Install(context.Background(), opts, &fakeRunner{}); err != nil {
				t.Fatalf("Install: %v", err)
			}
			want := mintedEnrollment()
			want.ExpiresAt = "2026-09-06T11:07:00Z"
			if got := loadEnrollment(t, opts.StateDir); got != want {
				t.Errorf("staged %+v, want %+v", got, want)
			}
		})
	}
}

// A date the mint gave that is about to pass, or has passed, is refused as
// that, and is not said to be the date of a staged copy: the variable is set,
// and the refusal does not say that it is not.
func TestADateTheEnvironmentCarriesIsNotSaidToBeAFirstDate(t *testing.T) {
	for passed, date := range map[string]string{"about to pass": "2026-09-06T11:00:30Z", "passed": "2026-09-06T10:59:00Z"} {
		for name, staged := range map[string]bool{"nothing staged": false, "the same enrollment staged": true} {
			for over, replace := range map[string]bool{"no identity": false, "an identity to replace": true} {
				t.Run(passed+", "+name+", "+over, func(t *testing.T) {
					opts := options(t, "linux")
					vars := minted(t)
					vars[enroll.VarExpiresAt] = date
					opts.LookupEnv = environment(vars)
					if replace {
						exchanged(t, opts.StateDir)
						opts.ReplaceIdentity = true
					}
					if staged {
						save(t, opts.StateDir, mintedEnrollment())
					}
					err := Install(context.Background(), opts, &fakeRunner{})
					says(t, err, "the enrollment from the OVERLAY_* environment runs out at "+date+", which is less than 1m0s from now")
					var out *OutdatedEnrollmentError
					if errors.As(err, &out) || strings.Contains(err.Error(), enroll.VarExpiresAt) {
						t.Errorf("a date the environment carries is refused as one it does not: %v", err)
					}
				})
			}
		}
	}
}

// Over an identity. An enrollment whose first date has passed is no offer to
// replace the identity with: told to replace, the install does not discard
// the identity for it, and not told to, it does not say that it could. With
// time left on the first date, that date is the one the refusal names and
// the one that is staged.
func TestAnIdentityIsNotReplacedWithAnEnrollmentWhoseFirstDateHasPassed(t *testing.T) {
	for _, replace := range []bool{true, false} {
		t.Run(fmt.Sprintf("passed, replace %t", replace), func(t *testing.T) {
			opts, runner, node := replacing(t, "linux")
			opts.ReplaceIdentity = replace
			staged := mintedEnrollment()
			staged.ExpiresAt = "2026-09-06T10:59:00Z"
			save(t, opts.StateDir, staged)
			unit, before := unitText(t, opts), everything(t, opts.StateDir)

			err := Install(context.Background(), opts, runner)
			refusal := outdated(t, err)
			if want := (OutdatedEnrollmentError{StateDir: opts.StateDir, NodeID: node.NodeID, EnrollmentID: "enr_env", ExpiredAt: "2026-09-06T10:59:00Z"}); *refusal != want {
				t.Errorf("the refusal carries %+v, want %+v", *refusal, want)
			}
			// The machine is a device: how it stays one is said first.
			said := err.Error()
			keep, mint := strings.Index(said, "to keep this machine the device it is, unset the OVERLAY_* variables"), strings.Index(said, "mint a new enrollment")
			if keep < 0 || mint < keep || !strings.Contains(said, "holds the identity of node "+node.NodeID) {
				t.Errorf("the refusal does not say how to keep the device before it says to mint another enrollment:\n%v", err)
			}
			nothingDone(t, opts, runner, unit, before, node)

			// Where the identity was claimed with this very enrollment, that
			// is what is said: minting another is not what is wanted.
			if err := (&state.Store{Dir: opts.StateDir}).StartClaims(node.NodeID, state.Claim{Via: state.ViaEnrollment, EnrollmentID: "enr_env"}); err != nil {
				t.Fatal(err)
			}
			usedEnrollment(t, Install(context.Background(), opts, runner))

			// What the refusal says to do keeps the device.
			opts.LookupEnv = environment(nil)
			if err := Install(context.Background(), opts, runner); err != nil {
				t.Fatalf("the install with the variables unset: %v", err)
			}
			whole(t, opts.StateDir, node)
		})
	}

	t.Run("still to come, not told to replace", func(t *testing.T) {
		opts, runner, node := replacing(t, "linux")
		opts.ReplaceIdentity = false
		staged := mintedEnrollment()
		staged.ExpiresAt = "2026-09-06T11:03:00Z"
		save(t, opts.StateDir, staged)
		unit, before := unitText(t, opts), everything(t, opts.StateDir)

		would := wouldReplace(t, Install(context.Background(), opts, runner))
		if would.ExpiresAt != "2026-09-06T11:03:00Z" {
			t.Errorf("the refusal says the offer is good until %s, want the first date it was given, 2026-09-06T11:03:00Z", would.ExpiresAt)
		}
		nothingDone(t, opts, runner, unit, before, node)
	})

	t.Run("still to come, told to replace", func(t *testing.T) {
		opts, runner, _ := replacing(t, "linux")
		staged := mintedEnrollment()
		staged.ExpiresAt = "2026-09-06T11:03:00Z"
		save(t, opts.StateDir, staged)

		if err := Install(context.Background(), opts, runner); err != nil {
			t.Fatalf("Install: %v", err)
		}
		if got := loadEnrollment(t, opts.StateDir); got != staged {
			t.Errorf("staged %+v, want %+v", got, staged)
		}
		if _, err := (&state.Store{Dir: opts.StateDir}).LoadNode(); !state.IsNotEnrolled(err) {
			t.Errorf("the identity was not discarded: %v", err)
		}
	})
}

// What the refusal prints of the enrollment is read from a variable and from
// the daemon's directory, and printed on root's terminal: the terminal's
// controls are taken out.
func TestTheRefusalForAnOutdatedEnrollmentPrintsItsNamesSafely(t *testing.T) {
	err := &OutdatedEnrollmentError{StateDir: "/var/lib/6net", NodeID: "node\x1b[2J_01", EnrollmentID: "enr\x1b]0;x\a_01", ExpiredAt: "2026\x1b[2J"}
	if said := err.Error(); strings.ContainsAny(said, "\x1b\a") {
		t.Errorf("the refusal carries the terminal's controls: %q", said)
	}
}
