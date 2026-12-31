package supervise

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/supervise/systemdtest"
)

// asLoaded is o on a machine whose systemd has loaded the units under o.Root
// just as they are written, and says so when it is asked. A test of what the
// file reader refuses runs against it: a unit it refuses is one a systemd
// that agrees with the file would not have saved.
func asLoaded(o Options) Options {
	o.Show = systemdtest.AsWritten(o.Root)
	o.Property = func(string, string) (string, error) {
		return "", errors.New("the test's systemd prints every property, and was asked for one again")
	}
	return o
}

// startedBySystemd marks root as a machine systemd started, which is where
// it is asked about a unit at all.
func startedBySystemd(t *testing.T, root string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Join(root, "run/systemd/system"), 0o755); err != nil {
		t.Fatal(err)
	}
}

// installUnit writes the unit Install would write for o under o.Root, and
// returns where.
func installUnit(t *testing.T, o Options) string {
	t.Helper()
	o = o.withDefaults()
	p, err := platformFor(o)
	if err != nil {
		t.Fatal(err)
	}
	unit, err := o.unit()
	if err != nil {
		t.Fatal(err)
	}
	text, err := p.render(unit)
	if err != nil {
		t.Fatal(err)
	}
	putUnit(t, p.unitPath, text)
	return p.unitPath
}

func putUnit(t *testing.T, path, text string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(text), 0o644); err != nil {
		t.Fatal(err)
	}
}

// Whatever directory a unit was rendered with is the directory read back from
// it, on both supervisors, for a daemon with an interface and without.
func TestUnitStateDirReadsBackWhatTheRendererWrote(t *testing.T) {
	dirs := []string{
		"/var/lib/6net",
		"/var/lib/6net node",
		"/var/lib/ two  spaces /6net ",
		`/var/lib/"quoted"/6net`,
		`/var/lib/it's/6net`,
		`/var/lib/back\slash/6net`,
		`/var/lib/back\\slash\"both"/6net\`,
		"/var/lib/100%/6net",
		"/var/lib/%h/%%/6net%",
		"/srv/データ/6net",
		"/srv/café/Ünïcödé/6net",
		"/var/lib/a&b/<c>/6net",
		"/var/lib/ExecStart=/6net",
		"/var/lib/x --state-dir /y --interface",
		"/--state-dir",
		"/var/lib/</string><string>/6net",
	}
	// systemd reads `${NAME}` in an argument as a variable and `$$` as one
	// `$`, so the renderer doubles each; launchd reads neither.
	dirs = append(dirs,
		"/var/lib/$HOME/6net",
		"/var/lib/${x}/6net",
		"/var/lib/${x} y/6net",
		"/var/lib/cost$/6net",
		"/var/lib/cost$",
		"/var/lib/a$$b/6net",
		"/var/lib/$$",
		"/var/lib/$$$/${$}/6net",
		"/var/lib/$%$%/%$%$/6net",
		`/var/lib/"$x"\$y/6net`,
	)
	// What each supervisor's unit holds and the other's does not: a tab in a
	// directory for systemd, and for launchd a `$` and the quotes in the
	// program's path, which systemd does not start a program from.
	only := map[string][]string{"linux": {"/var/lib/tab\there/6net", "/var/lib/bell\a/\x01/6net"}}
	binaries := map[string][]string{
		"linux":  {"/usr/local/bin/6net", "/opt/6 net/100%/bin/6net"},
		"darwin": {"/usr/local/bin/6net", "/opt/6 net/bin/6net", `/opt/a$b/${c}/$$/100%/"q"/it's/back\slash/6net`},
	}
	for _, goos := range []string{"linux", "darwin"} {
		for _, iface := range []bool{true, false} {
			for _, binary := range binaries[goos] {
				for _, dir := range append(dirs[:len(dirs):len(dirs)], only[goos]...) {
					o := Options{GOOS: goos, Root: t.TempDir(), StateDir: dir, Interface: iface, BinaryPath: binary}
					installUnit(t, o)
					got, err := UnitStateDir(asLoaded(o))
					if err != nil || got != dir {
						t.Errorf("%s, interface %t, binary %q: a unit rendered for %q read back as %q, %v", goos, iface, binary, dir, got, err)
					}
					// The directory asked about plays no part in what is read.
					o.StateDir = "/somewhere/else"
					if got, err := UnitStateDir(asLoaded(o)); err != nil || got != dir {
						t.Errorf("%s: asked about another directory, %q read back as %q, %v", goos, dir, got, err)
					}
				}
			}
		}
	}
}

