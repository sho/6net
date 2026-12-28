//go:build linux

package supervise

import (
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"
)

// realSystemd is the machine's own systemd, for a test that writes units
// into /etc/systemd/system and asks systemd what it made of them. It runs
// only where it is asked to, as root, on a machine that has no 6net service:
//
//	SIXNET_TEST_REAL_SYSTEMD=throwaway go test ./internal/supervise -run RealSystemd
//
// in a container that is nobody's machine. It is how the reading of a unit
// here is held to systemd itself, and not to this package's idea of it.
func realSystemd(t *testing.T) (unitPath string) {
	t.Helper()
	if os.Getenv("SIXNET_TEST_REAL_SYSTEMD") != "throwaway" {
		t.Skip("set SIXNET_TEST_REAL_SYSTEMD=throwaway, on a machine that is nobody's, to run this against systemd")
	}
	if os.Geteuid() != 0 {
		t.Fatal("writing units needs root")
	}
	version, err := exec.Command("systemctl", "--version").Output()
	if err != nil {
		t.Fatalf("no systemd to ask: %v", err)
	}
	t.Logf("%s", strings.SplitN(string(version), "\n", 2)[0])
	unitPath = "/etc/systemd/system/" + realUnit
	if _, err := os.Lstat(unitPath); err == nil {
		t.Fatalf("%s is there already: this machine has a 6net service, and the test would write over it", unitPath)
	}
	if err := NoUnitElsewhere(Options{GOOS: "linux"}); err != nil {
		t.Fatalf("this machine has a 6net service: %v", err)
	}
	return unitPath
}

const realUnit = "6net-connector.service"

func reload(t *testing.T) {
	t.Helper()
	if out, err := exec.Command("systemctl", "daemon-reload").CombinedOutput(); err != nil {
		t.Fatalf("systemctl daemon-reload: %v: %s", err, out)
	}
}

func write(t *testing.T, path, text string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(text), 0o644); err != nil {
		t.Fatal(err)
	}
}

// standIn is put where a unit says the daemon is. Started as the daemon, it
// writes the arguments it was started with into the directory after
// `--state-dir`, as the service sees that directory, and stays. It is how a
// test knows what a unit runs, and where, without asking systemd: by having
// systemd run it.
const (
	standInMark = "# sixnet-test stand-in"
	standIn     = "#!/bin/sh\n" + standInMark + "\n[ \"$1\" = serve ] || exit 0\nmkdir -p -- \"$3\" && printf '%s\\0' \"$@\" > \"$3/witness\"\nexec sleep 600\n"
)

func putStandIn(t *testing.T, path string) {
	t.Helper()
	if text, err := os.ReadFile(path); err == nil && !strings.Contains(string(text), standInMark) {
		t.Fatalf("%s is there already, and is not this test's: this machine has a 6net", path)
	}
	write(t, path, standIn)
	if err := os.Chmod(path, 0o755); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.Remove(path) })
}

// started starts the service and says which of dirs the daemon wrote its
// arguments into, and what they were. "" is a service that did not start, or
// one that ran on a directory this machine cannot see from outside it.
func started(t *testing.T, dirs ...string) (where string, argv []string) {
	t.Helper()
	for _, dir := range dirs {
		os.Remove(filepath.Join(dir, "witness"))
	}
	exec.Command("systemctl", "reset-failed", realUnit).Run()
	// A unit that does not start ran nowhere: that is an answer, not an error.
	exec.Command("systemctl", "start", realUnit).Run()
	look := func() bool {
		for _, dir := range dirs {
			text, err := os.ReadFile(filepath.Join(dir, "witness"))
			if err == nil && len(text) > 0 && text[len(text)-1] == 0 {
				where, argv = dir, strings.Split(strings.TrimSuffix(string(text), "\x00"), "\x00")
				return true
			}
		}
		return false
	}
	for i := 0; i < 150; i++ {
		if look() {
			return where, argv
		}
		if i%10 == 9 {
			state, _ := exec.Command("systemctl", "is-active", realUnit).Output()
			if s := strings.TrimSpace(string(state)); s == "failed" || s == "inactive" {
				look()
				return where, argv
			}
		}
		time.Sleep(20 * time.Millisecond)
	}
	return "", nil
}

