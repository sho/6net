package supervise

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/state"
)

// joinsBeforeTheStop has the daemon of a served machine earn an identity with
// the enrollment id after the install has read the directory: at the moment
// it is told to stop. It answers what the directory held then.
func joinsBeforeTheStop(t *testing.T, opts Options, runner *stepped, claim state.Claim) (node *state.Node, held *string) {
	t.Helper()
	node, held = &state.Node{}, new(string)
	stop := commandsOf(t, opts).stop
	runner.before = func(line string) error {
		if line == stop {
			*node = exchanged(t, opts.StateDir)
			if err := (&state.Store{Dir: opts.StateDir}).StartClaims(node.NodeID, claim); err != nil {
				t.Fatal(err)
			}
			*held = everything(t, opts.StateDir)
		}
		return nil
	}
	return node, held
}

// An install reads the identity and its record twice: before it writes
// anything, and again with the daemon stopped and the directory held. An
// enrollment the daemon joined with in between is refused at the second: the
// identity it earned is not discarded, nothing is staged beside it, and the
// daemon is started again on it.
func TestAnEnrollmentThatIsUsedWhileAnInstallRunsIsRefusedOnceTheDirectoryIsHeld(t *testing.T) {
	for _, goos := range []string{"linux", "darwin"} {
		for _, from := range []string{"the environment", "a file in the person's directory"} {
			for _, replace := range []bool{true, false} {
				for _, uncertain := range []bool{false, true} {
					t.Run(fmt.Sprintf("%s, %s, replace %t, uncertain %t", goos, from, replace, uncertain), func(t *testing.T) {
						grace(t, 0)
						opts, runner := served(t, goos)
						id, origin, copy := offers[from](t, &opts)
						opts.ReplaceIdentity = replace
						out := &strings.Builder{}
						opts.Out = out
						node, held := joinsBeforeTheStop(t, opts, runner, state.Claim{Via: state.ViaEnrollment, EnrollmentID: id, Uncertain: uncertain})
						person := everythingOrNone(t, opts.SourceStateDir)
						resume, freeAtResume := commandsOf(t, opts).resume, false
						joined := runner.before
						runner.before = func(line string) error {
							if line == resume {
								freeAtResume = free(t, opts.StateDir)
							}
							return joined(line)
						}

						err := Install(context.Background(), opts, runner)
						used := usedEnrollment(t, err)
						want := UsedEnrollmentError{StateDir: opts.StateDir, NodeID: node.NodeID, EnrollmentID: id, Offered: origin, Copy: copy, Uncertain: uncertain, Late: true}
						if *used != want {
							t.Errorf("the refusal carries %+v, want %+v", *used, want)
						}
						remedy := "Unset the OVERLAY_* variables this install was run with, and run the install again"
						if copy != "" {
							remedy = "Delete " + copy + ", and run the install again"
						}
						says(t, err, "Nothing in "+opts.StateDir+" was changed: the identity of node "+node.NodeID+" is whole",
							"which this install had stopped, was started again on the identity it had", remedy)
						if strings.Contains(err.Error(), "nothing was stopped") {
							t.Errorf("the refusal says nothing was stopped, and the service was:\n%v", err)
						}
						if strings.Contains(out.String(), "is now supervised") || strings.Contains(out.String(), "staged") {
							t.Errorf("the refused install printed the summary of one that went through:\n%s", out)
						}
						if got := ranLast(runner); got != resume {
							t.Errorf("the last command was %q, want %q", got, resume)
						}
						if !freeAtResume {
							t.Error("the directory was still held when the service was started again: its daemon would have ended busy")
						}
						whole(t, opts.StateDir, *node)
						if got := everything(t, opts.StateDir); got != *held {
							t.Errorf("the state directory changed:\n%s\nwas:\n%s", got, *held)
						}
						if got := everythingOrNone(t, opts.SourceStateDir); got != person {
							t.Errorf("the person's directory changed:\n%s\nwas:\n%s", got, person)
						}
					})
				}
			}
		}
	}
}

