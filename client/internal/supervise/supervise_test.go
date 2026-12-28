package supervise

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/exitcodes"
)

// installed is the unit the golden files were rendered from. Every path is
// absolute, as a real installation's would be.
func installed() Unit {
	return Unit{
		BinaryPath: "/usr/local/bin/6net",
		StateDir:   "/var/lib/6net",
		Label:      "io.6net.connector",
		LogDir:     "/var/log/6net",
	}
}

func golden(t *testing.T, name string) string {
	t.Helper()
	b, err := os.ReadFile(filepath.Join("testdata", name))
	if err != nil {
		t.Fatalf("read golden: %v", err)
	}
	return string(b)
}

func TestLaunchdPlistMatchesGolden(t *testing.T) {
	got, err := RenderLaunchd(installed())
	if err != nil {
		t.Fatalf("RenderLaunchd: %v", err)
	}
	if want := golden(t, "io.6net.connector.plist"); got != want {
		t.Fatalf("RenderLaunchd() =\n%s\nwant\n%s", got, want)
	}
}

func TestSystemdUnitMatchesGolden(t *testing.T) {
	got, err := RenderSystemd(installed())
	if err != nil {
		t.Fatalf("RenderSystemd: %v", err)
	}
	if want := golden(t, "6net-connector.service"); got != want {
		t.Fatalf("RenderSystemd() =\n%s\nwant\n%s", got, want)
	}
}

// interfaceUnit is the same installation run with a real network interface. The
// goldens it renders differ from installed()'s only where the interface's need
// for root and a writable /etc says they must.
func interfaceUnit() Unit {
	u := installed()
	u.Interface = true
	return u
}

func TestLaunchdInterfacePlistMatchesGolden(t *testing.T) {
	got, err := RenderLaunchd(interfaceUnit())
	if err != nil {
		t.Fatalf("RenderLaunchd: %v", err)
	}
	if want := golden(t, "interface.plist"); got != want {
		t.Fatalf("RenderLaunchd() =\n%s\nwant\n%s", got, want)
	}
}

func TestSystemdInterfaceUnitMatchesGolden(t *testing.T) {
	got, err := RenderSystemd(interfaceUnit())
	if err != nil {
		t.Fatalf("RenderSystemd: %v", err)
	}
	if want := golden(t, "interface.service"); got != want {
		t.Fatalf("RenderSystemd() =\n%s\nwant\n%s", got, want)
	}
}

// A refusal is not a reason to start again. exitcodes says so in prose; the
// unit has to say so in a line systemd reads, and the numbers in that line
// have to be the ones the binary actually exits with — so they are asserted
// against the constants, not against literals a later edit could drift from.
func TestSystemdPreventsRestartOnRefusals(t *testing.T) {
	got, err := RenderSystemd(installed())
	if err != nil {
		t.Fatalf("RenderSystemd: %v", err)
	}

	if strings.Contains(got, "Restart=always") {
		t.Errorf("RenderSystemd() still has Restart=always:\n%s", got)
	}
	if !strings.Contains(got, "\nRestart=on-failure\n") {
		t.Errorf("RenderSystemd() has no Restart=on-failure:\n%s", got)
	}

	want := fmt.Sprintf("\nRestartPreventExitStatus=%d %d %d %d\n",
		exitcodes.Usage, exitcodes.EnrollRefused, exitcodes.MaterialExpired, exitcodes.CapverTooOld)
	if !strings.Contains(got, want) {
		t.Errorf("RenderSystemd() has no %q:\n%s", strings.TrimSpace(want), got)
	}

	// Temporary and Restart mean "start me again"; preventing them would
	// strand a node that asked to be restarted.
	for _, code := range []int{exitcodes.Temporary, exitcodes.Restart} {
		if strings.Contains(want, fmt.Sprintf(" %d", code)) {
			t.Errorf("RestartPreventExitStatus prevents %d, which means start me again", code)
		}
	}
}

