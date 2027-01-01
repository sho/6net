package supervise

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/state"
)

// changing is a machine whose daemon runs as the service user, on a directory
// that is that account's with an identity and the engine's state in it, and
// root's install of an interface daemon that is about to be run on it. had is
// the unit that is there.
type changing struct {
	opts   Options
	runner *stepped
	c      commands
	unit   string
	had    string
	node   state.Node
	said   *strings.Builder
}

func changes(t *testing.T) *changing {
	t.Helper()
	opts, runner := served(t, "linux")
	m := &changing{runner: runner, c: commandsOf(t, opts), said: &strings.Builder{}}
	m.node = exchanged(t, opts.StateDir)
	must(t, os.MkdirAll(filepath.Join(opts.StateDir, state.TSNetDir, "certs"), 0o700))
	for _, name := range []string{"tailscaled.state", "certs/key"} {
		must(t, os.WriteFile(filepath.Join(opts.StateDir, state.TSNetDir, name), []byte("{}"), 0o600))
	}
	belongs(serviceUID, append(strings.Split(everything(t, opts.StateDir), "\n"), opts.StateDir)...)
	p, err := platformFor(opts.withDefaults())
	must(t, err)
	m.unit, m.had = p.unitPath, read(t, p.unitPath)
	opts.Interface, opts.BinaryPath, opts.Out = true, rootsBinary(t), m.said
	opts.Euid = func() int { return 0 }
	opts.CheckIngress = func(string) error { return nil }
	m.opts = opts
	return m
}

// stages has the install discard the identity for a fresh enrollment.
func (m *changing) stages(t *testing.T) {
	m.opts.LookupEnv, m.opts.ReplaceIdentity = environment(minted(t)), true
}

// notRoots is the first thing of this program's that is not root's.
func (m *changing) notRoots(t *testing.T) string {
	t.Helper()
	dir, err := os.Open(m.opts.StateDir)
	must(t, err)
	defer dir.Close()
	at, _, err := state.NotRoots(dir, m.opts.look.owner)
	must(t, err)
	return at
}

// asItWas fails unless the directory is the service user's and the unit the one
// that was there.
func (m *changing) asItWas(t *testing.T) {
	t.Helper()
	if got := whose(t, m.opts, m.opts.StateDir); got != serviceUID {
		t.Errorf("the state directory is uid %d's, want the service user's", got)
	}
	if got := read(t, m.unit); got != m.had {
		t.Errorf("the unit was written:\n%s", got)
	}
}

// finished fails unless everything is root's and the unit is this install's.
func (m *changing) finished(t *testing.T) {
	t.Helper()
	if at := m.notRoots(t); at != "" {
		t.Errorf("%s is not root's", at)
	}
	want, err := RenderSystemd(unitOf(m.opts))
	must(t, err)
	if got := read(t, m.unit); got != want {
		t.Errorf("unit =\n%s\nwant\n%s", got, want)
	}
}