// A unit with one of the overlay ingress filter's flags is read back like any
// other, and is this program's: its directory is known and it is owned. With
// words this program does not write there, it is refused.
func TestAUnitWithAFilterFlagIsReadBack(t *testing.T) {
	const dir = "/var/lib/6net"
	for _, goos := range []string{"linux", "darwin"} {
		for flag, o := range map[string]Options{
			requireFilterFlag:   {RequireIngressFilter: true},
			allowUnfilteredFlag: {AllowUnfilteredInterface: true},
		} {
			o.GOOS, o.Root, o.StateDir, o.Interface, o.BinaryPath = goos, t.TempDir(), dir, true, "/usr/local/bin/6net"
			path := installUnit(t, o)
			text, err := os.ReadFile(path)
			if err != nil || strings.Count(string(text), flag) != 1 {
				t.Fatalf("%s: the unit does not have %s once (%v):\n%s", goos, flag, err, text)
			}
			if got, err := UnitStateDir(asLoaded(o)); err != nil || got != dir {
				t.Errorf("%s, %s: read back as %q, %v", goos, flag, got, err)
			}
			if ok, err := OwnsState(o); !ok || err != nil {
				t.Errorf("%s, %s: OwnsState = %v, %v", goos, flag, ok, err)
			}
			for what, with := range map[string]string{
				"an unknown flag": "--some-other-flag", "the same flag twice": flag + map[string]string{"linux": " " + flag, "darwin": "</string>\n    <string>" + flag}[goos],
			} {
				if err := os.WriteFile(path, []byte(strings.Replace(string(text), flag, with, 1)), 0o644); err != nil {
					t.Fatal(err)
				}
				if got, err := UnitStateDir(asLoaded(o)); err == nil {
					t.Errorf("%s: a unit with %s in place of %s is read as %q", goos, what, flag, got)
				}
			}
		}
	}
}

