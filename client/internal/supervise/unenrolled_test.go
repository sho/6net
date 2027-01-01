package supervise

import (
	"errors"
	"os"
	"os/user"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/terminal"
)

// unenrolled takes the identity away from a machine, and leaves what else a
// daemon left in the directory.
func unenrolled(t *testing.T, opts *Options) {
	t.Helper()
	must(t, os.RemoveAll(filepath.Join(opts.StateDir, "node.json")))
	opts.LookupEnv, opts.ReplaceIdentity, opts.AllowUnenrolled = environment(nil), false, true
}

// An install of a machine with no identity, and no enrollment on offer, goes on
// where it is told to, and puts nothing in the directory.
func TestAnInstallOfAMachineThatIsNotEnrolledGoesOnWhereItIsAllowed(t *testing.T) {
	first := func(goos string, iface bool) func(*testing.T) *starts {
		return func(t *testing.T) *starts {
			s := firstInstall(t, goos, iface)
			if goos == "linux" {
				s.root()
			}
			return s
		}
	}
	same := func(goos string, iface bool) func(*testing.T) *starts {
		return func(t *testing.T) *starts { return again(t, goos, iface, false) }
	}
	for name, of := range map[string]func(*testing.T) *starts{
		"a first install, root's":             first("linux", true),
		"a first install, the service user's": first("linux", false),
		"a first install on macOS":            first("darwin", true),
		"root's again":                        same("linux", true),
		"the service user's again":            same("linux", false),
		"macOS again":                         same("darwin", true),
	} {
		t.Run(name, func(t *testing.T) {
			s := of(t)
			unenrolled(t, &s.opts)
			there := everything(t, s.opts.StateDir)

			refused := s.opts
			refused.AllowUnenrolled = false
			if err := Install(t.Context(), refused, s.runner); !state.IsNoEnrollment(err) {
				t.Fatalf("without the option Install = %v, want %v", err, state.ErrNoEnrollment)
			}
			if len(s.calls) != 0 || len(s.runner.argv()) != 0 {
				t.Errorf("refused, it called the step %d times and ran %q", len(s.calls), s.runner.argv())
			}

			must(t, Install(t.Context(), s.opts, s.runner))
			// Root's directory is given to the service user, and that is done
			// with the directory held.
			gives := name == "a first install, the service user's"
			if len(s.calls) != 1 || s.calls[0].Stopped != gives {
				t.Errorf("the step was told %+v, want one call, with the directory held: %t", s.calls, gives)
			}
			if _, err := os.Lstat(s.unit); err != nil {
				t.Errorf("the unit: %v", err)
			}
			if got := everything(t, s.opts.StateDir); withoutTheLock(got) != withoutTheLock(there) {
				t.Errorf("the directory has\n%s\nand had\n%s", got, there)
			}
		})
	}
}

// withoutTheLock is a listing without the lock file, which asking for the lock
// makes.
func withoutTheLock(listed string) string {
	lines := strings.Split(listed, "\n")
	kept := lines[:0]
	for _, line := range lines {
		if filepath.Base(line) != state.LockFile {
			kept = append(kept, line)
		}
	}
	return strings.Join(kept, "\n")
}

// The same unit for the same account restarts nothing there either.
func TestAnInstallOfAMachineThatIsNotEnrolledRestartsNothingThatIsTheSame(t *testing.T) {
	for _, goos := range []string{"linux", "darwin"} {
		s := again(t, goos, true, false)
		unenrolled(t, &s.opts)
		must(t, Install(t.Context(), s.opts, s.runner)) // Its unit is another.
		ran := len(s.runner.argv())
		must(t, Install(t.Context(), s.opts, s.runner))
		for _, line := range s.runner.argv()[ran:] {
			if line == s.c.stop || strings.Contains(line, "restart") || strings.Contains(line, "bootout") || strings.Contains(line, "kickstart") {
				t.Errorf("%s: it ran %q", goos, line)
			}
		}
	}
}