// The node such a refusal names twice is printed without the terminal's
// controls both times.
func TestARefusalWithTheDirectoryHeldPrintsTheNodeSafely(t *testing.T) {
	opts, runner := served(t, "linux")
	opts.LookupEnv = environment(minted(t))
	claim := state.Claim{Via: state.ViaEnrollment, EnrollmentID: mintedEnrollment().EnrollmentID}
	stop := commandsOf(t, opts).stop
	runner.before = func(line string) error {
		if line == stop {
			node := exchanged(t, opts.StateDir)
			node.NodeID = "node\x1b[2J\a_01"
			store := &state.Store{Dir: opts.StateDir}
			if err := errors.Join(store.SaveNode(node), store.StartClaims(node.NodeID, claim)); err != nil {
				t.Fatal(err)
			}
		}
		return nil
	}
	err := Install(context.Background(), opts, runner)
	usedEnrollment(t, err)
	if strings.ContainsAny(err.Error(), "\x1b\a") || strings.Count(err.Error(), "_01") < 2 {
		t.Errorf("the refusal carries the terminal's controls, or not the node: %q", err.Error())
	}
}

// An identity the daemon earned meanwhile with another enrollment is one an
// install that was told to replace replaces, and the summary names it.
func TestAnIdentityEarnedMeanwhileWithAnotherEnrollmentIsReplacedAndNamed(t *testing.T) {
	opts, runner := served(t, "linux")
	opts.LookupEnv, opts.ReplaceIdentity = environment(minted(t)), true
	out := &strings.Builder{}
	opts.Out = out
	node, _ := joinsBeforeTheStop(t, opts, runner, state.Claim{Via: state.ViaEnrollment, EnrollmentID: "enr_before"})
	if err := Install(context.Background(), opts, runner); err != nil {
		t.Fatalf("Install: %v", err)
	}
	if !strings.Contains(out.String(), "discarded node "+node.NodeID) {
		t.Errorf("the summary does not name the node that was discarded:\n%s", out)
	}
	if got := loadEnrollment(t, opts.StateDir); got != mintedEnrollment() {
		t.Errorf("staged %+v, want %+v", got, mintedEnrollment())
	}
}

// An install that was not told to replace an identity refuses one the daemon
// earned meanwhile with another enrollment, as it refuses one it finds at the
// first look: nothing is staged beside it, and the daemon is started again on
// it.
func TestAnIdentityEarnedMeanwhileWithAnotherEnrollmentIsNotStagedBeside(t *testing.T) {
	for _, goos := range []string{"linux", "darwin"} {
		for _, from := range []string{"the environment", "a file in the person's directory"} {
			t.Run(goos+", "+from, func(t *testing.T) {
				grace(t, 0)
				opts, runner := served(t, goos)
				_, origin, _ := offers[from](t, &opts)
				expires := mintedEnrollment().ExpiresAt
				if from != "the environment" {
					expires = enrollment().ExpiresAt
				}
				out := &strings.Builder{}
				opts.Out = out
				node, held := joinsBeforeTheStop(t, opts, runner, state.Claim{Via: state.ViaEnrollment, EnrollmentID: "enr_before"})
				person := everythingOrNone(t, opts.SourceStateDir)
				resume, freeAtResume := commandsOf(t, opts).resume, false
				joined := runner.before
				runner.before = func(line string) error {
					if line == resume {
						freeAtResume = free(t, opts.StateDir)
					}
					return joined(line)
				}

				err := Install(context.Background(), opts, runner)
				would := wouldReplace(t, err)
				if want := (WouldReplaceError{StateDir: opts.StateDir, NodeID: node.NodeID, Offered: origin, ExpiresAt: expires, Late: true}); *would != want {
					t.Errorf("the refusal carries %+v, want %+v", *would, want)
				}
				says(t, err, "Nothing in "+opts.StateDir+" was changed: the identity of node "+node.NodeID+" is whole",
					"which this install had stopped, was started again on the identity it had",
					"run the install again with no enrollment on offer")
				for _, not := range []string{"nothing was stopped", "nothing was changed"} {
					if strings.Contains(err.Error(), not) {
						t.Errorf("the refusal says %q, and the unit was written and the service stopped:\n%v", not, err)
					}
				}
				if strings.Contains(out.String(), "is now supervised") || strings.Contains(out.String(), "staged") {
					t.Errorf("the refused install printed the summary of one that went through:\n%s", out)
				}
				if got := ranLast(runner); got != resume {
					t.Errorf("the last command was %q, want %q", got, resume)
				}
				if !freeAtResume {
					t.Error("the directory was still held when the service was started again: its daemon would have ended busy")
				}
				whole(t, opts.StateDir, *node)
				if got := everything(t, opts.StateDir); got != *held {
					t.Errorf("the state directory changed:\n%s\nwas:\n%s", got, *held)
				}
				if got := everythingOrNone(t, opts.SourceStateDir); got != person {
					t.Errorf("the person's directory changed:\n%s\nwas:\n%s", got, person)
				}
			})
		}
	}
}

