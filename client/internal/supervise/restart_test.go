package supervise

import (
	"context"
	"errors"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
)

// system is a supervisor that is asked only by absolute path. It hands each
// command to the fake under its bare name, so the fake answers as it does for
// Install, and it fails the test on a command found through PATH.
type system struct {
	t *testing.T
	*fakeRunner
}

func (s system) bare(name string) string {
	s.t.Helper()
	if !filepath.IsAbs(name) {
		s.t.Errorf("%s was run through PATH", name)
	}
	if name != tool(filepath.Base(name)) {
		s.t.Errorf("%s is not where the system keeps %s", name, filepath.Base(name))
	}
	return filepath.Base(name)
}

func (s system) Run(ctx context.Context, name string, args ...string) error {
	return s.fakeRunner.Run(ctx, s.bare(name), args...)
}

func (s system) Output(ctx context.Context, name string, args ...string) (string, error) {
	return s.fakeRunner.Output(ctx, s.bare(name), args...)
}

// Updating a service someone disabled must not enable it: the restart is the
// restart alone, with none of Install's activation before it.
func TestRestartOnSystemdRestartsTheUnitAndNothingElse(t *testing.T) {
	runner := &fakeRunner{}
	if err := Restart(t.Context(), Options{GOOS: "linux", Root: t.TempDir()}, system{t, runner}); err != nil {
		t.Fatal(err)
	}
	runner.wants(t, "systemctl restart 6net-connector")
	for _, line := range runner.argv() {
		if strings.Contains(line, "enable") || strings.Contains(line, "daemon-reload") {
			t.Errorf("an update ran %q", line)
		}
	}

	failing := &fakeRunner{fail: map[string]error{"systemctl": errors.New("exit status 1")}}
	if err := Restart(t.Context(), Options{GOOS: "linux", Root: t.TempDir()}, system{t, failing}); err == nil {
		t.Fatal("a restart the supervisor refused was called a restart")
	}
}

func TestRestartOnLaunchdKickstartsALoadedLabel(t *testing.T) {
	runner := &fakeRunner{loaded: true}
	if err := Restart(t.Context(), Options{GOOS: "darwin", Root: t.TempDir()}, system{t, runner}); err != nil {
		t.Fatal(err)
	}
	runner.wants(t,
		"launchctl print system/io.6net.connector",
		"launchctl kickstart -k system/io.6net.connector")
}

// A label someone booted out stays out: an update does not load it.
func TestRestartOnLaunchdDoesNotLoadALabelThatIsNotLoaded(t *testing.T) {
	runner := &fakeRunner{}
	err := Restart(t.Context(), Options{GOOS: "darwin", Root: t.TempDir()}, system{t, runner})
	if err == nil || !strings.Contains(err.Error(), "an update does not load it") {
		t.Fatalf("Restart: %v", err)
	}
	runner.wants(t, "launchctl print system/io.6net.connector")
}

// A label launchd has given up spawning is not brought back by a kickstart:
// it is unloaded and bootstrapped afresh, which is the path a swapped binary
// can need.
func TestRestartOnLaunchdBootstrapsAWedgedLabelAfresh(t *testing.T) {
	root := t.TempDir()
	runner := &fakeRunner{loaded: true, printed: "\tjob state = spawn failed\n"}
	opts := Options{GOOS: "darwin", Root: root}

	if !Wedged(t.Context(), opts, system{t, runner}) {
		t.Fatal("a label whose job state is spawn failed was not called wedged")
	}
	runner.calls = nil
	if err := Restart(t.Context(), opts, system{t, runner}); err != nil {
		t.Fatal(err)
	}
	var ran []string
	for _, call := range runner.calls {
		ran = append(ran, call[1])
	}
	plist := filepath.Join(root, "Library/LaunchDaemons/io.6net.connector.plist")
	if !reflect.DeepEqual(ran, []string{"print", "bootout", "print", "bootstrap", "kickstart"}) {
		t.Fatalf("ran launchctl %v", ran)
	}
	if got := runner.calls[3]; !reflect.DeepEqual(got, []string{"launchctl", "bootstrap", "system", plist}) {
		t.Fatalf("bootstrapped %v", got)
	}

	if Wedged(t.Context(), Options{GOOS: "darwin", Root: root}, system{t, &fakeRunner{loaded: true, printed: "\tjob state = running\n"}}) {
		t.Fatal("a running label was called wedged")
	}
	if Wedged(t.Context(), Options{GOOS: "linux", Root: root}, system{t, &fakeRunner{}}) {
		t.Fatal("systemd was called wedged")
	}
}