// Where the daemon's account changes, the service is stopped, the directory is
// given while it is held, the step is called and the unit is written after, as
// with an identity.
func TestAMachineThatIsNotEnrolledChangesAccountsInTheSameOrder(t *testing.T) {
	bothWays(t, "no identity", func(t *testing.T, changes func(*testing.T) *changing) {
		m := changes(t)
		unenrolled(t, &m.opts)
		s := startsOf(t, m.opts, m.runner)
		must(t, Install(t.Context(), s.opts, s.runner))
		m.finished(t)
		m.ran(t, m.c.stop, m.give, "systemctl daemon-reload", m.c.start)
		if len(s.calls) != 1 || !s.calls[0].Stopped || s.calls[0].From == s.calls[0].To {
			t.Fatalf("the step was told %+v, want a change, once, with the service stopped", s.calls)
		}
		if !s.found.held || s.found.given != "" || s.found.unit != m.had {
			t.Errorf("as the step is called: held %t, not given %q, the unit\n%s", s.found.held, s.found.given, s.found.unit)
		}
	})
}

// The option is for a machine with nothing on offer and no identity, and for no
// other: what is on offer is staged, and what is refused without it is refused.
func TestWhatIsOnOfferIsNoDifferentWhereAnUnenrolledMachineIsAllowed(t *testing.T) {
	for name, c := range map[string]struct {
		has     func(t *testing.T, opts *Options)
		staged  bool
		refusal string
	}{
		"an enrollment in the environment": {staged: true, has: func(t *testing.T, opts *Options) {
			opts.LookupEnv = environment(minted(t))
		}},
		"one in a person's directory": {staged: true, has: func(t *testing.T, opts *Options) {
			must(t, (&state.Store{Dir: opts.SourceStateDir}).SaveEnrollment(mintedEnrollment()))
		}},
		"an identity that cannot be read": {refusal: "node.json", has: func(t *testing.T, opts *Options) {
			must(t, os.WriteFile(filepath.Join(opts.StateDir, "node.json"), []byte("{"), 0o600))
		}},
		"an enrollment staged that cannot be read": {refusal: "enrollment.json", has: func(t *testing.T, opts *Options) {
			must(t, os.WriteFile(filepath.Join(opts.StateDir, "enrollment.json"), []byte("{"), 0o600))
		}},
		"an enrollment staged that is a link": {refusal: "enrollment.json", has: func(t *testing.T, opts *Options) {
			must(t, os.Symlink("elsewhere", filepath.Join(opts.StateDir, "enrollment.json")))
		}},
		"one in a person's directory that cannot be read": {refusal: "enrollment.json", has: unreadableOffer},
		"the same, beside one that is staged": {refusal: "enrollment.json", has: func(t *testing.T, opts *Options) {
			must(t, (&state.Store{Dir: opts.StateDir}).SaveEnrollment(mintedEnrollment()))
			unreadableOffer(t, opts)
		}},
		"one in a person's directory, and one in the environment that has run out": {staged: true, has: func(t *testing.T, opts *Options) {
			must(t, (&state.Store{Dir: opts.SourceStateDir}).SaveEnrollment(mintedEnrollment()))
			vars := minted(t)
			vars["OVERLAY_EXPIRES_AT"] = "2026-01-01T00:00:00Z"
			opts.LookupEnv = environment(vars)
		}},
		"an identity, and an enrollment about to run out": {refusal: "node_01", has: func(t *testing.T, opts *Options) {
			exchanged(t, opts.StateDir)
			offered := mintedEnrollment()
			offered.ExpiresAt = now.Add(offerMargin - time.Second).Format(time.RFC3339)
			must(t, (&state.Store{Dir: opts.SourceStateDir}).SaveEnrollment(offered))
		}},
		"an account sudo was run from that the machine does not know": {refusal: "$SUDO_USER names", has: unknownPerson},
		"the same, with one staged that has run out": {refusal: "$SUDO_USER names", has: func(t *testing.T, opts *Options) {
			unknownPerson(t, opts)
			staged := mintedEnrollment()
			staged.ExpiresAt = "2026-01-01T00:00:00Z"
			must(t, (&state.Store{Dir: opts.StateDir}).SaveEnrollment(staged))
		}},
		"an identity that is a link": {refusal: "node.json", has: func(t *testing.T, opts *Options) {
			must(t, os.Symlink("elsewhere", filepath.Join(opts.StateDir, "node.json")))
		}},
	} {
		t.Run(name, func(t *testing.T) {
			s := firstInstall(t, "linux", true)
			unenrolled(t, &s.opts)
			c.has(t, &s.opts)
			err := Install(t.Context(), s.opts, s.runner)
			if c.staged {
				must(t, err)
				if got := loadEnrollment(t, s.opts.StateDir); got.EnrollmentID != mintedEnrollment().EnrollmentID {
					t.Errorf("staged %+v", got)
				}
				return
			}
			if err == nil || !strings.Contains(err.Error(), c.refusal) {
				t.Fatalf("Install = %v, want a refusal that says %q", err, c.refusal)
			}
			if len(s.runner.argv()) != 0 || len(s.calls) != 0 {
				t.Errorf("it ran %q, and called the step %d times", s.runner.argv(), len(s.calls))
			}
			if _, err := os.Lstat(s.unit); err == nil {
				t.Error("the unit was written")
			}
		})
	}
}