// A unit this program did not write is not guessed at. Each of these is a
// refusal that names the unit file.
func TestUnitStateDirRefusesAUnitItDidNotWrite(t *testing.T) {
	const plistHead = `<?xml version="1.0" encoding="UTF-8"?>` + "\n" + `<plist version="1.0">` + "\n<dict>\n"
	plist := func(body string) string { return plistHead + body + "</dict>\n</plist>\n" }
	args := func(words ...string) string {
		var b strings.Builder
		b.WriteString("\t<key>ProgramArguments</key>\n\t<array>\n")
		for _, word := range words {
			b.WriteString("\t\t<string>" + word + "</string>\n")
		}
		b.WriteString("\t</array>\n")
		return b.String()
	}
	for goos, units := range map[string]map[string]string{
		"linux": {
			"an empty file":                               "",
			"no ExecStart":                                "[Service]\nType=simple\n",
			"ExecStart twice":                             "[Service]\nExecStart=/b serve --state-dir /a --interface\nExecStart=/b serve --state-dir /c --interface\n",
			"no --state-dir":                              "[Service]\nExecStart=/b serve --interface\n",
			"--state-dir twice":                           "[Service]\nExecStart=/b serve --state-dir /a --state-dir /c\n",
			"--state-dir with nothing after":              "[Service]\nExecStart=/b serve --state-dir\n",
			"--state-dir=DIR as one word":                 "[Service]\nExecStart=/b serve --state-dir=/a --interface\n",
			"single quotes":                               "[Service]\nExecStart=/b serve --state-dir '/var/lib/6 net' --interface\n",
			"quotes around a word needing none":           "[Service]\nExecStart=/b serve --state-dir \"/var/lib/6net\" --interface\n",
			"an escape systemd reads and we do not write": "[Service]\nExecStart=/b serve --state-dir \"/var/lib/6\\x20net\" --interface\n",
			"a quoted word that does not end":             "[Service]\nExecStart=/b serve --state-dir \"/var/lib/6 net --interface\n",
			"a quoted word that runs into the next":       "[Service]\nExecStart=/b serve --state-dir \"/var/lib/6 net\"x --interface\n",
			"a specifier":                                 "[Service]\nExecStart=/b serve --state-dir %S/6net --interface\n",
			"a tab between words":                         "[Service]\nExecStart=/b serve --state-dir\t/a --interface\n",
			"a continued line":                            "[Service]\nExecStart=/b serve --state-dir \\\n  /a --interface\n",
			"an environment variable":                     "[Service]\nExecStart=/b serve --state-dir $STATE_DIRECTORY --interface\n",
			"an environment variable in a path":           "[Service]\nExecStart=/b serve --state-dir /var/lib/${NAME}/6net --interface\n",
			"a path that is not absolute":                 "[Service]\nExecStart=/b serve --state-dir var/lib/6net --interface\n",
			// What systemd reads as ExecStart and this program does not write.
			"an indented ExecStart":                "[Service]\n  ExecStart=/b serve --state-dir /a --interface\n",
			"a space before the =":                 "[Service]\nExecStart =/b serve --state-dir /a --interface\n",
			"a tab before the =":                   "[Service]\nExecStart\t= /b serve --state-dir /a --interface\n",
			"ours, and then an indented one":       "[Service]\nExecStart=/b serve --state-dir /a --interface\n\tExecStart=/b serve --state-dir /srv/A --interface\n",
			"ours, and then one with a space":      "[Service]\nExecStart=/b serve --state-dir /a --interface\nExecStart = /b serve --state-dir /srv/A --interface\n",
			"ours, emptied and set again":          "[Service]\nExecStart=/b serve --state-dir /a --interface\n ExecStart=\nExecStart = /b serve --state-dir /srv/A --interface\n",
			"ours, after a carriage return":        "[Service]\r\n\rExecStart=/b serve --state-dir /a --interface\n",
			"ours, in a section systemd ignores":   "[X-Notes]\nExecStart=/b serve --state-dir /a --interface\n[Service]\nExecStart = /b serve --state-dir /srv/A\n",
			"ours, joined to the line before it":   "[Service]\nDescription=a \\\nExecStart=/b serve --state-dir /a --interface\n",
			"a line that runs on, anywhere at all": "[Unit]\nDescription=a \\\n b\n[Service]\nExecStart=/b serve --state-dir /a --interface\n",
			// What systemd takes for the end of a line, and a split on
			// newlines does not: each of these starts the daemon on /srv/A.
			"ours, and another after a carriage return": "[Service]\nExecStart=/b serve --state-dir /a --interface\nDescription=x\rExecStart=\rExecStart=/b serve --state-dir /srv/A --interface\n",
			"ours, and another after a NUL":             "[Service]\nExecStart=/b serve --state-dir /a --interface\nDescription=x\x00ExecStart=\x00ExecStart=/b serve --state-dir /srv/A --interface\n",
			"ours, and another after a byte-order mark": "[Service]\nType=oneshot\nExecStart=/b serve --state-dir /a --interface\n\ufeffExecStart=/b serve --state-dir /srv/A --interface\n",
			"a byte-order mark after the first byte":    "\n\ufeff[Service]\nExecStart=/b serve --state-dir /a --interface\n",
			"two byte-order marks at the start":         "\ufeff\ufeff[Service]\nExecStart=/b serve --state-dir /a --interface\n",
			// Where systemd does not read ExecStart at all.
			"ExecStart in [Unit] and nowhere else": "[Unit]\nExecStart=/b serve --state-dir /a --interface\n[Service]\nType=simple\n",
			"ExecStart before any section":         "ExecStart=/b serve --state-dir /a --interface\n[Service]\nType=simple\n",
			"ours, and one more in [Unit]":         "[Unit]\nExecStart=/b serve --state-dir /srv/A --interface\n[Service]\nExecStart=/b serve --state-dir /a --interface\n",
			"a section heading that does not end":  "[Service\nExecStart=/b serve --state-dir /a --interface\n",
			"[Service] by another spelling":        "[ Service ]\nExecStart=/b serve --state-dir /a --interface\n",
			// A command that is not the daemon's, with the daemon's words in it.
			"a shell handed the daemon's command":    "[Service]\nExecStart=/bin/sh -c \"exec /b serve --state-dir /srv/A\" --state-dir /a\n",
			"a wrapper before the daemon":            "[Service]\nExecStart=/usr/bin/env /b serve --state-dir /a --interface\n",
			"another subcommand":                     "[Service]\nExecStart=/b run --state-dir /a --interface\n",
			"a word after --interface":               "[Service]\nExecStart=/b serve --state-dir /a --interface --state-dir-too\n",
			"a word between serve and --state-dir":   "[Service]\nExecStart=/b serve --verbose --state-dir /a\n",
			"--interface before --state-dir":         "[Service]\nExecStart=/b serve --interface --state-dir /a\n",
			"another flag where --interface goes":    "[Service]\nExecStart=/b serve --state-dir /a --userspace\n",
			"a second command after a semicolon":     "[Service]\nExecStart=/b serve --state-dir /a ; /b serve --state-dir /srv/A\n",
			"a program that is not an absolute path": "[Service]\nExecStart=6net serve --state-dir /a --interface\n",
			"a failure that is ignored (-)":          "[Service]\nExecStart=-/b serve --state-dir /a --interface\n",
			"another argv[0] (@)":                    "[Service]\nExecStart=@/b serve --state-dir /a --interface\n",
			"full privileges (+)":                    "[Service]\nExecStart=+/b serve --state-dir /a --interface\n",
			"no variables (:)":                       "[Service]\nExecStart=:/b serve --state-dir /a --interface\n",
			"a `$` in the program's path":            "[Service]\nExecStart=/opt/a$b/6net serve --state-dir /a --interface\n",
			"a quote in the program's path":          "[Service]\nExecStart=\"/opt/it's/6net\" serve --state-dir /a --interface\n",
		},
		"darwin": {
			"an empty file":                  "",
			"not XML":                        "{ ProgramArguments = ( serve ); }",
			"no ProgramArguments":            plist("\t<key>Label</key>\n\t<string>io.6net.connector</string>\n"),
			"ProgramArguments twice":         plist(args("/b", "serve", "--state-dir", "/a") + args("/b", "serve", "--state-dir", "/c")),
			"ProgramArguments not an array":  plist("\t<key>ProgramArguments</key>\n\t<string>/b serve --state-dir /a</string>\n"),
			"something that is not a string": plist("\t<key>ProgramArguments</key>\n\t<array>\n\t\t<string>--state-dir</string>\n\t\t<integer>7</integer>\n\t</array>\n"),
			"no --state-dir":                 plist(args("/b", "serve", "--interface")),
			"--state-dir twice":              plist(args("/b", "serve", "--state-dir", "/a", "--state-dir", "/c")),
			"--state-dir with nothing after": plist(args("/b", "serve", "--state-dir")),
			"an empty directory":             plist(args("/b", "serve", "--state-dir", "")),
			"a path that is not absolute":    plist(args("/b", "serve", "--state-dir", "var/lib/6net")),
			"laid out otherwise":             plist("\t<key>ProgramArguments</key>\n\t<array><string>/b</string><string>serve</string><string>--state-dir</string><string>/a</string></array>\n"),
			"escaped otherwise":              plist(args("/b", "serve", "--state-dir", "<![CDATA[/a & b]]>")),
		},
	} {
		for name, text := range units {
			o := Options{GOOS: goos, Root: t.TempDir(), StateDir: "/a"}.withDefaults()
			p, err := platformFor(o)
			if err != nil {
				t.Fatal(err)
			}
			putUnit(t, p.unitPath, text)
			for what, read := range map[string]func() (any, error){
				"UnitStateDir": func() (any, error) { return UnitStateDir(asLoaded(o)) },
				"RunsStateDir": func() (any, error) { return RunsStateDir(asLoaded(o)) },
			} {
				got, err := read()
				if err == nil {
					t.Errorf("%s, %s: %s read %v from a unit it should refuse", goos, name, what, got)
				} else if !strings.Contains(err.Error(), p.unitPath) {
					t.Errorf("%s, %s: %s does not name the unit file: %v", goos, name, what, err)
				}
			}
		}
	}
}

