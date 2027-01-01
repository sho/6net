package supervise

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/state"
)

// starts is an install, with what its BeforeStart was told and what it found.
type starts struct {
	opts   Options
	runner *stepped
	c      commands
	unit   string
	// calls is each call. found is the install as the last found it.
	calls []Starting
	found struct {
		unit  string
		held  bool
		given string
		ran   []string
	}
	// answers is what it answers.
	answers error
}

// startsOf has the install count what its BeforeStart is told.
func startsOf(t *testing.T, opts Options, runner *stepped) *starts {
	t.Helper()
	p, err := platformFor(opts.withDefaults())
	must(t, err)
	s := &starts{opts: opts, runner: runner, c: commandsOf(t, opts), unit: p.unitPath}
	s.opts.BeforeStart = func(_ context.Context, at Starting) error {
		s.isTheDirectory(t, at.Dir)
		at.Dir = nil // Another each time.
		s.calls = append(s.calls, at)
		unit, err := os.ReadFile(s.unit)
		if err != nil && !errors.Is(err, os.ErrNotExist) {
			t.Error(err)
		}
		// Before the lock is asked, which makes its file.
		s.found.given = (&changing{opts: s.opts}).firstNot(t, uint32(at.UID))
		s.found.unit, s.found.held, s.found.ran = string(unit), !free(t, s.opts.StateDir), s.runner.argv()
		return s.answers
	}
	return s
}

// isTheDirectory fails unless the step is given the state directory, open, and
// reads it from its beginning.
func (s *starts) isTheDirectory(t *testing.T, dir *os.File) {
	t.Helper()
	want, err := os.Stat(s.opts.StateDir)
	must(t, err)
	got, err := dir.Stat()
	must(t, err)
	if !os.SameFile(got, want) || dir.Name() != s.opts.StateDir {
		t.Errorf("it was given %s, which is not the state directory", dir.Name())
	}
	there, err := os.ReadDir(s.opts.StateDir)
	must(t, err)
	if names, err := dir.Readdirnames(-1); err != nil || len(names) != len(there) {
		t.Errorf("it reads %q in it, %v, want %d names", names, err, len(there))
	}
}

// root is the install as root's.
func (s *starts) root() *starts {
	s.opts.Euid = func() int { return 0 }
	return s
}

// firstInstall is a first install, of an enrollment.
func firstInstall(t *testing.T, goos string, iface bool) *starts {
	t.Helper()
	opts := options(t, goos)
	opts.Interface, opts.BinaryPath = iface, rootsBinary(t)
	opts.CheckIngress = func(string) error { return nil }
	opts.LookupEnv = environment(minted(t))
	asked := 0
	opts.Show = saysRunning("inactive", "0", &asked)
	must(t, os.MkdirAll(opts.StateDir, 0o711))
	belongs(0, opts.StateDir)
	return startsOf(t, opts, &stepped{fakeRunner: &fakeRunner{}, letGo: func() {}})
}

// again is an install over a service of the same account, of an enrollment where
// staged says so. Without one the unit changes, and so one written too early
// shows.
func again(t *testing.T, goos string, iface, staged bool) *starts {
	t.Helper()
	var opts Options
	var runner *stepped
	if goos == "darwin" {
		opts, runner = served(t, goos)
		exchanged(t, opts.StateDir)
	} else {
		m := changesBack(t)
		if !iface {
			m = changes(t)
		}
		opts, runner = m.opts, m.runner
		opts.Interface = iface
		writeUnit(t, opts, unitOf(opts))
		opts.Process = startedWith(unitOf(opts).args()...)
	}
	if staged {
		opts.LookupEnv, opts.ReplaceIdentity = environment(minted(t)), true
	}
	s := startsOf(t, opts, runner)
	if !staged {
		must(t, os.WriteFile(s.unit, []byte(read(t, s.unit)+"\n"), 0o644))
	}
	return s
}

