//go:build linux

package supervise

import (
	"crypto/rand"
	"encoding/hex"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/state"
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

// controlDir is where `systemctl set-property` keeps what it is told, and
// where systemd looks for a unit before it looks in /etc/systemd/system. A
// machine that has never been told anything has no such directory.
const controlDir = "/etc/systemd/system.control"

// ifMadeHere answers what removes dir again, for a test that is about to
// write a file under it: nothing when dir is there already, and its removal
// when it is not. A test that put a unit in controlDir used to leave the
// directory behind, empty, on a machine that had none.
func ifMadeHere(dir string) func() {
	if _, err := os.Lstat(dir); err == nil {
		return func() {}
	}
	return func() { os.Remove(dir) }
}

// absentAbove names the directories above path that are not there, the
// deepest first: the ones a write of path makes on its way, which a test
// then removes (os.Remove, so one that came to hold something else stays).
// A test that put a generator in /etc/systemd/system-generators, or a
// drop-in under /etc/systemd/system.attached, used to leave those behind,
// empty, on a systemd that ships without them.
func absentAbove(path string) []string {
	var absent []string
	for dir := filepath.Dir(path); dir != "/" && dir != "."; dir = filepath.Dir(dir) {
		if _, err := os.Lstat(dir); err == nil {
			break
		}
		absent = append(absent, dir)
	}
	return absent
}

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
// says on its standard output what it was started with and what it finds in
// the directory after `--state-dir`: the token in that directory's `mark`, or
// "none". It then writes its arguments into that directory, as the service
// sees that directory, and stays. It is how a test knows what a unit runs,
// and where, without asking systemd: by having systemd run it.
const (
	standInMark = "# sixnet-test stand-in"
	standIn     = "#!/bin/sh\n" + standInMark + "\n[ \"$1\" = serve ] || exit 0\n" +
		"saw=none\n[ -r \"$3/mark\" ] && saw=$(cat -- \"$3/mark\")\n" +
		"printf 'arg=%s\\n' \"$@\"\nprintf 'saw=%s\\nend\\n' \"$saw\"\n" +
		"{ mkdir -p -- \"$3\" && printf '%s\\0' \"$@\" > \"$3/witness\"; } 2>/dev/null\nexec sleep 600\n"
)

func putStandIn(t *testing.T, path string) {
	t.Helper()
	if text, err := os.ReadFile(path); err == nil && !strings.Contains(string(text), standInMark) {
		t.Fatalf("%s is there already, and is not this test's: this machine has a 6net", path)
	}
	madeDir(t, filepath.Dir(path))
	write(t, path, standIn)
	if err := os.Chmod(path, 0o755); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.Remove(path) })
}

