package supervise

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"runtime"
	"slices"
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
	// from and to are the uids of the account the directory comes from and of
	// the one it goes to. account is the second as the install says it, and give
	// the line that says it is about to be given to it.
	from, to      uint32
	account, give string
}

func changes(t *testing.T) *changing {
	t.Helper()
	opts, runner := served(t, "linux")
	m := &changing{runner: runner, c: commandsOf(t, opts), said: &strings.Builder{}}
	m.node = exchanged(t, opts.StateDir)
	must(t, os.MkdirAll(filepath.Join(opts.StateDir, state.TSNetDir, "certs"), 0o700))
	must(t, os.WriteFile(filepath.Join(opts.StateDir, state.TSNetDir, "certs/key"), []byte("{}"), 0o600))
	must(t, os.WriteFile(filepath.Join(opts.StateDir, state.TSNetDir, "tailscaled.state"), engineState(t), 0o600))
	// An install to root keeps no revision, so that the node is the same after.
	m.node.LastRevision, opts.ExpectHeadURL = state.NoRevision, m.node.HeadURL
	must(t, (&state.Store{Dir: opts.StateDir}).SaveNode(m.node))
	belongs(serviceUID, append(strings.Split(everything(t, opts.StateDir), "\n"), opts.StateDir)...)
	p, err := platformFor(opts.withDefaults())
	must(t, err)
	m.unit, m.had = p.unitPath, read(t, p.unitPath)
	opts.Interface, opts.BinaryPath, opts.Out = true, rootsBinary(t), m.said
	opts.Euid = func() int { return 0 }
	opts.CheckIngress = func(string) error { return nil }
	m.opts = opts
	m.from, m.give, m.account = serviceUID, "give root "+opts.StateDir, "root"
	return m
}

// rootsUnit has the unit that is installed be one that runs the daemon as root.
func (m *changing) rootsUnit(t *testing.T) {
	t.Helper()
	writeUnit(t, m.opts, unitOf(m.opts))
	m.opts.Process = startedWith(unitOf(m.opts).args()...)
}

// changesBack is the other way about: a service whose daemon runs as root, with
// an identity, and an install that runs it as the service user.
func changesBack(t *testing.T) *changing {
	t.Helper()
	m := changes(t)
	belongs(0, append(strings.Split(everything(t, m.opts.StateDir), "\n"), m.opts.StateDir)...)
	m.rootsUnit(t)
	m.had, m.from, m.to, m.opts.Interface = read(t, m.unit), 0, serviceUID, false
	m.give, m.account = "give 6net "+m.opts.StateDir, "the 6net account"
	return m
}

// bothWays runs f for an install that gives the directory to root, and for one
// that gives it to the service user.
func bothWays(t *testing.T, name string, f func(t *testing.T, changes func(*testing.T) *changing)) {
	t.Helper()
	t.Run(name+", to root", func(t *testing.T) { f(t, changes) })
	t.Run(name+", to the service user", func(t *testing.T) { f(t, changesBack) })
}

// ran fails unless these are the commands that were run, and before them what
// asks for the service user where the daemon is to run as that account.
func (m *changing) ran(t *testing.T, want ...string) {
	t.Helper()
	if m.to != 0 {
		want = append([]string{"getent passwd 6net"}, want...)
	}
	m.runner.wants(t, want...)
}

// notGiven is the first thing the daemon opens that is not yet the account's it
// is to run as.
func (m *changing) notGiven(t *testing.T) string { return m.firstNot(t, m.to) }

func (m *changing) firstNot(t *testing.T, uid uint32) string {
	t.Helper()
	dir, err := os.Open(m.opts.StateDir)
	must(t, err)
	defer dir.Close()
	at, err := state.FirstOpened(dir, append(state.Names(), state.TSNetDir), func(path string, st *unix.Stat_t) (bool, error) {
		return m.opts.looks().owner(path, st.Uid) != uid, nil
	})
	must(t, err)
	return at
}

// stages has the install discard the identity for a fresh enrollment.
func (m *changing) stages(t *testing.T) {
	m.opts.LookupEnv, m.opts.ReplaceIdentity = environment(minted(t)), true
}

