package supervise

import (
	"context"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"sort"
	"strings"
	"syscall"
	"testing"

	"github.com/sho/6net/client/internal/sysenv"
)

// A mount setting taken out of the unit and loaded while the service ran on
// leaves a unit that reads as an ordinary one, a daemon whose command line
// is the unit's, and a daemon that is on another directory all the same:
// systemd put that directory under the name for it alone. So the directory
// is looked at from where the daemon stands, and must be the one this
// command finds by the name.
func TestADaemonThatFindsAnotherDirectoryUnderTheNameIsARefusal(t *testing.T) {
	here, other := t.TempDir(), t.TempDir()
	absent := filepath.Join(t.TempDir(), "not-there")
	const running = "MainPID=77\nActiveState=active\n"
	root, ordinary := func() int { return 0 }, func() int { return 1000 }
	stat := func(path string) func(int, string) (os.FileInfo, error) {
		return func(int, string) (os.FileInfo, error) { return os.Stat(path) }
	}
	fails := func(err error) func(int, string) (os.FileInfo, error) {
		return func(int, string) (os.FileInfo, error) { return nil, err }
	}
	restart := []string{"`systemctl restart 6net-connector`", "or stop it (`systemctl stop 6net-connector`)", "run this again"}

	for name, c := range map[string]struct {
		dir     string
		euid    func() int
		seen    func(int, string) (os.FileInfo, error)
		refusal []string
	}{
		"the same directory":                  {here, root, stat(here), nil},
		"the same, for an ordinary account":   {here, ordinary, stat(here), nil},
		"there for neither":                   {absent, root, fails(fs.ErrNotExist), nil},
		"another directory under the name":    {here, root, stat(other), append([]string{"process 77", "that name leads to another directory than it does here", "BindPaths or PrivateTmp", "was not restarted"}, restart...)},
		"another, for an ordinary account":    {here, ordinary, stat(other), []string{"that name leads to another directory than it does here"}},
		"not there for the daemon":            {here, root, fails(fs.ErrNotExist), []string{"that name leads to another directory than it does here"}},
		"there for the daemon and not here":   {absent, root, stat(other), []string{"that name leads to another directory than it does here"}},
		"the daemon's directory unreadable":   {here, root, fails(syscall.EIO), []string{"cannot be looked at as that process sees it", "input/output error"}},
		"root cannot look at the process":     {here, root, fails(&unseenError{fs.ErrPermission}), append([]string{"process 77", "cannot be looked at as that process sees it", "cannot be told", "permission denied"}, restart...)},
		"the process is gone by then":         {here, root, fails(&unseenError{fs.ErrNotExist}), []string{"cannot be told"}},
		"gone, for an ordinary account":       {here, ordinary, fails(&unseenError{fs.ErrNotExist}), []string{"cannot be told"}},
		"an ordinary account is not let look": {here, ordinary, fails(&unseenError{fs.ErrPermission}), nil},
	} {
		t.Run(name, func(t *testing.T) {
			o := Options{GOOS: "linux", Root: t.TempDir(), StateDir: c.dir, Interface: true, BinaryPath: "/usr/local/bin/6net", Euid: c.euid}
			unitPath := installUnit(t, o)
			o.Seen = c.seen
			asUnit := []string{"/usr/local/bin/6net", "serve", "--state-dir", c.dir, "--interface"}
			o = asRunning(o, func() (string, error) { return running, nil }, func(int) ([]string, error) { return asUnit, nil })

			got, err := UnitStateDir(o)
			runs, runsErr := RunsStateDir(o)
			if c.refusal == nil {
				if err != nil || got != c.dir || runsErr != nil || !runs {
					t.Fatalf("UnitStateDir = %q, %v; RunsStateDir = %t, %v", got, err, runs, runsErr)
				}
				return
			}
			if err == nil || runsErr == nil || runs {
				t.Fatalf("read as %q (%v), runs %t (%v), want a refusal", got, err, runs, runsErr)
			}
			for _, piece := range append(c.refusal, unitPath, c.dir, "may not be what systemd runs") {
				if !strings.Contains(err.Error(), piece) || !strings.Contains(runsErr.Error(), piece) {
					t.Errorf("the refusal has no %q:\n%v", piece, err)
				}
			}
			// It is a refusal for every directory, not only the unit's.
			elsewhere := o
			elsewhere.StateDir = other
			if runs, err := RunsStateDir(elsewhere); err == nil || runs {
				t.Errorf("for another directory: RunsStateDir = %t, %v", runs, err)
			}
		})
	}

	// It is asked of the process systemd named, about the directory the unit
	// names, and of nothing when no daemon is running or when the daemon is
	// not the unit's to begin with.
	o := Options{GOOS: "linux", Root: t.TempDir(), StateDir: here, Interface: true, BinaryPath: "/usr/local/bin/6net"}
	installUnit(t, o)
	var asked []string
	o.Seen = func(pid int, dir string) (os.FileInfo, error) {
		asked = append(asked, fmt.Sprintf("%d %s", pid, dir))
		return os.Stat(dir)
	}
	asUnit := []string{"/usr/local/bin/6net", "serve", "--state-dir", here, "--interface"}
	started := func(argv []string) func(int) ([]string, error) {
		return func(int) ([]string, error) { return argv, nil }
	}
	says := func(text string) func() (string, error) { return func() (string, error) { return text, nil } }
	if _, err := UnitStateDir(asRunning(o, says("MainPID=4242\nActiveState=active\n"), started(asUnit))); err != nil || !slices.Equal(asked, []string{"4242 " + here}) {
		t.Fatalf("asked %v (%v), want process 4242 and %s once", asked, err, here)
	}
	asked = nil
	if _, err := UnitStateDir(asRunning(o, says("MainPID=0\nActiveState=inactive\n"), started(nil))); err != nil || asked != nil {
		t.Fatalf("stopped: %v, asked %v", err, asked)
	}
	onB := []string{"/usr/local/bin/6net", "serve", "--state-dir", other, "--interface"}
	if _, err := UnitStateDir(asRunning(o, says(running), started(onB))); err == nil || !strings.Contains(err.Error(), "was started on "+other) || asked != nil {
		t.Fatalf("a daemon started on another directory: %v, asked %v", err, asked)
	}
}