// An enrollment that has run out, or is about to, is nothing to join on there: it
// stays where it is, as it is, and the install says so and goes on. It makes no
// difference to what the install takes the directory for. Without the option it is
// refused.
func TestAnEnrollmentThatHasRunOutIsPassedOverWhereAnUnenrolledMachineIsAllowed(t *testing.T) {
	old := mintedEnrollment()
	odd := func(opts Options) string { return filepath.Join(filepath.Dir(opts.SourceStateDir), "odd\x1b[2J") }
	aboutTo := now.Add(offerMargin - time.Second).Format(time.RFC3339)
	for name, c := range map[string]struct {
		in   func(opts Options) string
		date string
	}{
		"in a person's directory":               {func(opts Options) string { return opts.SourceStateDir }, "2026-01-01T00:00:00Z"},
		"in the daemon's":                       {func(opts Options) string { return opts.StateDir }, "2026-01-01T00:00:00Z"},
		"with a date that cannot be read":       {func(opts Options) string { return opts.SourceStateDir }, "soon\x1b[2J"},
		"in one with a name a terminal acts on": {odd, "2026-01-01T00:00:00Z"},
		"in the environment, and nothing else":  {nil, "2026-01-01T00:00:00Z"},
		"about to, in a person's directory":     {func(opts Options) string { return opts.SourceStateDir }, aboutTo},
		"about to, in the environment":          {nil, aboutTo},
	} {
		bothWays(t, name, func(t *testing.T, changes func(*testing.T) *changing) {
			for _, same := range []bool{false, true} {
				m := changes(t)
				unenrolled(t, &m.opts)
				if same {
					// The daemon's account is the one it was.
					m.opts.Interface = !m.opts.Interface
				}
				from, file := "the OVERLAY_* environment", ""
				if c.in == nil {
					vars := minted(t)
					vars["OVERLAY_EXPIRES_AT"] = c.date
					m.opts.LookupEnv = environment(vars)
				} else {
					old.ExpiresAt = c.date
					from = c.in(m.opts)
					if from != m.opts.StateDir {
						m.opts.SourceStateDir = from
					}
					must(t, (&state.Store{Dir: from}).SaveEnrollment(old))
					file = filepath.Join(from, "enrollment.json")
					if from == m.opts.StateDir {
						belongs(m.from, file)
					}
				}
				var had string
				if file != "" {
					had = read(t, file)
				}
				s := startsOf(t, m.opts, m.runner)

				refused := s.opts
				refused.AllowUnenrolled = false
				if err := Install(t.Context(), refused, s.runner); err == nil || len(s.runner.argv()) != 0 {
					t.Fatalf("without the option Install = %v, and it ran %q, want a refusal", err, s.runner.argv())
				}
				m.said.Reset()

				must(t, Install(t.Context(), s.opts, s.runner))
				if got, want := m.said.String(), "found an enrollment in "+terminal.Text(from)+" that "+map[bool]string{true: "is about to run out", false: "has run out"}[c.date == aboutTo]+" ("+terminal.Text(c.date)+"), and did not use it\n"; strings.Count(got, want) != 1 {
					t.Errorf("it said\n%s\nwant once\n%s", got, want)
				}
				if dropped := from == m.opts.StateDir && s.opts.Interface && !same; dropped {
					// To root, what the service user had there and is not used is removed.
					if _, err := os.Lstat(file); !errors.Is(err, os.ErrNotExist) {
						t.Errorf("%s: %v, want it removed", file, err)
					}
				} else if file != "" && read(t, file) != had {
					t.Errorf("%s was changed", file)
				}
				if file == "" || from != m.opts.StateDir {
					if _, err := os.Lstat(filepath.Join(m.opts.StateDir, "enrollment.json")); err == nil {
						t.Error("it was staged")
					}
				}
				if len(s.calls) != 1 || s.calls[0].Stopped == same || (s.calls[0].From == s.calls[0].To) != same {
					t.Errorf("the same account: %t, and the step was told %+v", same, s.calls)
				}
			}
		})
	}
}