// An install that gives root what was the service user's does it with the
// daemon stopped and the directory held, and writes the unit after: until the
// directory is root's, the service is what it was. It is so with an enrollment
// to stage and with none, and where only something in the directory is the
// service user's.
func TestTheDaemonIsStoppedBeforeItsDirectoryIsGivenToRoot(t *testing.T) {
	for name, c := range map[string]struct {
		staged bool
		roots  bool
	}{
		"with nothing to stage":             {},
		"with an enrollment":                {staged: true},
		"and only what is in it is not":     {roots: true},
		"and only that, with an enrollment": {roots: true, staged: true},
	} {
		t.Run(name, func(t *testing.T) {
			m := changes(t)
			if c.staged {
				m.stages(t)
			}
			if c.roots {
				belongs(0, strings.Split(everything(t, m.opts.StateDir), "\n")...)
				belongs(0, m.opts.StateDir)
				belongs(serviceUID, filepath.Join(m.opts.StateDir, state.TSNetDir, "certs/key"))
			}
			first := m.notRoots(t)
			m.runner.before = func(line string) error {
				unwritten, held := read(t, m.unit) == m.had, !free(t, m.opts.StateDir)
				switch line {
				case m.c.stop, "give root " + m.opts.StateDir:
					if at := m.notRoots(t); at != first || !unwritten || !held {
						t.Errorf("at %q: not root's: %q, want %q; the unit is as it was: %t; the directory is held: %t", line, at, first, unwritten, held)
					}
				case "systemctl daemon-reload":
					if at := m.notRoots(t); at != "" || unwritten || !held {
						t.Errorf("at %q: not root's: %q; the unit is as it was: %t; the directory is held: %t", line, at, unwritten, held)
					}
				case m.c.start:
					if held {
						t.Errorf("at %q the directory is held", line)
					}
				}
				return nil
			}
			if err := Install(t.Context(), m.opts, m.runner); err != nil {
				t.Fatalf("Install: %v", err)
			}
			m.runner.wants(t, m.c.stop, "give root "+m.opts.StateDir, "systemctl daemon-reload", m.c.start)
			m.finished(t)
			if c.staged {
				if _, err := os.Lstat(filepath.Join(m.opts.StateDir, "enrollment.json")); err != nil {
					t.Errorf("the enrollment is not staged: %v", err)
				}
			} else {
				whole(t, m.opts.StateDir, m.node)
			}
			for _, want := range []string{"gave " + m.opts.StateDir + " to root, with no daemon running on it\n", "wrote " + m.unit + "\n", "stopped io.6net.connector before "} {
				if !strings.Contains(m.said.String(), want) {
					t.Errorf("the summary does not say %q:\n%s", want, m.said)
				}
			}
			if strings.Contains(m.said.String(), "enrollment") != c.staged {
				t.Errorf("the summary speaks of an enrollment, or does not:\n%s", m.said)
			}

			// The next one finds root's directory: it stops nothing.
			m.opts.LookupEnv, m.opts.ReplaceIdentity = environment(nil), false
			if !c.staged {
				m.runner.calls, m.runner.before = nil, nil
				must(t, Install(t.Context(), m.opts, m.runner))
				m.runner.wants(t, "give root "+m.opts.StateDir, "systemctl daemon-reload", m.c.start)
			}
		})
	}
}

// What is not this program's in the directory, and the log directory, make no
// change of it: the daemon is not stopped for them.
func TestAnotherProgramsFilesAreNoReasonToStopTheDaemon(t *testing.T) {
	m := changes(t)
	belongs(0, strings.Split(everything(t, m.opts.StateDir), "\n")...)
	belongs(0, m.opts.StateDir)
	other := filepath.Join(m.opts.StateDir, "other")
	must(t, os.WriteFile(other, nil, 0o600))
	must(t, os.MkdirAll(m.opts.LogDir, 0o755))
	belongs(serviceUID, other, m.opts.LogDir)
	must(t, Install(t.Context(), m.opts, m.runner))
	if wasRun(m.runner, m.c.stop) {
		t.Errorf("the service was stopped: %q", m.runner.argv())
	}
	m.finished(t)
}

// Nor is what this program owns in it and the daemon does not open: the
// command's login, and a file that was not finished. Root is given them by the
// install all the same.
func TestALoginIsNoReasonToStopTheDaemon(t *testing.T) {
	m := changes(t)
	belongs(0, append(strings.Split(everything(t, m.opts.StateDir), "\n"), m.opts.StateDir)...)
	login := filepath.Join(m.opts.StateDir, state.LoginDir)
	must(t, os.Mkdir(login, 0o700))
	theirs := []string{login, filepath.Join(login, "auth.json"), filepath.Join(m.opts.StateDir, unfinished)}
	for _, name := range theirs[1:] {
		must(t, os.WriteFile(name, nil, 0o600))
	}
	belongs(serviceUID, theirs...)
	must(t, Install(t.Context(), m.opts, m.runner))
	if wasRun(m.runner, m.c.stop) {
		t.Errorf("the service was stopped: %q", m.runner.argv())
	}
	m.finished(t)
	for _, name := range theirs {
		if got := whose(t, m.opts, name); got != 0 {
			t.Errorf("%s is uid %d's, want root's", name, got)
		}
	}
}