// asItWas fails unless the directory is whose it was and the unit the one that
// was there.
func (m *changing) asItWas(t *testing.T) {
	t.Helper()
	if got := whose(t, m.opts, m.opts.StateDir); got != m.from {
		t.Errorf("the state directory is uid %d's, want uid %d's", got, m.from)
	}
	if got := read(t, m.unit); got != m.had {
		t.Errorf("the unit was written:\n%s", got)
	}
}

// finished fails unless everything is the account's the daemon is to run as, and
// the unit is this install's.
func (m *changing) finished(t *testing.T) {
	t.Helper()
	if at := m.notGiven(t); at != "" {
		t.Errorf("%s is not %s's", at, m.account)
	}
	want, err := RenderSystemd(unitOf(m.opts))
	must(t, err)
	if got := read(t, m.unit); got != want {
		t.Errorf("unit =\n%s\nwant\n%s", got, want)
	}
}

// An install that gives the directory from one account to the other does it with
// the daemon stopped and the directory held, and writes the unit after: until all
// of it is given, the service is what it was. It is so with an enrollment to
// stage and with none, and where only something in the directory is given.
func TestTheDaemonIsStoppedBeforeItsDirectoryIsGiven(t *testing.T) {
	for name, c := range map[string]struct {
		staged bool
		partly bool
	}{
		"with nothing to stage":       {},
		"with an enrollment":          {staged: true},
		"only in part":                {partly: true},
		"in part, with an enrollment": {partly: true, staged: true},
	} {
		bothWays(t, name, func(t *testing.T, changes func(*testing.T) *changing) {
			m := changes(t)
			if c.staged {
				m.stages(t)
			}
			if c.partly {
				belongs(m.to, append(strings.Split(everything(t, m.opts.StateDir), "\n"), m.opts.StateDir)...)
				belongs(m.from, filepath.Join(m.opts.StateDir, state.TSNetDir, "certs/key"))
			}
			m.runner.before = func(line string) error {
				unwritten, held := read(t, m.unit) == m.had, !free(t, m.opts.StateDir)
				switch line {
				case m.c.stop, m.give:
					if at := m.notGiven(t); at == "" || !unwritten || !held {
						t.Errorf("at %q: not given: %q; the unit is as it was: %t; the directory is held: %t", line, at, unwritten, held)
					}
				case "systemctl daemon-reload":
					if at := m.notGiven(t); at != "" || unwritten || !held {
						t.Errorf("at %q: not given: %q; the unit is as it was: %t; the directory is held: %t", line, at, unwritten, held)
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
			m.ran(t, m.c.stop, m.give, "systemctl daemon-reload", m.c.start)
			m.finished(t)
			if c.staged {
				if _, err := os.Lstat(filepath.Join(m.opts.StateDir, "enrollment.json")); err != nil {
					t.Errorf("the enrollment is not staged: %v", err)
				}
			} else {
				whole(t, m.opts.StateDir, m.node)
			}
			for _, want := range []string{"gave " + m.opts.StateDir + " to " + m.account + ", with no daemon running on it\n", "wrote " + m.unit + "\n", "stopped io.6net.connector before "} {
				if !strings.Contains(m.said.String(), want) {
					t.Errorf("the summary does not say %q:\n%s", want, m.said)
				}
			}
			if strings.Contains(m.said.String(), "enrollment") != c.staged {
				t.Errorf("the summary speaks of an enrollment, or does not:\n%s", m.said)
			}

			// The next one finds the directory given, and the daemon started as the unit
			// says: it stops nothing.
			m.opts.Process = startedWith(unitOf(m.opts).args()...)
			m.opts.LookupEnv, m.opts.ReplaceIdentity = environment(nil), false
			if !c.staged {
				m.runner.calls, m.runner.before = nil, nil
				must(t, Install(t.Context(), m.opts, m.runner))
				m.ran(t, m.give, "systemctl daemon-reload", m.c.start)
			}
		})
	}
}

// To the service user the directory goes after what is in it, so that account
// can change nothing there before, and the lock file after the directory: one of
// that account's in root's directory is one no install takes.
func TestTheDirectoryGoesToTheServiceUserAfterWhatIsInIt(t *testing.T) {
	m := changesBack(t)
	names := gives(t, &m.opts)
	must(t, Install(t.Context(), m.opts, m.runner))
	if n := len(*names); n < 5 || !slices.Equal((*names)[n-2:], []string{".", state.LockFile}) || slices.Index(*names, state.LockFile) != n-1 {
		t.Errorf("it gave %q, want the directory and then the lock file last, and once", *names)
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
	m.rootsUnit(t)
	must(t, Install(t.Context(), m.opts, m.runner))
	if wasRun(m.runner, m.c.stop) {
		t.Errorf("the service was stopped: %q", m.runner.argv())
	}
	m.finished(t)
}

// Nor is what this program owns in it and the daemon does not open: the
// command's login, and a file that was not finished. The install removes them all
// the same: a login of the service user's is not root's to act as.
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
	m.rootsUnit(t)
	must(t, Install(t.Context(), m.opts, m.runner))
	if wasRun(m.runner, m.c.stop) {
		t.Errorf("the service was stopped: %q", m.runner.argv())
	}
	m.finished(t)
	for _, name := range theirs {
		if _, err := os.Lstat(name); !errors.Is(err, os.ErrNotExist) {
			t.Errorf("%s: %v, want it removed", name, err)
		}
	}
	if want := "removed the login in " + login + ", which was the 6net account's: log in again as root\n"; strings.Count(m.said.String(), want) != 1 {
		t.Errorf("it said\n%s\nwant once\n%s", m.said, want)
	}
}

// Whether an install gives the directory goes by whose the files are, and not by
// what is recorded of how the daemon ran (mode.json), or by whether there is a
// unit. Where they are all root's the unit says whose daemon is stopped first.
func TestWhoseTheFilesAreSaysWhetherTheDaemonsAccountChanges(t *testing.T) {
	for name, c := range map[string]struct{ users, unit, roots, recorded bool }{
		"root's files, no record, a unit":         {unit: true},
		"root's files, no record, root's unit":    {unit: true, roots: true},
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
			if c.roots {
				m.rootsUnit(t)
			}
			must(t, Install(t.Context(), m.opts, m.runner))
			m.finished(t)
			whole(t, m.opts.StateDir, m.node)
			if got := strings.Contains(m.said.String(), "gave "+m.opts.StateDir+" to root, with no daemon running on it"); got != c.users {
				t.Errorf("that the directory changed hands was said: %t, want %t:\n%s", got, c.users, m.said)
			}
			if got := wasRun(m.runner, m.c.stop); got != (c.unit && !c.roots) {
				t.Errorf("the service was stopped: %t, want %t", got, c.unit && !c.roots)
			}
		})
	}
}

// enrollmentsIn is every file in dir that holds an enrollment, by its name or by
// the one it has until it is whole.
func enrollmentsIn(t *testing.T, dir string) []string {
	t.Helper()
	entries, err := os.ReadDir(dir)
	must(t, err)
	var names []string
	for _, entry := range entries {
		if strings.Contains(entry.Name(), "enrollment.json") {
			names = append(names, entry.Name())
		}
	}
	return names
}

// An enrollment that goes to the service user with the directory has the name a
// daemon looks for only once the directory is that account's. Until then root's
// old daemon, which a boot may start, finds no identity and no enrollment. An
// install that ends before has staged nothing and has left what was on offer, so
// the same one goes on, and leaves one file.
func TestAnEnrollmentIsStagedOnceTheDirectoryIsTheServiceUsers(t *testing.T) {
	broken := errors.New("it did not work")
	for name, killed := range map[string]bool{"fails": false, "is killed": true} {
		t.Run(name, func(t *testing.T) {
			m := changesBack(t)
			m.opts.ReplaceIdentity = true
			source := &state.Store{Dir: m.opts.SourceStateDir}
			must(t, source.SaveEnrollment(mintedEnrollment()))
			nothingToJoinOn := func(when string) {
				t.Helper()
				daemons := &state.Store{Dir: m.opts.StateDir}
				_, node := daemons.LoadNode()
				_, enrollment := daemons.LoadEnrollment()
				if !state.IsNotEnrolled(node) || !state.IsNoEnrollment(enrollment) {
					t.Errorf("%s: an identity: %v; an enrollment: %v; want neither", when, node, enrollment)
				}
				if _, err := source.LoadEnrollment(); err != nil {
					t.Errorf("%s: what was on offer: %v", when, err)
				}
			}

			give, gave, mended := m.opts.look.give, 0, false
			m.opts.look.give = func(f *os.File, uid, gid int) error {
				if !strings.HasPrefix(f.Name(), m.opts.StateDir) {
					return give(f, uid, gid)
				}
				if !mended {
					nothingToJoinOn("before " + f.Name() + " is given")
				}
				gave++
				err := give(f, uid, gid)
				// The lock file is the last of it, and the directory is given.
				if mended || filepath.Base(f.Name()) != state.LockFile || err != nil {
					return err
				}
				if got := whose(t, m.opts, m.opts.StateDir); got != serviceUID {
					t.Errorf("the directory is uid %d's by then, want the service user's", got)
				}
				if killed {
					runtime.Goexit()
				}
				return broken
			}
			ended := make(chan error, 1)
			go func() {
				defer close(ended)
				ended <- Install(t.Context(), m.opts, m.runner)
			}()
			err := <-ended
			if gave == 0 {
				t.Fatal("nothing was given")
			}
			nothingToJoinOn("after an install that " + name)
			if got := read(t, m.unit); got != m.had || !free(t, m.opts.StateDir) {
				t.Errorf("the unit was written, or the directory is held: %s", got)
			}
			if killed {
				// What a program leaves that does not get to clear it up.
				must(t, os.WriteFile(filepath.Join(m.opts.StateDir, ".enrollment.json.77"), []byte("{}"), 0o600))
				belongs(serviceUID, filepath.Join(m.opts.StateDir, ".enrollment.json.77"))
			} else {
				if !errors.Is(err, broken) {
					t.Fatalf("Install = %v, want %v", err, broken)
				}
				says(t, err, "The enrollment is not staged in "+m.opts.StateDir, "io.6net.connector is left stopped",
					"The enrollment is still where it came from, "+m.opts.SourceStateDir, "run the same command again before then")
				if got := enrollmentsIn(t, m.opts.StateDir); len(got) != 0 {
					t.Errorf("it left %q", got)
				}
			}

			mended = true
			m.runner.letGo()
			must(t, Install(t.Context(), m.opts, m.runner))
			m.finished(t)
			if got := enrollmentsIn(t, m.opts.StateDir); !slices.Equal(got, []string{"enrollment.json"}) {
				t.Errorf("the directory has %q, want one enrollment", got)
			}
			if _, err := source.LoadEnrollment(); !state.IsNoEnrollment(err) {
				t.Errorf("what was on offer is still there: %v", err)
			}
		})
	}
}

// What was on offer is cleared only once it is staged.
func TestAnEnrollmentThatCannotTakeItsNameIsStillOnOffer(t *testing.T) {
	m := changesBack(t)
	m.opts.ReplaceIdentity = true
	source := &state.Store{Dir: m.opts.SourceStateDir}
	must(t, source.SaveEnrollment(mintedEnrollment()))
	way := filepath.Join(m.opts.StateDir, "enrollment.json")
	give := m.opts.look.give
	m.opts.look.give = func(f *os.File, uid, gid int) error {
		if filepath.Base(f.Name()) == state.LockFile {
			must(t, os.MkdirAll(filepath.Join(way, "in the way"), 0o700))
		}
		return give(f, uid, gid)
	}
	err := Install(t.Context(), m.opts, m.runner)
	says(t, err, "staging the enrollment in "+m.opts.StateDir, "The enrollment is still where it came from, "+m.opts.SourceStateDir)
	if _, err := source.LoadEnrollment(); err != nil {
		t.Errorf("what was on offer: %v", err)
	}
	m.ran(t, m.c.stop, m.give)
}

// The enrollment on offer can be the one that is in the state directory already.
// An install that discards the identity for it and ends as it gives the directory
// says where it is, and the same install run again goes on.
func TestAnEnrollmentThatWasInTheDirectoryIsSaidToBeThere(t *testing.T) {
	m := changesBack(t)
	m.opts.ReplaceIdentity, m.opts.SourceStateDir = true, m.opts.StateDir
	daemons := &state.Store{Dir: m.opts.StateDir}
	must(t, daemons.SaveEnrollment(mintedEnrollment()))
	give, broken := m.opts.look.give, errors.New("it did not work")
	m.opts.look.give = func(f *os.File, uid, gid int) error {
		if filepath.Base(f.Name()) == state.LockFile {
			return broken
		}
		return give(f, uid, gid)
	}
	err := Install(t.Context(), m.opts, m.runner)
	if !errors.Is(err, broken) {
		t.Fatalf("Install = %v, want %v", err, broken)
	}
	says(t, err, "io.6net.connector is left stopped and "+"the identity of node "+m.node.NodeID+" has been discarded",
		"The enrollment is in the directory this install held, "+m.opts.StateDir+", under its own name as before, alive until ", "run the same command again before then")
	for _, not := range []string{"not staged", "came from"} {
		if strings.Contains(err.Error(), not) {
			t.Errorf("it says %q of an enrollment that is there: %v", not, err)
		}
	}
	if got := enrollmentsIn(t, m.opts.StateDir); !slices.Equal(got, []string{"enrollment.json"}) {
		t.Errorf("the directory has %q, want the enrollment as it was", got)
	}

	m.opts.look.give = give
	m.runner.letGo()
	must(t, Install(t.Context(), m.opts, m.runner))
	m.finished(t)
	if _, err := daemons.LoadEnrollment(); err != nil {
		t.Errorf("the enrollment: %v", err)
	}
}

// A link and a device are never given, so one that is the other account's is no
// reason to stop the daemon.
func TestALinkAndADeviceAreNoReasonToStopTheDaemon(t *testing.T) {
	roots := &rootsLook{owner: func(string, uint32) uint32 { return 0 }}
	for name, c := range map[string]struct {
		st     unix.Stat_t
		counts bool
	}{
		"a directory": {unix.Stat_t{Mode: unix.S_IFDIR}, true}, "a file": {unix.Stat_t{Mode: unix.S_IFREG}, true}, "a pipe": {unix.Stat_t{Mode: unix.S_IFIFO}, true}, "a socket": {unix.Stat_t{Mode: unix.S_IFSOCK}, true},
		"a link": {unix.Stat_t{Mode: unix.S_IFLNK}, false}, "a block device": {unix.Stat_t{Mode: unix.S_IFBLK}, false}, "a character device": {unix.Stat_t{Mode: unix.S_IFCHR}, false},
	} {
		if got := (Options{Interface: false, look: roots}).isOthers("x", &c.st); got != c.counts {
			t.Errorf("%s of root's, for the service user's daemon: %t, want %t", name, got, c.counts)
		}
	}

	opts, runner := served(t, "linux")
	exchanged(t, opts.StateDir)
	link := filepath.Join(opts.StateDir, "status.json")
	must(t, os.Remove(link))
	must(t, os.Symlink("elsewhere", link))
	belongs(serviceUID, append(strings.Split(everything(t, opts.StateDir), "\n"), opts.StateDir)...)
	belongs(0, link)
	opts.Euid = func() int { return 0 }
	must(t, Install(t.Context(), opts, runner))
	if stop := commandsOf(t, opts).stop; wasRun(runner, stop) {
		t.Errorf("the service was stopped for a link: %q", runner.argv())
	}
}

// Root is the account of a unit that names none, and of one that names it by its
// name or its number.
func TestTheAccountAUnitRunsItsServiceAs(t *testing.T) {
	for unit, want := range map[string]string{
		"":                                      rootsName,
		"[Service]\nExecStart=/bin/true\n":      rootsName,
		"[Service]\nUser=\n":                    rootsName,
		"[Service]\nUser=0\n":                   rootsName,
		"[Service]\nUser=root\n":                rootsName,
		"[Service]\nUser=6net\n":                "6net",
		"[Service]\n User= 6net \n":             "6net",
		"[Service]\nUser=6net\nUser=0\n":        rootsName,
		"[Service]\nUser=root\nUser=6net\n":     "6net",
		"[Service]\nUser=6net\nUser=\n":         rootsName,
		"[Service]\n#User=6net\nDynamicUser=no": rootsName,
	} {
		if got := runsAs(unit); got != want {
			t.Errorf("%q runs as %q, want %q", unit, got, want)
		}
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

// Up to where something in the directory is given, a refusal leaves the
// directory whose it was and the unit unwritten, and starts the service that was
// stopped.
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
		"a lock file with a second name, as root takes it": {want: ErrUntrustedDirectory, how: func(t *testing.T, m *changing, _ func()) {
			at := filepath.Join(m.opts.StateDir, state.LockFile)
			m.opts.handing = func(context.Context, Runner, string, string) error {
				must(t, os.Link(at, filepath.Join(filepath.Dir(m.opts.StateDir), "second")))
				return nil
			}
		}},
		"the directory cannot be given": {want: unix.EPERM, how: func(_ *testing.T, m *changing, _ func()) {
			must(t, os.MkdirAll(m.opts.LogDir, 0o755)) // Or it is the first that cannot.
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
		bothWays(t, name, func(t *testing.T, changes func(*testing.T) *changing) {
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
			// What the install or the test makes is root's here.
			if at := m.firstNot(t, 0); m.from == 0 && at != "" && whose(t, m.opts, at) != person {
				t.Errorf("%s was given", at)
			}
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
	bothWays(t, "not running", func(t *testing.T, changes func(*testing.T) *changing) {
		m := changes(t)
		asked := 0
		m.runner.letGo()
		m.opts.Show = saysRunning("inactive", "0", &asked)
		must(t, os.MkdirAll(m.opts.LogDir, 0o755))
		m.opts.look.give = func(*os.File, int, int) error { return unix.EIO }
		err := Install(t.Context(), m.opts, m.runner)
		if !errors.Is(err, unix.EIO) {
			t.Fatalf("Install = %v, want EIO", err)
		}
		says(t, err, "io.6net.connector was not running, and was not started.")
		m.asItWas(t)
		m.ran(t, m.give)
	})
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
		bothWays(t, name, func(t *testing.T, changes func(*testing.T) *changing) {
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

// Where the name leads to another directory once the one that is held is given,
// the service is not started, and the unit is not written.
func TestAServiceIsNotStartedOnAnotherDirectoryThanWasGiven(t *testing.T) {
	bothWays(t, "replaced", func(t *testing.T, changes func(*testing.T) *changing) {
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
		m.ran(t, m.c.stop)
	})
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
		replace(t, filepath.Join(m.opts.StateDir, "node.json"), "elsewhere")
		return nil
	}
	err := Install(t.Context(), m.opts, m.runner)
	if !errors.Is(err, ErrUntrustedDirectory) || !errors.Is(err, unix.EIO) {
		t.Fatalf("Install = %v, want ErrUntrustedDirectory and EIO", err)
	}
	says(t, err, "could not be given back", "io.6net.connector is left stopped")
	m.runner.wants(t, m.c.stop)
}

// cannotBeRemoved makes path what only root removes, and answers what mends it.
func cannotBeRemoved(t *testing.T, path string, uid uint32) (mend func()) {
	t.Helper()
	if os.Geteuid() == 0 {
		t.Skip("root removes whatever it likes")
	}
	must(t, os.MkdirAll(filepath.Join(path, "in it"), 0o700))
	belongs(uid, filepath.Join(path, "in it"), path)
	must(t, os.Chmod(path, 0))
	t.Cleanup(func() { os.Chmod(path, 0o700) })
	return func() { must(t, os.Chmod(path, 0o700)) }
}

// From where something in the directory is given on, a failure leaves the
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
			some := filepath.Join(m.opts.StateDir, state.TSNetDir)
			if m.opts.ReplaceIdentity { // The engine's directory is gone by then.
				if some = filepath.Join(m.opts.StateDir, ".watch.lock"); m.to == 0 {
					return cannotBeRemoved(t, some, m.from)
				}
				must(t, os.WriteFile(some, nil, 0o600))
				belongs(m.from, some)
			}
			give := m.opts.look.give
			m.opts.look.give = func(f *os.File, uid, gid int) error {
				if f.Name() == some {
					return broken
				}
				return give(f, uid, gid)
			}
			return func() { m.opts.look.give = give }
		},
		"the unit cannot be written": func(t *testing.T, m *changing) func() {
			write := writeUnitText
			writer(t, func(*os.File, []byte) error { return broken })
			return func() { writeUnitText = write }
		},
		"systemd does not read it": fails("systemctl daemon-reload"),
		"the start fails":          fails("systemctl enable --now 6net-connector"),
	} {
		for _, staged := range []bool{false, true} {
			bothWays(t, name+map[bool]string{true: ", with an enrollment"}[staged], func(t *testing.T, changes func(*testing.T) *changing) {
				m := changes(t)
				if staged {
					m.stages(t)
				}
				mend := how(t, m)
				err := Install(t.Context(), m.opts, m.runner)
				if !errors.Is(err, broken) && !errors.Is(err, os.ErrPermission) {
					t.Fatalf("Install = %v, want %v", err, broken)
				}
				if !strings.Contains(strings.ToLower(err.Error()), "run install again") && !strings.Contains(err.Error(), "run the same command again") && !strings.Contains(err.Error(), "install that is run again") {
					t.Errorf("it does not say what to do: %v", err)
				}
				// The directory is the service user's again, and so is asked about.
				if got, want := strings.HasSuffix(err.Error(), "An install that is run again once that is put right gives root the rest and starts it. Tell it again which control server to expect."), m.to == 0 && !staged && name == "something in it cannot be given"; got != want {
					t.Errorf("that it is to be told the control server again is said: %t, want %t: %v", got, want, err)
				}
				if wasRun(m.runner, m.c.resume) {
					t.Errorf("the service was started again: %q", m.runner.argv())
				}
				mend()
				asked := 0
				m.opts.Show = saysRunning("inactive", "0", &asked)
				// One that failed before the directory was the service user's has
				// staged nothing for that account, and says the same command again.
				if same := strings.Contains(err.Error(), "run the same command again"); same != (staged && m.to != 0 && name == "something in it cannot be given") {
					t.Errorf("that the same command is run again is said: %t: %v", same, err)
				} else if !same {
					m.opts.LookupEnv, m.opts.ReplaceIdentity = environment(nil), false
					m.opts.SourceStateDir = m.opts.StateDir
				}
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
		bothWays(t, name, func(t *testing.T, changes func(*testing.T) *changing) {
			m := changes(t)
			how(t, m)
			must(t, Install(t.Context(), m.opts, m.runner))
			m.finished(t)
			m.ran(t, m.c.stop, m.give, "systemctl daemon-reload", m.c.start)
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

// For the service user's daemon it gives a directory no daemon has run on, and
// leaves one that root's has run on, or runs on now, to the install.
func TestPrepareDirectoriesGivesTheServiceUserWhatNoDaemonRanOn(t *testing.T) {
	const left = ", and is given to the 6net account with the daemon stopped"
	for name, c := range map[string]struct {
		// holds are names in the directory, each root's. users has the
		// directory be the service user's.
		holds []string
		users bool
		// running has a program hold the directory.
		running bool
		// says is what it says of the directory it leaves, and "" for one that
		// it gives.
		says string
	}{
		"nothing in it":          {},
		"an enrollment":          {holds: []string{"enrollment.json", ".lock"}},
		"another program's file": {holds: []string{"machine.json"}},
		"a login":                {holds: []string{"accounts"}},
		"an enrollment, and a daemon that started": {holds: []string{"enrollment.json"}, running: true, says: "it is root's, a program has its lock"},
		"an identity":                       {holds: []string{"node.json"}, says: "it is root's"},
		"the engine's directory":            {holds: []string{"tailscale"}, says: "it is root's"},
		"the account's, with an enrollment": {users: true, holds: []string{"enrollment.json"}},
		"the account's, with an identity":   {users: true, holds: []string{"node.json"}, says: "what is in it is in part root's"},
		"the account's, and a daemon runs":  {users: true, running: true},
	} {
		t.Run(name, func(t *testing.T) {
			opts, _ := onLinux(t, false)
			must(t, os.RemoveAll(opts.StateDir))
			must(t, os.Mkdir(opts.StateDir, 0o711))
			belongs(serviceUID, opts.LogDir)
			for _, name := range c.holds {
				if at := filepath.Join(opts.StateDir, name); name == "accounts" || name == "tailscale" {
					must(t, os.Mkdir(at, 0o700))
				} else {
					must(t, os.WriteFile(at, []byte("{}"), 0o600))
				}
			}
			if c.users {
				belongs(serviceUID, opts.StateDir)
			}
			if c.running {
				heldAsADaemonHolds(t, opts.StateDir)
			}
			names, out := gives(t, &opts), &strings.Builder{}
			opts.Out = out
			must(t, PrepareDirectories(t.Context(), opts, &fakeRunner{}))
			given := slices.DeleteFunc(slices.Clone(*names), func(name string) bool { return strings.HasPrefix(name, "..") })
			if c.says != "" {
				if want := "left " + opts.StateDir + " to the install: " + c.says + left + "\n"; out.String() != want || len(given) != 0 {
					t.Errorf("it said %q and gave %q, want %q and nothing", out, given, want)
				}
				return
			}
			if strings.Contains(out.String(), "to the install") {
				t.Errorf("it said %q", out)
			}
			for _, name := range append(c.holds, ".") {
				want := uint32(serviceUID)
				if name == "machine.json" {
					want = 0
				}
				if got := whose(t, opts, filepath.Join(opts.StateDir, name)); got != want {
					t.Errorf("%s is uid %d's, want %d", name, got, want)
				}
			}
		})
	}
}

// What root wrote beside the state of the service user's own daemon is given to
// that account: no daemon of root's has run there.
func TestPrepareDirectoriesGivesAnEnrollmentBesideTheAccountsOwnState(t *testing.T) {
	opts, _ := onLinux(t, false)
	must(t, os.RemoveAll(opts.StateDir))
	must(t, os.Mkdir(opts.StateDir, 0o711))
	in := func(name string) string { return filepath.Join(opts.StateDir, name) }
	for _, name := range []string{"node.json", "enrollment.json"} {
		must(t, os.WriteFile(in(name), []byte("{}"), 0o600))
	}
	belongs(serviceUID, opts.StateDir, in("node.json"))
	gives(t, &opts)
	out := &strings.Builder{}
	opts.Out = out
	must(t, PrepareDirectories(t.Context(), opts, &fakeRunner{}))
	if got := whose(t, opts, in("enrollment.json")); got != serviceUID || strings.Contains(out.String(), "to the install") {
		t.Errorf("the enrollment is uid %d's, want %d; it said %q", got, serviceUID, out)
	}
}

// A directory of root's is held while it is given, so that root's daemon does
// not start on it in between, and is let go after.
func TestPrepareDirectoriesHoldsTheDirectoryItGives(t *testing.T) {
	opts, _ := onLinux(t, false)
	must(t, os.RemoveAll(opts.StateDir))
	must(t, os.Mkdir(opts.StateDir, 0o711))
	gives(t, &opts)
	asked := 0
	opts.handing = func(context.Context, Runner, string, string) error {
		if asked++; free(t, opts.StateDir) {
			t.Error("the directory is not held as it is given")
		}
		return nil
	}
	must(t, PrepareDirectories(t.Context(), opts, &fakeRunner{}))
	if asked != 1 || !free(t, opts.StateDir) {
		t.Errorf("it was given %d times, or is held still", asked)
	}
}

// Once the identity is being discarded, nothing starts the daemon that had it:
// not where the discard stops part of the way, and not where the enrollment that
// was to take its place cannot be staged.
func TestAChangeStartsNothingOnceTheIdentityIsBeingDiscarded(t *testing.T) {
	for name, how := range map[string]func(t *testing.T, m *changing){
		"part of it cannot be discarded": func(t *testing.T, m *changing) {
			if m.to == 0 && os.Geteuid() == 0 {
				t.Skip("root removes whatever it likes")
			}
			// The engine's directory goes before it. To root a directory in the way
			// goes too, but for one that cannot be changed.
			at := filepath.Join(m.opts.StateDir, "claims.json")
			beforeDiscard = func() {
				must(t, os.MkdirAll(filepath.Join(at, "in the way"), 0o700))
				must(t, os.Chmod(at, 0o500))
			}
			t.Cleanup(func() { os.Chmod(at, 0o700) })
			t.Cleanup(func() { beforeDiscard = nil })
		},
		"the enrollment cannot be staged": func(t *testing.T, m *changing) {
			beforeStaging = func() {
				must(t, os.MkdirAll(filepath.Join(m.opts.StateDir, "enrollment.json", "in the way"), 0o700))
			}
			t.Cleanup(func() { beforeStaging = nil })
		},
	} {
		bothWays(t, name, func(t *testing.T, changes func(*testing.T) *changing) {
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