// What the caller has to do before the service starts is done once in every
// install, at one place, and it is told which install it is.
func TestTheCallersStepIsCalledOnceInEveryInstall(t *testing.T) {
	const user = "6net"
	users := func(from string, stopped bool) Starting {
		return Starting{From: from, To: user, UID: serviceUID, GID: serviceGID, Stopped: stopped}
	}
	roots := func(from string, stopped bool) Starting { return Starting{From: from, To: "root", Stopped: stopped} }
	ofChange := func(changes func(*testing.T) *changing, staged bool) func(*testing.T) *starts {
		return func(t *testing.T) *starts {
			m := changes(t)
			if staged {
				m.stages(t)
			}
			return startsOf(t, m.opts, m.runner)
		}
	}
	// given is a directory that is the account's already, under a unit that runs
	// the daemon as the other.
	given := func(changes func(*testing.T) *changing) func(*testing.T) *starts {
		return func(t *testing.T) *starts {
			m := changes(t)
			belongs(m.to, append(strings.Split(everything(t, m.opts.StateDir), "\n"), m.opts.StateDir)...)
			return startsOf(t, m.opts, m.runner)
		}
	}
	for name, c := range map[string]struct {
		of   func(*testing.T) *starts
		want Starting
	}{
		"to the service user":                     {ofChange(changesBack, false), users("root", true)},
		"to the service user, with an enrollment": {ofChange(changesBack, true), users("root", true)},
		"to the service user, given already":      {given(changesBack), users("root", true)},
		"to root":                                 {ofChange(changes, false), roots(user, true)},
		"to root, with an enrollment":             {ofChange(changes, true), roots(user, true)},
		"to root, given already":                  {given(changes), roots(user, true)},
		"a first install, the service user's":     {func(t *testing.T) *starts { return firstInstall(t, "linux", false).root() }, users("", true)},
		"a first install, root's":                 {func(t *testing.T) *starts { return firstInstall(t, "linux", true).root() }, roots("", true)},
		"a first install on macOS":                {func(t *testing.T) *starts { return firstInstall(t, "darwin", true) }, roots("", true)},
		"the service user's again":                {func(t *testing.T) *starts { return again(t, "linux", false, false) }, users(user, false)},
		"root's again":                            {func(t *testing.T) *starts { return again(t, "linux", true, false) }, roots("root", false)},
		"macOS again":                             {func(t *testing.T) *starts { return again(t, "darwin", true, false) }, roots("root", false)},
		"the service user's, with an enrollment":  {func(t *testing.T) *starts { return again(t, "linux", false, true) }, users(user, true)},
		"root's, with an enrollment":              {func(t *testing.T) *starts { return again(t, "linux", true, true) }, roots("root", true)},
		"macOS, with an enrollment":               {func(t *testing.T) *starts { return again(t, "darwin", true, true) }, roots("root", true)},
	} {
		t.Run(name, func(t *testing.T) {
			s := c.of(t)
			had, _ := os.ReadFile(s.unit)
			must(t, Install(t.Context(), s.opts, s.runner))
			if len(s.calls) != 1 || s.calls[0] != c.want {
				t.Fatalf("it was told %+v, want %+v once", s.calls, c.want)
			}
			if s.found.unit != string(had) {
				t.Errorf("the unit was written by then:\n%s", s.found.unit)
			}
			if s.opts.GOOS == "linux" && s.found.given != "" {
				t.Errorf("%s is not the daemon's account's by then", s.found.given)
			}
			// A daemon that is not stopped holds it in the install's place.
			if !s.found.held && (c.want.Stopped || s.opts.GOOS == "linux") {
				t.Error("the directory is not held")
			}
			ran := strings.Join(s.found.ran, "\n")
			stopped := strings.Contains(ran, s.c.stop)
			if stopped != (c.want.Stopped && c.want.From != "") {
				t.Errorf("the service was stopped by then: %t:\n%s", stopped, ran)
			}
			for _, late := range []string{"daemon-reload", s.c.start, s.c.resume, "restart", "kickstart"} {
				if strings.Contains(ran, late) {
					t.Errorf("%q was run by then:\n%s", late, ran)
				}
			}
			if all := s.runner.argv(); len(all) <= len(s.found.ran) {
				t.Errorf("nothing was run after it: %q", all)
			}
		})
	}
}