// launchd cannot be told which exit codes to give up on. What it can be told
// is not to restart a clean exit, and not to restart faster than every 30s.
func TestLaunchdThrottlesAndStopsOnCleanExit(t *testing.T) {
	got, err := RenderLaunchd(installed())
	if err != nil {
		t.Fatalf("RenderLaunchd: %v", err)
	}

	if strings.Contains(got, "<key>KeepAlive</key>\n\t<true/>") {
		t.Errorf("RenderLaunchd() still has an unconditional KeepAlive:\n%s", got)
	}
	if want := "<key>KeepAlive</key>\n\t<dict>\n\t\t<key>SuccessfulExit</key>\n\t\t<false/>\n\t</dict>"; !strings.Contains(got, want) {
		t.Errorf("RenderLaunchd() has no SuccessfulExit=false KeepAlive dict:\n%s", got)
	}
	if want := "<key>ThrottleInterval</key>\n\t<integer>30</integer>"; !strings.Contains(got, want) {
		t.Errorf("RenderLaunchd() has no 30s ThrottleInterval:\n%s", got)
	}
}

// systemd splits ExecStart and its space-separated path lists on whitespace,
// so an unquoted directory with a space in it becomes two arguments: `serve`
// exits Usage, which the unit prevents restarting, and the service stays down
// for a reason nothing in it explains.
func TestSystemdQuotesADirectoryWithASpaceInIt(t *testing.T) {
	u := installed()
	u.StateDir = "/var/lib/6net node"

	got, err := RenderSystemd(u)
	if err != nil {
		t.Fatalf("RenderSystemd: %v", err)
	}

	want := "\nExecStart=/usr/local/bin/6net serve --state-dir \"/var/lib/6net node\"\n"
	if !strings.Contains(got, want) {
		t.Errorf("RenderSystemd() has no %q:\n%s", strings.TrimSpace(want), got)
	}
	want = "\nReadWritePaths=\"/var/lib/6net node\" /var/log/6net\n"
	if !strings.Contains(got, want) {
		t.Errorf("RenderSystemd() has no %q:\n%s", strings.TrimSpace(want), got)
	}
}

// A binary path with a space in it is the first word of ExecStart, and an
// unquoted one names a program that does not exist.
func TestSystemdQuotesABinaryPathWithASpaceInIt(t *testing.T) {
	u := installed()
	u.BinaryPath = "/opt/6net tools/connector"

	got, err := RenderSystemd(u)
	if err != nil {
		t.Fatalf("RenderSystemd: %v", err)
	}
	if want := "\nExecStart=\"/opt/6net tools/connector\" serve "; !strings.Contains(got, want) {
		t.Errorf("RenderSystemd() has no %q:\n%s", strings.TrimSpace(want), got)
	}
}

// The quoting is systemd's C-style one, and it only speaks when spoken to:
// every path a real installation uses comes through untouched, which is what
// keeps the golden units byte-identical.
func TestQuoteArgSpeaksOnlyWhenItMustAndEscapesWhenItDoes(t *testing.T) {
	for _, c := range []struct{ in, want string }{
		{"/var/lib/6net", "/var/lib/6net"},
		{"/usr/local/bin/6net", "/usr/local/bin/6net"},
		{"", ""},
		{"/var/lib/%n", "/var/lib/%%n"},
		{"/opt/%i tools/6net", `"/opt/%%i tools/6net"`},
		{"/var/lib/6net node", `"/var/lib/6net node"`},
		{"/var/lib/a\tb", "\"/var/lib/a\tb\""},
		{`/var/lib/say "hi"`, `"/var/lib/say \"hi\""`},
		{`/var/lib/back\slash`, `"/var/lib/back\\slash"`},
		{`/var/lib/it's`, `"/var/lib/it's"`},
	} {
		if got := quoteArg(c.in); got != c.want {
			t.Errorf("quoteArg(%q) = %q, want %q", c.in, got, c.want)
		}
		if got := quoteWord(c.in); got != c.want {
			t.Errorf("quoteWord(%q) = %q, want %q", c.in, got, c.want)
		}
	}
}