// What is by the identity's name when the directory is held and cannot be
// read is not discarded, and nothing is staged beside it. The service is
// started again.
func TestAnIdentityThatCannotBeReadOnceTheDirectoryIsHeldIsLeft(t *testing.T) {
	for name, row := range map[string]struct {
		put  func(path string) error
		says []string
		is   error
	}{
		"a link": {func(path string) error { return os.Symlink("/nonexistent/node.json", path) },
			[]string{"is a symbolic link", "follows no link there", "Put the identity's own file there in its place"}, state.ErrNodeNotAFile},
		"a file that is no identity": {func(path string) error { return os.WriteFile(path, []byte("{"), 0o600) },
			[]string{"reading the identity again", "it is not an identity as this program writes one", "Run install again once the identity can be read"}, nil},
	} {
		for _, replace := range []bool{true, false} {
			t.Run(fmt.Sprintf("%s, replace %t", name, replace), func(t *testing.T) {
				opts, runner, _ := replacing(t, "linux")
				opts.ReplaceIdentity = replace
				if !replace {
					if err := (&state.Store{Dir: opts.StateDir}).ClearNode(); err != nil {
						t.Fatal(err)
					}
				}
				path, held := filepath.Join(opts.StateDir, "node.json"), ""
				c, freeAtResume := commandsOf(t, opts), false
				runner.before = func(line string) error {
					if line == c.resume {
						freeAtResume = free(t, opts.StateDir)
					}
					if line == c.stop {
						os.Remove(path)
						if err := row.put(path); err != nil {
							t.Fatal(err)
						}
						held = everything(t, opts.StateDir)
					}
					return nil
				}
				err := Install(context.Background(), opts, runner)
				says(t, err, append(row.says, "Nothing in "+opts.StateDir+" was changed.", "was started again on what the directory held")...)
				if row.is != nil && !errors.Is(err, row.is) {
					t.Errorf("Install = %v, want %v", err, row.is)
				}
				if got := everything(t, opts.StateDir); got != held {
					t.Errorf("the state directory changed:\n%s\nwas:\n%s", got, held)
				}
				if ranLast(runner) != c.resume {
					t.Errorf("the last command was %q, want %q", ranLast(runner), c.resume)
				}
				if !freeAtResume {
					t.Error("the directory was still held when the service was started again")
				}
			})
		}
	}
}

// joinBegins is what a daemon leaves in its directory between presenting an
// enrollment to the head and having an identity: tsnet's half alone.
func joinBegins(t *testing.T, dir string) {
	t.Helper()
	exchanged(t, dir)
	if err := (&state.Store{Dir: dir}).ClearNode(); err != nil {
		t.Fatal(err)
	}
}