// Where the step fails in an install that stopped the service, the service is
// left stopped with its unit as it was, and nothing that was given goes back.
// The same install run again goes on from there, and calls it again, told the
// same.
func TestAStepThatFailsLeavesTheServiceStoppedAndIsDoneAgain(t *testing.T) {
	broken := errors.New("the caller's files cannot be given")
	for name, staged := range map[string]bool{"nothing staged": false, "an enrollment staged": true} {
		bothWays(t, name, func(t *testing.T, changes func(*testing.T) *changing) {
			m := changes(t)
			if staged {
				m.stages(t)
			}
			s := startsOf(t, m.opts, m.runner)
			s.answers = broken
			m.opts = s.opts
			err := Install(t.Context(), m.opts, m.runner)
			if !errors.Is(err, broken) {
				t.Fatalf("Install = %v, want %v", err, broken)
			}
			want := "supervise: before io.6net.connector is started: the caller's files cannot be given. " + m.opts.StateDir + " is " + m.account + "'s by now, and io.6net.connector is left stopped, with its unit as it was. " +
				"Run install again: it goes on from there, and does this step again."
			if staged {
				want = "supervise: before io.6net.connector is started: the caller's files cannot be given. " + m.opts.StateDir + " is " + m.account + "'s by now, the enrollment is staged in it and the identity of node node_01 has been discarded, and io.6net.connector is left stopped, with its unit as it was. " +
					"Run install again before the enrollment runs out at 2026-09-06T11:10:00Z: it goes on from there, and does this step again."
			}
			if err.Error() != want {
				t.Errorf("it says\n%v\nwant\n%s", err, want)
			}
			if at := m.notGiven(t); at != "" {
				t.Errorf("%s went back", at)
			}
			if got := read(t, m.unit); got != m.had {
				t.Errorf("the unit was written:\n%s", got)
			}
			m.ran(t, m.c.stop, m.give)

			s.answers = nil
			asked := 0
			m.opts.Show = saysRunning("inactive", "0", &asked)
			m.opts.LookupEnv, m.opts.ReplaceIdentity = environment(nil), false
			must(t, Install(t.Context(), m.opts, m.runner))
			m.finished(t)
			if len(s.calls) != 2 || s.calls[0] != s.calls[1] {
				t.Errorf("it was told %+v, want the same twice", s.calls)
			}
			if got := ranLast(m.runner); got != m.c.start {
				t.Errorf("the last command was %q, want the start", got)
			}
		})
	}
}

// An install that is run again after one that failed in the step goes on with
// what that one staged, whatever it is offered: the same enrollment, from where
// it came the first time, or none.
func TestAnInstallAfterAStepThatFailedGoesOnWithWhatIsStaged(t *testing.T) {
	for name, c := range map[string]struct{ person, none bool }{
		"the same from the environment":        {},
		"the same from a person's directory":   {person: true},
		"none, after one from the environment": {none: true},
	} {
		bothWays(t, name, func(t *testing.T, changes func(*testing.T) *changing) {
			m := changes(t)
			m.stages(t)
			want := mintedEnrollment()
			if c.person {
				m.opts.LookupEnv, m.opts.SourceStateDir = environment(nil), t.TempDir()
				must(t, (&state.Store{Dir: m.opts.SourceStateDir}).SaveEnrollment(want))
			}
			s := startsOf(t, m.opts, m.runner)
			s.answers = errors.New("not yet")
			if err := Install(t.Context(), s.opts, s.runner); !errors.Is(err, s.answers) {
				t.Fatalf("Install = %v, want %v", err, s.answers)
			}
			was := loadEnrollment(t, s.opts.StateDir)

			s.answers = nil
			asked := 0
			s.opts.Show = saysRunning("inactive", "0", &asked)
			if c.none {
				s.opts.LookupEnv, s.opts.ReplaceIdentity = environment(nil), false
			}
			must(t, Install(t.Context(), s.opts, s.runner))
			m.finished(t)
			if len(s.calls) != 2 || s.calls[0] != s.calls[1] || s.calls[0].From == s.calls[0].To {
				t.Errorf("it was told %+v, want the same change twice", s.calls)
			}
			if got := loadEnrollment(t, s.opts.StateDir); got != was || got.EnrollmentID != want.EnrollmentID {
				t.Errorf("staged %+v, want %+v still", got, was)
			}
			if got := ranLast(s.runner); got != s.c.start {
				t.Errorf("the last command was %q, want the start", got)
			}
		})
	}
}

