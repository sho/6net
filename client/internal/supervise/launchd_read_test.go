package supervise

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// launchd cannot be asked what it runs, so a plist is this program's only
// when it is, byte for byte, what the renderer writes for the command in it.
// A key that gives the daemon another root or another program is refused
// without being looked for by name, and so is any other change.
func TestAPlistIsReadOnlyWhenItIsWhatTheRendererWrites(t *testing.T) {
	for _, iface := range []bool{true, false} {
		u := Unit{Label: DefaultLabel, BinaryPath: "/usr/local/bin/6net", StateDir: "/var/lib/6 net & co", LogDir: "/var/log/6net", Interface: iface}
		written, err := RenderLaunchd(u)
		if err != nil {
			t.Fatal(err)
		}
		o := Options{GOOS: "darwin", Root: t.TempDir(), StateDir: u.StateDir}.withDefaults()
		p, err := platformFor(o)
		if err != nil {
			t.Fatal(err)
		}
		putUnit(t, p.unitPath, written)
		if got, err := UnitStateDir(o); err != nil || got != u.StateDir {
			t.Fatalf("interface %t: the plist as it is written reads as %q, %v", iface, got, err)
		}
		if runs, err := RunsStateDir(o); err != nil || !runs {
			t.Fatalf("interface %t: RunsStateDir = %t, %v", iface, runs, err)
		}

		end := "</dict>\n</plist>\n"
		add := func(key string) string {
			if !strings.HasSuffix(written, end) {
				t.Fatalf("the plist does not end as expected:\n%s", written)
			}
			return strings.TrimSuffix(written, end) + key + end
		}
		change := func(old, new string) string {
			if strings.Count(written, old) != 1 {
				t.Fatalf("the plist has %q %d times", old, strings.Count(written, old))
			}
			return strings.Replace(written, old, new, 1)
		}
		for name, text := range map[string]string{
			"RootDirectory added":        add("\t<key>RootDirectory</key>\n\t<string>/b</string>\n"),
			"Program added":              add("\t<key>Program</key>\n\t<string>/opt/wrapper</string>\n"),
			"WorkingDirectory added":     add("\t<key>WorkingDirectory</key>\n\t<string>/b</string>\n"),
			"EnvironmentVariables added": add("\t<key>EnvironmentVariables</key>\n\t<dict>\n\t\t<key>SIXNET_STATE_DIR</key>\n\t\t<string>/b</string>\n\t</dict>\n"),
			"UserName added":             add("\t<key>UserName</key>\n\t<string>nobody</string>\n"),
			"a key nobody has heard of":  add("\t<key>SomethingNew</key>\n\t<true/>\n"),
			"Program added first":        change("<dict>\n\t<key>Label</key>", "<dict>\n\t<key>Program</key>\n\t<string>/opt/wrapper</string>\n\t<key>Label</key>"),
			"another process type":       change("<string>Interactive</string>", "<string>Background</string>"),
			"another stop limit":         change(launchdStop, "\t<key>ExitTimeOut</key>\n\t<integer>1</integer>\n"),
			"no end to a stop":           change(launchdStop, "\t<key>ExitTimeOut</key>\n\t<integer>0</integer>\n"),
			"KeepAlive taken away":       change("\t<key>KeepAlive</key>\n\t<dict>\n\t\t<key>SuccessfulExit</key>\n\t\t<false/>\n\t</dict>\n", ""),
			"RunAtLoad off":              change("\t<key>RunAtLoad</key>\n\t<true/>", "\t<key>RunAtLoad</key>\n\t<false/>"),
			"its errors sent elsewhere":  change("/var/log/6net/"+DefaultLabel+".err.log", "/b/err.log"),
			"its output sent elsewhere":  change("/var/log/6net/"+DefaultLabel+".out.log", "/b/out.log"),
			"a comment":                  change("<dict>\n\t<key>Label</key>", "<dict>\n\t<!-- edited -->\n\t<key>Label</key>"),
			"a blank line at its end":    written + "\n",
			"no line end at its end":     strings.TrimSuffix(written, "\n"),
			"a byte-order mark":          "\ufeff" + written,
			"carriage returns":           strings.ReplaceAll(written, "\n", "\r\n"),
			"the label twice":            change("\t<key>ProgramArguments</key>", "\t<key>Label</key>\n\t<string>"+DefaultLabel+"</string>\n\t<key>ProgramArguments</key>"),
			"a label that is no string":  change("\t<string>"+DefaultLabel+"</string>\n\t<key>ProgramArguments</key>", "\t<integer>7</integer>\n\t<key>ProgramArguments</key>"),
			"the binary written twice":   change("\t\t<string>/usr/local/bin/6net</string>\n", "\t\t<string>/usr/local/bin/6net</string>\n\t\t<string>/usr/local/bin/6net</string>\n"),
			"another word after":         change("\t</array>", "\t\t<string>--verbose</string>\n\t</array>"),
			"the directory in CDATA":     change("<string>/var/lib/6 net &amp; co</string>", "<string><![CDATA[/var/lib/6 net & co]]></string>"),
		} {
			putUnit(t, p.unitPath, text)
			for what, read := range map[string]func() (any, error){
				"UnitStateDir": func() (any, error) { return UnitStateDir(o) },
				"RunsStateDir": func() (any, error) { return RunsStateDir(o) },
			} {
				got, err := read()
				if err == nil || !strings.Contains(err.Error(), p.unitPath) || !strings.Contains(err.Error(), "is not one this program wrote") {
					t.Errorf("interface %t, %s: %s = %v, %v", iface, name, what, got, err)
				}
			}
		}

		// A plist that is whole and is another label's: launchd knows the job
		// by the label inside, and it would be stopped by the file's.
		other := u
		other.Label = "io.example.other"
		text, err := RenderLaunchd(other)
		if err != nil {
			t.Fatal(err)
		}
		putUnit(t, p.unitPath, text)
		if got, err := UnitStateDir(o); err == nil || !strings.Contains(err.Error(), `its Label is "io.example.other"`) || !strings.Contains(err.Error(), DefaultLabel) {
			t.Errorf("interface %t, another label's plist: %q, %v", iface, got, err)
		}
	}
}