// madeDir makes dir and whatever is missing above it, and when the test ends
// takes away the topmost directory it made, with what is in it. A directory
// that was there already is left as it was.
func madeDir(t *testing.T, dir string) {
	t.Helper()
	top := ""
	for d := filepath.Clean(dir); ; d = filepath.Dir(d) {
		if _, err := os.Lstat(d); err == nil || d == filepath.Dir(d) {
			break
		}
		top = d
	}
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	if top != "" {
		t.Cleanup(func() { os.RemoveAll(top) })
	}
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
		// Where a private /tmp would give the daemon another directory: the
		// renderer leaves PrivateTmp out, and the daemon says it is there.
		"/tmp/sixnet-test-round/6net",
		"/var/tmp/sixnet-test-round/6net",
		"/tmpfoo-sixnet-test/6net",
	}
	for _, made := range []string{"/tmp/sixnet-test-round", "/var/tmp/sixnet-test-round", "/tmpfoo-sixnet-test"} {
		if _, err := os.Lstat(made); err == nil {
			t.Fatalf("%s is there already: the test would write into it", made)
		}
		t.Cleanup(func() { os.RemoveAll(made) })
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
					madeDir(t, made)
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
			var made, above []string
			unmake := ifMadeHere(controlDir)
			t.Cleanup(func() {
				stopped(t, "/var/lib/6net", "/b")
				for _, path := range made {
					os.RemoveAll(path)
				}
				// What the files' own directories were made under, where this
				// test made it: the deepest first, and only when empty.
				for _, dir := range above {
					os.Remove(dir)
				}
				unmake()
				reload(t)
			})
			for path, text := range r.files {
				above = append(above, absentAbove(path)...)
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
			var made, above []string
			unmake := ifMadeHere(controlDir)
			t.Cleanup(func() {
				stopped(t, "/var/lib/6net", "/b")
				for _, path := range made {
					os.RemoveAll(path)
				}
				for _, dir := range above {
					os.Remove(dir)
				}
				unmake()
				reload(t)
			})
			for path, text := range files {
				above = append(above, absentAbove(path)...)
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

// said is where a unit of the test below sends its daemon's standard output:
// a file systemd opens before it gives the service its own view of the
// machine, in a directory no row hides. A daemon that cannot write into its
// state directory, or that sees another one, still says so here.
const said = "/run/sixnet-test/said"

// ran starts the service and reads what its daemon said: its arguments, and
// the token it found in the directory it was started on, "none" if it found
// none. ok is false for a service that did not start.
func ran(t *testing.T) (argv []string, saw string, ok bool) {
	t.Helper()
	os.Remove(said)
	exec.Command("systemctl", "reset-failed", realUnit).Run()
	// A unit that does not start ran nowhere: that is an answer, not an error.
	exec.Command("systemctl", "start", realUnit).Run()
	defer func() {
		exec.Command("systemctl", "stop", realUnit).Run()
		exec.Command("systemctl", "reset-failed", realUnit).Run()
		os.Remove(said)
	}()
	look := func() bool {
		text, err := os.ReadFile(said)
		whole, _, ended := strings.Cut(string(text), "\nend\n")
		if err != nil || !ended {
			return false
		}
		argv, saw = nil, ""
		for _, line := range strings.Split(whole, "\n") {
			if arg, is := strings.CutPrefix(line, "arg="); is {
				argv = append(argv, arg)
			}
			if token, is := strings.CutPrefix(line, "saw="); is {
				saw = token
			}
		}
		return true
	}
	for i := 0; i < 150; i++ {
		if look() {
			return argv, saw, true
		}
		if i%10 == 9 {
			state, _ := exec.Command("systemctl", "is-active", realUnit).Output()
			if s := strings.TrimSpace(string(state)); s == "failed" || s == "inactive" {
				return argv, saw, look()
			}
		}
		time.Sleep(20 * time.Millisecond)
	}
	return nil, "", false
}

// fresh makes a directory that is not on the machine, and takes away at the
// end the topmost one it had to make for it.
func fresh(t *testing.T, dir string) {
	t.Helper()
	if _, err := os.Lstat(dir); err == nil {
		t.Fatalf("%s is there already: the test would write into it", dir)
	}
	top := dir
	for {
		parent := filepath.Dir(top)
		if _, err := os.Lstat(parent); err == nil || parent == top {
			break
		}
		top = parent
	}
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(top) })
}

// A setting that gives the service a place of its own gives the daemon
// another directory than the one the unit names, when the state directory is
// in that place. Each row puts a token in the directory everybody sees, has
// systemd start the daemon, and has the daemon say what it found: a directory
// is read from a unit only when the daemon found that token.
func TestRealSystemdRefusesADirectoryTheDaemonHasAnotherOf(t *testing.T) {
	unitPath := realSystemd(t)
	putStandIn(t, "/usr/local/bin/6net")
	fresh(t, filepath.Dir(said))
	// The unit as `install` wrote it before it left PrivateTmp out for a
	// state directory in /tmp, with what the row adds.
	unit := func(dir, service string) string {
		return "[Unit]\nDescription=6net connector (io.6net.connector)\nAfter=network-online.target\nWants=network-online.target\n\n" +
			"[Service]\nType=simple\nStandardOutput=file:" + said + "\nExecStart=/usr/local/bin/6net serve --state-dir " + dir + " --interface\n" +
			"ExecStopPost=/usr/local/bin/6net cleanup --interface\nRestart=on-failure\nRestartPreventExitStatus=2 3 4 5\nRestartSec=2\nNoNewPrivileges=true\nPrivateTmp=true\nProtectSystem=true\n" +
			service + "\n[Install]\nWantedBy=multi-user.target\n"
	}
	type row struct {
		// dir is the state directory the unit names.
		dir string
		// service is added to [Service].
		service string
		// rendered is a unit the renderer writes for dir, and not the one
		// above.
		rendered bool
		// made are the directories the row needs, in order: dir alone when
		// there are none.
		made []string
		// links are made after them: name to target.
		links map[string]string
		// moved are places of the machine's own that the row has as links
		// to somewhere else: each is set aside, a link is put in its place
		// to the directory named, which is made, and it is put back at the
		// end. They are made before anything else.
		moved map[string]string
		// refusal is in the error. "" is a unit that reads back as dir.
		refusal string
		// hidden is a row whose daemon is started on another directory than
		// everybody's: one that found the token is a row that set up nothing.
		hidden bool
		// byVersion is a row not every systemd acts on, or not on every
		// machine: 239 has no LogNamespace and no credentials, and in a
		// container that may not make device nodes, or remount what
		// DynamicUser has it remount, it starts the service without the
		// places it was told to give it. A daemon that then has
		// the directory itself is one whose directory may be read, or
		// refused: the daemon is asked, and only a read is held to it.
		byVersion bool
		// after are other units the row's service starts, stopped at the end.
		after []string
	}
	const (
		inTmp   = "/tmp/sixnet-test/6net"
		inSrv   = "/srv/sixnet-test/6net"
		inHome  = "/home/sixnet-test/6net"
		varLib  = "/var/lib/6net"
		journal = "systemd-journald@sixnettest.service"
	)
	rows := map[string]row{
		"PrivateTmp over a directory in /tmp":               {dir: inTmp, refusal: "PrivateTmp=yes", hidden: true},
		"PrivateTmp over a directory in /var/tmp":           {dir: "/var/tmp/sixnet-test/6net", refusal: "PrivateTmp=yes", hidden: true},
		"PrivateTmp over a directory reached by a link":     {dir: "/srv/sixnet-test/in-tmp/6net", made: []string{"/srv/sixnet-test", inTmp}, links: map[string]string{"/srv/sixnet-test/in-tmp": "/tmp/sixnet-test"}, refusal: "PrivateTmp=yes", hidden: true},
		"PrivateTmp and a directory in /tmpfoo":             {dir: "/tmpfoo/6net"},
		"PrivateTmp and a directory in /var/tmp.d":          {dir: "/var/tmp.d/6net"},
		"PrivateTmp and a directory elsewhere":              {dir: varLib},
		"a directory in /tmp as install writes the unit":    {dir: inTmp, rendered: true},
		"a directory in /var/tmp as install writes it":      {dir: "/var/tmp/sixnet-test/6net", rendered: true},
		"a directory linked into /tmp as install writes it": {dir: "/srv/sixnet-test/in-tmp/6net", made: []string{"/srv/sixnet-test", inTmp}, links: map[string]string{"/srv/sixnet-test/in-tmp": "/tmp/sixnet-test"}, rendered: true},
		// A place that is itself a link: systemd mounts over where it leads,
		// and the directory there is named by no path that starts with the
		// place.
		"ProtectHome=yes where /home is a link, as on ostree": {dir: "/var/sixnet-test-home/kay/6net", moved: map[string]string{"/home": "/var/sixnet-test-home"}, service: "ProtectHome=yes\n", refusal: "ProtectHome=yes", hidden: true},
		"ProtectHome=tmpfs where /home is a link":             {dir: "/var/sixnet-test-home/kay/6net", moved: map[string]string{"/home": "/var/sixnet-test-home"}, service: "ProtectHome=tmpfs\n", refusal: "ProtectHome=tmpfs", hidden: true},
		"ProtectHome=yes beside where /home leads":            {dir: "/var/sixnet-test-home.d/6net", moved: map[string]string{"/home": "/var/sixnet-test-home"}, service: "ProtectHome=yes\n"},
		"PrivateTmp where /var/tmp is a link":                 {dir: "/srv/sixnet-test-realtmp/a/6net", moved: map[string]string{"/var/tmp": "/srv/sixnet-test-realtmp"}, refusal: "PrivateTmp=yes", hidden: true},
		"where /var/tmp leads, as install writes the unit":    {dir: "/srv/sixnet-test-realtmp/a/6net", moved: map[string]string{"/var/tmp": "/srv/sixnet-test-realtmp"}, rendered: true},
		"InaccessiblePaths that is a link to above it":        {dir: inSrv, links: map[string]string{"/srv/sixnet-test-link": "/srv/sixnet-test"}, service: "InaccessiblePaths=/srv/sixnet-test-link\n", refusal: "InaccessiblePaths", hidden: true},
		"InaccessiblePaths that is a link to beside it":       {dir: inSrv, made: []string{inSrv, "/srv/sixnet-test/other"}, links: map[string]string{"/srv/sixnet-test-link": "/srv/sixnet-test/other"}, service: "InaccessiblePaths=/srv/sixnet-test-link\n"},
		"ProtectHome=yes over a directory in /home":           {dir: inHome, service: "ProtectHome=yes\n", refusal: "ProtectHome=yes", hidden: true},
		"ProtectHome=true over a directory in /root":          {dir: "/root/sixnet-test/6net", service: "ProtectHome=true\n", refusal: "ProtectHome=yes", hidden: true},
		"ProtectHome=yes over a directory in /run/user":       {dir: "/run/user/sixnet-test/6net", service: "ProtectHome=yes\n", refusal: "ProtectHome=yes", hidden: true},
		"ProtectHome=tmpfs over a directory in /home":         {dir: inHome, service: "ProtectHome=tmpfs\n", refusal: "ProtectHome=tmpfs", hidden: true},
		"ProtectHome=read-only and a directory in /home":      {dir: inHome, service: "ProtectHome=read-only\n"},
		"ProtectHome=yes and a directory elsewhere":           {dir: varLib, service: "ProtectHome=yes\n"},
		"ProtectHome=yes and a directory in /homefoo":         {dir: "/homefoo/6net", service: "ProtectHome=yes\n"},
		"DynamicUser":                                       {dir: varLib, service: "DynamicUser=yes\n", refusal: "DynamicUser=yes"},
		"DynamicUser over a directory in /tmp":              {dir: inTmp, service: "DynamicUser=yes\n", refusal: "DynamicUser=yes", hidden: true, byVersion: true},
		"InaccessiblePaths that is the directory":           {dir: inSrv, service: "InaccessiblePaths=" + inSrv + "\n", refusal: "InaccessiblePaths", hidden: true},
		"InaccessiblePaths that is a parent of it":          {dir: inSrv, service: "InaccessiblePaths=/srv/sixnet-test\n", refusal: "InaccessiblePaths", hidden: true},
		"InaccessiblePaths that may be missing":             {dir: inSrv, service: "InaccessiblePaths=-/srv/sixnet-test\n", refusal: "InaccessiblePaths", hidden: true},
		"InaccessiblePaths with the directory among others": {dir: inSrv, made: []string{inSrv, "/srv/sixnet-test/other"}, service: "InaccessiblePaths=/srv/sixnet-test/other " + inSrv + "\n", refusal: "InaccessiblePaths", hidden: true},
		"InaccessiblePaths that is beside it":               {dir: inSrv, made: []string{inSrv, "/srv/sixnet-test/other"}, service: "InaccessiblePaths=/srv/sixnet-test/other\n"},
		"InaccessiblePaths that only begins as it does":     {dir: inSrv, made: []string{inSrv, "/srv/sixnet-test/6"}, service: "InaccessiblePaths=/srv/sixnet-test/6\n"},
		"InaccessiblePaths that is inside it":               {dir: inSrv, made: []string{inSrv, inSrv + "/inner"}, service: "InaccessiblePaths=" + inSrv + "/inner\n"},
		"PrivateDevices over a directory in /dev":           {dir: "/dev/sixnet-test/6net", service: "PrivateDevices=yes\n", refusal: "PrivateDevices=yes", hidden: true, byVersion: true},
		"PrivateDevices and a directory elsewhere":          {dir: varLib, service: "PrivateDevices=yes\n"},
		"ProtectKernelModules over a directory of modules":  {dir: "/usr/lib/modules/sixnet-test/6net", service: "ProtectKernelModules=yes\n", refusal: "ProtectKernelModules=yes", hidden: true},
		"ProtectKernelModules and a directory elsewhere":    {dir: varLib, service: "ProtectKernelModules=yes\n"},
		"PAMName": {dir: varLib, service: "PAMName=login\n", refusal: "PAMName=login"},
		"LogNamespace over a directory of the journal's": {dir: "/run/systemd/journal/sixnet-test/6net", service: "LogNamespace=sixnettest\n", refusal: "LogNamespace=sixnettest", hidden: true, byVersion: true, after: []string{journal, "systemd-journald@sixnettest.socket", "systemd-journald-varlink@sixnettest.socket"}},
		"LogNamespace and a directory elsewhere":         {dir: varLib, service: "LogNamespace=sixnettest\n", after: []string{journal, "systemd-journald@sixnettest.socket", "systemd-journald-varlink@sixnettest.socket"}},
		"a directory among the service's credentials":    {dir: "/run/credentials/" + realUnit + "/6net", service: "LoadCredential=mark:/etc/hostname\n", refusal: "/run/credentials", hidden: true, byVersion: true},
	}
	for name, r := range rows {
		t.Run(name, func(t *testing.T) {
			t.Cleanup(func() {
				os.Remove(unitPath)
				reload(t)
				for _, unit := range r.after {
					exec.Command("systemctl", "stop", unit).Run()
				}
			})
			for place, leads := range r.moved {
				aside := place + ".sixnet-test-aside"
				for _, path := range []string{aside, leads} {
					if _, err := os.Lstat(path); err == nil {
						t.Fatalf("%s is there already: the test would write over it", path)
					}
				}
				// Set aside by its name where that can be done. A directory
				// of a container's image cannot be renamed (the rename is
				// across the layers of its file system): one that is empty
				// is removed, and made again as it was.
				info, err := os.Lstat(place)
				if err != nil || !info.IsDir() {
					t.Fatalf("%s is no directory: %v", place, err)
				}
				putBack := func() error { return os.Rename(aside, place) }
				if err := os.Rename(place, aside); err != nil {
					if removeErr := os.Remove(place); removeErr != nil {
						t.Skipf("%s can be neither set aside (%v) nor removed (%v) on this machine", place, err, removeErr)
					}
					putBack = func() error {
						if err := os.Mkdir(place, info.Mode().Perm()); err != nil {
							return err
						}
						return os.Chmod(place, info.Mode().Perm()|info.Mode()&(os.ModeSticky|os.ModeSetgid))
					}
				}
				t.Cleanup(func() {
					os.Remove(place)
					if err := putBack(); err != nil {
						t.Errorf("%s was not put back: %v", place, err)
					}
					os.RemoveAll(leads)
				})
				if err := os.Mkdir(leads, 0o755); err != nil {
					t.Fatal(err)
				}
				if err := os.Symlink(leads, place); err != nil {
					t.Fatal(err)
				}
			}
			made := r.made
			if made == nil {
				made = []string{r.dir}
			}
			for _, dir := range made {
				fresh(t, dir)
			}
			for link, target := range r.links {
				if err := os.Symlink(target, link); err != nil {
					t.Fatal(err)
				}
				t.Cleanup(func() { os.Remove(link) })
			}
			if info, err := os.Stat(r.dir); err != nil || !info.IsDir() {
				t.Fatalf("the row made no %s: %v", r.dir, err)
			}
			random := make([]byte, 8)
			if _, err := rand.Read(random); err != nil {
				t.Fatal(err)
			}
			token := hex.EncodeToString(random)
			write(t, filepath.Join(r.dir, "mark"), token)

			o := Options{GOOS: "linux", StateDir: r.dir, Interface: true, BinaryPath: "/usr/local/bin/6net"}
			text := unit(r.dir, r.service)
			if r.rendered {
				u, err := o.withDefaults().unit()
				if err != nil {
					t.Fatal(err)
				}
				if text, err = RenderSystemd(u); err != nil {
					t.Fatal(err)
				}
				if strings.Contains(text, "PrivateTmp") {
					t.Fatalf("the renderer gave a private /tmp to a state directory in one:\n%s", text)
				}
				text = strings.Replace(text, "[Service]\n", "[Service]\nStandardOutput=file:"+said+"\n", 1)
			}
			write(t, unitPath, text)
			reload(t)

			got, err := UnitStateDir(o)
			// What the service really does, from the daemon it starts.
			argv, saw, started := ran(t)
			found := started && saw == token && slices.Equal(argv, []string{"serve", "--state-dir", r.dir, "--interface"})
			switch {
			case !started:
				t.Logf("the service did not start")
			case found:
				t.Logf("the daemon was started on the directory, and found the token there")
			default:
				t.Logf("the daemon was started with %q, and found %q where the token is %q", argv, saw, token)
			}
			if err == nil {
				// The one thing that must never be: a directory read from a
				// unit whose daemon is started on another.
				if got != r.dir || !found {
					t.Fatalf("UnitStateDir = %q, and the daemon (started: %t) ran with %q and found %q, not %q", got, started, argv, saw, token)
				}
				if r.refusal != "" && !r.byVersion {
					t.Fatalf("UnitStateDir = %q: want a refusal with %q in it", got, r.refusal)
				}
				if r.refusal != "" {
					t.Logf("this systemd does not act on it: the daemon has the directory, and it is read")
				}
				return
			}
			if r.refusal == "" || !strings.Contains(err.Error(), r.refusal) || !strings.Contains(err.Error(), unitPath) {
				t.Fatalf("UnitStateDir = %q, %v: want %q in it", got, err, r.refusal)
			}
			t.Logf("refused: %v", err)
			if found && r.hidden && !r.byVersion {
				t.Fatalf("the daemon found the token: the row hid nothing")
			}
			if found {
				t.Logf("refused though the daemon has the directory")
			}
			// Not the service of that directory, for leave or logout.
			if runs, err := RunsStateDir(o); runs || err == nil {
				t.Fatalf("RunsStateDir = %t, %v", runs, err)
			}
		})
	}
}

// TestMain lets this test's own program stand in for the daemon. A unit's
// daemon is held to the command line it was started with, and a shell script
// is started as its interpreter: only a program is started as the unit
// writes it. So the tests that need a daemon that is running put a copy of
// this program where the unit says the daemon is, and systemd starts it as
// `<path> serve --state-dir <dir>`.
func TestMain(m *testing.M) {
	if len(os.Args) > 1 && (os.Args[1] == "serve" || os.Args[1] == "cleanup") {
		daemonStandIn(os.Args[1:])
		return
	}
	os.Exit(m.Run())
}

// daemonStandIn is the stand-in as a program: what the script does, the
// lock a daemon holds on its state directory, and two things more. With a
// file named `fail` in its directory it ends with status
// 3, as the daemon of a device that was refused or revoked does, which
// systemd does not restart and leaves failed. And where there is a directory
// for it (standInRecord), it writes down what its state directory held when
// it started and when it was told to stop: that is how a test knows what a
// daemon ran on, and what was under it when it ended. It writes that it
// started once it has the lock, so a test that reads "start" there knows the
// directory is held without trying the lock itself, which the daemon would
// find taken. There it also ends as the daemon does on a directory something
// else holds: with status 75, which systemd starts again.
//
// Files beside the record change what kind of daemon it is. It locks the
// directory alone, as a 6net does that knows no lock file, and with `current`
// it takes the directory as this one does (state.ExclusiveBeside). With
// `nolock` it takes no lock at all, as a daemon by sixnet/join, the egress
// modes, sixnet/embedded or 6net-gateway took none at client/v0.3.3. With
// `wrapper` it is a wrapper that stays: it starts the daemon as a process
// under it and waits, so the service's main process is not the one that
// holds the directory; and with the word `orphan` in that file the daemon
// is started by a process in between that ends at once, so that it is left
// in the unit's control group with no parent of the service's.
func daemonStandIn(args []string) {
	if args[0] != "serve" || len(args) < 3 {
		os.Exit(0)
	}
	dir := args[2]
	saw := "none"
	if mark, err := os.ReadFile(filepath.Join(dir, "mark")); err == nil {
		saw = strings.TrimRight(string(mark), "\n")
	}
	for _, arg := range args {
		os.Stdout.WriteString("arg=" + arg + "\n")
	}
	os.Stdout.WriteString("saw=" + saw + "\nend\n")
	stop := make(chan os.Signal, 1)
	signal.Notify(stop, unix.SIGTERM)
	beside := filepath.Dir(standInRecord)
	_, err := os.Stat(beside)
	recording := err == nil
	under := func(role string) *exec.Cmd {
		child := exec.Command(os.Args[0], os.Args[1:]...)
		child.Env = append(os.Environ(), standInRole+"="+role)
		child.Stdout, child.Stderr = os.Stdout, os.Stderr
		if err := child.Start(); err != nil {
			os.Stderr.WriteString("the stand-in could not start the daemon under it: " + err.Error() + "\n")
			os.Exit(1)
		}
		return child
	}
	switch how, err := os.ReadFile(filepath.Join(beside, "wrapper")); {
	case os.Getenv(standInRole) == "between":
		// Ends at once, and leaves the daemon with no parent of the
		// service's.
		under("daemon")
		os.Exit(0)
	case err == nil && os.Getenv(standInRole) == "":
		role := "daemon"
		if strings.TrimSpace(string(how)) == "orphan" {
			role = "between"
		}
		go under(role).Wait()
		select {
		case <-stop:
		case <-time.After(10 * time.Minute):
		}
		return
	}
	if os.MkdirAll(dir, 0o755) == nil {
		// As the daemon does before anything else: the lock on its state
		// directory, kept until it ends. With a file named `late` there it
		// takes the lock a second after it starts, and with one named
		// `nolock` beside the record it takes none.
		if _, err := os.Stat(filepath.Join(dir, "late")); err == nil {
			time.Sleep(time.Second)
		}
		if _, err := os.Stat(filepath.Join(beside, "current")); err == nil {
			ended := make(chan error, 1)
			took := make(chan struct{})
			go func() {
				ended <- state.ExclusiveBeside(dir, false, "", func(_ *state.Store, over *state.PassedOver) (func(func()), error) {
					close(took)
					if over == nil {
						select {}
					}
					if err := <-over.Ended; err != nil {
						return nil, err
					}
					select {}
				})
			}()
			busy := func(err error) {
				os.Stderr.WriteString(err.Error() + "\n")
				recordStandIn("busy", dir)
				os.Exit(75)
			}
			select {
			case err := <-ended:
				busy(err)
			case <-took:
				go func() { busy(<-ended) }()
			}
		} else if _, err := os.Stat(filepath.Join(beside, "nolock")); err != nil {
			if held, err := os.Open(dir); err == nil {
				if err := unix.Flock(int(held.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != nil && recording {
					recordStandIn("busy", dir)
					os.Exit(75)
				}
				defer held.Close()
			}
		}
		recordStandIn("start", dir)
		os.WriteFile(filepath.Join(dir, "witness"), []byte(strings.Join(args, "\x00")+"\x00"), 0o644)
	}
	if _, err := os.Stat(filepath.Join(dir, "fail")); err == nil {
		os.Exit(3)
	}
	select {
	case <-stop:
		recordStandIn("stop", dir)
	case <-time.After(10 * time.Minute):
	}
}

// standInRecord is where the stand-in writes down what it found, when a test
// has made the directory for it. It is outside every state directory, so
// that nothing a test does to one hides it.
const standInRecord = "/run/sixnet-test-record/record"

// standInRole is the variable a stand-in that is a wrapper sets for what it
// starts under it: `daemon`, or `between` for a process that starts the
// daemon and ends.
const standInRole = "SIXNET_TEST_STAND_IN_ROLE"

// standInUnit is a variable a test's unit may set for its daemon, so that
// the record says which unit a daemon was started under.
const standInUnit = "SIXNET_TEST_UNIT"

// recordStandIn adds a line to the record: the moment, what the unit the
// daemon was started under set for it (standInUnit) between brackets, and
// the names the state directory holds, in order, but for the lock file
// (lockFile), which whoever takes or asks the lock leaves there.
func recordStandIn(moment, dir string) {
	if _, err := os.Stat(filepath.Dir(standInRecord)); err != nil {
		return
	}
	entries, _ := os.ReadDir(dir)
	names := make([]string, 0, len(entries))
	for _, e := range entries {
		if e.Name() == lockFile {
			continue
		}
		names = append(names, e.Name())
	}
	f, err := os.OpenFile(standInRecord, os.O_WRONLY|os.O_APPEND|os.O_CREATE, 0o644)
	if err != nil {
		return
	}
	defer f.Close()
	f.WriteString(moment + " [" + os.Getenv(standInUnit) + "] " + strings.Join(names, " ") + "\n")
}

// putProgram puts this program where a unit says the daemon is.
func putProgram(t *testing.T, path string) {
	t.Helper()
	if text, err := os.ReadFile(path); err == nil && !strings.Contains(string(text), standInMark) {
		t.Fatalf("%s is there already, and is not this test's: this machine has a 6net", path)
	}
	self, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	program, err := os.ReadFile(self)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(program), standInMark) {
		t.Fatal("this program does not carry the stand-in's mark")
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, program, 0o755); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.Remove(path) })
}