// systemd puts a variable's value where an argument has `${NAME}`, and makes
// one `$` of two. An argument is written so that neither happens. The program
// and a path list are not arguments: systemd reads a `$` in them as it is.
func TestQuoteArgDoublesADollarAndQuoteWordDoesNot(t *testing.T) {
	for _, c := range []struct{ in, arg, word string }{
		{"/x/$HOME", "/x/$$HOME", "/x/$HOME"},
		{"/x/${HOME}/y", "/x/$${HOME}/y", "/x/${HOME}/y"},
		{"/x/a$$b", "/x/a$$$$b", "/x/a$$b"},
		{"$", "$$", "$"},
		{"/x/${a} b", `"/x/$${a} b"`, `"/x/${a} b"`},
		{"/x/$%", "/x/$$%%", "/x/$%%"},
	} {
		if got := quoteArg(c.in); got != c.arg {
			t.Errorf("quoteArg(%q) = %q, want %q", c.in, got, c.arg)
		}
		if got := quoteWord(c.in); got != c.word {
			t.Errorf("quoteWord(%q) = %q, want %q", c.in, got, c.word)
		}
	}
}

func TestSystemdDoublesADollarOnlyWhereSystemdReadsOne(t *testing.T) {
	u := installed()
	u.BinaryPath = "/opt/ab/6net"
	u.StateDir = "/srv/${site}/6net"
	u.LogDir = "/var/log/$x"

	got, err := RenderSystemd(u)
	if err != nil {
		t.Fatalf("RenderSystemd: %v", err)
	}
	for _, want := range []string{
		"\nExecStart=/opt/ab/6net serve --state-dir /srv/$${site}/6net\n",
		"\nReadWritePaths=/srv/${site}/6net /var/log/$x\n",
	} {
		if !strings.Contains(got, want) {
			t.Errorf("RenderSystemd() has no %q:\n%s", strings.TrimSpace(want), got)
		}
	}

	u.Interface = true
	if got, err = RenderSystemd(u); err != nil {
		t.Fatalf("RenderSystemd: %v", err)
	}
	for _, want := range []string{
		"\nExecStart=/opt/ab/6net serve --state-dir /srv/$${site}/6net --interface\n",
		"\nExecStopPost=/opt/ab/6net cleanup --interface\n",
	} {
		if !strings.Contains(got, want) {
			t.Errorf("RenderSystemd() has no %q:\n%s", strings.TrimSpace(want), got)
		}
	}
}

// launchd takes its arguments as a list of separate strings, so a space in a
// path needs no quoting there — only the XML escaping it already does. Asserted
// so that the platforms' different answers to the same problem stay honest.
func TestLaunchdCarriesASpacedPathAsOneArgument(t *testing.T) {
	u := installed()
	u.StateDir = "/var/lib/6net node"

	got, err := RenderLaunchd(u)
	if err != nil {
		t.Fatalf("RenderLaunchd: %v", err)
	}
	if want := "<string>/var/lib/6net node</string>"; !strings.Contains(got, want) {
		t.Errorf("RenderLaunchd() has no %q:\n%s", want, got)
	}
}

// A supervisor unit pointing at a relative path is a unit that starts the
// wrong binary after a `cd` — or nothing at all.
func TestRenderRefusesARelativeBinaryPath(t *testing.T) {
	u := installed()
	u.BinaryPath = "connector"

	if _, err := RenderLaunchd(u); err == nil {
		t.Fatal("RenderLaunchd(relative binary) = nil error, want a refusal")
	} else if !strings.Contains(err.Error(), "BinaryPath") {
		t.Fatalf("RenderLaunchd error = %v, want it to name BinaryPath", err)
	}

	if _, err := RenderSystemd(u); err == nil {
		t.Fatal("RenderSystemd(relative binary) = nil error, want a refusal")
	} else if !strings.Contains(err.Error(), "BinaryPath") {
		t.Fatalf("RenderSystemd error = %v, want it to name BinaryPath", err)
	}
}