// One that is about to run out does not take the place of one that is staged for
// the daemon and is good for longer.
func TestAnEnrollmentAboutToRunOutLeavesTheOneThatIsStaged(t *testing.T) {
	s := firstInstall(t, "linux", true)
	unenrolled(t, &s.opts)
	staged, offered := mintedEnrollment(), mintedEnrollment()
	staged.EnrollmentID, offered.ExpiresAt = "enr_staged", now.Add(offerMargin-time.Second).Format(time.RFC3339)
	must(t, (&state.Store{Dir: s.opts.StateDir}).SaveEnrollment(staged))
	must(t, (&state.Store{Dir: s.opts.SourceStateDir}).SaveEnrollment(offered))
	had := read(t, filepath.Join(s.opts.SourceStateDir, "enrollment.json"))
	must(t, Install(t.Context(), s.opts, s.runner))
	if got := loadEnrollment(t, s.opts.StateDir); got.EnrollmentID != staged.EnrollmentID {
		t.Errorf("staged %+v, want the one that was", got)
	}
	if read(t, filepath.Join(s.opts.SourceStateDir, "enrollment.json")) != had {
		t.Error("the one on offer was changed")
	}
}

// Where the one that is staged has run out as well, neither is used, each is said,
// and the install goes on.
func TestTwoEnrollmentsThatAreNoUseAreBothPassedOver(t *testing.T) {
	s, out := firstInstall(t, "linux", true), &strings.Builder{}
	unenrolled(t, &s.opts)
	s.opts.Out = out
	staged, offered := mintedEnrollment(), mintedEnrollment()
	staged.EnrollmentID, staged.ExpiresAt = "enr_staged", now.Add(-time.Second).Format(time.RFC3339)
	offered.ExpiresAt = now.Add(offerMargin - time.Second).Format(time.RFC3339)
	files := map[string]string{}
	for dir, e := range map[string]state.Enrollment{s.opts.StateDir: staged, s.opts.SourceStateDir: offered} {
		must(t, (&state.Store{Dir: dir}).SaveEnrollment(e))
		file := filepath.Join(dir, "enrollment.json")
		files[file] = read(t, file)
	}
	must(t, Install(t.Context(), s.opts, s.runner))
	for file, had := range files {
		if read(t, file) != had {
			t.Errorf("%s was changed", file)
		}
	}
	for _, want := range []string{
		"found an enrollment in " + s.opts.StateDir + " that has run out (" + staged.ExpiresAt + "), and did not use it\n",
		"found an enrollment in " + s.opts.SourceStateDir + " that is about to run out (" + offered.ExpiresAt + "), and did not use it\n",
	} {
		if strings.Count(out.String(), want) != 1 {
			t.Errorf("it said\n%s\nwant once\n%s", out, want)
		}
	}
	if len(s.calls) != 1 {
		t.Errorf("the step was called %d times, want once", len(s.calls))
	}
}