// Whether an install changes the daemon's account goes by whose the files are,
// and not by what is recorded of how the daemon ran (mode.json), or by whether
// there is a unit.
func TestWhoseTheFilesAreSaysWhetherTheDaemonsAccountChanges(t *testing.T) {
	for name, c := range map[string]struct{ users, unit, recorded bool }{
		"root's files, no record, a unit":         {unit: true},
		"root's files, no record, no unit":        {},
		"root's files, a record, no unit":         {recorded: true},
		"the service user's, no record, a unit":   {users: true, unit: true},
		"the service user's, no record, no unit":  {users: true},
		"the service user's, a record, no unit":   {users: true, recorded: true},
		"the service user's, a record and a unit": {users: true, unit: true, recorded: true},
	} {
		t.Run(name, func(t *testing.T) {
			m := changes(t)
			if c.recorded {
				// The record of an interface daemon, whoever's the files are.
				must(t, (&state.Store{Dir: m.opts.StateDir}).SaveMode(state.Mode{Interface: "6net0", NodeID: m.node.NodeID, At: now}))
			} else if _, err := os.Lstat(filepath.Join(m.opts.StateDir, "mode.json")); !errors.Is(err, os.ErrNotExist) {
				t.Fatalf("mode.json: %v: the test set up something else", err)
			}
			uid := uint32(0)
			if c.users {
				uid = serviceUID
			}
			belongs(uid, append(strings.Split(everything(t, m.opts.StateDir), "\n"), m.opts.StateDir)...)
			if !c.unit {
				m.runner.letGo()
				must(t, os.Remove(m.unit))
				asked := 0
				m.opts.Show = saysRunning("inactive", "0", &asked)
			}
			must(t, Install(t.Context(), m.opts, m.runner))
			m.finished(t)
			whole(t, m.opts.StateDir, m.node)
			if got := strings.Contains(m.said.String(), "gave "+m.opts.StateDir+" to root, with no daemon running on it"); got != c.users {
				t.Errorf("that the directory changed hands was said: %t, want %t:\n%s", got, c.users, m.said)
			}
			if got := wasRun(m.runner, m.c.stop); got != (c.users && c.unit) {
				t.Errorf("the service was stopped: %t, want %t", got, c.users && c.unit)
			}
		})
	}
}

// Another program's names in the directory are no reason to refuse, whoever's
// they are and whatever they are.
func TestAnotherProgramsNamesAreNoReasonToRefuseAChange(t *testing.T) {
	for name, uid := range map[string]uint32{"root's": 0, "the service user's": serviceUID, "a third account's": person} {
		t.Run(name, func(t *testing.T) {
			m := changes(t)
			in := func(name string) string { return filepath.Join(m.opts.StateDir, name) }
			must(t, os.MkdirAll(in("jobs/42"), 0o777))
			must(t, os.MkdirAll(in("sessions"), 0o700))
			files := []string{"machine.json", "machine.json.previous", "runner.json", "serve.lock", "jobs/42/spec.json", "sessions/one"}
			for _, name := range files {
				must(t, os.WriteFile(in(name), []byte("not for this program to read"), 0o666))
			}
			must(t, os.Link(in("runner.json"), filepath.Join(filepath.Dir(m.opts.StateDir), "second")))
			must(t, os.Symlink(t.TempDir(), in("sessions/link")))
			for _, name := range append(files, "jobs", "jobs/42", "sessions", "sessions/link") {
				belongs(uid, in(name))
			}
			must(t, Install(t.Context(), m.opts, m.runner))
			m.finished(t)
			for _, name := range files {
				if got := read(t, in(name)); got != "not for this program to read" {
					t.Errorf("%s holds %q", name, got)
				}
			}
			for _, name := range append(files, "jobs", "jobs/42", "sessions", "sessions/link") {
				if got := whose(t, m.opts, in(name)); got != uid {
					t.Errorf("%s is uid %d's, want it left uid %d's", name, got, uid)
				}
				if strings.Contains(m.said.String(), in(name)) {
					t.Errorf("it spoke of %s:\n%s", name, m.said)
				}
			}
		})
	}
}