// With nothing to stand in for it, the directory is looked at under the
// process's own root in /proc, and a process whose root cannot be looked at
// is told apart from a directory that is not there under it.
func TestTheDirectoryIsLookedAtUnderTheProcesssRoot(t *testing.T) {
	dir := t.TempDir()
	var unseen *unseenError
	if _, err := os.Stat("/proc/self/root"); err != nil {
		if _, err := (Options{}).seen(os.Getpid(), dir); !errors.As(err, &unseen) {
			t.Fatalf("on a machine with no /proc: %v, want a process that cannot be looked at", err)
		}
		return
	}
	seen, err := Options{}.seen(os.Getpid(), dir)
	named, statErr := os.Stat(dir)
	if err != nil || statErr != nil || !os.SameFile(seen, named) {
		t.Fatalf("this process's own %s: %v, %v", dir, err, statErr)
	}
	if _, err := (Options{}).seen(os.Getpid(), filepath.Join(dir, "not-there")); !errors.Is(err, fs.ErrNotExist) || errors.As(err, &unseen) {
		t.Fatalf("a directory that is not there: %v", err)
	}
	if _, err := (Options{}).seen(1<<30, dir); !errors.As(err, &unseen) {
		t.Fatalf("a process that is not there: %v", err)
	}
}

// A machine whose /proc shows an account only its own processes (hidepid)
// answers "no such file" for the service's daemon, which reads as a process
// that ended. It is the account that may not look, and that is what is said,
// with what to do.
func TestAProcessThisAccountMayNotReadIsSaidForWhatItIs(t *testing.T) {
	const dir = "/var/lib/6net"
	o := Options{GOOS: "linux", Root: t.TempDir(), StateDir: dir, Interface: true, BinaryPath: "/usr/local/bin/6net", Euid: func() int { return 1000 }}
	unitPath := installUnit(t, o)
	o = asRunning(o, func() (string, error) { return "MainPID=9256\nActiveState=active\n", nil }, func(pid int) ([]string, error) {
		return nil, fmt.Errorf("%w: %w", errProcessHidden, &fs.PathError{Op: "open", Path: fmt.Sprintf("/proc/%d/cmdline", pid), Err: syscall.ENOENT})
	})
	for _, read := range []func() error{
		func() error { _, err := UnitStateDir(o); return err },
		func() error {
			other := o
			other.StateDir = "/home/someone/own"
			_, err := RunsStateDir(other)
			return err
		},
	} {
		err := read()
		if err == nil {
			t.Fatal("read with the daemon hidden")
		}
		for _, piece := range []string{unitPath, "process 9256", "this account may not read that process on this machine", "hidepid", "Stop the service first (`systemctl stop 6net-connector`, as root)", "or run this as root", "/proc/9256/cmdline"} {
			if !strings.Contains(err.Error(), piece) {
				t.Errorf("the refusal has no %q:\n%v", piece, err)
			}
		}
		if strings.Contains(err.Error(), "the command it was started with cannot be read") {
			t.Errorf("the refusal reads as a process that ended:\n%v", err)
		}
	}

	// Which it is: a refusal by name, or no such process where the first
	// process cannot be seen either. Never for root, who is refused nothing.
	yes, no := func() bool { return true }, func() bool { return false }
	for name, c := range map[string]struct {
		err    error
		root   bool
		others func() bool
		want   bool
	}{
		"refused by name":                      {fs.ErrPermission, false, no, true},
		"not there, and nor is the first":      {fs.ErrNotExist, false, yes, true},
		"not there, on a machine that shows":   {fs.ErrNotExist, false, no, false},
		"root, refused":                        {fs.ErrPermission, true, yes, false},
		"root, not there":                      {fs.ErrNotExist, true, yes, false},
		"wrapped as the file system writes it": {&fs.PathError{Op: "open", Path: "/proc/7/cmdline", Err: syscall.EACCES}, false, no, true},
	} {
		if got := hiddenFrom(c.err, c.root, c.others); got != c.want {
			t.Errorf("%s: hiddenFrom = %t", name, got)
		}
		// And that is what reading the command line says of it.
		var asked string
		argv, err := commandLine(9256, func(path string) ([]byte, error) { asked = path; return nil, c.err }, c.root, c.others)
		if argv != nil || !errors.Is(err, c.err) || errors.Is(err, errProcessHidden) != c.want || asked != "/proc/9256/cmdline" {
			t.Errorf("%s: commandLine read %s and gave %q, %v", name, asked, argv, err)
		}
	}
	argv, err := commandLine(7, func(string) ([]byte, error) {
		return []byte("/usr/local/bin/6net\x00serve\x00--state-dir\x00/var/lib/6 net\x00"), nil
	}, false, yes)
	if err != nil || !slices.Equal(argv, []string{"/usr/local/bin/6net", "serve", "--state-dir", "/var/lib/6 net"}) {
		t.Errorf("commandLine = %q, %v", argv, err)
	}
	if argv, err := commandLine(7, func(string) ([]byte, error) { return nil, nil }, false, yes); err == nil {
		t.Errorf("a process with no command line read as %q", argv)
	}
}