func stopped(t *testing.T, dirs ...string) {
	t.Helper()
	exec.Command("systemctl", "stop", realUnit).Run()
	exec.Command("systemctl", "reset-failed", realUnit).Run()
	for _, dir := range dirs {
		os.Remove(filepath.Join(dir, "witness"))
	}
}

// Every directory the renderer will write a unit for is the directory read
// back from that unit, with systemd agreeing that it is what it runs.
func TestRealSystemdRunsWhatIsReadBack(t *testing.T) {
	unitPath := realSystemd(t)
	t.Cleanup(func() { stopped(t); os.Remove(unitPath); reload(t) })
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
		"/var/lib/$HOME/6net",
		"/var/lib/${x}/6net",
		"/var/lib/${x} y/6net",
		"/var/lib/cost$",
		"/var/lib/a$$b/6net",
		"/var/lib/$$$/${$}/6net",
		"/var/lib/$%$%/%$%$/6net",
		`/var/lib/"$x"\$y/6net`,
		"/var/lib/tab\there/6net",
		"/var/lib/bell\a/\x01/6net",
		"/var/lib/a ; b/6net",
		"/var/lib/a ; ignore_errors=no ; start_time=[n/a] }/6net",
	}
	for _, binary := range []string{"/usr/local/bin/6net", "/opt/6 net/100%/bin/6net"} {
		putStandIn(t, binary)
		for _, iface := range []bool{true, false} {
			for _, dir := range dirs {
				o := Options{GOOS: "linux", StateDir: dir, Interface: iface, BinaryPath: binary}
				unit, err := o.withDefaults().unit()
				if err != nil {
					t.Fatal(err)
				}
				if !iface {
					// No account is made for the test: the daemon's own is
					// left out.
					unit.Product.ServiceUser = "root"
				}
				text, err := RenderSystemd(unit)
				if err != nil {
					t.Fatalf("%q: %v", dir, err)
				}
				write(t, unitPath, text)
				reload(t)
				got, err := UnitStateDir(o)
				if err != nil || got != dir {
					t.Errorf("binary %q, interface %t: a unit for %q read back as %q, %v", binary, iface, dir, got, err)
					continue
				}
				if runs, err := RunsStateDir(o); err != nil || !runs {
					t.Errorf("binary %q, interface %t, %q: RunsStateDir = %t, %v", binary, iface, dir, runs, err)
				}
				o.StateDir = "/somewhere/else"
				if runs, err := RunsStateDir(o); err != nil || runs {
					t.Errorf("binary %q, interface %t, %q, asked about another directory: RunsStateDir = %t, %v", binary, iface, dir, runs, err)
				}
				// And it is the directory the daemon is started on, word for
				// word: systemd runs the unit, and the daemon says.
				for _, made := range []string{dir, unit.LogDir} {
					if err := os.MkdirAll(made, 0o755); err != nil {
						t.Fatal(err)
					}
				}
				want := []string{"serve", "--state-dir", dir}
				if iface {
					want = append(want, "--interface")
				}
				where, argv := started(t, dir)
				stopped(t, dir)
				os.Remove(dir)
				if where != dir || !slices.Equal(argv, want) {
					t.Errorf("binary %q, interface %t: the unit for %q read back as that, and the daemon was started on %q with %q", binary, iface, dir, where, argv)
				}
			}
		}
	}
}