// A client before this one wrote a `$` in the directory as it stood. systemd
// may start the daemon somewhere else from such a unit, so where it runs is
// not read from it.
func TestUnitStateDirRefusesADollarAnOlderClientWrote(t *testing.T) {
	unitWith := func(command string) (Options, string) {
		o := Options{GOOS: "linux", Root: t.TempDir(), StateDir: "/var/lib/6net"}
		p, err := platformFor(o.withDefaults())
		if err != nil {
			t.Fatal(err)
		}
		putUnit(t, p.unitPath, "[Service]\nExecStart="+command+"\n")
		return o, p.unitPath
	}
	for _, command := range []string{
		"/b serve --state-dir /var/lib/$HOME/6net --interface",
		"/b serve --state-dir /var/lib/${x}/6net --interface",
		"/b serve --state-dir \"/var/lib/${x} y/6net\" --interface",
		"/b serve --state-dir /var/lib/cost$ --interface",
		"/b serve --state-dir /var/lib/a$$$b --interface",
		"/b serve --state-dir $STATE_DIRECTORY --interface",
	} {
		o, path := unitWith(command)
		got, err := UnitStateDir(asLoaded(o))
		if err == nil || !strings.Contains(err.Error(), path) || !strings.Contains(err.Error(), "`$$`") {
			t.Errorf("ExecStart=%s read back as %q, %v", command, got, err)
		}
		if got, err := RunsStateDir(asLoaded(o)); got || err == nil {
			t.Errorf("ExecStart=%s: asked whether it runs a directory, %t, %v", command, got, err)
		}
	}
	// The program is not an argument, and systemd takes a `$` in it as it
	// stands. The renderer writes no program with one, so neither is read.
	for _, command := range []string{
		"/opt/a$b/6net serve --state-dir /var/lib/6net --interface",
		"/opt/a$$b/${c}/6net serve --state-dir /var/lib/6net --interface",
	} {
		o, path := unitWith(command)
		if got, err := UnitStateDir(asLoaded(o)); err == nil || !strings.Contains(err.Error(), path) {
			t.Errorf("ExecStart=%s read back as %q, %v", command, got, err)
		}
	}
}

func TestUnitStateDirSaysWhenThereIsNoUnitToRead(t *testing.T) {
	for _, goos := range []string{"linux", "darwin"} {
		o := Options{GOOS: goos, Root: t.TempDir(), StateDir: "/a"}.withDefaults()
		p, _ := platformFor(o)
		if _, err := UnitStateDir(asLoaded(o)); err == nil || !strings.Contains(err.Error(), p.unitPath) || !strings.Contains(err.Error(), "cannot be read") {
			t.Errorf("%s, no unit: %v", goos, err)
		}
		if err := os.MkdirAll(p.unitPath, 0o755); err != nil {
			t.Fatal(err)
		}
		if _, err := RunsStateDir(asLoaded(o)); err == nil || !strings.Contains(err.Error(), p.unitPath) {
			t.Errorf("%s, a directory where the unit is: %v", goos, err)
		}
	}
}