// Up to where root has taken the directory and looked at it again, a refusal
// leaves the directory the service user's and the unit unwritten, and starts
// the service that was stopped.
func TestAChangeThatIsRefusedStartsTheServiceByTheUnitItHad(t *testing.T) {
	broken := errors.New("it did not work")
	for name, c := range map[string]struct {
		how    func(t *testing.T, m *changing, cancel func())
		staged bool
		want   error
		says   string
	}{
		"called off as the daemon stops": {want: context.Canceled, how: func(_ *testing.T, m *changing, cancel func()) {
			m.runner.before = func(line string) error {
				if line == m.c.stop {
					cancel()
				}
				return nil
			}
		}},
		"the stop fails": {want: broken, says: "was told to start again, in case the stop had ended its daemon", how: func(_ *testing.T, m *changing, _ func()) {
			m.runner.before = func(line string) error {
				if line == m.c.stop {
					return broken
				}
				return nil
			}
		}},
		"another program holds the directory": {want: state.ErrBusy, says: "was told to start again", how: func(t *testing.T, m *changing, _ func()) {
			letGo := m.runner.letGo
			m.runner.letGo = func() { letGo(); heldAsADaemonHolds(t, m.opts.StateDir) }
		}},
		"a third account's file, once the daemon is stopped": {want: ErrUntrustedDirectory, how: func(_ *testing.T, m *changing, _ func()) {
			letGo := m.runner.letGo
			m.runner.letGo = func() { letGo(); belongs(person, filepath.Join(m.opts.StateDir, "node.json")) }
		}},
		"a second name, as root takes it": {want: ErrUntrustedDirectory, how: func(t *testing.T, m *changing, _ func()) {
			m.opts.handing = func(context.Context, Runner, string, string) error {
				must(t, os.Link(filepath.Join(m.opts.StateDir, "node.json"), filepath.Join(filepath.Dir(m.opts.StateDir), "second")))
				return nil
			}
		}},
		"the directory cannot be given": {want: unix.EPERM, how: func(_ *testing.T, m *changing, _ func()) {
			m.opts.look.give = func(f *os.File, _, _ int) error {
				return &os.PathError{Op: "chown", Path: f.Name(), Err: unix.EPERM}
			}
		}},
		"the enrollment cannot be staged": {staged: true, says: "was started again by the unit it had.", how: func(t *testing.T, m *changing, _ func()) {
			m.opts.ReplaceIdentity = false
			must(t, os.Remove(filepath.Join(m.opts.StateDir, "node.json")))
			beforeStaging = func() {
				must(t, os.MkdirAll(filepath.Join(m.opts.StateDir, "enrollment.json", "in the way"), 0o700))
			}
			t.Cleanup(func() { beforeStaging = nil })
		}},
	} {
		t.Run(name, func(t *testing.T) {
			m := changes(t)
			if c.staged {
				m.stages(t)
			}
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			c.how(t, m, cancel)
			err := Install(ctx, m.opts, m.runner)
			if err == nil || c.want != nil && !errors.Is(err, c.want) {
				t.Fatalf("Install = %v, want %v", err, c.want)
			}
			if c.says == "" {
				c.says = "io.6net.connector, which this install had stopped, was started again by the unit it had."
			}
			says(t, err, c.says)
			if strings.Contains(err.Error(), "the unit at") {
				t.Errorf("it says that a unit was written: %v", err)
			}
			m.asItWas(t)
			if got := ranLast(m.runner); got != m.c.resume {
				t.Errorf("the last command was %q, want %q", got, m.c.resume)
			}
			if wasRun(m.runner, "systemctl daemon-reload") {
				t.Errorf("systemd was told to read a unit that was not written: %q", m.runner.argv())
			}
		})
	}
}

// A service that was not running is not started by an install that is refused.
func TestAChangeThatIsRefusedStartsNothingThatWasNotRunning(t *testing.T) {
	m := changes(t)
	asked := 0
	m.runner.letGo()
	m.opts.Show = saysRunning("inactive", "0", &asked)
	m.opts.look.give = func(*os.File, int, int) error { return unix.EIO }
	err := Install(t.Context(), m.opts, m.runner)
	if !errors.Is(err, unix.EIO) {
		t.Fatalf("Install = %v, want EIO", err)
	}
	says(t, err, "io.6net.connector was not running, and was not started.")
	m.asItWas(t)
	m.runner.wants(t, "give root "+m.opts.StateDir)
}

// What the directory's lock answers is asked before anything is written or
// stopped: a file system that takes none, and a program that holds the
// directory while the service does not run.
func TestAChangeAsksForTheLockBeforeItStopsTheDaemon(t *testing.T) {
	for name, c := range map[string]struct {
		how  func(*testing.T, *changing)
		want error
	}{
		"no locks": {want: state.ErrNoLocks, how: func(t *testing.T, _ *changing) {
			t.Cleanup(state.Answering(unix.ENOLCK))
		}},
		"held, and not by the service": {want: state.ErrBusy, how: func(_ *testing.T, m *changing) {
			asked := 0
			m.opts.Show = saysRunning("inactive", "0", &asked)
		}},
	} {
		t.Run(name, func(t *testing.T) {
			m := changes(t)
			c.how(t, m)
			if err := Install(t.Context(), m.opts, m.runner); !errors.Is(err, c.want) {
				t.Fatalf("Install = %v, want %v", err, c.want)
			}
			m.asItWas(t)
			if _, err := os.Lstat(m.opts.LogDir); len(m.runner.calls) != 0 || !errors.Is(err, os.ErrNotExist) {
				t.Errorf("ran %q; the log directory: %v, want nothing done", m.runner.argv(), err)
			}
		})
	}
}