// `uninstall` with no unit file stops nothing by its name: what runs under
// that name, if anything does, is not something a file said. It says that no
// service is installed, and that is no failure.
func TestUninstallWithNoUnitStopsNothingAndSaysSo(t *testing.T) {
	stopped := func(text string) func(string, []string) (string, error) {
		return func(string, []string) (string, error) { return text, nil }
	}
	link := func(o Options) string {
		return filepath.Join(o.Root, "etc/systemd/system/multi-user.target.wants/6net-connector.service")
	}
	enabled := func(t *testing.T, o Options, target string) {
		t.Helper()
		if err := os.MkdirAll(filepath.Dir(link(o)), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink(target, link(o)); err != nil {
			t.Fatal(err)
		}
	}

	t.Run("nothing there", func(t *testing.T) {
		o := options(t, "linux")
		o.Show = stopped("MainPID=0\nActiveState=inactive\n")
		var out strings.Builder
		o.Out = &out
		// A supervisor that would refuse a stop is not asked for one.
		runner := &fakeRunner{fail: map[string]error{"systemctl": errors.New("Unit 6net-connector.service not loaded.")}}
		if err := Uninstall(context.Background(), o, runner); err != nil {
			t.Fatalf("Uninstall = %v", err)
		}
		runner.wants(t, "systemctl daemon-reload")
		for _, piece := range []string{"no unit at", "no service is installed, so nothing was stopped"} {
			if !strings.Contains(out.String(), piece) {
				t.Errorf("it does not say %q:\n%s", piece, out.String())
			}
		}
	})

	t.Run("a failure systemd still lists", func(t *testing.T) {
		o := options(t, "linux")
		o.Show = stopped("MainPID=0\nActiveState=failed\n")
		runner := &fakeRunner{}
		if err := Uninstall(context.Background(), o, runner); err != nil {
			t.Fatalf("Uninstall = %v", err)
		}
		// Told to forget it, by the unit's name and no wider, after the
		// reload.
		runner.wants(t, "systemctl daemon-reload", "systemctl reset-failed 6net-connector")
	})

	t.Run("the link an enable left", func(t *testing.T) {
		o := options(t, "linux")
		o.Show = stopped("MainPID=0\nActiveState=inactive\n")
		enabled(t, o, "/etc/systemd/system/6net-connector.service")
		var out strings.Builder
		o.Out = &out
		runner := &fakeRunner{}
		if err := Uninstall(context.Background(), o, runner); err != nil {
			t.Fatalf("Uninstall = %v", err)
		}
		// systemd is not asked to disable a unit that has no file: what
		// that removes is not the same from one systemd to the next. The
		// link is this program's to remove, and it is told to read again.
		runner.wants(t, "systemctl daemon-reload")
		if _, err := os.Lstat(link(o)); !os.IsNotExist(err) {
			t.Errorf("the link is still there: %v", err)
		}
		if !strings.Contains(out.String(), "removed "+link(o)) {
			t.Errorf("it does not say the link went:\n%s", out.String())
		}
	})

	t.Run("a link that leads somewhere else", func(t *testing.T) {
		o := options(t, "linux")
		o.Show = stopped("MainPID=0\nActiveState=inactive\n")
		enabled(t, o, "/usr/lib/systemd/system/6net-connector.service")
		runner := &fakeRunner{}
		if err := Uninstall(context.Background(), o, runner); err != nil {
			t.Fatalf("Uninstall = %v", err)
		}
		// Somebody else's unit, enabled by somebody else: not this
		// program's to take away, and systemd is not asked to either,
		// since 239 and 257 would take it wherever it leads.
		runner.wants(t, "systemctl daemon-reload")
		if _, err := os.Lstat(link(o)); err != nil {
			t.Errorf("the link is gone: %v", err)
		}
	})

	t.Run("a unit, stopped and then forgotten", func(t *testing.T) {
		o := options(t, "linux")
		seedEnrollment(t, o.SourceStateDir)
		if err := Install(context.Background(), o, &fakeRunner{}); err != nil {
			t.Fatal(err)
		}
		o.Show = stopped("MainPID=0\nActiveState=failed\n")
		var out strings.Builder
		o.Out = &out
		runner := &fakeRunner{}
		if err := Uninstall(context.Background(), o, runner); err != nil {
			t.Fatalf("Uninstall = %v", err)
		}
		runner.wants(t, "systemctl stop 6net-connector", "systemctl disable 6net-connector", "systemctl daemon-reload", "systemctl reset-failed 6net-connector")
		if strings.Contains(out.String(), "no service is installed") {
			t.Errorf("it says no service was installed:\n%s", out.String())
		}
	})

	t.Run("a unit whose service had not failed", func(t *testing.T) {
		o := options(t, "linux")
		seedEnrollment(t, o.SourceStateDir)
		if err := Install(context.Background(), o, &fakeRunner{}); err != nil {
			t.Fatal(err)
		}
		// systemd 239 and 257 answer a reset-failed for a unit they no
		// longer hold with an error, so it is asked only for one that is.
		for _, show := range []func(string, []string) (string, error){
			stopped("MainPID=0\nActiveState=inactive\n"),
			func(string, []string) (string, error) { return "", errors.New("Failed to connect to bus") },
		} {
			o.Show = show
			runner := &fakeRunner{}
			if err := Uninstall(context.Background(), o, runner); err != nil {
				t.Fatalf("Uninstall = %v", err)
			}
			for _, argv := range runner.argv() {
				if strings.Contains(argv, "reset-failed") {
					t.Errorf("ran %q", argv)
				}
			}
		}
	})
}

// A machine systemd did not start has no service to install: a unit there is
// a file nothing will run. `install` finds that out before it writes
// anything, and `uninstall` there removes the file and runs nothing.
func TestInstallAndUninstallWhereSystemdIsNotRunning(t *testing.T) {
	o := options(t, "linux")
	o.Booted = nil // look for /run/systemd/system under Root, which has none
	seedEnrollment(t, o.SourceStateDir)
	before := tree(t, filepath.Dir(o.Root))
	runner := &fakeRunner{}
	err := Install(context.Background(), o, runner)
	if !errors.Is(err, ErrNotBooted) {
		t.Fatalf("Install = %v", err)
	}
	for _, piece := range []string{"systemd is not running here", "no service can be installed", "Nothing was written", "`6net serve --state-dir " + o.StateDir + "`"} {
		if !strings.Contains(err.Error(), piece) {
			t.Errorf("the refusal has no %q:\n%v", piece, err)
		}
	}
	if after := tree(t, filepath.Dir(o.Root)); !slices.Equal(before, after) || len(runner.calls) != 0 {
		t.Errorf("install wrote or ran something:\nbefore %v\n after %v\n   ran %v", before, after, runner.argv())
	}

	// With systemd there it goes on, from the same options.
	startedBySystemd(t, o.Root)
	if err := Install(context.Background(), o, runner); err != nil {
		t.Fatalf("Install where systemd runs: %v", err)
	}
	unit := filepath.Join(o.Root, "etc/systemd/system/6net-connector.service")
	if _, err := os.Stat(unit); err != nil {
		t.Fatal(err)
	}

	// And a unit on a machine systemd did not start: removed, with nothing
	// run.
	if err := os.RemoveAll(filepath.Join(o.Root, "run")); err != nil {
		t.Fatal(err)
	}
	enabledLink := filepath.Join(o.Root, "etc/systemd/system/multi-user.target.wants/6net-connector.service")
	if err := os.MkdirAll(filepath.Dir(enabledLink), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("/etc/systemd/system/6net-connector.service", enabledLink); err != nil {
		t.Fatal(err)
	}
	o.Show = func(string, []string) (string, error) {
		t.Error("systemd was asked on a machine it did not start")
		return "", errors.New("not asked")
	}
	var out strings.Builder
	o.Out = &out
	runner = &fakeRunner{}
	if err := Uninstall(context.Background(), o, runner); err != nil {
		t.Fatalf("Uninstall = %v", err)
	}
	if len(runner.calls) != 0 {
		t.Errorf("uninstall ran %v", runner.argv())
	}
	for _, gone := range []string{unit, enabledLink} {
		if _, err := os.Lstat(gone); !os.IsNotExist(err) {
			t.Errorf("%s is still there: %v", gone, err)
		}
	}
	if !strings.Contains(out.String(), "systemd is not running here, so there was no service to stop") {
		t.Errorf("it does not say why nothing was stopped:\n%s", out.String())
	}
}

// tree is every path under dir, with what kind of thing it is.
func tree(t *testing.T, dir string) []string {
	t.Helper()
	var paths []string
	err := filepath.WalkDir(dir, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		info, err := d.Info()
		if err != nil {
			return err
		}
		paths = append(paths, fmt.Sprintf("%s %s %d", path, info.Mode(), info.Size()))
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	sort.Strings(paths)
	return paths
}

// On a machine systemd did not start, `uninstall` goes by the file alone,
// and still only for the directory the file names.
func TestAUnitFileIsReadAloneOnlyWhereSystemdIsNotRunning(t *testing.T) {
	const dir = "/var/lib/6net"
	o := Options{GOOS: "linux", Root: t.TempDir(), StateDir: dir, Interface: true, BinaryPath: "/usr/local/bin/6net"}
	unitPath := installUnit(t, o)
	o.Show = func(string, []string) (string, error) {
		t.Error("systemd was asked")
		return "", errors.New("not asked")
	}
	if ours, err := UnitFileNamesStateDir(o); err != nil || !ours {
		t.Fatalf("its own directory: %t, %v", ours, err)
	}
	other := o
	other.StateDir = "/srv/b"
	if ours, err := UnitFileNamesStateDir(other); err != nil || ours {
		t.Fatalf("another directory: %t, %v", ours, err)
	}
	// One that does not read back is nobody's to remove by this.
	putUnit(t, unitPath, "[Service]\nExecStart=/usr/local/bin/6net serve --state-dir "+dir+" --interface\nExecStart=/bin/true\n")
	if ours, err := UnitFileNamesStateDir(o); err == nil || ours {
		t.Fatalf("a unit with two commands: %t, %v", ours, err)
	}
	installUnit(t, o)
	// And where systemd runs, the file alone is not enough to go by.
	startedBySystemd(t, o.Root)
	if ours, err := UnitFileNamesStateDir(o); err == nil || ours {
		t.Fatalf("where systemd runs: %t, %v", ours, err)
	}
}

// Every command is run with an environment of this program's own. systemctl
// and busctl take the bus they talk to and a good deal else from theirs, so
// one somebody else arranged could have them ask another manager than the
// machine's.
func TestCommandsRunInAnEnvironmentOfThisProgramsOwn(t *testing.T) {
	if _, err := os.Stat("/usr/bin/env"); err != nil {
		t.Skip("no /usr/bin/env to print an environment with")
	}
	t.Setenv("DBUS_SYSTEM_BUS_ADDRESS", "unix:path=/tmp/somebody-elses-bus")
	t.Setenv("DBUS_SESSION_BUS_ADDRESS", "unix:path=/tmp/somebody-elses-bus")
	t.Setenv("SYSTEMD_PAGER", "/tmp/somebody-elses-pager")
	t.Setenv("SYSTEMCTL_FORCE_BUS", "1")
	t.Setenv("LD_PRELOAD", "/tmp/somebody-elses.so")
	t.Setenv("LC_ALL", "de_DE.UTF-8")
	t.Setenv("PATH", t.TempDir())

	want := []string{"LC_ALL=C", "PATH=" + strings.Join(sysenv.Dirs, ":")}
	printed, err := (Exec{}).Output(context.Background(), "env")
	if err != nil {
		t.Fatal(err)
	}
	// macOS's env adds nothing; whatever a system's does is not one of ours.
	got := strings.Fields(printed)
	sort.Strings(got)
	if !slices.Equal(got, want) {
		t.Errorf("a command was run with %q, want %q", got, want)
	}
	if !slices.Equal(toolEnv(), []string{want[1], want[0]}) {
		t.Errorf("toolEnv = %q", toolEnv())
	}

	// And Run, which prints to where it is told.
	var out strings.Builder
	if err := (Exec{Stderr: &out}).Run(context.Background(), "env"); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"DBUS_", "SYSTEMD_", "SYSTEMCTL_", "LD_PRELOAD"} {
		if strings.Contains(out.String(), name) {
			t.Errorf("Run passed %s on:\n%s", name, out.String())
		}
	}
}

// A command that is in none of the system's directories is not looked for
// anywhere else, and what is said names where it was looked for.
func TestACommandThatIsNotInstalledSaysWhereItWasLookedFor(t *testing.T) {
	const name = "sixnet-no-such-command"
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, name), []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", dir)
	_, err := findTool(name)
	runErr := (Exec{Stderr: io.Discard}).Run(context.Background(), name)
	_, outErr := (Exec{}).Output(context.Background(), name)
	for _, err := range []error{err, runErr, outErr} {
		if err == nil {
			t.Fatal("found through PATH")
		}
		for _, piece := range []string{name + " was not found in", strings.Join(sysenv.Dirs, ", "), "never found through PATH"} {
			if !strings.Contains(err.Error(), piece) {
				t.Errorf("the error has no %q:\n%v", piece, err)
			}
		}
	}
	// A directory by the name is no command.
	if path, err := findTool("."); err == nil {
		t.Errorf("a directory was found as a command: %s", path)
	}
	// A path is left as it is.
	if path, err := findTool("/opt/somewhere/tool"); err != nil || path != "/opt/somewhere/tool" {
		t.Errorf("findTool of a path = %q, %v", path, err)
	}
}

// A plist with a key added reads as not this program's, and what puts it
// right is `install` for the directory the plist names, which writes the
// file again whole. That is said, and it is so.
func TestAChangedPlistSaysWhatWritesItAgainAndInstallDoes(t *testing.T) {
	o := options(t, "darwin")
	o.StateDir = filepath.Join(filepath.Dir(o.StateDir), "state of ours")
	seedEnrollment(t, o.SourceStateDir)
	if err := Install(context.Background(), o, &fakeRunner{}); err != nil {
		t.Fatal(err)
	}
	p, err := platformFor(o.withDefaults())
	if err != nil {
		t.Fatal(err)
	}
	written, err := os.ReadFile(p.unitPath)
	if err != nil {
		t.Fatal(err)
	}
	const end = "</dict>\n</plist>\n"
	changed := strings.TrimSuffix(string(written), end) + "\t<key>WorkingDirectory</key>\n\t<string>/b</string>\n" + end
	if changed == string(written) {
		t.Fatal("the plist does not end as expected")
	}
	putUnit(t, p.unitPath, changed)

	_, err = UnitStateDir(o)
	advice := "`sudo 6net install --state-dir '" + o.StateDir + "'` writes the file again as this program writes it"
	if err == nil || !strings.Contains(err.Error(), "is not, in every byte") || !strings.Contains(err.Error(), advice) {
		t.Fatalf("UnitStateDir = %v, want it to say %s", err, advice)
	}
	// `install` takes the file for that directory's, and for no other's.
	if ours, err := OwnsState(o); err != nil || !ours {
		t.Fatalf("OwnsState = %t, %v", ours, err)
	}
	other := o
	other.StateDir = "/srv/b"
	if ours, err := OwnsState(other); err != nil || ours {
		t.Fatalf("OwnsState for another directory = %t, %v", ours, err)
	}
	if err := Install(context.Background(), o, &fakeRunner{loaded: true, printed: "state = running"}); err != nil {
		t.Fatalf("Install over the changed plist: %v", err)
	}
	if after, err := os.ReadFile(p.unitPath); err != nil || string(after) != string(written) {
		t.Fatalf("install did not write the plist again as it writes it (%v)", err)
	}
	if got, err := UnitStateDir(o); err != nil || got != o.StateDir {
		t.Fatalf("after install: %q, %v", got, err)
	}

	// Where even the directory is not written as this program writes it
	// (here it is indented one tab further, which a property list does not
	// mind), `install` takes the file for another directory's and refuses,
	// so that is not what is said.
	const asWritten = "<string>--state-dir</string>\n\t\t<string>"
	if strings.Count(string(written), asWritten) != 1 {
		t.Fatalf("the plist does not name its directory as expected:\n%s", written)
	}
	putUnit(t, p.unitPath, strings.Replace(string(written), asWritten, "<string>--state-dir</string>\n\t\t\t<string>", 1))
	_, err = UnitStateDir(o)
	if err == nil || !strings.Contains(err.Error(), "in every byte") || strings.Contains(err.Error(), "writes the file again") {
		t.Fatalf("UnitStateDir of a plist indented otherwise = %v", err)
	}
	for _, piece := range []string{"`6net install` will not write over it either", "`sudo launchctl bootout system/" + DefaultLabel + "`", "remove the file", "`sudo 6net install --state-dir '" + o.StateDir + "'`"} {
		if !strings.Contains(err.Error(), piece) {
			t.Errorf("the refusal has no %q:\n%v", piece, err)
		}
	}
	if ours, err := OwnsState(o); err != nil || ours {
		t.Errorf("OwnsState = %t, %v, and the refusal says install will not write over it", ours, err)
	}
}

func TestShellWord(t *testing.T) {
	for in, want := range map[string]string{
		"/var/lib/6net":        "/var/lib/6net",
		"/var/lib/6 net & co":  "'/var/lib/6 net & co'",
		"/srv/it's":            `'/srv/it'\''s'`,
		"":                     "''",
		"/srv/$HOME":           "'/srv/$HOME'",
		"/srv/a_b-c.d+e:f@g%h": "/srv/a_b-c.d+e:f@g%h",
	} {
		if got := shellWord(in); got != want {
			t.Errorf("shellWord(%q) = %s, want %s", in, got, want)
		}
	}
}

// The systemd that can be asked is the one that runs this machine. Units
// under any other root, an image's or a test's, are not its to answer for,
// and it is not asked about them.
func TestSystemdIsAskedOnlyAboutTheMachinesOwnUnits(t *testing.T) {
	for _, root := range []string{"", "/", "//"} {
		if err := (Options{Root: root}).onThisMachine(); err != nil {
			t.Errorf("root %q: %v", root, err)
		}
	}
	root := t.TempDir()
	o := Options{GOOS: "linux", Root: root}
	if err := o.onThisMachine(); err == nil || !strings.Contains(err.Error(), root) {
		t.Errorf("root %s: %v", root, err)
	}
	if _, err := o.show("6net-connector.service"); err == nil || !strings.Contains(err.Error(), "the systemd that can be asked runs this machine") {
		t.Errorf("show under %s = %v", root, err)
	}
	if _, _, err := o.running("6net-connector.service"); err == nil || !strings.Contains(err.Error(), "the systemd that can be asked runs this machine") {
		t.Errorf("running under %s = %v", root, err)
	}
	if _, err := o.property("6net-connector.service", "BindPaths"); err == nil || !strings.Contains(err.Error(), "the systemd that can be asked runs this machine") {
		t.Errorf("property under %s = %v", root, err)
	}
}