// One directory by two paths is one directory, and the service that runs it
// is the service of both.
func TestRunsStateDirKnowsADirectoryByAnyPath(t *testing.T) {
	base := t.TempDir()
	real := filepath.Join(base, "real", "state")
	other := filepath.Join(base, "real", "other")
	for _, dir := range []string{real, other} {
		if err := os.MkdirAll(dir, 0o700); err != nil {
			t.Fatal(err)
		}
	}
	link := filepath.Join(base, "link-to-state")
	parentLink := filepath.Join(base, "link-to-parent")
	dangling := filepath.Join(base, "link-to-nothing")
	toOther := filepath.Join(base, "link-to-other")
	for name, target := range map[string]string{link: real, parentLink: filepath.Join(base, "real"), dangling: filepath.Join(base, "gone"), toOther: other} {
		if err := os.Symlink(target, name); err != nil {
			t.Fatal(err)
		}
	}
	resolved, err := filepath.EvalSymlinks(real)
	if err != nil {
		t.Fatal(err)
	}
	// A link from beside the state directory to a directory somewhere else.
	// To the system, `..` after it is the directory above where it leads:
	// far/state. A state directory is not read that way. Its path is made
	// plain where it is taken, as text, and that is the directory the daemon
	// locks and keeps its identity in: real/state.
	far := filepath.Join(base, "far")
	farState := filepath.Join(far, "state")
	for _, dir := range []string{filepath.Join(far, "sub"), farState} {
		if err := os.MkdirAll(dir, 0o700); err != nil {
			t.Fatal(err)
		}
	}
	away := filepath.Join(base, "real", "away")
	if err := os.Symlink(filepath.Join(far, "sub"), away); err != nil {
		t.Fatal(err)
	}

	type pair struct{ unit, asked string }
	same := map[string]pair{
		"the same path":                                      {real, real},
		"a trailing slash":                                   {real, real + "/"},
		"a way round through ..":                             {real, filepath.Join(base, "real") + "/other/../state"},
		"a link to it, asked about":                          {real, link},
		"a link to it, in the unit":                          {link, real},
		"a link to its parent":                               {real, filepath.Join(parentLink, "state")},
		"two links to it":                                    {link, filepath.Join(parentLink, "state")},
		"its real path, as macOS's /var resolves":            {real, resolved},
		"the same path to a directory not there":             {filepath.Join(base, "gone"), filepath.Join(base, "gone") + "/"},
		"several slashes at the end":                         {real + "//", real + "///"},
		"a doubled slash and a dot on the way":               {real, filepath.Join(base, "real") + "//./state"},
		".. after a link, asked about":                       {real, away + "/../state"},
		".. after a link, installed with":                    {away + "/../state", real},
		".. after a link, in both":                           {away + "/../state", away + "/../state"},
		".. after a link, to a directory not there, in both": {away + "/../absent", filepath.Join(base, "real", "absent")},
		"a directory not there, by a doubled slash":          {filepath.Join(base, "gone"), filepath.Join(base) + "//gone"},
	}
	different := map[string]pair{
		"another directory":                    {real, other},
		"a link to another directory":          {real, toOther},
		"a directory inside it":                {real, filepath.Join(real, "inner")},
		"its parent":                           {real, filepath.Join(base, "real")},
		"the unit's directory is not there":    {filepath.Join(base, "gone"), real},
		"the directory asked about is not":     {real, filepath.Join(base, "gone")},
		"neither is there":                     {filepath.Join(base, "gone"), filepath.Join(base, "gone-too")},
		"a link to nothing":                    {real, dangling},
		"a name that only begins the same":     {real, real + "-2"},
		"the default directory, on any system": {"/var/lib/6net", real},
		// The directory the system would find by following the link and
		// then `..` is another one, and no daemon given that path is on it.
		".. after a link, asked about, as the system reads it":    {farState, away + "/../state"},
		".. after a link, installed with, as the system reads it": {away + "/../state", farState},
	}
	// A path that differs only in case is the same directory where the
	// filesystem ignores case, and another where it does not.
	upper := filepath.Join(base, "REAL", "STATE")
	if _, err := os.Stat(upper); err == nil {
		same["another case, on a filesystem that ignores it"] = pair{real, upper}
	} else {
		different["another case, on a filesystem that keeps it"] = pair{real, upper}
	}

	for _, goos := range []string{"linux", "darwin"} {
		for want, cases := range map[bool]map[string]pair{true: same, false: different} {
			for name, c := range cases {
				root := t.TempDir()
				installUnit(t, Options{GOOS: goos, Root: root, StateDir: c.unit, Interface: true, BinaryPath: "/usr/bin/6net"})
				got, err := RunsStateDir(asLoaded(Options{GOOS: goos, Root: root, StateDir: c.asked}))
				if err != nil || got != want {
					t.Errorf("%s, %s: a service on %q, asked about %q: %t, %v; want %t", goos, name, c.unit, c.asked, got, err, want)
				}
			}
		}
	}
}