func TestRenderRefusesAnEmptyField(t *testing.T) {
	for _, tc := range []struct {
		name  string
		unit  func(Unit) Unit
		wants string
	}{
		{"state dir", func(u Unit) Unit { u.StateDir = ""; return u }, "StateDir"},
		{"label", func(u Unit) Unit { u.Label = ""; return u }, "Label"},
		{"log dir", func(u Unit) Unit { u.LogDir = ""; return u }, "LogDir"},
		{"binary path", func(u Unit) Unit { u.BinaryPath = ""; return u }, "BinaryPath"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			u := tc.unit(installed())

			if _, err := RenderLaunchd(u); err == nil {
				t.Fatal("RenderLaunchd = nil error, want a refusal")
			} else if !strings.Contains(err.Error(), tc.wants) {
				t.Fatalf("RenderLaunchd error = %v, want it to name %s", err, tc.wants)
			}

			if _, err := RenderSystemd(u); err == nil {
				t.Fatal("RenderSystemd = nil error, want a refusal")
			} else if !strings.Contains(err.Error(), tc.wants) {
				t.Fatalf("RenderSystemd error = %v, want it to name %s", err, tc.wants)
			}
		})
	}
}

// systemd reads a unit a line at a time, whatever the quotes, and will not
// load one with a line break inside a word. Install renders before it writes
// anything, so this is where such a path is refused.
func TestRenderSystemdRefusesALineBreakInAPath(t *testing.T) {
	for _, tc := range []struct {
		name  string
		unit  func(Unit) Unit
		wants string
	}{
		{"a newline in the state directory", func(u Unit) Unit { u.StateDir = "/var/lib/new\nline/6net"; return u }, "the state directory"},
		{"a carriage return in the state directory", func(u Unit) Unit { u.StateDir = "/var/lib/cr\rhere/6net"; return u }, "the state directory"},
		{"a newline in the log directory", func(u Unit) Unit { u.LogDir = "/var/log/new\nline"; return u }, "the log directory"},
		{"a carriage return in the log directory", func(u Unit) Unit { u.LogDir = "/var/log/cr\rhere"; return u }, "the log directory"},
	} {
		for _, iface := range []bool{false, true} {
			u := tc.unit(installed())
			u.Interface = iface
			got, err := RenderSystemd(u)
			if err == nil || got != "" {
				t.Errorf("%s, interface %t: RenderSystemd wrote a unit:\n%s", tc.name, iface, got)
				continue
			}
			if !strings.Contains(err.Error(), tc.wants) || !strings.Contains(err.Error(), "line break") {
				t.Errorf("%s: the refusal does not say what is wrong: %v", tc.name, err)
			}
		}
	}
	// Nothing else in a directory's name is refused: systemd 252 and 257
	// both hand the daemon each of these as it was given.
	for _, dir := range []string{"/var/lib/tab\there/6net", `/var/lib/"q"/it's/back\slash/$x/${y}/6net`, "/var/lib/bell\a/\x01/\x7f/6net"} {
		u := installed()
		u.StateDir, u.LogDir = dir, dir
		if _, err := RenderSystemd(u); err != nil {
			t.Errorf("RenderSystemd refused the directory %q: %v", dir, err)
		}
	}
}

// systemd 252 does not start a program whose path it had to unquote, and
// starts one with a `$` in its path under another name. So the program's path
// is held to more than a directory's is, and the refusal names the character.
func TestRenderSystemdRefusesABinaryPathSystemdWillNotStart(t *testing.T) {
	for path, names := range map[string]string{
		`/opt/"six"/6net`:      `a double quote (")`,
		`/opt/it's/6net`:       `a single quote (')`,
		`/opt/back\slash/6net`: `a backslash (\)`,
		`/opt/$x/6net`:         `a dollar sign ($)`,
		`/opt/${x}/6net`:       `a dollar sign ($)`,
		`/opt/a$$b/6net`:       `a dollar sign ($)`,
		"/opt/tab\there/6net":  `a control character ('\t')`,
		"/opt/new\nline/6net":  `a control character ('\n')`,
		"/opt/cr\rhere/6net":   `a control character ('\r')`,
		"/opt/bell\a/6net":     `a control character ('\a')`,
		"/opt/one\x01/6net":    `a control character ('\x01')`,
		"/opt/del\x7f/6net":    `a control character ('\x7f')`,
		"/opt/nel\u0085/6net":  `a control character ('\u0085')`,
	} {
		for _, iface := range []bool{false, true} {
			u := installed()
			u.BinaryPath, u.Interface = path, iface
			got, err := RenderSystemd(u)
			if err == nil || got != "" {
				t.Errorf("binary %q, interface %t: RenderSystemd wrote a unit:\n%s", path, iface, got)
				continue
			}
			if !strings.Contains(err.Error(), "the binary's path") || !strings.Contains(err.Error(), names) {
				t.Errorf("binary %q: the refusal does not name %s: %v", path, names, err)
			}
		}
	}
	for _, path := range []string{"/usr/local/bin/6net", "/opt/6net tools/6net", "/opt/100%/6net", "/opt/a&b/<c>/6net", "/opt/データ/café/6net"} {
		u := installed()
		u.BinaryPath = path
		if _, err := RenderSystemd(u); err != nil {
			t.Errorf("RenderSystemd refused the binary %q: %v", path, err)
		}
	}
}