// systemdSays is what systemd answers about the unit, for the log.
func systemdSays(t *testing.T) string {
	t.Helper()
	out, _ := exec.Command("systemctl", "show", "-p", "LoadState,ActiveState,SubState,FragmentPath,MainPID", realUnit).CombinedOutput()
	return strings.Join(strings.Fields(string(out)), " ")
}

// is waits for the service to be in one of the states, and says which it is
// in at the end.
func is(t *testing.T, states ...string) string {
	t.Helper()
	state := ""
	for i := 0; i < 250; i++ {
		out, _ := exec.Command("systemctl", "show", "-p", "ActiveState", realUnit).Output()
		state = strings.TrimPrefix(strings.TrimSpace(string(out)), "ActiveState=")
		if slices.Contains(states, state) {
			return state
		}
		time.Sleep(20 * time.Millisecond)
	}
	return state
}

// rendered writes the unit `install` writes for dir, for a daemon at
// /usr/local/bin/6net, and has systemd load it.
func rendered(t *testing.T, unitPath, dir string) Options {
	t.Helper()
	o := Options{GOOS: "linux", StateDir: dir, Interface: true, BinaryPath: "/usr/local/bin/6net"}
	unit, err := o.withDefaults().unit()
	if err != nil {
		t.Fatal(err)
	}
	text, err := RenderSystemd(unit)
	if err != nil {
		t.Fatal(err)
	}
	write(t, unitPath, text)
	reload(t)
	return o
}