// A directory that is there and cannot be looked at may be the one in hand.
func TestRunsStateDirDoesNotGuessAtADirectoryItCannotSee(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root sees every directory")
	}
	base := t.TempDir()
	closed := filepath.Join(base, "closed")
	hidden := filepath.Join(closed, "state")
	mine := filepath.Join(base, "mine")
	for _, dir := range []string{hidden, mine} {
		if err := os.MkdirAll(dir, 0o700); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Chmod(closed, 0); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(closed, 0o700) })

	for _, goos := range []string{"linux", "darwin"} {
		root := t.TempDir()
		path := installUnit(t, Options{GOOS: goos, Root: root, StateDir: hidden, Interface: true, BinaryPath: "/usr/bin/6net"})
		got, err := RunsStateDir(asLoaded(Options{GOOS: goos, Root: root, StateDir: mine}))
		if got || err == nil {
			t.Fatalf("%s: %t, %v", goos, got, err)
		}
		for _, want := range []string{path, hidden, mine} {
			if !strings.Contains(err.Error(), want) {
				t.Errorf("%s: the error does not name %s: %v", goos, want, err)
			}
		}
		// The same path needs no looking.
		if got, err := RunsStateDir(asLoaded(Options{GOOS: goos, Root: root, StateDir: hidden})); !got || err != nil {
			t.Errorf("%s, the same path: %t, %v", goos, got, err)
		}
	}
}

// What systemd runs is the unit and its drop-ins. One that sets ExecStart
// replaces the unit's command, so the directory in the unit is not the one
// the service runs, and is not read as if it were.
func TestUnitStateDirRefusesADropInThatSetsExecStart(t *testing.T) {
	const reset = "[Service]\nExecStart=\nExecStart=/usr/local/bin/6net serve --state-dir /srv/A --interface\n"
	installed := func(t *testing.T, goos string) (Options, string) {
		o := Options{GOOS: goos, Root: t.TempDir(), StateDir: "/var/lib/6net", Interface: true, BinaryPath: "/usr/local/bin/6net"}
		return o, installUnit(t, o)
	}
	unit := "6net-connector.service"
	for name, dropIn := range map[string]struct{ path, text string }{
		"systemctl edit":                      {"etc/systemd/system/" + unit + ".d/override.conf", reset},
		"systemctl edit --runtime":            {"run/systemd/system/" + unit + ".d/override.conf", reset},
		"a package's":                         {"usr/lib/systemd/system/" + unit + ".d/10-vendor.conf", reset},
		"a package's, where /lib is its own":  {"lib/systemd/system/" + unit + ".d/10-vendor.conf", reset},
		"a local package's":                   {"usr/local/lib/systemd/system/" + unit + ".d/10-local.conf", reset},
		"systemctl set-property":              {"etc/systemd/system.control/" + unit + ".d/50-ExecStart.conf", reset},
		"systemctl set-property --runtime":    {"run/systemd/system.control/" + unit + ".d/50-ExecStart.conf", reset},
		"a transient unit's":                  {"run/systemd/transient/" + unit + ".d/50-ExecStart.conf", reset},
		"a portable service's":                {"etc/systemd/system.attached/" + unit + ".d/override.conf", reset},
		"a portable service's, until reboot":  {"run/systemd/system.attached/" + unit + ".d/override.conf", reset},
		"a generator's":                       {"run/systemd/generator/" + unit + ".d/override.conf", reset},
		"an early generator's":                {"run/systemd/generator.early/" + unit + ".d/override.conf", reset},
		"a late generator's":                  {"run/systemd/generator.late/" + unit + ".d/override.conf", reset},
		"after a carriage return":             {"etc/systemd/system/" + unit + ".d/override.conf", "[Service]\nDescription=x\rExecStart=\rExecStart=/b serve --state-dir /srv/A\n"},
		"after a NUL":                         {"etc/systemd/system/" + unit + ".d/override.conf", "[Service]\nDescription=x\x00ExecStart=\x00ExecStart=/b serve --state-dir /srv/A\n"},
		"after a byte-order mark":             {"etc/systemd/system/" + unit + ".d/override.conf", "\ufeffExecStart=\n\ufeffExecStart=/b serve --state-dir /srv/A\n"},
		"for every unit whose name begins so": {"etc/systemd/system/6net-.service.d/all.conf", reset},
		"for every service":                   {"etc/systemd/system/service.d/all.conf", reset},
		"indented":                            {"etc/systemd/system/" + unit + ".d/override.conf", "[Service]\n  ExecStart=\n\tExecStart=/b serve --state-dir /srv/A\n"},
		"with a space before the =":           {"etc/systemd/system/" + unit + ".d/override.conf", "[Service]\nExecStart = /b serve --state-dir /srv/A\n"},
		"adding a second command":             {"etc/systemd/system/" + unit + ".d/override.conf", "[Service]\nType=oneshot\nExecStart=/b serve --state-dir /srv/A\n"},
		"the same command again":              {"etc/systemd/system/" + unit + ".d/override.conf", "[Service]\nExecStart=/usr/local/bin/6net serve --state-dir /var/lib/6net --interface\n"},
		"among others that set none":          {"etc/systemd/system/" + unit + ".d/50-b.conf", reset},
		// systemd joins a line that ends in a backslash to the next, and
		// reads the two as the key and its value.
		"split from its = by a line end": {"etc/systemd/system/" + unit + ".d/override.conf", "[Service]\nExecStart\\\n=/b serve --state-dir /srv/A\n"},
	} {
		o, unitPath := installed(t, "linux")
		path := filepath.Join(o.Root, dropIn.path)
		putUnit(t, path, dropIn.text)
		putUnit(t, filepath.Join(filepath.Dir(path), "10-a.conf"), "[Service]\nLimitNOFILE=65536\n")
		for what, read := range map[string]func() (any, error){
			"UnitStateDir": func() (any, error) { return UnitStateDir(asLoaded(o)) },
			"RunsStateDir": func() (any, error) { return RunsStateDir(asLoaded(o)) },
		} {
			got, err := read()
			if err == nil {
				t.Errorf("%s: %s read %v from a unit with a drop-in that sets ExecStart", name, what, got)
				continue
			}
			for _, want := range []string{unitPath, path} {
				if !strings.Contains(err.Error(), want) {
					t.Errorf("%s: %s does not name %s: %v", name, what, want, err)
				}
			}
		}
		// The directory the drop-in names is not known to be the service's
		// either: nothing is read from a drop-in.
		o.StateDir = "/srv/A"
		if got, err := RunsStateDir(asLoaded(o)); got || err == nil {
			t.Errorf("%s: asked about the drop-in's directory: %t, %v", name, got, err)
		}
	}

	// launchd has no drop-ins, and a directory that looks like one is nothing
	// to it.
	o, _ := installed(t, "darwin")
	putUnit(t, filepath.Join(o.Root, "etc/systemd/system", unit+".d", "override.conf"), reset)
	if got, err := UnitStateDir(asLoaded(o)); err != nil || got != "/var/lib/6net" {
		t.Errorf("darwin: %q, %v", got, err)
	}
}