// systemd 252 does not load a unit with a byte in it that is not UTF-8: its
// LoadState is "error", and the service never starts. So no path is written
// into one that is not UTF-8, the program's or a directory's, and nothing is
// written at all.
func TestRenderSystemdRefusesAPathThatIsNotUTF8(t *testing.T) {
	fields := map[string]func(*Unit, string){
		"the state directory": func(u *Unit, bad string) { u.StateDir = "/var/lib/" + bad + "/6net" },
		"the binary's path":   func(u *Unit, bad string) { u.BinaryPath = "/opt/" + bad + "/6net" },
		"the log directory":   func(u *Unit, bad string) { u.LogDir = "/var/log/" + bad },
	}
	for _, bad := range []string{"not\xffutf8", "half\xe3\x83", "\xc0\xaf", "surrogate\xed\xa0\x80"} {
		for name, set := range fields {
			for _, iface := range []bool{false, true} {
				u := installed()
				u.Interface = iface
				set(&u, bad)
				got, err := RenderSystemd(u)
				if err == nil || got != "" {
					t.Errorf("%s with %q, interface %t: RenderSystemd wrote a unit:\n%s", name, bad, iface, got)
					continue
				}
				if !strings.Contains(err.Error(), name) || !strings.Contains(err.Error(), "is not UTF-8") {
					t.Errorf("%s with %q: the refusal does not say what is wrong: %v", name, bad, err)
				}
			}
		}
	}
	// What is UTF-8 is written, whatever script it is in.
	u := installed()
	u.StateDir, u.LogDir, u.BinaryPath = "/srv/データ/café/6net", "/var/log/Ünïcödé", "/opt/データ/6net"
	if _, err := RenderSystemd(u); err != nil {
		t.Errorf("RenderSystemd refused paths that are UTF-8: %v", err)
	}
}