// One that is staged and is about to run out is the daemon's still, and nothing is
// said of it. One on offer that is good for longer takes its place.
func TestAnEnrollmentThatIsStagedAndAboutToRunOutIsReplacedOrKept(t *testing.T) {
	for _, offers := range []bool{false, true} {
		s, out := firstInstall(t, "linux", true), &strings.Builder{}
		unenrolled(t, &s.opts)
		s.opts.Out = out
		staged, want := mintedEnrollment(), "enr_staged"
		staged.EnrollmentID, staged.ExpiresAt = want, now.Add(offerMargin-time.Second).Format(time.RFC3339)
		must(t, (&state.Store{Dir: s.opts.StateDir}).SaveEnrollment(staged))
		if offers {
			must(t, (&state.Store{Dir: s.opts.SourceStateDir}).SaveEnrollment(mintedEnrollment()))
			want = mintedEnrollment().EnrollmentID
		}
		must(t, Install(t.Context(), s.opts, s.runner))
		if got := loadEnrollment(t, s.opts.StateDir); got.EnrollmentID != want {
			t.Errorf("another on offer %t: the daemon has %q, want %q", offers, got.EnrollmentID, want)
		}
		if strings.Contains(out.String(), "did not use it") {
			t.Errorf("another on offer %t: it said\n%s", offers, out)
		}
	}
}

// What is on offer is judged at one instant, however long the judging takes: one
// that is good at the first ask is not refused at the next.
func TestWhatIsOnOfferIsJudgedAtOneInstant(t *testing.T) {
	for name, put := range map[string]func(t *testing.T, opts *Options, e state.Enrollment){
		"in a person's directory": func(t *testing.T, opts *Options, e state.Enrollment) {
			must(t, (&state.Store{Dir: opts.SourceStateDir}).SaveEnrollment(e))
		},
		"beside one that is staged": func(t *testing.T, opts *Options, e state.Enrollment) {
			must(t, (&state.Store{Dir: opts.SourceStateDir}).SaveEnrollment(e))
			e.EnrollmentID = "enr_staged"
			must(t, (&state.Store{Dir: opts.StateDir}).SaveEnrollment(e))
		},
		"in the environment": func(t *testing.T, opts *Options, e state.Enrollment) {
			vars := minted(t)
			vars["OVERLAY_EXPIRES_AT"] = e.ExpiresAt
			opts.LookupEnv = environment(vars)
		},
	} {
		t.Run(name, func(t *testing.T) {
			s := firstInstall(t, "linux", true)
			unenrolled(t, &s.opts)
			asked := 0
			s.opts.Now = func() time.Time { asked++; return now.Add(time.Duration(asked-1) * time.Second) }
			e := mintedEnrollment()
			// Enough for one ask before the service is stopped, and for one after.
			e.ExpiresAt = now.Add(offerMargin + 2*time.Second).Format(time.RFC3339)
			put(t, &s.opts, e)
			must(t, Install(t.Context(), s.opts, s.runner))
			if got := loadEnrollment(t, s.opts.StateDir); got.EnrollmentID != e.EnrollmentID {
				t.Errorf("staged %q, want %q", got.EnrollmentID, e.EnrollmentID)
			}
			if asked != 2 {
				t.Errorf("the time was asked %d times, want once before the service is stopped and once after", asked)
			}
		})
	}
}

// Nor is it anything of a daemon's to PrepareDirectories, which gives a directory
// of root's with one in it to the service user, as with any enrollment.
func TestPrepareDirectoriesGivesADirectoryWithAnEnrollmentThatHasRunOut(t *testing.T) {
	old := mintedEnrollment()
	old.ExpiresAt = "2026-01-01T00:00:00Z"
	s := firstInstall(t, "linux", false).root()
	must(t, (&state.Store{Dir: s.opts.StateDir}).SaveEnrollment(old))
	belongs(0, s.opts.StateDir, filepath.Join(s.opts.StateDir, "enrollment.json"))
	must(t, PrepareDirectories(t.Context(), s.opts, s.runner))
	if at := (&changing{opts: s.opts}).firstNot(t, serviceUID); at != "" {
		t.Errorf("%s was not given", at)
	}
}