// A plist a client before this one wrote names the directory as it was
// given. It is still read, so that the person is told what to do about it.
func TestAPlistWithADirectoryThatIsNotPlainSaysToInstallAgain(t *testing.T) {
	o := Options{GOOS: "darwin", Root: t.TempDir(), StateDir: "/var/lib/6net"}.withDefaults()
	p, err := platformFor(o)
	if err != nil {
		t.Fatal(err)
	}
	putUnit(t, p.unitPath, renderLaunchd(Unit{Label: DefaultLabel, BinaryPath: "/usr/local/bin/6net", StateDir: "/var/lib/6net/", LogDir: "/var/log/6net", Interface: true}))
	got, err := UnitStateDir(o)
	if err == nil || !strings.Contains(err.Error(), "is not a plain path") || !strings.Contains(err.Error(), "install` again") || !strings.Contains(err.Error(), "--state-dir /var/lib/6net") {
		t.Fatalf("UnitStateDir = %q, %v", got, err)
	}
	if owns, err := OwnsState(o); err != nil || !owns {
		t.Fatalf("OwnsState = %t, %v: install must be able to write that plist over", owns, err)
	}
}

// launchd stops a job by its label, and the plist is all that says which
// state directory a job of that label runs. With no plist nothing is booted
// out: a job that is loaded all the same is said to be there, with the
// command that stops it.
func TestUninstallOnMacOSBootsOutNothingWithNoPlist(t *testing.T) {
	const print = "launchctl print system/io.6net.connector"
	discovery := func(t *testing.T, opts Options) string {
		t.Helper()
		path := filepath.Join(opts.StateDir, "discovery.json")
		if err := os.MkdirAll(opts.StateDir, 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte("{}"), 0o600); err != nil {
			t.Fatal(err)
		}
		return path
	}

	t.Run("and no job loaded", func(t *testing.T) {
		opts := options(t, "darwin")
		left := discovery(t, opts)
		var out strings.Builder
		opts.Out = &out
		runner := &fakeRunner{}
		if err := Uninstall(context.Background(), opts, runner); err != nil {
			t.Fatalf("Uninstall = %v", err)
		}
		runner.wants(t, print)
		if !strings.Contains(out.String(), "no unit at") {
			t.Errorf("not told that there is no plist:\n%s", out.String())
		}
		// Nothing in the state directory is this command's to remove.
		if _, err := os.Stat(left); err != nil {
			t.Errorf("a file in the state directory was removed: %v", err)
		}
	})

	t.Run("and a job loaded all the same", func(t *testing.T) {
		opts := options(t, "darwin")
		left := discovery(t, opts)
		runner := &fakeRunner{loaded: true}
		err := Uninstall(context.Background(), opts, runner)
		runner.wants(t, print)
		var stop *StopError
		if err == nil || errors.As(err, &stop) {
			t.Fatalf("Uninstall = %v, want an error that is no stop refused", err)
		}
		for _, piece := range []string{"no plist was found at ", "Library/LaunchDaemons/io.6net.connector.plist", "has a job loaded by this label all the same (io.6net.connector)", "was not stopped", "`sudo launchctl bootout system/io.6net.connector`"} {
			if !strings.Contains(err.Error(), piece) {
				t.Errorf("the error has no %q:\n%v", piece, err)
			}
		}
		if _, err := os.Stat(left); err != nil {
			t.Errorf("something was removed: %v", err)
		}
	})

	t.Run("with a plist it is booted out as ever", func(t *testing.T) {
		opts := options(t, "darwin")
		writeUnit(t, opts, unitOf(opts))
		runner := &fakeRunner{loaded: true}
		if err := Uninstall(context.Background(), opts, runner); err != nil {
			t.Fatalf("Uninstall = %v", err)
		}
		runner.wants(t, "launchctl bootout system/io.6net.connector", print)
	})

	t.Run("a plist that is a link to nothing is no plist", func(t *testing.T) {
		opts := options(t, "darwin")
		p, err := platformFor(opts.withDefaults())
		if err != nil {
			t.Fatal(err)
		}
		if err := os.MkdirAll(filepath.Dir(p.unitPath), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink(filepath.Join(t.TempDir(), "nothing"), p.unitPath); err != nil {
			t.Fatal(err)
		}
		runner := &fakeRunner{loaded: true}
		if err := Uninstall(context.Background(), opts, runner); err == nil || !strings.Contains(err.Error(), "was not stopped") {
			t.Fatalf("Uninstall = %v", err)
		}
		runner.wants(t, print)
	})
}
