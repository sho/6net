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

	"github.com/sho/6net/client/internal/state"
)

// leadsElsewhere puts something else by the state directory's name: a link to
// another directory, or that directory itself. The other holds an identity of
// its own.
type leadsElsewhere struct {
	dir, was, other string
	link, done      bool
}

func elsewhere(t *testing.T, dir string, link bool) *leadsElsewhere {
	t.Helper()
	e := &leadsElsewhere{dir: dir, was: dir + "-was", other: filepath.Join(filepath.Dir(dir), "other"), link: link}
	if err := os.Mkdir(e.other, 0o700); err != nil {
		t.Fatal(err)
	}
	exchanged(t, e.other)
	return e
}

func (e *leadsElsewhere) swap(t *testing.T) {
	t.Helper()
	if e.done {
		return
	}
	e.done = true
	if err := os.Rename(e.dir, e.was); err != nil && !errors.Is(err, os.ErrNotExist) {
		t.Fatal(err)
	}
	if e.link {
		if err := os.Symlink(e.other, e.dir); err != nil {
			t.Fatal(err)
		}
	} else if err := os.Rename(e.other, e.dir); err != nil {
		t.Fatal(err)
	}
}

// now is where the other directory is.
func (e *leadsElsewhere) now() string {
	if e.link || !e.done {
		return e.other
	}
	return e.dir
}

// The state directory is looked at again once it is locked, and before the
// service is started. An install whose directory's name leads to a link by
// then, or to another directory than the one it holds, is refused: what is in
// the other directory is as it was, and no service is said to be up.
func TestTheStateDirectoryIsLookedAtAgain(t *testing.T) {
	for _, goos := range []string{"linux", "darwin"} {
		for _, replace := range []bool{true, false} {
			for name, when := range map[string]struct {
				// at is the command the name changes before, give says that is
				// the giving, and clock has it change at the first look
				// at the time once the service was stopped, which is with the
				// lock taken and the directory looked at once.
				at    string
				give  bool
				clock bool
				// staged says the enrollment was staged by then.
				staged bool
				linux  bool
				// staging has it change with everything asked and the
				// enrollment about to be written.
				staging bool
				// another has a directory there, and no link, and nowhere a
				// link that leads nowhere.
				another, nowhere bool
			}{
				"as it is given":                         {give: true, linux: true, staged: true},
				"as it is given, another directory":      {give: true, linux: true, staged: true, another: true},
				"as systemd reads the unit":              {at: "systemctl daemon-reload", linux: true, staged: true},
				"as the service is stopped":              {at: "stop"},
				"as the service is stopped, to nowhere":  {at: "stop", nowhere: true},
				"with the lock taken":                    {clock: true},
				"with the lock taken, another directory": {clock: true, another: true},
				"as it is staged":                        {staging: true, staged: true},
				"as it is staged, another directory":     {staging: true, staged: true, another: true},
			} {
				if when.linux && goos != "linux" {
					continue
				}
				t.Run(fmt.Sprintf("%s, replace %t, %s", goos, replace, name), func(t *testing.T) {
					grace(t, 0)
					opts, runner := served(t, goos)
					opts.LookupEnv = environment(minted(t))
					opts.ReplaceIdentity = replace
					if replace {
						exchanged(t, opts.StateDir)
					} else if err := os.MkdirAll(opts.StateDir, 0o700); err != nil {
						t.Fatal(err)
					}
					c := commandsOf(t, opts)
					if when.at == "stop" {
						when.at = c.stop
					}
					e := elsewhere(t, opts.StateDir, !when.another)
					if when.nowhere {
						e.other = filepath.Join(filepath.Dir(opts.StateDir), "gone")
					}
					other, own := everythingOrNone(t, e.other), everything(t, opts.StateDir)
					stopped, freeAtResume := false, false
					var lines []string
					ranBefore := 0
					runner.before = func(line string) error {
						lines = append(lines, line)
						if (when.at != "" && line == when.at) || (when.give && strings.HasPrefix(line, "give ")) {
							e.swap(t)
						}
						stopped = stopped || line == c.stop
						if line == c.resume && e.done {
							freeAtResume = free(t, e.was)
						}
						return nil
					}
					opts.Now = func() time.Time {
						if when.clock && stopped {
							e.swap(t)
						}
						return now
					}
					if when.staging {
						beforeStaging = func() { e.swap(t); ranBefore = len(lines) }
						t.Cleanup(func() { beforeStaging = nil })
					}
					out := &strings.Builder{}
					opts.Out = out

					err := Install(context.Background(), opts, runner)
					if !e.done {
						t.Fatal("the name was not changed")
					}
					want := state.ErrLinkedDir
					if when.clock || when.staged {
						want = state.ErrReplaced
					}
					if !errors.Is(err, want) {
						t.Fatalf("Install = %v, want %v", err, want)
					}
					if got := strings.ReplaceAll(everythingOrNone(t, e.now()), e.now(), e.other); got != other {
						t.Errorf("the other directory changed:\n%s\nwas:\n%s", got, other)
					}
					if strings.Contains(out.String(), "is now supervised") {
						t.Errorf("the refused install printed the summary of one that went through:\n%s", out)
					}
					says(t, err, "Run install again once "+opts.StateDir+" is the state directory itself")
					if when.staged {
						// It is staged in the directory that was held, whatever the
						// name led to as it was written, or not yet: for the
						// service user that is once the directory is given.
						if goos == "linux" && when.at == "" {
							says(t, err, "The enrollment is not staged in "+opts.StateDir, "is left stopped", "still where it came from")
							if got := enrollmentsIn(t, e.was); len(got) != 0 {
								t.Errorf("the directory that was held has %q, want no enrollment", got)
							}
						} else {
							says(t, err, "The enrollment was staged by then", "is left stopped")
							if got := loadEnrollment(t, e.was); got != mintedEnrollment() {
								t.Errorf("the directory that was held has %+v staged, want %+v", got, mintedEnrollment())
							}
						}
						last := lines[len(lines)-1]
						if when.staging {
							if len(lines) != ranBefore {
								t.Errorf("ran %q once it was staged, want nothing: the name leads to the other directory", lines[ranBefore:])
							}
						} else if last != when.at && !strings.HasPrefix(last, "give ") {
							t.Errorf("the last command was %q, want nothing after the name was changed", last)
						}
						return
					}
					says(t, err, "Nothing in "+opts.StateDir+" was changed", "was told to start again")
					for _, not := range []string{"is whole", "on the identity it had"} {
						if strings.Contains(err.Error(), not) {
							t.Errorf("the refusal says %q of a directory the name does not lead to:\n%v", not, err)
						}
					}
					if got := strings.ReplaceAll(everything(t, e.was), e.was, e.dir); got != own {
						t.Errorf("the state directory changed:\n%s\nwas:\n%s", got, own)
					}
					if got := ranLast(runner); got != c.resume {
						t.Errorf("the last command was %q, want %q", got, c.resume)
					}
					if !freeAtResume {
						t.Error("the directory was still held when the service was started again")
					}
				})
			}
		}
	}
}