// unknownPerson has the install run with sudo by an account that there is not.
func unknownPerson(t *testing.T, opts *Options) {
	t.Helper()
	t.Setenv("SUDO_USER", "nobody-here")
	t.Setenv("SIXNET_STATE_DIR", "")
	opts.SourceStateDir = ""
	opts.LookupUser = func(name string) (*user.User, error) { return nil, user.UnknownUserError(name) }
}

// unreadableOffer puts an enrollment that does not parse in the person's directory.
func unreadableOffer(t *testing.T, opts *Options) {
	t.Helper()
	must(t, os.MkdirAll(opts.SourceStateDir, 0o711))
	must(t, os.WriteFile(filepath.Join(opts.SourceStateDir, "enrollment.json"), []byte("{"), 0o600))
}

// A machine that is not enrolled may have no state directory either. The install
// makes it, as it does for an enrollment, and gives it to the daemon's account
// before the caller's step.
func TestAMachineThatIsNotEnrolledGetsItsStateDirectory(t *testing.T) {
	first := func(goos string, iface bool) func(*testing.T) *starts {
		return func(t *testing.T) *starts { return firstInstall(t, goos, iface).root() }
	}
	for name, of := range map[string]func(*testing.T) *starts{
		"root's":             first("linux", true),
		"the service user's": first("linux", false),
		"on macOS":           first("darwin", true),
		"the service user's, after root's unit": func(t *testing.T) *starts {
			m := changesBack(t)
			return startsOf(t, m.opts, m.runner)
		},
	} {
		t.Run(name, func(t *testing.T) {
			s := of(t)
			unenrolled(t, &s.opts)
			must(t, os.RemoveAll(s.opts.StateDir))
			must(t, Install(t.Context(), s.opts, s.runner))
			made, err := os.Lstat(s.opts.StateDir)
			must(t, err)
			if !made.IsDir() || made.Mode().Perm() != 0o711 {
				t.Errorf("the state directory is %v", made.Mode())
			}
			if len(s.calls) != 1 || s.found.given != "" {
				t.Errorf("the step was told %+v, with %q not given", s.calls, s.found.given)
			}
			if s.opts.GOOS == "linux" {
				if got, want := whose(t, s.opts, s.opts.StateDir), uint32(s.calls[0].UID); got != want {
					t.Errorf("the state directory is uid %d's, want %d's", got, want)
				}
			}
		})
	}
}

// What an enrollment has left decides at a minute, and the line is said of one
// that has run out beside one that is staged too.
func TestAnEnrollmentWithAMinuteLeftIsPassedOverAndNoOther(t *testing.T) {
	for left, c := range map[time.Duration]struct {
		staged bool
		why    string
	}{
		offerMargin + time.Second: {staged: true},
		offerMargin:               {why: "is about to run out"},
		time.Second:               {why: "is about to run out"},
		0:                         {why: "has run out"},
	} {
		for _, beside := range []bool{false, true} {
			s, out := firstInstall(t, "linux", true), &strings.Builder{}
			unenrolled(t, &s.opts)
			s.opts.Out = out
			offered, there := mintedEnrollment(), mintedEnrollment()
			offered.EnrollmentID, there.EnrollmentID = "enr_offered", "enr_staged"
			offered.ExpiresAt = now.Add(left).Format(time.RFC3339)
			must(t, (&state.Store{Dir: s.opts.SourceStateDir}).SaveEnrollment(offered))
			if beside {
				must(t, (&state.Store{Dir: s.opts.StateDir}).SaveEnrollment(there))
			}
			must(t, Install(t.Context(), s.opts, s.runner))
			got, err := (&state.Store{Dir: s.opts.StateDir}).LoadEnrollment()
			if (err == nil && got.EnrollmentID == offered.EnrollmentID) != c.staged || (err == nil) != (c.staged || beside) {
				t.Errorf("%v left, beside one staged %t: the daemon has %q, %v", left, beside, got.EnrollmentID, err)
			}
			if said := strings.Count(out.String(), "did not use it"); (said == 1) == c.staged || !strings.Contains(out.String(), c.why) {
				t.Errorf("%v left, beside one staged %t: it said\n%s", left, beside, out)
			}
		}
	}
}