// What the supervisor says of the daemon: whether there is one to restart at
// all, whether a process is up, and which process, so that a daemon that was
// started again is not taken for the one that was there.
func TestStateOnSystemd(t *testing.T) {
	opts := Options{GOOS: "linux", Root: t.TempDir()}
	for name, tc := range map[string]struct {
		shown string
		want  Service
	}{
		"running": {"ActiveState=active\nMainPID=4242\nExecMainStartTimestampMonotonic=991\n",
			Service{Running: true, Instance: "4242@991"}},
		"started again": {"MainPID=4242\nExecMainStartTimestampMonotonic=1200\nActiveState=active\n",
			Service{Running: true, Instance: "4242@1200"}},
		"between crashes": {"ActiveState=activating\nMainPID=0\nExecMainStartTimestampMonotonic=991\n", Service{}},
		"stopping":        {"ActiveState=deactivating\nMainPID=4242\nExecMainStartTimestampMonotonic=991\n", Service{}},
		"stopped":         {"ActiveState=inactive\nMainPID=0\nExecMainStartTimestampMonotonic=0\n", Service{Stopped: true}},
		"given up on":     {"ActiveState=failed\nMainPID=0\nExecMainStartTimestampMonotonic=991\n", Service{Stopped: true}},
		"active, no pid":  {"ActiveState=active\nMainPID=0\n", Service{}},
	} {
		runner := &fakeRunner{printed: tc.shown}
		got, err := State(t.Context(), opts, system{t, runner})
		if err != nil || got != tc.want {
			t.Errorf("%s: State = %+v, %v; want %+v", name, got, err, tc.want)
		}
		runner.wants(t, "systemctl show --property=ActiveState --property=MainPID --property=ExecMainStartTimestampMonotonic 6net-connector")
	}

	if _, err := State(t.Context(), opts, system{t, &fakeRunner{printed: "no such thing\n"}}); err == nil {
		t.Error("an answer with no state in it was read as one")
	}
	failing := &fakeRunner{fail: map[string]error{"systemctl": errors.New("exit status 1")}}
	if _, err := State(t.Context(), opts, system{t, failing}); err == nil {
		t.Error("a systemctl that failed was read as an answer")
	}
	if _, err := State(t.Context(), opts, plainRunner{}); err == nil {
		t.Error("a runner that reads no answers was asked for one")
	}
}

type plainRunner struct{}

func (plainRunner) Run(context.Context, string, ...string) error { return nil }

func TestStateOnLaunchd(t *testing.T) {
	opts := Options{GOOS: "darwin", Root: t.TempDir()}
	const running = "system/io.6net.connector = {\n\tactive count = 1\n\tpath = /Library/LaunchDaemons/io.6net.connector.plist\n" +
		"\tstate = running\n\n\tprogram = /usr/local/bin/6net\n\tpid = 812\n\timmediate reason = speculative\n" +
		"\tendpoints = {\n\t\tstate = active\n\t\tpid = 1\n\t}\n}\n"
	for name, tc := range map[string]struct {
		runner *fakeRunner
		want   Service
	}{
		"running":         {&fakeRunner{loaded: true, printed: running}, Service{Running: true, Instance: "812"}},
		"between crashes": {&fakeRunner{loaded: true, printed: "\tstate = spawn scheduled\n\tlast exit code = 1\n"}, Service{}},
		"given up on":     {&fakeRunner{loaded: true, printed: "\tstate = not running\n\tjob state = spawn failed\n"}, Service{}},
		"not loaded":      {&fakeRunner{}, Service{Stopped: true}},
	} {
		got, err := State(t.Context(), opts, system{t, tc.runner})
		if err != nil || got != tc.want {
			t.Errorf("%s: State = %+v, %v; want %+v", name, got, err, tc.want)
		}
		tc.runner.wants(t, "launchctl print system/io.6net.connector")
	}
}

// Root replaces a binary only where no other account could have changed it
// first: the file is held to what its directories are held to.
func TestCheckBinaryHoldsTheFileToWhatItsDirectoriesAreHeldTo(t *testing.T) {
	dir := t.TempDir()
	binary := filepath.Join(dir, "6net")
	if err := os.WriteFile(binary, []byte("binary"), 0o755); err != nil {
		t.Fatal(err)
	}
	link := filepath.Join(dir, "link")
	if err := os.Symlink(binary, link); err != nil {
		t.Fatal(err)
	}
	if err := CheckBinary(link); err == nil || !strings.Contains(err.Error(), "symlink") {
		t.Errorf("a symlink: %v", err)
	}
	if err := CheckBinary(dir); err == nil || !strings.Contains(err.Error(), "not a regular file") {
		t.Errorf("a directory: %v", err)
	}
	if err := CheckBinary(filepath.Join(dir, "absent")); err == nil {
		t.Error("a file that is not there was accepted")
	}
	if os.Geteuid() != 0 {
		// This test's own file: another account's, as root sees it.
		if err := CheckBinary(binary); err == nil || !strings.Contains(err.Error(), binary+": it is owned by uid") {
			t.Errorf("a binary another account owns: %v", err)
		}
	}

	// The rule itself, on what a file's owner and mode can be.
	above := dirOwner{path: "/usr/local/bin", uid: 0, mode: fs.ModeDir | 0o755}
	for name, tc := range map[string]struct {
		file dirOwner
		ok   bool
	}{
		"root's, 0755":                {dirOwner{path: "/usr/local/bin/6net", uid: 0, mode: 0o755}, true},
		"root's, 0700":                {dirOwner{path: "/usr/local/bin/6net", uid: 0, mode: 0o700}, true},
		"another account's":           {dirOwner{path: "/usr/local/bin/6net", uid: 1000, mode: 0o755}, false},
		"root's, writable by all":     {dirOwner{path: "/usr/local/bin/6net", uid: 0, mode: 0o777}, false},
		"root's, writable by a group": {dirOwner{path: "/usr/local/bin/6net", uid: 0, mode: 0o775}, false},
	} {
		if err := trustedForRoot([]dirOwner{tc.file, above}); (err == nil) != tc.ok {
			t.Errorf("%s: %v", name, err)
		}
	}
}