// An install that is killed in the step is told from the unit, which is the old
// one still, whose daemon it was: the next calls the step again, and tells it the
// same. With no unit nothing says so.
func TestAnInstallAfterOneThatWasKilledInTheStepIsToldTheSame(t *testing.T) {
	for name, c := range map[string]struct{ staged, noUnit bool }{
		"nothing staged": {}, "an enrollment staged": {staged: true}, "no unit": {noUnit: true},
	} {
		bothWays(t, name, func(t *testing.T, changes func(*testing.T) *changing) {
			m := changes(t)
			if c.staged {
				m.stages(t)
			}
			asked := 0
			if c.noUnit {
				must(t, os.Remove(m.unit))
				m.runner.letGo()
				m.opts.Show = saysRunning("inactive", "0", &asked)
			}
			s := startsOf(t, m.opts, m.runner)
			step, kill := s.opts.BeforeStart, true
			s.opts.BeforeStart = func(ctx context.Context, at Starting) error {
				err := step(ctx, at)
				if kill {
					runtime.Goexit()
				}
				return err
			}
			done := make(chan struct{})
			go func() {
				defer close(done)
				Install(t.Context(), s.opts, s.runner)
				t.Error("the install was not ended")
			}()
			<-done
			if len(s.calls) != 1 || s.calls[0].From == s.calls[0].To {
				t.Fatalf("it was told %+v, want a change", s.calls)
			}

			kill = false
			s.opts.Show = saysRunning("inactive", "0", &asked)
			s.opts.LookupEnv, s.opts.ReplaceIdentity = environment(nil), false
			must(t, Install(t.Context(), s.opts, s.runner))
			m.finished(t)
			want := s.calls[0]
			if c.noUnit {
				want.From, want.Stopped = want.To, false
			}
			if len(s.calls) != 2 || s.calls[1] != want {
				t.Errorf("it was told %+v, want %+v the second time", s.calls, want)
			}
		})
	}
}

// What the step is given is its own: closed by the step, it is nothing to the
// install, which holds the directory still.
func TestTheStepMayCloseTheDirectoryItIsGiven(t *testing.T) {
	bothWays(t, "closed", func(t *testing.T, changes func(*testing.T) *changing) {
		m := changes(t)
		m.opts.BeforeStart = func(_ context.Context, at Starting) error {
			must(t, at.Dir.Close())
			if free(t, m.opts.StateDir) {
				t.Error("the directory is not held any more")
			}
			return nil
		}
		must(t, Install(t.Context(), m.opts, m.runner))
		m.finished(t)
	})
}

// It is the directory the install holds, and not the one its name leads to by
// then.
func TestTheStepIsGivenTheDirectoryThatIsHeld(t *testing.T) {
	for _, link := range []bool{true, false} {
		m := changes(t)
		e := elsewhere(t, m.opts.StateDir, link)
		held, err := os.Open(m.opts.StateDir)
		must(t, err)
		defer held.Close()
		want, err := held.Stat()
		must(t, err)
		e.swap(t)
		called := false
		m.opts.BeforeStart = func(_ context.Context, at Starting) error {
			called = true
			if got, err := at.Dir.Stat(); err != nil || !os.SameFile(got, want) {
				t.Errorf("a link: %t: the step was given another directory than the one that is held (%v)", link, err)
			}
			return nil
		}
		opts := m.opts.withDefaults()
		p, err := platformFor(opts)
		must(t, err)
		must(t, opts.beforeStart(t.Context(), p, change{to: rootsName}, held))
		if !called {
			t.Error("the step was not called")
		}
	}
}

// In an install that stops nothing, the service is as it was found, and the unit
// is not written.
func TestAStepThatFailsInAnInstallThatStopsNothingLeavesTheService(t *testing.T) {
	broken := errors.New("no")
	for _, goos := range []string{"linux", "darwin"} {
		s := again(t, goos, true, false)
		s.answers = broken
		had := read(t, s.unit)
		err := Install(t.Context(), s.opts, s.runner)
		if !errors.Is(err, broken) {
			t.Fatalf("%s: Install = %v, want %v", goos, err, broken)
		}
		if want := "supervise: before io.6net.connector is started: no. io.6net.connector was not touched, and its unit was not written. Run install again: it does this step again."; err.Error() != want {
			t.Errorf("%s: it says\n%v\nwant\n%s", goos, err, want)
		}
		if got := read(t, s.unit); got != had {
			t.Errorf("%s: the unit was written:\n%s", goos, got)
		}
		for _, line := range s.runner.argv() {
			if strings.HasPrefix(line, "systemctl") || strings.HasPrefix(line, "launchctl boot") || strings.HasPrefix(line, "launchctl kick") {
				t.Errorf("%s: ran %q", goos, line)
			}
		}
	}
}