// A drop-in that sets no ExecStart leaves the command as the unit has it.
func TestUnitStateDirPassesOverADropInThatSetsNoExecStart(t *testing.T) {
	unit := "6net-connector.service"
	o := Options{GOOS: "linux", Root: t.TempDir(), StateDir: "/var/lib/6net", Interface: true, BinaryPath: "/usr/local/bin/6net"}
	installUnit(t, o)
	for path, text := range map[string]string{
		"etc/systemd/system/" + unit + ".d/limits.conf":      "[Service]\nLimitNOFILE=65536\nMemoryMax=1G\n",
		"etc/systemd/system/" + unit + ".d/environment.conf": "[Service]\nEnvironment=STATE=/srv/A\nEnvironmentFile=-/etc/default/6net\n",
		"etc/systemd/system/" + unit + ".d/others.conf":      "[Service]\nExecStartPre=/bin/true\nExecStartPost=/bin/true\nExecStop=/bin/true\nExecStartX=/bin/true\n",
		"etc/systemd/system/" + unit + ".d/comments.conf":    "[Service]\n#ExecStart=/b serve --state-dir /srv/A\n; ExecStart=/b serve --state-dir /srv/A\n# sets no ExecStart=\nDescription=ExecStart=/b\n",
		"etc/systemd/system/" + unit + ".d/case.conf":        "[Service]\nexecstart=/b serve --state-dir /srv/A\nEXECSTART=/b\n",
		// Not a drop-in: systemd reads only *.conf, and only of this unit.
		"etc/systemd/system/" + unit + ".d/override.conf.bak":      "[Service]\nExecStart=/b serve --state-dir /srv/A\n",
		"etc/systemd/system/" + unit + ".d/README":                 "ExecStart=/b serve --state-dir /srv/A\n",
		"etc/systemd/system/other.service.d/override.conf":         "[Service]\nExecStart=/b serve --state-dir /srv/A\n",
		"etc/systemd/system/6net-connector.socket.d/override.conf": "[Service]\nExecStart=/b serve --state-dir /srv/A\n",
		"etc/systemd/system/6net-other-.service.d/override.conf":   "[Service]\nExecStart=/b serve --state-dir /srv/A\n",
		"etc/systemd/user/" + unit + ".d/override.conf":            "[Service]\nExecStart=/b serve --state-dir /srv/A\n",
	} {
		putUnit(t, filepath.Join(o.Root, path), text)
	}
	if got, err := UnitStateDir(asLoaded(o)); err != nil || got != "/var/lib/6net" {
		t.Fatalf("UnitStateDir = %q, %v", got, err)
	}
	if got, err := RunsStateDir(asLoaded(o)); err != nil || !got {
		t.Fatalf("RunsStateDir = %t, %v", got, err)
	}

	// A drop-in that is a link to nothing sets nothing, and systemd 252 lists
	// it among the unit's drop-ins and says the unit needs reloading for as
	// long as it is there. It is not passed over.
	dangling := filepath.Join(o.Root, "etc/systemd/system", unit+".d", "masked.conf")
	if err := os.Symlink(filepath.Join(o.Root, "nowhere"), dangling); err != nil {
		t.Fatal(err)
	}
	if got, err := RunsStateDir(asLoaded(o)); got || err == nil || !strings.Contains(err.Error(), dangling) {
		t.Fatalf("with a drop-in that is a link to nothing: %t, %v", got, err)
	}
}