// Each way a service can run something other than what its unit says is
// set up on the machine, systemd is told to load it, and the directory is
// then not read from the unit: the refusal names what differs.
func TestRealSystemdRefusesWhatTheUnitDoesNotSay(t *testing.T) {
	unitPath := realSystemd(t)
	const etc = "/etc/systemd/system"
	const (
		onA = "/usr/local/bin/6net serve --state-dir /var/lib/6net --interface"
		onB = "/usr/local/bin/6net serve --state-dir /b --interface"
	)
	unit := func(service string) string {
		return "[Unit]\nDescription=6net connector (io.6net.connector)\nAfter=network-online.target\nWants=network-online.target\n\n" +
			"[Service]\nType=simple\n" + service +
			"ExecStopPost=/usr/local/bin/6net cleanup --interface\nRestart=on-failure\nRestartPreventExitStatus=2 3 4 5\nRestartSec=2\nNoNewPrivileges=true\nPrivateTmp=true\nProtectSystem=true\n\n" +
			"[Install]\nWantedBy=multi-user.target\n"
	}
	asInstalled := unit("ExecStart=" + onA + "\n")
	override := "[Service]\nExecStart=\nExecStart=" + onB + "\n"
	generator := func(argument, path, text string) map[string]string {
		return map[string]string{"/etc/systemd/system-generators/sixnet-test": "#!/bin/sh\nmkdir -p \"$(dirname \"$" + argument + "/" + path + "\")\"\ncat > \"$" + argument + "/" + path + "\" <<\"G\"\n" + text + "G\n"}
	}
	merge := func(maps ...map[string]string) map[string]string {
		all := map[string]string{}
		for _, m := range maps {
			for path, text := range m {
				all[path] = text
			}
		}
		return all
	}
	installed := map[string]string{unitPath: asInstalled}
	putStandIn(t, "/usr/local/bin/6net")
	// The two directories a daemon here can be started on. Neither is this
	// machine's before the test.
	for _, dir := range []string{"/var/lib/6net", "/b"} {
		if _, err := os.Lstat(dir); err == nil {
			t.Fatalf("%s is there already: the test would write into it", dir)
		}
		if err := os.Mkdir(dir, 0o755); err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { os.RemoveAll(dir) })
	}
	asWritten := []string{"serve", "--state-dir", "/var/lib/6net", "--interface"}

	type row struct {
		files map[string]string
		// links are made after the files: name to target.
		links map[string]string
		// refusal is in the error. "" is a unit that reads back as /var/lib/6net.
		refusal string
		// elsewhere is a row with no unit where install puts one: what is
		// asked is whether the machine has one somewhere else.
		elsewhere bool
		// byVersion is a row not every systemd acts on. One that does not
		// runs the unit as it is written, and reading the directory from it
		// is then right: the daemon is asked.
		byVersion bool
		// ask is another name systemd is asked about before the unit is
		// read: an older systemd learns of an alias only when it is used.
		ask string
	}
	rows := map[string]row{
		"the unit as install writes it":          {files: installed},
		"a drop-in that sets a limit":            {files: merge(installed, map[string]string{unitPath + ".d/limits.conf": "[Service]\nLimitNOFILE=4096\n"})},
		"a drop-in that sets ExecStart":          {files: merge(installed, map[string]string{unitPath + ".d/override.conf": override}), refusal: "sets ExecStart"},
		"another command after a bare CR":        {files: map[string]string{unitPath: unit("ExecStart=" + onA + "\nDescription=x\rExecStart=\rExecStart=" + onB + "\n")}, refusal: "carriage return"},
		"another command after a NUL":            {files: map[string]string{unitPath: unit("ExecStart=" + onA + "\nDescription=x\x00ExecStart=\x00ExecStart=" + onB + "\n")}, refusal: "NUL"},
		"a byte-order mark in the middle":        {files: map[string]string{unitPath: unit("ExecStart=" + onA + "\n\ufeffExecStart=" + onB + "\n")}, refusal: "byte-order mark"},
		"a byte-order mark at the very start":    {files: map[string]string{unitPath: "\ufeff" + asInstalled}},
		"a drop-in under an alias's name":        {files: merge(map[string]string{unitPath: strings.Replace(asInstalled, "WantedBy=multi-user.target\n", "WantedBy=multi-user.target\nAlias=sixnet.service\n", 1), etc + "/sixnet.service.d/override.conf": override}), links: map[string]string{etc + "/sixnet.service": unitPath}, refusal: "may not be what systemd runs", byVersion: true},
		"a drop-in under an alias in use":        {files: merge(map[string]string{unitPath: strings.Replace(asInstalled, "WantedBy=multi-user.target\n", "WantedBy=multi-user.target\nAlias=sixnet.service\n", 1), etc + "/sixnet.service.d/override.conf": override}), links: map[string]string{etc + "/sixnet.service": unitPath}, refusal: "may not be what systemd runs", byVersion: true, ask: "sixnet.service"},
		"a drop-in under a link target's name":   {files: map[string]string{etc + "/real.service": asInstalled, etc + "/real.service.d/override.conf": override}, links: map[string]string{unitPath: "real.service"}, refusal: "symbolic link"},
		"a unit that is a link to a file":        {files: map[string]string{"/opt/sixnet-test/real.service": asInstalled}, links: map[string]string{unitPath: "/opt/sixnet-test/real.service"}, refusal: "symbolic link"},
		"a drop-in in /etc's system.attached":    {files: merge(installed, map[string]string{"/etc/systemd/system.attached/" + realUnit + ".d/override.conf": override}), refusal: "sets ExecStart"},
		"a drop-in in /run's system.attached":    {files: merge(installed, map[string]string{"/run/systemd/system.attached/" + realUnit + ".d/override.conf": override}), refusal: "sets ExecStart"},
		"a drop-in a generator writes":           {files: merge(installed, generator("1", realUnit+".d/override.conf", override)), refusal: "sets ExecStart"},
		"a drop-in a late generator writes":      {files: merge(installed, generator("3", realUnit+".d/override.conf", override)), refusal: "sets ExecStart"},
		"a whole unit in system.control":         {files: merge(installed, map[string]string{"/etc/systemd/system.control/" + realUnit: unit("ExecStart=" + onB + "\n")}), refusal: "runs the unit from /etc/systemd/system.control/"},
		"a whole unit in transient":              {files: merge(installed, map[string]string{"/run/systemd/transient/" + realUnit: unit("ExecStart=" + onB + "\n")}), refusal: "runs the unit from /run/systemd/transient/"},
		"a whole unit an early generator writes": {files: merge(installed, generator("2", realUnit, unit("ExecStart="+onB+"\n"))), refusal: "runs the unit from /run/systemd/generator.early/"},
		"a shell handed the daemon's command":    {files: map[string]string{unitPath: unit("ExecStart=/bin/sh -c \"exec /usr/local/bin/6net serve --state-dir /b\" --state-dir /var/lib/6net\n")}, refusal: "not one this program wrote"},
		"BindPaths over the directory":           {files: map[string]string{unitPath: unit("ExecStart=" + onA + "\nBindPaths=/b:/var/lib/6net\n")}, refusal: "BindPaths"},
		"BindReadOnlyPaths over the directory":   {files: map[string]string{unitPath: unit("ExecStart=" + onA + "\nBindReadOnlyPaths=/b:/var/lib/6net\n")}, refusal: "BindReadOnlyPaths"},
		"TemporaryFileSystem over the directory": {files: map[string]string{unitPath: unit("ExecStart=" + onA + "\nTemporaryFileSystem=/var/lib/6net\n")}, refusal: "TemporaryFileSystem"},
		"RootDirectory":                          {files: map[string]string{unitPath: unit("ExecStart=" + onA + "\nRootDirectory=/b\n")}, refusal: "RootDirectory"},
		"BindPaths in a drop-in":                 {files: merge(installed, map[string]string{unitPath + ".d/bind.conf": "[Service]\nBindPaths=/b:/var/lib/6net\n"}), refusal: "BindPaths"},
		"ExecStart only in [Unit]":               {files: map[string]string{unitPath: strings.Replace(unit(""), "Wants=network-online.target\n", "Wants=network-online.target\nExecStart="+onA+"\n", 1)}, refusal: "outside [Service]"},
		"a failure that is ignored":              {files: map[string]string{unitPath: unit("ExecStart=-" + onA + "\n")}, refusal: "not one this program wrote"},
		"a unit only in /run":                    {files: map[string]string{"/run/systemd/system/" + realUnit: unit("ExecStart=" + onB + "\n")}, refusal: "/run/systemd/system/" + realUnit, elsewhere: true},
		"a unit only in /usr/lib":                {files: map[string]string{"/usr/lib/systemd/system/" + realUnit: unit("ExecStart=" + onB + "\n")}, refusal: "/usr/lib/systemd/system/" + realUnit, elsewhere: true},
		"a unit only a generator writes":         {files: generator("1", realUnit, unit("ExecStart="+onB+"\n")), refusal: "/run/systemd/generator/" + realUnit, elsewhere: true},
		"no unit anywhere":                       {elsewhere: true},
	}

	for name, r := range rows {
		t.Run(name, func(t *testing.T) {
			var made []string
			t.Cleanup(func() {
				stopped(t, "/var/lib/6net", "/b")
				for _, path := range made {
					os.RemoveAll(path)
				}
				reload(t)
			})
			for path, text := range r.files {
				write(t, path, text)
				made = append(made, path)
				if strings.HasSuffix(filepath.Dir(path), ".d") || strings.Contains(path, "/sixnet-test/") {
					made = append(made, filepath.Dir(path))
				}
				if strings.Contains(path, "system-generators") {
					if err := os.Chmod(path, 0o755); err != nil {
						t.Fatal(err)
					}
				}
			}
			for link, target := range r.links {
				if err := os.Symlink(target, link); err != nil {
					t.Fatal(err)
				}
				made = append(made, link)
			}
			reload(t)
			if r.ask != "" {
				if out, err := exec.Command("systemctl", "show", "-p", "LoadState", r.ask).CombinedOutput(); err != nil {
					t.Fatalf("systemctl show %s: %v: %s", r.ask, err, out)
				}
			}

			o := Options{GOOS: "linux", StateDir: "/var/lib/6net", Interface: true, BinaryPath: "/usr/local/bin/6net"}
			if r.elsewhere {
				err := NoUnitElsewhere(o)
				if r.refusal == "" && err != nil {
					t.Fatalf("NoUnitElsewhere = %v", err)
				}
				if r.refusal != "" && (err == nil || !strings.Contains(err.Error(), r.refusal)) {
					t.Fatalf("NoUnitElsewhere = %v, want a refusal with %q in it", err, r.refusal)
				}
				return
			}
			got, err := UnitStateDir(o)
			// What the service really does, from the daemon it starts.
			where, argv := started(t, "/var/lib/6net", "/b")
			stopped(t, "/var/lib/6net", "/b")
			ranAsWritten := where == "/var/lib/6net" && slices.Equal(argv, asWritten)
			t.Logf("the daemon ran on %q with %q", where, argv)
			if err == nil {
				// The one thing that must never be: a directory read from a
				// unit whose daemon runs on another.
				if got != "/var/lib/6net" || !ranAsWritten {
					t.Fatalf("UnitStateDir = %q, and the daemon ran on %q with %q", got, where, argv)
				}
				if r.refusal != "" && !r.byVersion {
					t.Fatalf("UnitStateDir = %q: want a refusal with %q in it", got, r.refusal)
				}
				if r.refusal != "" {
					t.Logf("this systemd does not act on it: the unit runs as it is written, and is read")
				}
				return
			}
			if r.refusal == "" || !strings.Contains(err.Error(), r.refusal) || !strings.Contains(err.Error(), unitPath) {
				t.Fatalf("UnitStateDir = %q, %v: want %q in it", got, err, r.refusal)
			}
			t.Logf("refused: %v", err)
			if ranAsWritten {
				t.Logf("refused though the daemon ran as the unit is written")
			}
			// Not the service of the directory the override runs, either.
			o.StateDir = "/b"
			if runs, err := RunsStateDir(o); runs || err == nil {
				t.Fatalf("asked about /b: RunsStateDir = %t, %v", runs, err)
			}
		})
	}
}