// A unit written again for another directory and loaded, with the service
// left running: systemd has the new unit, and the daemon is the old one's.
// The directory is read from the unit only while the daemon that is running
// is the one it starts.
func TestRealSystemdHoldsARunningDaemonToItsUnit(t *testing.T) {
	unitPath := realSystemd(t)
	putProgram(t, "/usr/local/bin/6net")
	const first, second = "/srv/sixnet-test-first/6net", "/srv/sixnet-test-second/6net"
	fresh(t, first)
	fresh(t, second)
	t.Cleanup(func() { stopped(t, first, second); os.Remove(unitPath); reload(t) })

	o := rendered(t, unitPath, first)
	if where, argv := started(t, first, second); where != first {
		t.Fatalf("the daemon was started on %q with %q", where, argv)
	}
	t.Logf("running: %s", systemdSays(t))
	if got, err := UnitStateDir(o); err != nil || got != first {
		t.Fatalf("with its own daemon running, UnitStateDir = %q, %v", got, err)
	}
	if runs, err := RunsStateDir(o); err != nil || !runs {
		t.Fatalf("with its own daemon running, RunsStateDir = %t, %v", runs, err)
	}

	// Written again for the second directory, and not yet loaded.
	o2 := Options{GOOS: "linux", StateDir: second, Interface: true, BinaryPath: "/usr/local/bin/6net"}
	unit, err := o2.withDefaults().unit()
	if err != nil {
		t.Fatal(err)
	}
	text, err := RenderSystemd(unit)
	if err != nil {
		t.Fatal(err)
	}
	write(t, unitPath, text)
	if got, err := UnitStateDir(o2); err == nil {
		t.Fatalf("changed on disk and not loaded: UnitStateDir = %q", got)
	} else {
		t.Logf("changed and not loaded: %v", err)
	}

	// Loaded, and the service not restarted.
	reload(t)
	t.Logf("loaded, not restarted: %s", systemdSays(t))
	for name, asked := range map[string]Options{"the directory the unit names": o2, "the directory the daemon runs on": o} {
		got, err := UnitStateDir(asked)
		if err == nil {
			t.Fatalf("%s: UnitStateDir = %q, with the daemon of %s still running", name, got, first)
		}
		for _, piece := range []string{unitPath, "names the state directory " + second, "was started on " + first, "was not restarted", "systemctl restart 6net-connector"} {
			if !strings.Contains(err.Error(), piece) {
				t.Errorf("%s: the refusal has no %q:\n%v", name, piece, err)
			}
		}
		if runs, err := RunsStateDir(asked); runs || err == nil {
			t.Fatalf("%s: RunsStateDir = %t, %v", name, runs, err)
		}
	}
	t.Logf("refused: %v", func() error { _, err := UnitStateDir(o2); return err }())
	// The daemon nobody was asked about is still there, on its directory.
	if state := is(t, "active"); state != "active" {
		t.Fatalf("the service is %s", state)
	}

	// Restarted, as the refusal says: the daemon is the unit's.
	os.Remove(filepath.Join(second, "witness"))
	if out, err := exec.Command("systemctl", "restart", realUnit).CombinedOutput(); err != nil {
		t.Fatalf("systemctl restart: %v: %s", err, out)
	}
	for i := 0; i < 150; i++ {
		if _, err := os.Stat(filepath.Join(second, "witness")); err == nil {
			break
		}
		time.Sleep(20 * time.Millisecond)
	}
	if got, err := UnitStateDir(o2); err != nil || got != second {
		t.Fatalf("after a restart, UnitStateDir = %q, %v (%s)", got, err, systemdSays(t))
	}
	if runs, err := RunsStateDir(o); err != nil || runs {
		t.Fatalf("after a restart, asked about the first directory: RunsStateDir = %t, %v", runs, err)
	}

	// And stopped, with no daemon to hold to anything.
	stopped(t, first, second)
	if got, err := UnitStateDir(o2); err != nil || got != second {
		t.Fatalf("stopped, UnitStateDir = %q, %v (%s)", got, err, systemdSays(t))
	}
}

