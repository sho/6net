package supervise

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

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
		"/var/lib/6net/",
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
		"/var/lib/tab\there/6net",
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
	// The program is a word of its own kind: systemd reads no variable in it.
	// A property list holds a line break in a string. A systemd unit holds
	// none, and is not rendered for one (RenderSystemd).
	lineBreaks := map[string][]string{"darwin": {"/var/lib/new\nline/6net", "/var/lib/cr\rhere/6net"}}
	binaries := []string{"/opt/6 net/bin/6net", "/opt/a$b/${c}/$$/100%/6net"}
	for _, goos := range []string{"linux", "darwin"} {
		for _, iface := range []bool{true, false} {
			for _, binary := range binaries {
				for _, dir := range append(dirs[:len(dirs):len(dirs)], lineBreaks[goos]...) {
					o := Options{GOOS: goos, Root: t.TempDir(), StateDir: dir, Interface: iface, BinaryPath: binary}
					installUnit(t, o)
					got, err := UnitStateDir(o)
					if err != nil || got != dir {
						t.Errorf("%s, interface %t, binary %q: a unit rendered for %q read back as %q, %v", goos, iface, binary, dir, got, err)
					}
					// The directory asked about plays no part in what is read.
					o.StateDir = "/somewhere/else"
					if got, err := UnitStateDir(o); err != nil || got != dir {
						t.Errorf("%s: asked about another directory, %q read back as %q, %v", goos, dir, got, err)
					}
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
				"UnitStateDir": func() (any, error) { return UnitStateDir(o) },
				"RunsStateDir": func() (any, error) { return RunsStateDir(o) },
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
		got, err := UnitStateDir(o)
		if err == nil || !strings.Contains(err.Error(), path) || !strings.Contains(err.Error(), "`$$`") {
			t.Errorf("ExecStart=%s read back as %q, %v", command, got, err)
		}
		if got, err := RunsStateDir(o); got || err == nil {
			t.Errorf("ExecStart=%s: asked whether it runs a directory, %t, %v", command, got, err)
		}
	}
	// The program is not an argument: a `$` in it stands as it is, and two
	// are two.
	for _, command := range []string{
		"/opt/a$b/6net serve --state-dir /var/lib/6net --interface",
		"/opt/a$$b/${c}/6net serve --state-dir /var/lib/6net --interface",
	} {
		o, _ := unitWith(command)
		if got, err := UnitStateDir(o); err != nil || got != "/var/lib/6net" {
			t.Errorf("ExecStart=%s read back as %q, %v", command, got, err)
		}
	}
}

func TestUnitStateDirSaysWhenThereIsNoUnitToRead(t *testing.T) {
	for _, goos := range []string{"linux", "darwin"} {
		o := Options{GOOS: goos, Root: t.TempDir(), StateDir: "/a"}.withDefaults()
		p, _ := platformFor(o)
		if _, err := UnitStateDir(o); err == nil || !strings.Contains(err.Error(), p.unitPath) || !strings.Contains(err.Error(), "cannot be read") {
			t.Errorf("%s, no unit: %v", goos, err)
		}
		if err := os.MkdirAll(p.unitPath, 0o755); err != nil {
			t.Fatal(err)
		}
		if _, err := RunsStateDir(o); err == nil || !strings.Contains(err.Error(), p.unitPath) {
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

	type pair struct{ unit, asked string }
	same := map[string]pair{
		"the same path":                           {real, real},
		"a trailing slash":                        {real, real + "/"},
		"a way round through ..":                  {real, filepath.Join(base, "real") + "/other/../state"},
		"a link to it, asked about":               {real, link},
		"a link to it, in the unit":               {link, real},
		"a link to its parent":                    {real, filepath.Join(parentLink, "state")},
		"two links to it":                         {link, filepath.Join(parentLink, "state")},
		"its real path, as macOS's /var resolves": {real, resolved},
		"the same path to a directory not there":  {filepath.Join(base, "gone"), filepath.Join(base, "gone") + "/"},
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
				got, err := RunsStateDir(Options{GOOS: goos, Root: root, StateDir: c.asked})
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
		got, err := RunsStateDir(Options{GOOS: goos, Root: root, StateDir: mine})
		if got || err == nil {
			t.Fatalf("%s: %t, %v", goos, got, err)
		}
		for _, want := range []string{path, hidden, mine} {
			if !strings.Contains(err.Error(), want) {
				t.Errorf("%s: the error does not name %s: %v", goos, want, err)
			}
		}
		// The same path needs no looking.
		if got, err := RunsStateDir(Options{GOOS: goos, Root: root, StateDir: hidden}); !got || err != nil {
			t.Errorf("%s, the same path: %t, %v", goos, got, err)
		}
	}
}