// Asked with the file reader out of the way, systemd alone says that each of
// these is not the unit as it is written: the second opinion is one.
func TestRealSystemdDisagreesWithAFileItDoesNotRunAsWritten(t *testing.T) {
	unitPath := realSystemd(t)
	const onB = "/usr/local/bin/6net serve --state-dir /b --interface"
	asInstalled := "[Service]\nType=simple\nExecStart=/usr/local/bin/6net serve --state-dir /var/lib/6net --interface\n"
	want := loaded{unit: realUnit, fragment: unitPath, argv: []string{"/usr/local/bin/6net", "serve", "--state-dir", "/var/lib/6net", "--interface"}}
	o := Options{GOOS: "linux"}
	typed := func(property string) (string, error) { return o.property(realUnit, property) }
	putStandIn(t, "/usr/local/bin/6net")
	for _, dir := range []string{"/var/lib/6net", "/b"} {
		if _, err := os.Lstat(dir); err == nil {
			t.Fatalf("%s is there already: the test would write into it", dir)
		}
		if err := os.Mkdir(dir, 0o755); err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { os.RemoveAll(dir) })
	}
	type row struct {
		files map[string]string
		// everywhere is a row every systemd acts on: one where the daemon
		// ran as the unit is written is a test that set up nothing.
		everywhere bool
	}
	for name, r := range map[string]row{
		"a drop-in in system.attached":   {files: map[string]string{unitPath: asInstalled, "/etc/systemd/system.attached/" + realUnit + ".d/override.conf": "[Service]\nExecStart=\nExecStart=" + onB + "\n"}},
		"a drop-in":                      {files: map[string]string{unitPath: asInstalled, unitPath + ".d/override.conf": "[Service]\nExecStart=\nExecStart=" + onB + "\n"}, everywhere: true},
		"a whole unit in system.control": {files: map[string]string{unitPath: asInstalled, "/etc/systemd/system.control/" + realUnit: "[Service]\nExecStart=" + onB + "\n"}, everywhere: true},
		"another command after a CR":     {files: map[string]string{unitPath: asInstalled + "Description=x\rExecStart=\rExecStart=" + onB + "\n"}},
		"another command after a NUL":    {files: map[string]string{unitPath: asInstalled + "Description=x\x00ExecStart=\x00ExecStart=" + onB + "\n"}, everywhere: true},
		"BindPaths":                      {files: map[string]string{unitPath: asInstalled + "BindPaths=/b:/var/lib/6net\n"}, everywhere: true},
		"BindReadOnlyPaths":              {files: map[string]string{unitPath: asInstalled + "BindReadOnlyPaths=/b:/var/lib/6net\n"}, everywhere: true},
		"TemporaryFileSystem":            {files: map[string]string{unitPath: asInstalled + "TemporaryFileSystem=/var/lib/6net\n"}, everywhere: true},
		"a shell wrapper":                {files: map[string]string{unitPath: "[Service]\nExecStart=/bin/sh -c \"exec /usr/local/bin/6net serve --state-dir /b\" --state-dir /var/lib/6net\n"}, everywhere: true},
	} {
		files := r.files
		t.Run(name, func(t *testing.T) {
			var made []string
			t.Cleanup(func() {
				stopped(t, "/var/lib/6net", "/b")
				for _, path := range made {
					os.RemoveAll(path)
				}
				reload(t)
			})
			for path, text := range files {
				write(t, path, text)
				made = append(made, path)
				if strings.HasSuffix(filepath.Dir(path), ".d") {
					made = append(made, filepath.Dir(path))
				}
			}
			reload(t)
			answer, err := o.show(realUnit)
			if err != nil {
				t.Fatal(err)
			}
			agreed := agrees(answer, want, typed)
			where, argv := started(t, "/var/lib/6net", "/b")
			stopped(t, "/var/lib/6net", "/b")
			ranAsWritten := where == "/var/lib/6net" && slices.Equal(argv, want.argv[1:])
			t.Logf("the daemon ran on %q with %q", where, argv)
			switch {
			case ranAsWritten && r.everywhere:
				t.Fatalf("the daemon ran as the unit is written: the test set up nothing")
			case !ranAsWritten && agreed == nil:
				t.Fatalf("the daemon ran on %q with %q, and systemd's answer was taken to agree with the file:\n%s", where, argv, answer)
			case ranAsWritten && agreed == nil:
				t.Logf("this systemd does not act on it: the unit runs as it is written, and its answer agrees")
			default:
				t.Logf("refused: %v", agreed)
			}
		})
	}
	// And agrees with the unit as it is written, which is what runs.
	write(t, unitPath, asInstalled)
	t.Cleanup(func() { stopped(t, "/var/lib/6net", "/b"); os.Remove(unitPath); reload(t) })
	reload(t)
	answer, err := o.show(realUnit)
	if err != nil {
		t.Fatal(err)
	}
	if err := agrees(answer, want, typed); err != nil {
		t.Fatalf("the unit as it is written: %v\n%s", err, answer)
	}
	if where, argv := started(t, "/var/lib/6net", "/b"); where != "/var/lib/6net" || !slices.Equal(argv, want.argv[1:]) {
		t.Fatalf("the unit as it is written: the daemon ran on %q with %q", where, argv)
	}
}