// The same where there was no directory when the install began, and a link is
// there by the time it is made.
func TestALinkMadeWhereNoStateDirectoryWasIsRefused(t *testing.T) {
	for _, goos := range []string{"linux", "darwin"} {
		for _, replace := range []bool{true, false} {
			for _, leads := range []bool{true, false} {
				t.Run(fmt.Sprintf("%s, replace %t, leads somewhere %t", goos, replace, leads), func(t *testing.T) {
					opts, runner := options(t, goos), &fakeRunner{}
					opts.LookupEnv = environment(minted(t))
					opts.ReplaceIdentity = replace
					e := elsewhere(t, opts.StateDir, true)
					if !replace {
						// An identity found there is a refusal of its own.
						e.other = t.TempDir()
					}
					if !leads {
						e.other = filepath.Join(e.other, "gone")
					}
					// The first look at the time comes after the first look at
					// the directory.
					opts.Now = func() time.Time { e.swap(t); return now }
					other := everythingOrNone(t, e.other)

					err := Install(context.Background(), opts, runner)
					if !e.done {
						t.Fatal("no link was made")
					}
					if err == nil || (leads && !errors.Is(err, state.ErrLinkedDir)) {
						t.Fatalf("Install = %v, want %v", err, state.ErrLinkedDir)
					}
					if got := everythingOrNone(t, e.other); got != other {
						t.Errorf("where the link leads changed:\n%s\nwas:\n%s", got, other)
					}
					if goos == "linux" && strings.Contains(strings.Join(runner.argv(), "\n"), "enable") {
						t.Errorf("the service was started:\n%v", runner.argv())
					}
				})
			}
		}
	}
}