// The daemon of a device that was refused or revoked ends with status 3, and
// systemd leaves the service failed. An uninstall of that service must leave
// nothing behind that the next leave, logout or uninstall is refused for:
// each asks NoUnitElsewhere, having found no unit installed.
func TestRealSystemdForgetsAServiceThatHadFailed(t *testing.T) {
	unitPath := realSystemd(t)
	putProgram(t, "/usr/local/bin/6net")
	const dir = "/srv/sixnet-test-failed/6net"
	fresh(t, dir)
	t.Cleanup(func() {
		stopped(t, dir)
		os.Remove(unitPath)
		reload(t)
		exec.Command("systemctl", "reset-failed", realUnit).Run()
	})
	// failed installs the service and has its daemon end as a refused
	// device's does.
	failed := func(t *testing.T) Options {
		t.Helper()
		write(t, filepath.Join(dir, "fail"), "")
		o := rendered(t, unitPath, dir)
		exec.Command("systemctl", "reset-failed", realUnit).Run()
		if out, err := exec.Command("systemctl", "enable", "--now", realUnit).CombinedOutput(); err != nil {
			t.Fatalf("systemctl enable --now: %v: %s", err, out)
		}
		if state := is(t, "failed"); state != "failed" {
			t.Fatalf("the service is %s, and its daemon ended with status 3: %s", state, systemdSays(t))
		}
		return o
	}
	uninstall := func(t *testing.T, o Options) error {
		t.Helper()
		var out strings.Builder
		o.Out = &out
		err := Uninstall(t.Context(), o, Exec{Stderr: &out})
		t.Logf("uninstall:\n%s", out.String())
		return err
	}

	t.Run("an uninstall has systemd forget it", func(t *testing.T) {
		o := failed(t)
		t.Logf("failed: %s", systemdSays(t))
		if got, err := UnitStateDir(o); err != nil || got != dir {
			t.Fatalf("failed, UnitStateDir = %q, %v", got, err)
		}
		if err := uninstall(t, o); err != nil {
			t.Fatalf("Uninstall = %v", err)
		}
		says := systemdSays(t)
		t.Logf("after the uninstall: %s", says)
		if !strings.Contains(says, "LoadState=not-found") || strings.Contains(says, "FragmentPath=/") {
			t.Fatalf("systemd still has the unit loaded: %s", says)
		}
		// And no longer lists it as failed.
		if strings.Contains(says, "ActiveState=failed") {
			t.Fatalf("systemd still lists the service as failed: %s", says)
		}
		if err := NoUnitElsewhere(o); err != nil {
			t.Fatalf("the next command is refused: %v", err)
		}
	})

	t.Run("stopped after the unit was removed and before the reload", func(t *testing.T) {
		// Which is also what a client from before the reload left behind.
		o := failed(t)
		if out, err := exec.Command("systemctl", "disable", "--now", realUnit).CombinedOutput(); err != nil {
			t.Fatalf("systemctl disable --now: %v: %s", err, out)
		}
		if err := os.Remove(unitPath); err != nil {
			t.Fatal(err)
		}
		says := systemdSays(t)
		t.Logf("the unit removed and nothing reread: %s", says)
		if !strings.Contains(says, "LoadState=loaded") || !strings.Contains(says, "FragmentPath="+unitPath) {
			t.Logf("this systemd dropped the unit by itself")
		}
		if err := NoUnitElsewhere(o); err != nil {
			t.Fatalf("the next command is refused for this program's own leftover: %v", err)
		}
		// And the next uninstall finishes it. There is no unit by then, so
		// it stops nothing, and that is no failure.
		if err := uninstall(t, o); err != nil {
			t.Fatalf("Uninstall again = %v", err)
		}
		says = systemdSays(t)
		t.Logf("after the second uninstall: %s", says)
		if !strings.Contains(says, "LoadState=not-found") || strings.Contains(says, "ActiveState=failed") {
			t.Fatalf("systemd still has the unit loaded, or lists it as failed: %s", says)
		}
		if err := NoUnitElsewhere(o); err != nil {
			t.Fatalf("after the second uninstall: %v", err)
		}
	})

	t.Run("stopped after the service was disabled and before the unit was removed", func(t *testing.T) {
		o := failed(t)
		if out, err := exec.Command("systemctl", "disable", "--now", realUnit).CombinedOutput(); err != nil {
			t.Fatalf("systemctl disable --now: %v: %s", err, out)
		}
		t.Logf("disabled, the unit still there: %s", systemdSays(t))
		if got, err := UnitStateDir(o); err != nil || got != dir {
			t.Fatalf("UnitStateDir = %q, %v: the next run does not find its service", got, err)
		}
		if err := uninstall(t, o); err != nil {
			t.Fatalf("Uninstall again = %v", err)
		}
		if err := NoUnitElsewhere(o); err != nil {
			t.Fatalf("after it: %v", err)
		}
	})

	t.Run("the unit removed and nothing else done: the link and the failure go", func(t *testing.T) {
		o := failed(t)
		link := "/etc/systemd/system/multi-user.target.wants/" + realUnit
		if _, err := os.Lstat(link); err != nil {
			t.Fatalf("the service was enabled and has no link: %v", err)
		}
		if err := os.Remove(unitPath); err != nil {
			t.Fatal(err)
		}
		t.Logf("the unit removed, enabled and failed: %s", systemdSays(t))
		if err := NoUnitElsewhere(o); err != nil {
			t.Fatalf("the next command is refused for this program's own leftover: %v", err)
		}
		if err := uninstall(t, o); err != nil {
			t.Fatalf("Uninstall = %v", err)
		}
		if _, err := os.Lstat(link); !os.IsNotExist(err) {
			t.Errorf("the link is still there: %v", err)
		}
		says := systemdSays(t)
		t.Logf("after the uninstall: %s", says)
		if !strings.Contains(says, "LoadState=not-found") || strings.Contains(says, "ActiveState=failed") {
			t.Fatalf("systemd still has the unit loaded, or lists it as failed: %s", says)
		}
		// With nothing left at all, an uninstall is no failure either.
		if err := uninstall(t, o); err != nil {
			t.Fatalf("Uninstall with nothing there = %v", err)
		}
	})

	t.Run("a unit removed from under a daemon that is running is not a leftover", func(t *testing.T) {
		os.Remove(filepath.Join(dir, "fail"))
		o := rendered(t, unitPath, dir)
		exec.Command("systemctl", "reset-failed", realUnit).Run()
		if where, argv := started(t, dir); where != dir {
			t.Fatalf("the daemon was started on %q with %q", where, argv)
		}
		if err := os.Remove(unitPath); err != nil {
			t.Fatal(err)
		}
		t.Logf("running, its unit removed: %s", systemdSays(t))
		err := NoUnitElsewhere(o)
		if err == nil {
			t.Fatal("a service that is running was taken for a leftover")
		}
		for _, piece := range []string{"still runs the service", unitPath, "which has been removed", "systemctl stop " + realUnit} {
			if !strings.Contains(err.Error(), piece) {
				t.Errorf("the refusal has no %q:\n%v", piece, err)
			}
		}
		t.Logf("refused: %v", err)
		if state := is(t, "active"); state != "active" {
			t.Fatalf("the service is %s", state)
		}

		// And with systemd told to read its units again: it no longer finds
		// the unit, and runs its daemon all the same. That is no "no
		// service" either, and an uninstall there stops nothing: `disable
		// --now` would stop this daemon by its name on systemd 239 and 257.
		reload(t)
		says := systemdSays(t)
		t.Logf("running, its unit removed, and reloaded: %s", says)
		if !strings.Contains(says, "LoadState=not-found") || !strings.Contains(says, "ActiveState=active") {
			t.Fatalf("this systemd answers otherwise for a running service whose unit is gone: %s", says)
		}
		err = NoUnitElsewhere(o)
		if err == nil {
			t.Fatal("a service that is running, with no unit systemd can find, was taken for no service")
		}
		for _, piece := range []string{"still runs the service", "a unit whose file is gone", "(it is active)", "systemctl stop " + realUnit} {
			if !strings.Contains(err.Error(), piece) {
				t.Errorf("the refusal has no %q:\n%v", piece, err)
			}
		}
		t.Logf("refused: %v", err)
		if err := uninstall(t, o); err != nil {
			t.Fatalf("Uninstall = %v", err)
		}
		if state := is(t, "active"); state != "active" {
			t.Fatalf("an uninstall with no unit file stopped the daemon: the service is %s", state)
		}

		// Stopped, as the refusal says, it is a leftover or nothing at all.
		if out, err := exec.Command("systemctl", "stop", realUnit).CombinedOutput(); err != nil {
			t.Fatalf("systemctl stop: %v: %s", err, out)
		}
		t.Logf("stopped: %s", systemdSays(t))
		if err := NoUnitElsewhere(o); err != nil {
			t.Fatalf("stopped, and still refused: %v", err)
		}
	})
}