// Where the name leads to another directory once root has the one that is held,
// the service is not started, and the unit is not written.
func TestAServiceIsNotStartedOnAnotherDirectoryThanRootTook(t *testing.T) {
	m := changes(t)
	e := elsewhere(t, m.opts.StateDir, false)
	m.opts.handing = func(context.Context, Runner, string, string) error { e.swap(t); return nil }
	err := Install(t.Context(), m.opts, m.runner)
	if !e.done || !errors.Is(err, state.ErrReplaced) {
		t.Fatalf("Install = %v (name changed: %t), want %v", err, e.done, state.ErrReplaced)
	}
	says(t, err, "io.6net.connector is left stopped", "Run install again once "+m.opts.StateDir+" is the state directory itself")
	if got := read(t, m.unit); got != m.had {
		t.Errorf("the unit was written:\n%s", got)
	}
	m.runner.wants(t, m.c.stop)
}

// A directory that stays root's is one the daemon the unit runs cannot open:
// the service is not started on it.
func TestAServiceIsNotStartedOnADirectoryThatCouldNotBeGivenBack(t *testing.T) {
	m := changes(t)
	give := m.opts.look.give
	m.opts.look.give = func(f *os.File, uid, gid int) error {
		if uid != 0 {
			return &os.PathError{Op: "chown", Path: f.Name(), Err: unix.EIO}
		}
		return give(f, uid, gid)
	}
	m.opts.handing = func(context.Context, Runner, string, string) error {
		return os.Link(filepath.Join(m.opts.StateDir, "node.json"), filepath.Join(filepath.Dir(m.opts.StateDir), "second"))
	}
	err := Install(t.Context(), m.opts, m.runner)
	if !errors.Is(err, ErrUntrustedDirectory) || !errors.Is(err, unix.EIO) {
		t.Fatalf("Install = %v, want ErrUntrustedDirectory and EIO", err)
	}
	says(t, err, "could not be given back", "io.6net.connector is left stopped")
	m.runner.wants(t, m.c.stop)
}

// From where root is given what is in the directory on, a failure leaves the
// service stopped and says to run install again, which goes on from there.
func TestAChangeThatFailsPartWayIsFinishedByTheNextInstall(t *testing.T) {
	broken := errors.New("it did not work")
	fails := func(at string) func(*testing.T, *changing) func() {
		return func(_ *testing.T, m *changing) func() {
			m.runner.before = func(line string) error {
				if line == at {
					return broken
				}
				return nil
			}
			return func() { m.runner.before = nil }
		}
	}
	for name, how := range map[string]func(*testing.T, *changing) (mend func()){
		"something in it cannot be given": func(t *testing.T, m *changing) func() {
			login := filepath.Join(m.opts.StateDir, state.LoginDir)
			must(t, os.Mkdir(login, 0o700))
			belongs(serviceUID, login)
			give := m.opts.look.give
			m.opts.look.give = func(f *os.File, uid, gid int) error {
				if f.Name() == login {
					return broken
				}
				return give(f, uid, gid)
			}
			return func() { m.opts.look.give = give }
		},
		"the unit cannot be written": func(t *testing.T, m *changing) func() {
			if os.Geteuid() == 0 {
				t.Skip("root writes wherever it likes")
			}
			must(t, os.Chmod(filepath.Dir(m.unit), 0o500))
			return func() { must(t, os.Chmod(filepath.Dir(m.unit), 0o755)) }
		},
		"systemd does not read it": fails("systemctl daemon-reload"),
		"the start fails":          fails("systemctl enable --now 6net-connector"),
	} {
		for _, staged := range []bool{false, true} {
			t.Run(name+map[bool]string{true: ", with an enrollment"}[staged], func(t *testing.T) {
				m := changes(t)
				if staged {
					m.stages(t)
				}
				mend := how(t, m)
				err := Install(t.Context(), m.opts, m.runner)
				if !errors.Is(err, broken) && !errors.Is(err, os.ErrPermission) {
					t.Fatalf("Install = %v, want %v", err, broken)
				}
				if !strings.Contains(strings.ToLower(err.Error()), "run install again") && !strings.Contains(err.Error(), "install that is run again") {
					t.Errorf("it does not say what to do: %v", err)
				}
				if wasRun(m.runner, m.c.resume) {
					t.Errorf("the service was started again: %q", m.runner.argv())
				}
				mend()
				asked := 0
				m.opts.Show = saysRunning("inactive", "0", &asked)
				m.opts.LookupEnv, m.opts.ReplaceIdentity = environment(nil), false
				m.opts.SourceStateDir = m.opts.StateDir
				if err := Install(t.Context(), m.opts, m.runner); err != nil {
					t.Fatalf("the next install: %v", err)
				}
				m.finished(t)
				if got := ranLast(m.runner); got != m.c.start && got != "systemctl restart 6net-connector" {
					t.Errorf("the last command was %q, and starts nothing", got)
				}
			})
		}
	}
}