// Such an install holds no directory, so the one by its name is looked at once
// more before the step is given it: not one a link leads to, and not one that is
// not the daemon's account's to have.
func TestTheStepIsGivenNoOtherDirectoryWhereNothingIsStopped(t *testing.T) {
	for name, link := range map[string]bool{"a link": true, "a third account's": false} {
		for _, iface := range []bool{true, false} {
			t.Run(fmt.Sprintf("%s, interface %t", name, iface), func(t *testing.T) {
				s := again(t, "linux", iface, false)
				e, had := elsewhere(t, s.opts.StateDir, link), read(t, s.unit)
				s.opts.handing = func(context.Context, Runner, string, string) error {
					e.swap(t)
					belongs(person, e.now())
					return nil
				}
				err := Install(t.Context(), s.opts, s.runner)
				if err == nil || !link && !errors.Is(err, ErrUntrustedDirectory) {
					t.Errorf("Install = %v, want it refused", err)
				}
				if len(s.calls) != 0 || read(t, s.unit) != had {
					t.Errorf("the step was told %+v, or the unit was written", s.calls)
				}
			})
		}
	}
}

// A first install that fails there says that there is no unit.
func TestAStepThatFailsInAFirstInstall(t *testing.T) {
	s := firstInstall(t, "linux", true).root()
	s.answers = errors.New("no")
	err := Install(t.Context(), s.opts, s.runner)
	says(t, err, "is root's by now, the enrollment is staged in it, and io.6net.connector is left stopped, and has no unit yet. Run install again before the enrollment runs out")
	if _, err := os.Lstat(s.unit); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("the unit: %v, want none", err)
	}
}

// An install that is refused before it gives anything does not call it.
func TestTheCallersStepIsNotCalledByAnInstallThatIsRefused(t *testing.T) {
	bothWays(t, "a third account's file", func(t *testing.T, changes func(*testing.T) *changing) {
		m := changes(t)
		s := startsOf(t, m.opts, m.runner)
		letGo := m.runner.letGo
		m.runner.letGo = func() { letGo(); belongs(person, filepath.Join(m.opts.StateDir, "node.json")) }
		if err := Install(t.Context(), s.opts, m.runner); !errors.Is(err, ErrUntrustedDirectory) {
			t.Fatalf("Install = %v, want ErrUntrustedDirectory", err)
		}
		if len(s.calls) != 0 || ranLast(m.runner) != m.c.resume {
			t.Errorf("it was told %+v, and the last command was %q", s.calls, ranLast(m.runner))
		}
	})
}

// A caller that gives up by then ends nothing: the step has a time of its own,
// and what comes after it another.
func TestTheCallersStepHasATimeOfItsOwn(t *testing.T) {
	m := changesBack(t)
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	var gave, until time.Time
	give := m.opts.look.give
	m.opts.look.give = func(f *os.File, uid, gid int) error { gave = time.Now(); return give(f, uid, gid) }
	m.opts.BeforeStart = func(own context.Context, _ Starting) error {
		cancel()
		var bounded bool
		if until, bounded = own.Deadline(); own.Err() != nil || !bounded || time.Until(until) > finishTime || until.Before(gave.Add(finishTime)) {
			t.Errorf("its context: %v, until %v (%t)", own.Err(), until, bounded)
		}
		return nil
	}
	m.runner.given = func(ctx context.Context, line string) {
		if at, _ := ctx.Deadline(); line == m.c.start && !at.After(until) {
			t.Errorf("the start has until %v, want longer than the step's %v", at, until)
		}
	}
	must(t, Install(ctx, m.opts, m.runner))
	m.finished(t)
}

// A step that panics starts nothing, and the directory is let go.
func TestAStepThatPanicsStartsNothing(t *testing.T) {
	m := changes(t)
	m.opts.BeforeStart = func(context.Context, Starting) error { panic("the caller's") }
	func() {
		defer func() {
			if got := recover(); got != "the caller's" {
				t.Errorf("recovered %v, want the caller's panic", got)
			}
		}()
		Install(t.Context(), m.opts, m.runner)
	}()
	m.ran(t, m.c.stop, m.give)
	if !free(t, m.opts.StateDir) {
		t.Error("the directory is held still")
	}
}

// The name is looked at after the step, which may take a while: the service is
// not started on another directory.
func TestTheNameIsLookedAtAfterTheCallersStep(t *testing.T) {
	bothWays(t, "replaced", func(t *testing.T, changes func(*testing.T) *changing) {
		m := changes(t)
		e := elsewhere(t, m.opts.StateDir, false)
		m.opts.BeforeStart = func(context.Context, Starting) error { e.swap(t); return nil }
		err := Install(t.Context(), m.opts, m.runner)
		if !errors.Is(err, state.ErrReplaced) {
			t.Fatalf("Install = %v, want %v", err, state.ErrReplaced)
		}
		says(t, err, "io.6net.connector is left stopped")
		m.ran(t, m.c.stop, m.give, "systemctl daemon-reload")
	})
}