// A property list is XML. What XML cannot write, escapeXML writes as U+FFFD,
// and the daemon would be started on a directory with another name than the
// one given, and read back as running that one.
func TestRenderLaunchdRefusesWhatAPropertyListCannotHold(t *testing.T) {
	fields := map[string]func(*Unit, string){
		"the state directory": func(u *Unit, bad string) { u.StateDir = "/var/lib/" + bad + "/6net" },
		"the binary's path":   func(u *Unit, bad string) { u.BinaryPath = "/opt/" + bad + "/6net" },
		"the log directory":   func(u *Unit, bad string) { u.LogDir = "/var/log/" + bad },
	}
	for bad, says := range map[string]string{
		"new\nline":    `a control character in it ('\n')`,
		"cr\rhere":     `a control character in it ('\r')`,
		"tab\there":    `a control character in it ('\t')`,
		"nul\x00":      `a control character in it ('\x00')`,
		"one\x01":      `a control character in it ('\x01')`,
		"escape\x1b[m": `a control character in it ('\x1b')`,
		"del\x7f":      `a control character in it ('\x7f')`,
		"nel\u0085":    `a control character in it ('\u0085')`,
		"fffe\ufffe":   `a character in it that XML leaves out ('\ufffe')`,
		"ffff\uffff":   `a character in it that XML leaves out ('\uffff')`,
		"not\xffutf8":  "is not UTF-8",
		"half\xe3\x83": "is not UTF-8",
	} {
		for name, set := range fields {
			for _, iface := range []bool{false, true} {
				u := installed()
				u.Interface = iface
				set(&u, bad)
				got, err := RenderLaunchd(u)
				if err == nil || got != "" {
					t.Errorf("%s with %q, interface %t: RenderLaunchd wrote a property list:\n%s", name, bad, iface, got)
					continue
				}
				if !strings.Contains(err.Error(), name) || !strings.Contains(err.Error(), says) {
					t.Errorf("%s with %q: the refusal does not say that it %s: %v", name, bad, says, err)
				}
			}
		}
	}
	// What it does hold comes back out of it as it went in.
	for _, good := range []string{"6net node", "a&b", "<c>", `"q"`, "it's", `back\slash`, "$x", "${y}", "100%", "データ", "café", "fffd\ufffd", "\U0001F600"} {
		for name, set := range fields {
			u := installed()
			set(&u, good)
			got, err := RenderLaunchd(u)
			if err != nil {
				t.Errorf("%s with %q: RenderLaunchd refused it: %v", name, good, err)
				continue
			}
			if name != "the state directory" {
				continue
			}
			if dir, err := launchdStateDir(got); err != nil || dir != u.StateDir {
				t.Errorf("a property list rendered for %q reads back as %q, %v", u.StateDir, dir, err)
			}
		}
	}
}

// A unit is written for a state directory's plain path and no other: the
// daemon makes the path plain before it uses it, so a unit that named it
// another way would name a directory by a path nothing else knows it by.
func TestAUnitIsNotRenderedForAPathThatIsNotPlain(t *testing.T) {
	for _, dir := range []string{"/var/lib/6net/", "/var/lib/x/../6net", "/var//lib/6net", "/var/lib/./6net", "/var/lib/6net/."} {
		u := installed()
		u.StateDir = dir
		for name, render := range map[string]func(Unit) (string, error){"RenderSystemd": RenderSystemd, "RenderLaunchd": RenderLaunchd} {
			got, err := render(u)
			if err == nil || got != "" || !strings.Contains(err.Error(), "plain path") {
				t.Errorf("%s for %q = %q, %v: want a refusal that says the path is not plain", name, dir, got, err)
			}
		}
	}
}

// A service is given a /tmp of its own unless that is where its state is
// kept, by name or by where the path leads: with one, the daemon would be
// started on an empty directory of the same name.
func TestRenderSystemdGivesNoPrivateTmpToAStateDirectoryInOne(t *testing.T) {
	for _, tc := range []struct {
		dir, found string
		private    bool
	}{
		{"/var/lib/6net", "", true},
		{"/tmp", "", false},
		{"/tmp/6net", "", false},
		{"/tmp/a/b/6net", "", false},
		{"/var/tmp/6net", "", false},
		{"/tmpfoo/6net", "", true},
		{"/var/tmp.d/6net", "", true},
		{"/srv/tmp/6net", "", true},
		{"/var/lib/6net", "/tmp/elsewhere/6net", false},
		{"/var/lib/6net", "/var/tmp/6net", false},
		{"/var/lib/6net", "/data/6net", true},
		{"/tmp/link/6net", "/srv/6net", false},
	} {
		for _, iface := range []bool{true, false} {
			u := installed()
			u.StateDir, u.StateDirFound, u.Interface = tc.dir, tc.found, iface
			text, err := RenderSystemd(u)
			if err != nil {
				t.Fatalf("%q: %v", tc.dir, err)
			}
			if got := strings.Contains(text, "\nPrivateTmp=true\n"); got != tc.private {
				t.Errorf("state directory %q, found at %q, interface %t: PrivateTmp written %t, want %t", tc.dir, tc.found, iface, got, tc.private)
			}
			if strings.Contains(text, tc.found) && tc.found != "" {
				t.Errorf("state directory %q: the unit names %q, where its links lead", tc.dir, tc.found)
			}
		}
	}
}