// A drop-in that cannot be read may set ExecStart.
func TestUnitStateDirDoesNotGuessAtADropInItCannotRead(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root reads every file")
	}
	unit := "6net-connector.service"
	for name, shut := range map[string]func(t *testing.T, root string) string{
		"a drop-in": func(t *testing.T, root string) string {
			path := filepath.Join(root, "etc/systemd/system", unit+".d", "override.conf")
			putUnit(t, path, "[Service]\nLimitNOFILE=1\n")
			if err := os.Chmod(path, 0); err != nil {
				t.Fatal(err)
			}
			return path
		},
		"a directory of them": func(t *testing.T, root string) string {
			dir := filepath.Join(root, "run/systemd/system", unit+".d")
			putUnit(t, filepath.Join(dir, "override.conf"), "[Service]\nLimitNOFILE=1\n")
			if err := os.Chmod(dir, 0); err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { _ = os.Chmod(dir, 0o700) })
			return dir
		},
	} {
		o := Options{GOOS: "linux", Root: t.TempDir(), StateDir: "/var/lib/6net", Interface: true, BinaryPath: "/usr/local/bin/6net"}
		unitPath := installUnit(t, o)
		path := shut(t, o.Root)
		got, err := RunsStateDir(asLoaded(o))
		if got || err == nil || !strings.Contains(err.Error(), unitPath) || !strings.Contains(err.Error(), path) {
			t.Errorf("%s that cannot be read: %t, %v", name, got, err)
		}
	}
}

func TestDropInDirsAreTheOnesSystemdReads(t *testing.T) {
	for unit, want := range map[string][]string{
		"6net-connector.service": {"6net-connector.service.d", "6net-.service.d", "service.d"},
		"a-b-c.service":          {"a-b-c.service.d", "a-b-.service.d", "a-.service.d", "service.d"},
		"plain.service":          {"plain.service.d", "service.d"},
	} {
		if got := dropInDirs(unit); strings.Join(got, " ") != strings.Join(want, " ") {
			t.Errorf("dropInDirs(%q) = %v, want %v", unit, got, want)
		}
	}
}

// The file is read as systemd reads it, before systemd is asked anything: an
// ExecStart that is not in [Service] is not one systemd runs, and the reader
// says so itself, whatever systemd would go on to answer.
func TestTheFileReaderTakesExecStartFromServiceOnly(t *testing.T) {
	const ours = "ExecStart=/b serve --state-dir /a --interface\n"
	for name, unit := range map[string]string{
		"in [Unit] and nowhere else":      "[Unit]\n" + ours + "[Service]\nType=simple\n",
		"before any section":              ours + "[Service]\nType=simple\n",
		"in [Install], after [Service]":   "[Service]\nType=simple\n[Install]\n" + ours,
		"ours, and one more in [Unit]":    "[Unit]\nExecStart=/b serve --state-dir /srv/A --interface\n[Service]\n" + ours,
		"ours, and one more in [Install]": "[Service]\n" + ours + "[Install]\nExecStart=/b serve --state-dir /srv/A --interface\n",
		"in a section spelled otherwise":  "[service]\n" + ours,
	} {
		if got, err := systemdCommand(unit); err == nil || !strings.Contains(err.Error(), "outside [Service]") {
			t.Errorf("%s: read as %+v, %v: want a refusal that says it is outside [Service]", name, got, err)
		}
	}
	got, err := systemdCommand("[Unit]\nDescription=x\n\n[Service]\nType=simple\n" + ours + "\n[Install]\nWantedBy=multi-user.target\n")
	if err != nil || got.dir != "/a" || got.binary != "/b" || !got.iface {
		t.Fatalf("the unit as it is written: %+v, %v", got, err)
	}
}