// An install with nothing to stage takes no lock, and looks at the directory
// again before it starts the service.
func TestAnInstallWithNothingToStageLooksAtTheDirectoryAgain(t *testing.T) {
	opts, runner := served(t, "linux")
	node := exchanged(t, opts.StateDir)
	// A unit that is written again is one the service is restarted for.
	opts.BinaryPath = "/usr/local/bin/6net-other"
	e := elsewhere(t, opts.StateDir, true)
	other := everything(t, e.other)
	runner.before = func(line string) error {
		if strings.HasPrefix(line, "give ") {
			e.swap(t)
		}
		return nil
	}
	err := Install(context.Background(), opts, runner)
	if !e.done || !errors.Is(err, state.ErrLinkedDir) {
		t.Fatalf("Install = %v (name changed: %t), want %v", err, e.done, state.ErrLinkedDir)
	}
	says(t, err, "not starting", "Nothing was stopped", "the unit at ")
	for _, line := range runner.argv() {
		if strings.HasPrefix(line, "systemctl ") {
			t.Errorf("ran %q", line)
		}
	}
	if got := everything(t, e.other); got != other {
		t.Errorf("the other directory changed:\n%s\nwas:\n%s", got, other)
	}
	whole(t, e.was, node)
}

// A discard that stops part of the way is not called one that changed nothing
// by a listing of another directory, which the state directory's name leads
// to by then. The service is left stopped.
func TestADiscardThatStopsPartWayIsNotToldByAnotherDirectory(t *testing.T) {
	for _, link := range []bool{true, false} {
		t.Run(fmt.Sprintf("a link %t", link), func(t *testing.T) {
			opts, runner, _ := replacing(t, "linux")
			inTheWayOfTheDiscard(t, opts.StateDir)
			e := elsewhere(t, opts.StateDir, link)
			other := everything(t, e.other)
			beforeDiscard = func() { e.swap(t) }
			t.Cleanup(func() { beforeDiscard = nil })

			err := Install(t.Context(), opts, runner)
			if !e.done {
				t.Fatal("the name was not changed")
			}
			says(t, err, "discarding the identity in "+opts.StateDir, "Part of the identity of node node_01 is gone, so io.6net.connector is left stopped")
			if strings.Contains(err.Error(), "was changed") {
				t.Errorf("the refusal says nothing was changed:\n%v", err)
			}
			if got := ranLast(runner); got != "systemctl stop 6net-connector" {
				t.Errorf("the last command was %q, want the stop", got)
			}
			if _, err := os.Lstat(filepath.Join(e.was, state.TSNetDir)); !errors.Is(err, os.ErrNotExist) {
				t.Fatalf("the test did not stop the discard part of the way: %v", err)
			}
			if got := strings.ReplaceAll(everything(t, e.now()), e.now(), e.other); got != other {
				t.Errorf("the other directory changed:\n%s\nwas:\n%s", got, other)
			}
		})
	}
}

// Staging that fails in a directory its name no longer leads to, with no
// identity discarded: the refusal says that the name leads elsewhere, and
// says nothing of what the service is started on that it does not know.
func TestStagingThatFailsWithTheNameElsewhereSaysSo(t *testing.T) {
	for _, link := range []bool{true, false} {
		t.Run(fmt.Sprintf("a link %t", link), func(t *testing.T) {
			opts, runner := served(t, "linux")
			opts.LookupEnv = environment(minted(t))
			if err := os.MkdirAll(opts.StateDir, 0o700); err != nil {
				t.Fatal(err)
			}
			e := elsewhere(t, opts.StateDir, link)
			other := everything(t, e.other)
			beforeStaging = func() {
				e.swap(t)
				// Nothing can be made in a directory that was removed.
				if err := os.RemoveAll(e.was); err != nil {
					t.Fatal(err)
				}
			}
			t.Cleanup(func() { beforeStaging = nil })

			err := Install(t.Context(), opts, runner)
			if !errors.Is(err, state.ErrReplaced) {
				t.Errorf("Install = %v, want %v", err, state.ErrReplaced)
			}
			says(t, err, "staging the enrollment in "+opts.StateDir, "Its daemon starts on the directory that name leads to",
				"Run install again once "+opts.StateDir+" is the state directory itself")
			if strings.Contains(err.Error(), "on what the directory held") {
				t.Errorf("the refusal says the service is on what was held:\n%v", err)
			}
			if got := strings.ReplaceAll(everything(t, e.now()), e.now(), e.other); got != other {
				t.Errorf("the other directory changed:\n%s\nwas:\n%s", got, other)
			}
		})
	}
}