func TestToolIsAnAbsolutePathInASystemDirectory(t *testing.T) {
	for _, name := range []string{"systemctl", "launchctl", "dpkg-query", "rpm", "no-such-command"} {
		path := tool(name)
		if !filepath.IsAbs(path) || filepath.Base(path) != name {
			t.Errorf("tool(%q) = %q", name, path)
		}
		switch filepath.Dir(path) {
		case "/usr/bin", "/bin", "/usr/sbin", "/sbin", "/run/current-system/sw/bin":
		default:
			t.Errorf("tool(%q) = %q, outside the system's directories", name, path)
		}
	}
	t.Setenv("PATH", t.TempDir())
	if got := tool("systemctl"); !strings.HasPrefix(got, "/usr/bin/") && !strings.HasPrefix(got, "/bin/") {
		t.Errorf("tool followed PATH to %q", got)
	}
}

// Root's PATH may be one somebody else arranged, with a systemctl of their
// own ahead of the system's. Nothing this package runs is found through it:
// not what the runner is handed by name, and not the two questions it asks
// systemd itself.
func TestNoCommandIsFoundThroughPATH(t *testing.T) {
	dir := t.TempDir()
	mark := filepath.Join(dir, "ran")
	for _, name := range []string{"true", "systemctl", "busctl"} {
		script := "#!/bin/sh\necho " + name + " >>'" + mark + "'\n"
		if err := os.WriteFile(filepath.Join(dir, name), []byte(script), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	t.Setenv("PATH", dir+string(os.PathListSeparator)+os.Getenv("PATH"))

	ctx := context.Background()
	if err := (Exec{Stderr: io.Discard}).Run(ctx, "true"); err != nil {
		t.Errorf("the system's own true did not run: %v", err)
	}
	if _, err := (Exec{}).Output(ctx, "true"); err != nil {
		t.Errorf("the system's own true did not run for its output: %v", err)
	}
	// Whatever each answers on this machine, which may have no systemd.
	_, _ = systemctlShow("sixnet-no-such-unit.service", []string{"LoadState"})
	_, _ = busctlProperty("sixnet-no-such-unit.service", "BindPaths")

	if ran, err := os.ReadFile(mark); err == nil {
		t.Errorf("found through PATH and run: %s", strings.Fields(string(ran)))
	}
}

func TestRestartCommandIsWhatAPersonTypes(t *testing.T) {
	for goos, want := range map[string]string{
		"linux":   "sudo systemctl restart 6net-connector",
		"darwin":  "sudo launchctl kickstart -k system/io.6net.connector",
		"freebsd": "",
	} {
		if got := RestartCommand(Options{GOOS: goos}); got != want {
			t.Errorf("%s: %q, want %q", goos, got, want)
		}
	}
}

// UnitRuns reads the unit the renderers wrote, so it is tested against what
// they write, with a path that needs each one's escaping.
func TestUnitRunsNamesTheBinaryTheUnitStarts(t *testing.T) {
	for _, goos := range []string{"linux", "darwin"} {
		for _, binary := range []string{"/usr/local/bin/6net", "/opt/6net & co/bin dir/6net"} {
			root := t.TempDir()
			opts := Options{GOOS: goos, Root: root}.withDefaults()
			p, err := platformFor(opts)
			if err != nil {
				t.Fatal(err)
			}
			text, err := p.render(Unit{
				Product: opts.Product, BinaryPath: binary, StateDir: "/var/lib/6net",
				Label: opts.Label, LogDir: "/var/log/6net", Interface: true,
			})
			if err != nil {
				t.Fatal(err)
			}
			if UnitRuns(goos, root, opts.Label, binary) {
				t.Fatalf("%s: a unit that is not installed runs %s", goos, binary)
			}
			if err := os.MkdirAll(filepath.Dir(p.unitPath), 0o755); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(p.unitPath, []byte(text), 0o644); err != nil {
				t.Fatal(err)
			}
			if !UnitRuns(goos, root, opts.Label, binary) {
				t.Errorf("%s: the unit starts %s and UnitRuns says it does not:\n%s", goos, binary, text)
			}
			for _, other := range []string{binary + ".previous", "/usr/bin/6net", filepath.Dir(binary)} {
				if UnitRuns(goos, root, opts.Label, other) {
					t.Errorf("%s: the unit starts %s and UnitRuns says it starts %s", goos, binary, other)
				}
			}
		}
	}
}