// What an install with nothing to stage goes on over, it goes on over as it
// gives root the directory: a unit this program did not write, and a daemon
// that runs on another directory than its unit names.
func TestAChangeIsNotRefusedForWhatTheUnitSays(t *testing.T) {
	for name, how := range map[string]func(*testing.T, *changing){
		"a unit that names no directory": func(t *testing.T, m *changing) {
			must(t, os.WriteFile(m.unit, []byte("[Service]\nExecStart=/usr/bin/other\n"), 0o644))
		},
		"a daemon on another directory": func(t *testing.T, m *changing) {
			m.runner.letGo()
			other, info := otherDirectory(t)
			m.opts.Holds = func() []state.HeldDirectory {
				return []state.HeldDirectory{{PID: daemonPID, Path: other, Info: info}}
			}
		},
	} {
		t.Run(name, func(t *testing.T) {
			m := changes(t)
			how(t, m)
			must(t, Install(t.Context(), m.opts, m.runner))
			m.finished(t)
			m.runner.wants(t, m.c.stop, "give root "+m.opts.StateDir, "systemctl daemon-reload", m.c.start)
		})
	}
}

// PrepareDirectories stops no daemon, so it leaves the directory an install is
// to give to root, and says so. It makes the log directory all the same.
func TestPrepareDirectoriesLeavesAChangeToTheInstall(t *testing.T) {
	for name, c := range map[string]struct {
		roots bool
		whose string
	}{
		"the directory":   {whose: "it is the 6net account's"},
		"something in it": {roots: true, whose: "what is in it is in part the 6net account's"},
	} {
		t.Run(name, func(t *testing.T) {
			m := changes(t)
			if c.roots {
				belongs(0, m.opts.StateDir)
			}
			names := gives(t, &m.opts)
			must(t, PrepareDirectories(t.Context(), m.opts, m.runner))
			if want := "left " + m.opts.StateDir + " to the install: " + c.whose + ", and is given to root with the daemon stopped\n"; m.said.String() != want {
				t.Errorf("it said %q, want %q", m.said, want)
			}
			if len(*names) != 0 || len(m.runner.calls) != 0 {
				t.Errorf("gave %q and ran %q", *names, m.runner.argv())
			}
			if info, err := os.Stat(m.opts.LogDir); err != nil || !info.IsDir() {
				t.Errorf("the log directory: %v, %v", info, err)
			}
		})
	}
}

// Once the identity is being discarded, nothing starts the daemon that had it:
// not where the discard stops part of the way, and not where the enrollment that
// was to take its place cannot be staged.
func TestAChangeStartsNothingOnceTheIdentityIsBeingDiscarded(t *testing.T) {
	for name, how := range map[string]func(t *testing.T, m *changing){
		"part of it cannot be discarded": func(t *testing.T, m *changing) {
			// The engine's directory goes before it.
			beforeDiscard = func() {
				must(t, os.MkdirAll(filepath.Join(m.opts.StateDir, "claims.json", "in the way"), 0o700))
			}
			t.Cleanup(func() { beforeDiscard = nil })
		},
		"the enrollment cannot be staged": func(t *testing.T, m *changing) {
			beforeStaging = func() {
				must(t, os.MkdirAll(filepath.Join(m.opts.StateDir, "enrollment.json", "in the way"), 0o700))
			}
			t.Cleanup(func() { beforeStaging = nil })
		},
	} {
		t.Run(name, func(t *testing.T) {
			m := changes(t)
			m.stages(t)
			how(t, m)
			err := Install(t.Context(), m.opts, m.runner)
			if err == nil {
				t.Fatal("Install passed: the test set up something else")
			}
			says(t, err, "io.6net.connector is left stopped")
			if got := m.runner.argv(); wasRun(m.runner, m.c.resume) || wasRun(m.runner, m.c.start) {
				t.Errorf("the service was started: %q", got)
			}
			if got := read(t, m.unit); got != m.had {
				t.Errorf("the unit was written:\n%s", got)
			}
		})
	}
}
