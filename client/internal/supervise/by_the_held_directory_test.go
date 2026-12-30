package supervise

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/state"
)

// asked is a context that tells a test each time it is asked whether it has
// ended, which an install does once it holds the state directory and before
// it reads anything there.
type asked struct {
	context.Context
	tell func()
}

func (a asked) Err() error { a.tell(); return a.Context.Err() }

// ledAway has the name of the state directory lead to an empty directory
// beside it while an install reads what it decides on: from when the install
// holds the directory, once the test has said that the daemon was stopped,
// to when back is called. An install that decided to go on is told the time
// next (Options.Now, which is set here), and the name leads back from then,
// so that what it does then is done with its own directory under the name.
func ledAway(t *testing.T, opts *Options, now func() time.Time) (ctx context.Context, stopped func(), back func()) {
	t.Helper()
	dir := opts.StateDir
	was, other := dir+"-was", filepath.Join(filepath.Dir(dir), "other")
	if err := os.Mkdir(other, 0o700); err != nil {
		t.Fatal(err)
	}
	move := func(from, to string) {
		t.Helper()
		if err := os.Rename(from, to); err != nil {
			t.Fatal(err)
		}
	}
	down, away, returned := false, false, false
	back = func() {
		t.Helper()
		if away && !returned {
			move(dir, other)
			move(was, dir)
			returned = true
		}
	}
	opts.Now = func() time.Time { back(); return now() }
	t.Cleanup(func() {
		if !away {
			t.Error("the name never led elsewhere: the test set up nothing")
		}
	})
	return asked{context.Background(), func() {
		if down && !away && !free(t, dir) {
			move(dir, was)
			move(other, dir)
			away = true
		}
	}}, func() { down = true }, back
}

// readOnceHeld is what a daemon may have done in its state directory by the
// time it is stopped, and the refusal of an install that reads it there.
var readOnceHeld = map[string]struct {
	did  func(t *testing.T, dir string)
	want func(err error) bool
}{
	"a join that has begun": {func(t *testing.T, dir string) {
		save(t, dir, mintedEnrollment())
		joinBegins(t, dir)
	}, func(err error) bool { return errors.Is(err, ErrJoinBegun) }},
	"an identity earned with the enrollment": {func(t *testing.T, dir string) {
		node := exchanged(t, dir)
		if err := (&state.Store{Dir: dir}).StartClaims(node.NodeID, state.Claim{Via: state.ViaEnrollment, EnrollmentID: mintedEnrollment().EnrollmentID}); err != nil {
			t.Fatal(err)
		}
	}, func(err error) bool { var used *UsedEnrollmentError; return errors.As(err, &used) }},
}

// What an install reads of the state directory once it holds it, it reads in
// the directory it holds, wherever the name leads as it reads.
func TestWhatIsReadOnceTheDirectoryIsHeldIsReadThere(t *testing.T) {
	for name, tc := range readOnceHeld {
		t.Run(name, func(t *testing.T) {
			opts, runner := served(t, "linux")
			opts.LookupEnv, opts.ReplaceIdentity = environment(minted(t)), true
			ctx, stopped, back := ledAway(t, &opts, func() time.Time { return now })
			stop, before := commandsOf(t, opts).stop, ""
			runner.before = func(line string) error {
				if line == stop {
					tc.did(t, opts.StateDir)
					before = everything(t, opts.StateDir)
					stopped()
				} else {
					back()
				}
				return nil
			}
			err := Install(ctx, opts, runner)
			back()
			if !tc.want(err) {
				t.Errorf("Install = %v", err)
			}
			if got := everything(t, opts.StateDir); got != before {
				t.Errorf("the state directory changed:\n%s\nwas:\n%s", got, before)
			}
		})
	}
}

// Whether a discard that failed changed anything is told by two listings of
// the directory that is held. The name leads to another directory while they
// are made, and back before it is looked at again: one that holds what the
// held one held before the discard, or what is left there after it.
func TestADiscardIsToldByTheDirectoryThatIsHeld(t *testing.T) {
	for name, tsnet := range map[string]bool{"as it was before": true, "as it is after": false} {
		t.Run(name, func(t *testing.T) {
			opts, runner, _ := replacing(t, "linux")
			inTheWayOfTheDiscard(t, opts.StateDir)
			was, other := opts.StateDir+"-was", filepath.Join(filepath.Dir(opts.StateDir), "other")
			if err := os.CopyFS(other, os.DirFS(opts.StateDir)); err != nil {
				t.Fatal(err)
			}
			if !tsnet {
				if err := os.RemoveAll(filepath.Join(other, state.TSNetDir)); err != nil {
					t.Fatal(err)
				}
			}
			move := func(from, to string) {
				t.Helper()
				if err := os.Rename(from, to); err != nil {
					t.Fatal(err)
				}
			}
			back := false
			beforeDiscard = func() {
				// The lock file as well: the listings have it.
				if err := os.WriteFile(filepath.Join(other, lockFile), nil, 0o600); err != nil {
					t.Fatal(err)
				}
				move(opts.StateDir, was)
				move(other, opts.StateDir)
			}
			discardFailed = func() {
				move(opts.StateDir, other)
				move(was, opts.StateDir)
				back = true
			}
			t.Cleanup(func() { beforeDiscard, discardFailed = nil, nil })

			err := Install(t.Context(), opts, runner)
			if !back {
				t.Fatalf("the name did not lead away and back: Install = %v", err)
			}
			says(t, err, "Part of the identity of node node_01 is gone, so io.6net.connector is left stopped")
			if got := ranLast(runner); got != "systemctl stop 6net-connector" {
				t.Errorf("the last command was %q, want the stop", got)
			}
		})
	}
}

// An install decides on the identity the directory it holds has, and where
// that has none, on none: a join that has begun there with the enrollment on
// offer is refused as one.
func TestAnInstallDecidesOnTheIdentityTheHeldDirectoryHas(t *testing.T) {
	for _, goos := range []string{"linux", "darwin"} {
		t.Run(goos, func(t *testing.T) {
			grace(t, 0)
			opts, runner, _ := replacing(t, goos)
			c, before := commandsOf(t, opts), ""
			runner.before = func(line string) error {
				if line == c.stop {
					if err := (&state.Store{Dir: opts.StateDir}).ClearIdentity(); err != nil {
						t.Fatal(err)
					}
					save(t, opts.StateDir, mintedEnrollment())
					joinBegins(t, opts.StateDir)
					before = everything(t, opts.StateDir)
				}
				return nil
			}
			err := Install(t.Context(), opts, runner)
			if !errors.Is(err, ErrJoinBegun) {
				t.Fatalf("Install = %v, want %v", err, ErrJoinBegun)
			}
			if got := everything(t, opts.StateDir); got != before {
				t.Errorf("the state directory changed:\n%s\nwas:\n%s", got, before)
			}
			if got := ranLast(runner); got != c.resume {
				t.Errorf("the last command was %q, want %q", got, c.resume)
			}
		})
	}
}