// systemctl and busctl are run from the system's own directories. One of
// the same name ahead of them in PATH is not run, whatever it would say.
func TestRealSystemdIsAskedByTheSystemsOwnSystemctl(t *testing.T) {
	unitPath := realSystemd(t)
	const dir = "/var/lib/6net"
	t.Cleanup(func() { os.Remove(unitPath); reload(t) })
	o := rendered(t, unitPath, dir)

	fake := t.TempDir()
	mark := filepath.Join(fake, "ran")
	for _, name := range []string{"systemctl", "busctl"} {
		write(t, filepath.Join(fake, name), "#!/bin/sh\necho "+name+" >>'"+mark+"'\necho LoadState=not-found\necho FragmentPath=\n")
		if err := os.Chmod(filepath.Join(fake, name), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	t.Setenv("PATH", fake+":"+os.Getenv("PATH"))
	if got, err := UnitStateDir(o); err != nil || got != dir {
		t.Fatalf("UnitStateDir = %q, %v", got, err)
	}
	var out strings.Builder
	if err := (Exec{Stderr: &out}).Run(t.Context(), "systemctl", "is-enabled", "multi-user.target"); err != nil {
		t.Logf("systemctl is-enabled: %v", err)
	}
	if strings.Contains(out.String(), "not-found") {
		t.Errorf("the runner ran the one in PATH: %s", out.String())
	}
	if ran, err := os.ReadFile(mark); err == nil {
		t.Fatalf("found through PATH and run: %s", strings.Fields(string(ran)))
	}
}

// A mount setting that was in force when the daemon was started, and has
// been taken out of the unit and loaded since with the service not
// restarted: the unit reads as an ordinary one, the daemon's command line is
// the unit's, and the daemon is on another directory. It is found by looking
// at the directory from where the daemon stands.
func TestRealSystemdHoldsARunningDaemonToTheDirectoryItSees(t *testing.T) {
	unitPath := realSystemd(t)
	putProgram(t, "/usr/local/bin/6net")
	const (
		named  = "/srv/sixnet-test-named/6net"
		behind = "/srv/sixnet-test-behind/6net"
		inTmp  = "/tmp/sixnet-test-seen/6net"
	)
	dropIn := unitPath + ".d/sixnet-test.conf"
	for name, c := range map[string]struct {
		dir     string
		setting string
		// where is the directory the daemon is on, as this test can see it:
		// "" for one that only the daemon sees.
		where string
	}{
		"BindPaths over the directory":        {named, "BindPaths=" + behind + ":" + named, behind},
		"a private /tmp around the directory": {inTmp, "PrivateTmp=true", ""},
	} {
		t.Run(name, func(t *testing.T) {
			fresh(t, c.dir)
			fresh(t, behind)
			t.Cleanup(func() {
				stopped(t, c.dir, behind)
				os.RemoveAll(filepath.Dir(dropIn))
				os.Remove(unitPath)
				reload(t)
			})
			o := rendered(t, unitPath, c.dir)
			write(t, dropIn, "[Service]\n"+c.setting+"\n")
			reload(t)
			where, argv := started(t, c.dir, behind)
			if where != c.where {
				t.Fatalf("the daemon was started on %q with %q, and the setting puts it on %q", where, argv, c.where)
			}
			if state := is(t, "active"); state != "active" {
				t.Fatalf("the service is %s: %s", state, systemdSays(t))
			}
			// With the setting in the unit, the unit is refused for it.
			if got, err := UnitStateDir(o); err == nil {
				t.Fatalf("with %s set, UnitStateDir = %q", c.setting, got)
			}

			// Taken out again and loaded, the service left running.
			if err := os.RemoveAll(filepath.Dir(dropIn)); err != nil {
				t.Fatal(err)
			}
			reload(t)
			t.Logf("the setting removed and loaded, not restarted: %s", systemdSays(t))
			elsewhere := o
			elsewhere.StateDir = behind
			for which, asked := range map[string]Options{"the directory the unit names": o, "another directory": elsewhere} {
				got, err := UnitStateDir(asked)
				if err == nil {
					t.Fatalf("%s: UnitStateDir = %q, with the daemon on another directory under that name", which, got)
				}
				for _, piece := range []string{unitPath, "names the state directory " + c.dir, "that name leads to another directory than it does here", "was not restarted", "systemctl restart 6net-connector"} {
					if !strings.Contains(err.Error(), piece) {
						t.Errorf("%s: the refusal has no %q:\n%v", which, piece, err)
					}
				}
				if runs, err := RunsStateDir(asked); runs || err == nil {
					t.Fatalf("%s: RunsStateDir = %t, %v", which, runs, err)
				}
			}
			t.Logf("refused: %v", func() error { _, err := UnitStateDir(o); return err }())
			if state := is(t, "active"); state != "active" {
				t.Fatalf("the service is %s", state)
			}

			// Restarted, as the refusal says: the daemon is on the directory
			// the unit names, as everybody finds it.
			os.Remove(filepath.Join(c.dir, "witness"))
			if out, err := exec.Command("systemctl", "restart", realUnit).CombinedOutput(); err != nil {
				t.Fatalf("systemctl restart: %v: %s", err, out)
			}
			for i := 0; i < 150; i++ {
				if _, err := os.Stat(filepath.Join(c.dir, "witness")); err == nil {
					break
				}
				time.Sleep(20 * time.Millisecond)
			}
			if got, err := UnitStateDir(o); err != nil || got != c.dir {
				t.Fatalf("after a restart, UnitStateDir = %q, %v (%s)", got, err, systemdSays(t))
			}
			if runs, err := RunsStateDir(elsewhere); err != nil || runs {
				t.Fatalf("after a restart, asked about another directory: RunsStateDir = %t, %v", runs, err)
			}
		})
	}
}

// systemctl and busctl are run with an environment of this program's own:
// a bus address in the one the command was started in is not where busctl
// goes to ask.
func TestRealSystemdIsNotAskedOverABusTheEnvironmentNames(t *testing.T) {
	unitPath := realSystemd(t)
	const dir = "/var/lib/6net"
	t.Cleanup(func() { os.Remove(unitPath); reload(t) })
	o := rendered(t, unitPath, dir)

	t.Setenv("DBUS_SYSTEM_BUS_ADDRESS", "unix:path=/nonexistent/sixnet-test-bus")
	t.Setenv("SYSTEMD_PAGER", "/nonexistent/sixnet-test-pager")
	// Root's systemctl goes to systemd's own socket and not to the bus,
	// unless it is told to: with this it takes the address above.
	t.Setenv("SYSTEMCTL_FORCE_BUS", "1")
	if out, err := exec.Command("systemctl", "show", "-p", "LoadState", "--", realUnit).CombinedOutput(); err == nil {
		t.Logf("a systemctl with the environment answered all the same (%s): what follows shows nothing for systemctl on this systemd", strings.TrimSpace(string(out)))
	} else {
		t.Logf("a systemctl with the environment: %v: %s", err, strings.TrimSpace(string(out)))
	}
	if got, err := systemctlShow(realUnit, []string{"LoadState"}); err != nil || !strings.Contains(got, "LoadState=loaded") {
		t.Fatalf("systemctlShow = %q, %v", got, err)
	}
	// The environment does what it is feared to, for a busctl that has it.
	if out, err := exec.Command("busctl", "--system", "get-property", "org.freedesktop.systemd1", unitObjectPath(realUnit), "org.freedesktop.systemd1.Service", "BindPaths").CombinedOutput(); err == nil {
		t.Fatalf("a busctl with the environment answered all the same, so this test shows nothing: %s", out)
	}
	if got, err := busctlProperty(realUnit, "BindPaths"); err != nil {
		t.Fatalf("busctlProperty = %q, %v", got, err)
	}
	if got, err := UnitStateDir(o); err != nil || got != dir {
		t.Fatalf("UnitStateDir = %q, %v", got, err)
	}
}

// A mount setting that was taken out of the unit and loaded, with the
// service left running, is found where the look from outside used to miss
// it: when the unit names the directory through a link whose target is
// absolute, which leads for the daemon into its own file system and for
// anybody else into theirs; and when what is mounted is not the directory
// but the identity and the key inside it. A directory bound over itself,
// which changes nothing the daemon finds, is no refusal.
func TestRealSystemdFollowsTheDaemonsOwnLinksAndMounts(t *testing.T) {
	unitPath := realSystemd(t)
	putProgram(t, "/usr/local/bin/6net")
	const (
		a        = "/srv/sixnet-test-a/6net"
		b        = "/srv/sixnet-test-b/6net"
		absolute = "/srv/sixnet-test-absolute"
		relative = "/srv/sixnet-test-relative"
	)
	dropIn := unitPath + ".d/sixnet-test.conf"
	over := "BindPaths=" + filepath.Dir(b) + ":" + filepath.Dir(a)
	inside := "BindPaths=" + b + "/node.json:" + a + "/node.json " + b + "/tailscale:" + a + "/tailscale"
	for name, c := range map[string]struct {
		// dir is the directory as the unit names it.
		dir     string
		setting string
		// where is the directory the daemon writes in, as this test sees it.
		where string
		// refusal is what is said once the setting is gone from the unit
		// and the daemon runs on, or nothing where that is no refusal.
		refusal []string
	}{
		"a link with an absolute target in the unit's path, and BindPaths over where it leads": {
			absolute + "/6net", over, b, []string{"that name leads to another directory than it does here"}},
		"a link with a relative target, and the same": {
			relative + "/6net", over, b, []string{"that name leads to another directory than it does here"}},
		"BindPaths over the identity and the key inside the directory": {
			a, inside, a, []string{"has something else at " + a + "/", "in it than is found there here", "BindPaths"}},
		"the directory bound over itself": {
			a, "BindPaths=" + a + ":" + a, a, nil},
	} {
		t.Run(name, func(t *testing.T) {
			fresh(t, a)
			fresh(t, b)
			for dir, id := range map[string]string{a: "a", b: "b"} {
				write(t, filepath.Join(dir, "node.json"), id+"\n")
				write(t, filepath.Join(dir, "tailscale", "key"), id+"\n")
			}
			for link, target := range map[string]string{absolute: filepath.Dir(a), relative: filepath.Base(filepath.Dir(a))} {
				if _, err := os.Lstat(link); err == nil {
					t.Fatalf("%s is there already", link)
				}
				if err := os.Symlink(target, link); err != nil {
					t.Fatal(err)
				}
				t.Cleanup(func() { os.Remove(link) })
			}
			t.Cleanup(func() {
				stopped(t, a, b)
				os.RemoveAll(filepath.Dir(dropIn))
				os.Remove(unitPath)
				reload(t)
			})
			o := rendered(t, unitPath, c.dir)
			write(t, dropIn, "[Service]\n"+c.setting+"\n")
			reload(t)
			where, argv := started(t, a, b)
			if where != c.where {
				t.Fatalf("the daemon was started on %q with %q, and the setting puts it on %q (%s)", where, argv, c.where, systemdSays(t))
			}
			if state := is(t, "active"); state != "active" {
				t.Fatalf("the service is %s: %s", state, systemdSays(t))
			}

			// Taken out again and loaded, the service left running.
			if err := os.RemoveAll(filepath.Dir(dropIn)); err != nil {
				t.Fatal(err)
			}
			reload(t)
			t.Logf("the setting removed and loaded, not restarted: %s", systemdSays(t))
			byA, byB := o, o
			byA.StateDir, byB.StateDir = a, b
			got, err := UnitStateDir(o)
			if c.refusal == nil {
				if err != nil || got != c.dir {
					t.Fatalf("UnitStateDir = %q, %v, and the daemon finds in the directory what everybody finds", got, err)
				}
				if runs, err := RunsStateDir(byA); err != nil || !runs {
					t.Fatalf("RunsStateDir = %t, %v", runs, err)
				}
				return
			}
			if err == nil {
				t.Fatalf("UnitStateDir = %q, with the daemon on another device's files", got)
			}
			t.Logf("refused: %v", err)
			for _, piece := range append(c.refusal, unitPath, "names the state directory "+c.dir, "was not restarted", "systemctl restart 6net-connector") {
				if !strings.Contains(err.Error(), piece) {
					t.Errorf("the refusal has no %q:\n%v", piece, err)
				}
			}
			// Whichever directory is asked about, and by whichever name.
			for which, asked := range map[string]Options{"as the unit names it": o, "the directory by its own name": byA, "the other directory": byB} {
				if runs, err := RunsStateDir(asked); runs || err == nil {
					t.Fatalf("%s: RunsStateDir = %t, %v", which, runs, err)
				}
			}
			if state := is(t, "active"); state != "active" {
				t.Fatalf("the service is %s", state)
			}

			// Restarted, as the refusal says: the daemon is on the directory
			// the unit names, as everybody finds it.
			os.Remove(filepath.Join(a, "witness"))
			if out, err := exec.Command("systemctl", "restart", realUnit).CombinedOutput(); err != nil {
				t.Fatalf("systemctl restart: %v: %s", err, out)
			}
			for i := 0; i < 150; i++ {
				if _, err := os.Stat(filepath.Join(a, "witness")); err == nil {
					break
				}
				time.Sleep(20 * time.Millisecond)
			}
			if got, err := UnitStateDir(o); err != nil || got != c.dir {
				t.Fatalf("after a restart, UnitStateDir = %q, %v (%s)", got, err, systemdSays(t))
			}
			if runs, err := RunsStateDir(byA); err != nil || !runs {
				t.Fatalf("after a restart, asked about the directory: RunsStateDir = %t, %v", runs, err)
			}
			if runs, err := RunsStateDir(byB); err != nil || runs {
				t.Fatalf("after a restart, asked about the other directory: RunsStateDir = %t, %v", runs, err)
			}
		})
	}
}

// A command that holds the directory it was asked about is told whether the
// service runs that directory, and not whatever its name has come to lead
// to: with the directory renamed away and a link to the service's own put
// where it was, the name says the service is its, and systemd's daemon is on
// another.
func TestRealSystemdIsAskedAboutTheDirectoryThatIsHeld(t *testing.T) {
	unitPath := realSystemd(t)
	putProgram(t, "/usr/local/bin/6net")
	const (
		a     = "/srv/sixnet-test-held-a/6net"
		b     = "/srv/sixnet-test-held-b/6net"
		moved = "/srv/sixnet-test-held-moved"
	)
	fresh(t, a)
	fresh(t, b)
	if _, err := os.Lstat(moved); err == nil {
		t.Fatalf("%s is there already", moved)
	}
	t.Cleanup(func() {
		stopped(t, a, b)
		os.Remove(unitPath)
		reload(t)
		os.RemoveAll(moved)
	})
	o := rendered(t, unitPath, a)
	if where, argv := started(t, a, b); where != a {
		t.Fatalf("the daemon was started on %q with %q", where, argv)
	}
	if state := is(t, "active"); state != "active" {
		t.Fatalf("the service is %s: %s", state, systemdSays(t))
	}
	heldA, err := os.Stat(a)
	if err != nil {
		t.Fatal(err)
	}
	heldB, err := os.Stat(b)
	if err != nil {
		t.Fatal(err)
	}
	ask := func(dir string, held os.FileInfo, absent bool) (bool, error) {
		asked := o
		asked.StateDir, asked.Held, asked.Absent = dir, held, absent
		return RunsStateDir(asked)
	}
	if runs, err := ask(b, heldB, false); err != nil || runs {
		t.Fatalf("holding another directory than the service's: %t, %v", runs, err)
	}

	// As while a person is asked: b goes, and its name leads to a.
	if err := os.Rename(filepath.Dir(b), moved); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Dir(a), filepath.Dir(b)); err != nil {
		t.Fatal(err)
	}
	if runs, err := ask(b, nil, false); err != nil || !runs {
		t.Fatalf("by the name, which leads to the service's directory now: %t, %v (the test set up nothing)", runs, err)
	}
	runs, err := ask(b, heldB, false)
	t.Logf("holding the directory that was renamed away, asked by its old name: runs %t, %v", runs, err)
	if err != nil || runs {
		t.Fatalf("holding b, whose name now leads to the service's directory: %t, %v", runs, err)
	}
	if runs, err := ask(b, nil, true); err != nil || runs {
		t.Fatalf("a directory that was not there, whose name now leads to the service's: %t, %v", runs, err)
	}
	// And the service's own directory, held, is the service's by any name.
	for _, name := range []string{a, b} {
		if runs, err := ask(name, heldA, false); err != nil || !runs {
			t.Fatalf("holding the service's directory, asked as %s: %t, %v", name, runs, err)
		}
	}
	if state := is(t, "active"); state != "active" {
		t.Fatalf("the service is %s", state)
	}
}

// A mount is read from the kernel's list, which has one space between two
// fields. A name on that list may hold any other character, the other
// spaces Unicode has among them. Two things follow from reading such a name
// short: a state directory with one in its path has the mounts inside it
// missed, so that a daemon on another device's files passes; and a mount
// anywhere on the machine whose source has one in its name makes the whole
// list unreadable, so that every command is refused.
func TestRealSystemdReadsMountsWithOtherSpacesInTheirNames(t *testing.T) {
	unitPath := realSystemd(t)
	putProgram(t, "/usr/local/bin/6net")
	const b = "/srv/sixnet-test-b/6net"
	dropIn := unitPath + ".d/sixnet-test.conf"
	identities := func(t *testing.T, a string) {
		t.Helper()
		fresh(t, a)
		fresh(t, b)
		for dir, id := range map[string]string{a: "a", b: "b"} {
			write(t, filepath.Join(dir, "node.json"), id+"\n")
			write(t, filepath.Join(dir, "tailscale", "key"), id+"\n")
		}
		t.Cleanup(func() {
			stopped(t, a, b)
			os.RemoveAll(filepath.Dir(dropIn))
			os.Remove(unitPath)
			reload(t)
		})
	}
	for name, space := range map[string]string{"an ideographic space (U+3000)": "\u3000", "a no-break space (U+00A0)": "\u00a0"} {
		t.Run("a state directory with "+name+" in its path, and BindPaths over the identity inside", func(t *testing.T) {
			a := "/srv/sixnet-test-a" + space + "b/6net"
			identities(t, a)
			o := rendered(t, unitPath, a)
			write(t, dropIn, "[Service]\nBindPaths="+b+"/node.json:"+a+"/node.json "+b+"/tailscale:"+a+"/tailscale\n")
			reload(t)
			if where, argv := started(t, a, b); where != a {
				t.Fatalf("the daemon was started on %q with %q (%s)", where, argv, systemdSays(t))
			}
			if err := os.RemoveAll(filepath.Dir(dropIn)); err != nil {
				t.Fatal(err)
			}
			reload(t)
			got, err := UnitStateDir(o)
			if err == nil {
				t.Fatalf("UnitStateDir = %q, with the daemon on another device's files", got)
			}
			t.Logf("refused: %v", err)
			for _, piece := range []string{"has something else at " + a + "/", "in it than is found there here", "was not restarted"} {
				if !strings.Contains(err.Error(), piece) {
					t.Errorf("the refusal has no %q:\n%v", piece, err)
				}
			}
			if runs, err := RunsStateDir(o); runs || err == nil {
				t.Fatalf("RunsStateDir = %t, %v", runs, err)
			}
			if state := is(t, "active"); state != "active" {
				t.Fatalf("the service is %s", state)
			}
		})
		t.Run("a mount elsewhere on the machine whose source has "+name+" in its name", func(t *testing.T) {
			const a = "/srv/sixnet-test-a/6net"
			identities(t, a)
			source, at := "/srv/sixnet-test-x"+space+"y/src", "/mnt/sixnet-test-u"
			fresh(t, source)
			fresh(t, at)
			if out, err := exec.Command("mount", "--bind", source, at).CombinedOutput(); err != nil {
				t.Skipf("nothing can be mounted here: %v: %s", err, out)
			}
			t.Cleanup(func() { exec.Command("umount", at).Run() })
			list, err := os.ReadFile("/proc/self/mountinfo")
			if err != nil || !strings.Contains(string(list), " "+source+" "+at+" ") {
				t.Fatalf("the kernel's list has no line for the mount as the test expects it: %v", err)
			}
			o := rendered(t, unitPath, a)
			reload(t)
			if where, argv := started(t, a, b); where != a {
				t.Fatalf("the daemon was started on %q with %q (%s)", where, argv, systemdSays(t))
			}
			if got, err := UnitStateDir(o); err != nil || got != a {
				t.Fatalf("UnitStateDir = %q, %v, with nothing of the service's changed", got, err)
			}
			if runs, err := RunsStateDir(o); err != nil || !runs {
				t.Fatalf("RunsStateDir = %t, %v", runs, err)
			}
		})
	}
}

// A name in the state directory that is a link leads out of it, to a place
// where systemd may have mounted something for the daemon alone. With such
// a setting taken out of the unit and loaded, and the service left running,
// nothing is mounted in the directory and the directory is one for both,
// and the daemon is on another device's identity or key all the same. Each
// link in the directory and in its key directory is followed as the daemon
// follows it.
func TestRealSystemdFollowsTheDirectorysLinksAsTheDaemonDoes(t *testing.T) {
	unitPath := realSystemd(t)
	putProgram(t, "/usr/local/bin/6net")
	const (
		a     = "/srv/sixnet-test-links/6net"
		ids   = "/srv/sixnet-test-ids"
		idsB  = "/srv/sixnet-test-idsb"
		keys  = "/srv/sixnet-test-keys"
		keysB = "/srv/sixnet-test-keysb"
	)
	dropIn := unitPath + ".d/sixnet-test.conf"
	for name, c := range map[string]struct {
		// links are made in the state directory: name -> target.
		links   map[string]string
		setting string
		refusal []string
	}{
		"node.json a link, and BindPaths over the directory it leads into": {
			map[string]string{"node.json": ids + "/node.json"},
			"BindPaths=" + idsB + ":" + ids,
			[]string{`has a link in it, "` + a + `/node.json", and it leads the daemon`}},
		"the key directory a link, and BindPaths over where it leads": {
			map[string]string{"tailscale": keys},
			"BindPaths=" + keysB + ":" + keys,
			[]string{`has a link in it, "` + a + `/tailscale", and it leads the daemon`}},
		"the key directory a link, and BindPaths over the key inside where it leads": {
			map[string]string{"tailscale": keys},
			"BindPaths=" + keysB + "/key:" + keys + "/key",
			[]string{`has a link in it, "` + a + `/tailscale", and it leads the daemon`, `what the daemon has at "` + a + `/tailscale/key" is not what is found there here`}},
		"a link in the key directory, and BindPaths over where it leads": {
			map[string]string{"tailscale/tailscaled.state": keys + "/key"},
			"BindPaths=" + keysB + ":" + keys,
			[]string{`has a link in it, "` + a + `/tailscale/tailscaled.state", and it leads the daemon`}},
		"links with nothing of the daemon's own where they lead": {
			map[string]string{"node.json": ids + "/node.json", "tailscale": keys, "nowhere": "/srv/sixnet-test-nowhere/x"},
			"BindPaths=" + ids + ":" + ids + " " + keys + ":" + keys,
			nil},
	} {
		t.Run(name, func(t *testing.T) {
			fresh(t, a)
			for dir, id := range map[string]string{ids: "a", idsB: "b", keys: "a", keysB: "b"} {
				fresh(t, dir)
				write(t, filepath.Join(dir, "node.json"), id+"\n")
				write(t, filepath.Join(dir, "key"), id+"\n")
			}
			if _, linked := c.links["tailscale"]; !linked {
				if err := os.Mkdir(filepath.Join(a, "tailscale"), 0o700); err != nil {
					t.Fatal(err)
				}
			}
			for link, target := range c.links {
				if err := os.Symlink(target, filepath.Join(a, link)); err != nil {
					t.Fatal(err)
				}
			}
			t.Cleanup(func() {
				stopped(t, a)
				os.RemoveAll(filepath.Dir(dropIn))
				os.Remove(unitPath)
				reload(t)
			})
			o := rendered(t, unitPath, a)
			write(t, dropIn, "[Service]\n"+c.setting+"\n")
			reload(t)
			if where, argv := started(t, a); where != a {
				t.Fatalf("the daemon was started on %q with %q (%s)", where, argv, systemdSays(t))
			}
			if state := is(t, "active"); state != "active" {
				t.Fatalf("the service is %s: %s", state, systemdSays(t))
			}

			// Taken out again and loaded, the service left running.
			if err := os.RemoveAll(filepath.Dir(dropIn)); err != nil {
				t.Fatal(err)
			}
			reload(t)
			got, err := UnitStateDir(o)
			if c.refusal == nil {
				if err != nil || got != a {
					t.Fatalf("UnitStateDir = %q, %v, and every link leads the daemon where it leads everybody", got, err)
				}
				if runs, err := RunsStateDir(o); err != nil || !runs {
					t.Fatalf("RunsStateDir = %t, %v", runs, err)
				}
				return
			}
			if err == nil {
				t.Fatalf("UnitStateDir = %q, with the daemon led to another device's files by a link", got)
			}
			t.Logf("refused: %v", err)
			for _, piece := range append(c.refusal, unitPath, "the state directory "+a+" has a link in it", "If the unit was changed and loaded", "was not restarted", "a restart clears it", "systemctl restart 6net-connector") {
				if !strings.Contains(err.Error(), piece) {
					t.Errorf("the refusal has no %q:\n%v", piece, err)
				}
			}
			if runs, err := RunsStateDir(o); runs || err == nil {
				t.Fatalf("RunsStateDir = %t, %v", runs, err)
			}
			if state := is(t, "active"); state != "active" {
				t.Fatalf("the service is %s", state)
			}

			// Restarted, as the refusal says: every link leads the daemon
			// where it leads this command.
			os.Remove(filepath.Join(a, "witness"))
			if out, err := exec.Command("systemctl", "restart", realUnit).CombinedOutput(); err != nil {
				t.Fatalf("systemctl restart: %v: %s", err, out)
			}
			for i := 0; i < 150; i++ {
				if _, err := os.Stat(filepath.Join(a, "witness")); err == nil {
					break
				}
				time.Sleep(20 * time.Millisecond)
			}
			if got, err := UnitStateDir(o); err != nil || got != a {
				t.Fatalf("after a restart, UnitStateDir = %q, %v (%s)", got, err, systemdSays(t))
			}
		})
	}
}

// A unit whose file is removed while its service runs, with systemd told to
// read its units again, is a service systemd still runs and has no unit
// for. An install is told so before it writes anything, on every systemd.
func TestRealSystemdStillRunsAServiceWhoseUnitFileIsGone(t *testing.T) {
	unitPath := realSystemd(t)
	putProgram(t, "/usr/local/bin/6net")
	const dir = "/srv/sixnet-test-orphan/6net"
	fresh(t, dir)
	t.Cleanup(func() {
		stopped(t, dir)
		os.Remove(unitPath)
		reload(t)
	})
	asked := Options{GOOS: "linux", StateDir: dir, Interface: true, BinaryPath: "/usr/local/bin/6net"}.withDefaults()

	// A machine that has never had the service.
	if err := asked.noDaemonWithoutUnit(unitPath); err != nil {
		t.Fatalf("with no unit and no service: %v (%s)", err, systemdSays(t))
	}

	rendered(t, unitPath, dir)
	if where, argv := started(t, dir); where != dir {
		t.Fatalf("the daemon was started on %q with %q (%s)", where, argv, systemdSays(t))
	}
	// With its unit, the question is not this one's.
	if err := asked.noDaemonWithoutUnit(unitPath); err != nil {
		t.Fatalf("with the unit there: %v", err)
	}
	if err := os.Remove(unitPath); err != nil {
		t.Fatal(err)
	}
	reload(t)
	t.Logf("the unit removed and the units read again, the daemon running: %s", systemdSays(t))
	err := asked.noDaemonWithoutUnit(unitPath)
	if err == nil {
		t.Fatalf("an install would go on over a service that runs with no unit file (%s)", systemdSays(t))
	}
	t.Logf("refused: %v", err)
	for _, piece := range []string{realUnit, "it is active, process ", unitPath, "Nothing was written", "`systemctl stop " + realUnit + "`"} {
		if !strings.Contains(err.Error(), piece) {
			t.Errorf("the refusal has no %q:\n%v", piece, err)
		}
	}
	if state := is(t, "active"); state != "active" {
		t.Fatalf("the service is %s after being asked about", state)
	}

	// Stopped, as the refusal says.
	if out, err := exec.Command("systemctl", "stop", realUnit).CombinedOutput(); err != nil {
		t.Fatalf("systemctl stop: %v: %s", err, out)
	}
	if err := asked.noDaemonWithoutUnit(unitPath); err != nil {
		t.Fatalf("after the stop: %v (%s)", err, systemdSays(t))
	}
}

// A unit that names its directory through a process's root in /proc is
// followed as text: the link `root` there reads as "/", and is taken up from
// the daemon's own root. For /proc/self/root that is where the daemon goes,
// and a stale setting under it is the refusal it should be. For another
// process's root (/proc/1/root) the daemon goes to that process's file
// system, past whatever was mounted for the daemon, so the daemon is on the
// directory everybody sees and is refused all the same while a setting is
// stale. That refusal is not needed, and is accepted: it errs toward
// refusing, and passes once the service is restarted or when nothing is
// stale.
func TestRealSystemdRefusesAStaleSettingReachedThroughProc(t *testing.T) {
	unitPath := realSystemd(t)
	putProgram(t, "/usr/local/bin/6net")
	const (
		a        = "/srv/sixnet-test-pa/6net"
		b        = "/srv/sixnet-test-pb/6net"
		byFirst  = "/srv/sixnet-test-p1"
		bySelf   = "/srv/sixnet-test-ps"
		theirOwn = "that name leads to another directory than it does here"
	)
	dropIn := unitPath + ".d/sixnet-test.conf"
	over := "BindPaths=" + filepath.Dir(b) + ":" + filepath.Dir(a)
	for name, c := range map[string]struct {
		dir, setting string
		// where is the directory the daemon is on.
		where   string
		refusal string
	}{
		"through the daemon's own root, a setting stale: the daemon is on the other, and it is refused": {
			bySelf + "/6net", over, b, theirOwn},
		"through the first process's root, a setting stale: the daemon is on this one, and it is refused all the same": {
			byFirst + "/6net", over, a, theirOwn},
		"through the first process's root, nothing stale": {
			byFirst + "/6net", "BindPaths=" + a + ":" + a, a, ""},
	} {
		t.Run(name, func(t *testing.T) {
			fresh(t, a)
			fresh(t, b)
			for link, target := range map[string]string{byFirst: "/proc/1/root" + filepath.Dir(a), bySelf: "/proc/self/root" + filepath.Dir(a)} {
				if _, err := os.Lstat(link); err == nil {
					t.Fatalf("%s is there already", link)
				}
				if err := os.Symlink(target, link); err != nil {
					t.Fatal(err)
				}
				t.Cleanup(func() { os.Remove(link) })
			}
			t.Cleanup(func() {
				stopped(t, a, b)
				os.RemoveAll(filepath.Dir(dropIn))
				os.Remove(unitPath)
				reload(t)
			})
			o := rendered(t, unitPath, c.dir)
			write(t, dropIn, "[Service]\n"+c.setting+"\n")
			reload(t)
			if where, argv := started(t, a, b); where != c.where {
				t.Fatalf("the daemon was started on %q with %q, want %q (%s)", where, argv, c.where, systemdSays(t))
			}
			if err := os.RemoveAll(filepath.Dir(dropIn)); err != nil {
				t.Fatal(err)
			}
			reload(t)
			got, err := UnitStateDir(o)
			if c.refusal == "" {
				if err != nil || got != c.dir {
					t.Fatalf("UnitStateDir = %q, %v", got, err)
				}
				return
			}
			if err == nil || !strings.Contains(err.Error(), c.refusal) || !strings.Contains(err.Error(), "systemctl restart 6net-connector") {
				t.Fatalf("UnitStateDir = %q, %v, want a refusal that says %q and to restart", got, err, c.refusal)
			}
			// Restarted, as it says, it passes.
			os.Remove(filepath.Join(a, "witness"))
			if out, err := exec.Command("systemctl", "restart", realUnit).CombinedOutput(); err != nil {
				t.Fatalf("systemctl restart: %v: %s", err, out)
			}
			for i := 0; i < 150; i++ {
				if _, err := os.Stat(filepath.Join(a, "witness")); err == nil {
					break
				}
				time.Sleep(20 * time.Millisecond)
			}
			if got, err := UnitStateDir(o); err != nil || got != c.dir {
				t.Fatalf("after a restart, UnitStateDir = %q, %v (%s)", got, err, systemdSays(t))
			}
		})
	}
}