// A daemon that has begun to join, and has no identity yet, has used the
// enrollment's key. An install told to replace the identity does not discard
// what the join has kept for the same enrollment: it is refused, by reading
// when the join began before it, and with the directory held when it began
// after.
func TestAJoinThatHasBegunIsNotDiscardedForTheSameEnrollment(t *testing.T) {
	for _, goos := range []string{"linux", "darwin"} {
		for _, from := range []string{"the environment", "a file in the person's directory"} {
			for _, late := range []bool{false, true} {
				t.Run(fmt.Sprintf("%s, %s, late %t", goos, from, late), func(t *testing.T) {
					grace(t, 0)
					opts, runner := served(t, goos)
					_, _, _ = offers[from](t, &opts)
					opts.ReplaceIdentity = true
					staged := mintedEnrollment()
					if from != "the environment" {
						staged = enrollment()
					}
					save(t, opts.StateDir, staged)
					unit := unitText(t, opts)
					c, freeAtResume := commandsOf(t, opts), false
					if late {
						runner.before = func(line string) error {
							if line == c.resume {
								freeAtResume = free(t, opts.StateDir)
							}
							if line == c.stop {
								joinBegins(t, opts.StateDir)
							}
							return nil
						}
					} else {
						joinBegins(t, opts.StateDir)
					}

					err := Install(context.Background(), opts, runner)
					if !errors.Is(err, ErrJoinBegun) {
						t.Fatalf("Install = %v, want ErrJoinBegun", err)
					}
					says(t, err, "("+staged.EnrollmentID+") is staged in "+opts.StateDir, "without telling it to replace the identity, or mint a new enrollment")
					for _, secret := range []string{staged.PreauthKey, staged.Nonce} {
						if strings.Contains(err.Error(), secret) {
							t.Errorf("the refusal says %q, which is of the enrollment's secrets", secret)
						}
					}
					if late {
						says(t, err, "Nothing in "+opts.StateDir+" was changed.", "was started again on what the directory held")
						if ranLast(runner) != c.resume {
							t.Errorf("the last command was %q, want %q", ranLast(runner), c.resume)
						}
						if !freeAtResume {
							t.Error("the directory was still held when the service was started again")
						}
					} else {
						says(t, err, "Nothing was written, and nothing was stopped")
						if len(runner.calls) != 0 || unitText(t, opts) != unit {
							t.Errorf("the refused install ran %v, or wrote the unit", runner.argv())
						}
					}
					if _, err := os.Stat(filepath.Join(opts.StateDir, state.TSNetDir, "tailscaled.state")); err != nil {
						t.Errorf("what the join kept is gone: %v", err)
					}
					if got := loadEnrollment(t, opts.StateDir); got != staged {
						t.Errorf("staged %+v, want %+v", got, staged)
					}
				})
			}
		}
	}
}

// What goes on over a join that has begun: the same enrollment without the
// option, which keeps what the join has; another enrollment with it, which
// does not; and the same one with it where no join has begun.
func TestAJoinThatHasBegunRefusesNoOtherInstall(t *testing.T) {
	for name, row := range map[string]struct {
		staged  string
		replace bool
		begun   bool
		kept    bool
	}{
		"the same enrollment, not told to replace":        {"enr_env", false, true, true},
		"another enrollment, told to replace":             {"enr_before", true, true, false},
		"the same enrollment, told to replace, not begun": {"enr_env", true, false, false},
		"nothing staged, told to replace":                 {"", true, true, false},
	} {
		t.Run(name, func(t *testing.T) {
			opts, runner := served(t, "linux")
			opts.LookupEnv, opts.ReplaceIdentity = environment(minted(t)), row.replace
			if row.staged != "" {
				staged := mintedEnrollment()
				staged.EnrollmentID = row.staged
				save(t, opts.StateDir, staged)
			}
			if row.begun {
				joinBegins(t, opts.StateDir)
			}
			if err := Install(context.Background(), opts, runner); err != nil {
				t.Fatalf("Install: %v", err)
			}
			if got := loadEnrollment(t, opts.StateDir); got != mintedEnrollment() {
				t.Errorf("staged %+v, want %+v", got, mintedEnrollment())
			}
			if _, err := os.Stat(filepath.Join(opts.StateDir, state.TSNetDir)); (err == nil) != row.kept {
				t.Errorf("what the join kept: %v, want it kept %t", err, row.kept)
			}
		})
	}
}
