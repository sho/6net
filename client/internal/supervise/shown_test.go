package supervise

import (
	"errors"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/supervise/systemdtest"
)

// recorded is what a real systemd answered when it was asked, by
// testdata/<version>/record.sh, on a machine whose root is /.
func recorded(t *testing.T, version, name string) string {
	t.Helper()
	text, err := os.ReadFile(filepath.Join("testdata", version, name+".show"))
	if err != nil {
		t.Fatal(err)
	}
	return string(text)
}

const recordedUnit = "6net-connector.service"

// asInstalled is what the file reader reads from the unit `install` writes
// for /var/lib/6net: the file every recording but a few was made beside.
func asInstalled() loaded {
	return loaded{
		unit:     recordedUnit,
		fragment: "/etc/systemd/system/" + recordedUnit,
		argv:     []string{"/usr/local/bin/6net", "serve", "--state-dir", "/var/lib/6net", "--interface"},
		dir:      "/var/lib/6net",
	}
}

// on is the unit read as one for another state directory.
func on(dir string) func(*loaded) {
	return func(l *loaded) { l.argv[3], l.dir = dir, dir }
}

func neverTyped(t *testing.T) func(string) (string, error) {
	return func(property string) (string, error) {
		t.Errorf("%s was asked for again, of a systemd that printed it", property)
		return "", errors.New("not asked for")
	}
}

// Each way a service can run something other than what its unit file says,
// as systemd 252 answered for it, is a refusal that says what differs. The
// file in /etc/systemd/system is the one `install` writes in every row: what
// makes the difference is somewhere this program does not read, or reads
// otherwise than systemd does.
func TestWhatSystemd252AnswersIsHeldToTheFile(t *testing.T) {
	rows := map[string]struct {
		// refusal is in the error, and "" is no error.
		refusal string
		// with changes what the file reader is taken to have read.
		with func(*loaded)
	}{
		// The unit as it is written, and nothing else.
		"as-written":               {},
		"asked-by-another-account": {},
		"running":                  {},
		"as-written-userspace": {with: func(l *loaded) {
			l.argv = []string{"/usr/local/bin/6net", "serve", "--state-dir", "/var/lib/6net"}
		}},
		"space-in-directory": {with: on("/var/lib/6 net")},
		"dollar-and-percent": {with: on("/var/lib/$HOME/%h")},
		"dropin-harmless": {with: func(l *loaded) {
			l.dropIns = []string{"/etc/systemd/system/" + recordedUnit + ".d/limits.conf"}
		}},

		// Nothing loaded, or nothing that can be started.
		"not-installed":             {refusal: `LoadState is "not-found"`},
		"bom-mid-file":              {refusal: `LoadState is "bad-setting"`},
		"two-commands":              {refusal: `LoadState is "bad-setting"`},
		"execstart-in-unit-section": {refusal: `LoadState is "bad-setting"`},

		// Another command than the file's: the daemon on /b.
		"dropin-unit":           {refusal: "another command", with: func(l *loaded) { l.dropIns = []string{"/etc/systemd/system/" + recordedUnit + ".d/override.conf"} }},
		"bare-cr":               {refusal: "another command"},
		"nul-byte":              {refusal: "another command"},
		"dropin-etc-attached":   {refusal: "another command"},
		"dropin-run-attached":   {refusal: "another command"},
		"dropin-generator":      {refusal: "another command"},
		"dropin-generator-late": {refusal: "another command"},
		"shell-wrapper":         {refusal: "another command"},
		"ignore-errors-prefix":  {refusal: "another command"},
		"argv0-prefix":          {refusal: "another command"},
		"changed-since-loaded":  {refusal: "another command"},

		// Loaded from another file than the one that was read.
		"unit-system-control":     {refusal: "runs the unit from /etc/systemd/system.control/" + recordedUnit},
		"unit-transient":          {refusal: "runs the unit from /run/systemd/transient/" + recordedUnit},
		"unit-generator-early":    {refusal: "runs the unit from /run/systemd/generator.early/" + recordedUnit},
		"unit-only-in-run":        {refusal: "runs the unit from /run/systemd/system/" + recordedUnit},
		"unit-only-in-usr-lib":    {refusal: "runs the unit from /usr/lib/systemd/system/" + recordedUnit},
		"dropin-link-target-name": {refusal: "runs the unit from /etc/systemd/system/real.service"},

		// Known by a second name, whose drop-ins it reads.
		"dropin-alias-name": {refusal: "more names than its own"},

		// The daemon's paths lead somewhere else.
		"bind-paths":            {refusal: "BindPaths=/b:/var/lib/6net:rbind"},
		"bind-read-only-paths":  {refusal: "BindReadOnlyPaths=/b:/var/lib/6net:rbind"},
		"root-directory":        {refusal: "RootDirectory=/b"},
		"temporary-file-system": {refusal: "TemporaryFileSystem=/var/lib/6net"},

		// The daemon is given places of its own, and the directory is in one.
		"state-in-tmp":           {refusal: "PrivateTmp=yes", with: on("/tmp/6net")},
		"protect-home-yes":       {refusal: "ProtectHome=yes", with: on("/home/kay/6net")},
		"protect-home-tmpfs":     {refusal: "ProtectHome=tmpfs", with: on("/home/kay/6net")},
		"private-devices":        {refusal: "PrivateDevices=yes", with: on("/dev/shm/6net")},
		"protect-kernel-modules": {refusal: "ProtectKernelModules=yes", with: on("/usr/lib/modules/6net")},
		"log-namespace":          {refusal: "LogNamespace=sixnet", with: on("/run/systemd/journal/6net")},
		"inaccessible-directory": {refusal: "InaccessiblePaths=/var/lib/6net, which hides /var/lib/6net"},
		"inaccessible-parent":    {refusal: "which hides /var/lib from"},
		"dynamic-user":           {refusal: "DynamicUser=yes"},
		"pam-name":               {refusal: "PAMName=login"},
		// And the same settings where the directory is in none of them.
		"state-in-tmp-no-private-tmp":      {with: on("/tmp/6net")},
		"state-in-tmpfoo":                  {with: on("/tmpfoo/6net")},
		"state-in-home":                    {with: on("/home/kay/6net")},
		"protect-home-read-only":           {with: on("/home/kay/6net")},
		"protect-home-yes-state-elsewhere": {},
		"inaccessible-elsewhere":           {},
		"inaccessible-with-a-space":        {},

		// What is loaded is not what is on disk.
		"running-changed-since-loaded": {refusal: "systemctl daemon-reload"},

		// What systemd answers no differently for, and the file reader
		// refuses: see TestUnitStateDirRefusesAUnitThatIsALink and the rows
		// of TestUnitStateDirRefusesAUnitItDidNotWrite.
		"unit-is-a-link":                 {},
		"execstart-also-in-unit-section": {},
	}

	for name, row := range rows {
		t.Run(name, func(t *testing.T) {
			want := asInstalled()
			if row.with != nil {
				row.with(&want)
			}
			err := agrees(recorded(t, "systemd252", name), want, neverTyped(t))
			switch {
			case row.refusal == "" && err != nil:
				t.Fatalf("refused: %v", err)
			case row.refusal != "" && (err == nil || !strings.Contains(err.Error(), row.refusal)):
				t.Fatalf("want a refusal with %q in it, got %v", row.refusal, err)
			}
		})
	}

	// Every recording has a row: one that is added says what it is.
	files, err := filepath.Glob("testdata/systemd252/*.show")
	if err != nil || len(files) == 0 {
		t.Fatalf("no recordings: %v", err)
	}
	for _, file := range files {
		if name := strings.TrimSuffix(filepath.Base(file), ".show"); !slices.Contains(mapKeys(rows), name) {
			t.Errorf("the recording %s has no row here", name)
		}
	}
}

func mapKeys[V any](m map[string]V) []string {
	keys := make([]string, 0, len(m))
	for key := range m {
		keys = append(keys, key)
	}
	return keys
}

// What the file reader is taken to have read decides it as much as the
// answer does: the same answers, against another reading of the file.
func TestAnAnswerThatFitsAnotherFileIsARefusal(t *testing.T) {
	for name, c := range map[string]struct {
		recording string
		with      func(*loaded)
		refusal   string
	}{
		"another directory":             {"as-written", func(l *loaded) { l.argv[3] = "/var/lib/6net2" }, "another command"},
		"a directory that begins alike": {"as-written", func(l *loaded) { l.argv[3] = "/var/lib/6" }, "another command"},
		"no --interface in the file":    {"as-written", func(l *loaded) { l.argv = l.argv[:4] }, "another command"},
		"--interface in the file only":  {"as-written-userspace", nil, "another command"},
		"another program":               {"as-written", func(l *loaded) { l.argv[0] = "/usr/bin/6net" }, "another command"},
		// One word with a space in it prints as two words do.
		"a word that is two to systemd": {"space-in-directory", func(l *loaded) { l.argv = append(l.argv[:3:3], "/var/lib/6", "net", "--interface") }, ""},
		"a `$` that was not doubled":    {"dollar-and-percent", func(l *loaded) { l.argv[3] = "/var/lib/$$HOME/%h" }, "another command"},
		"a drop-in that was not read":   {"dropin-harmless", nil, "systemd reads a drop-in for the unit that was not read here: /etc/systemd/system/" + recordedUnit + ".d/limits.conf"},
		"another unit's name":           {"as-written", func(l *loaded) { l.unit = "6net.service" }, "more names than its own"},
		"another file":                  {"as-written", func(l *loaded) { l.fragment = "/srv/root/etc/systemd/system/" + recordedUnit }, "runs the unit from /etc/systemd/system/" + recordedUnit},
	} {
		want := asInstalled()
		if c.with != nil {
			c.with(&want)
		}
		err := agrees(recorded(t, "systemd252", c.recording), want, neverTyped(t))
		if name == "a word that is two to systemd" {
			// What `systemctl show` cannot tell apart, the file reader does:
			// it reads no command but `serve --state-dir <one word>`.
			if err != nil {
				t.Errorf("%s: %v", name, err)
			}
			continue
		}
		if err == nil || !strings.Contains(err.Error(), c.refusal) {
			t.Errorf("%s: want a refusal with %q in it, got %v", name, c.refusal, err)
		}
	}
}

// An answer that is not one is a refusal: nothing is read out of half of it.
func TestAnAnswerThatDoesNotParseIsARefusal(t *testing.T) {
	good := recorded(t, "systemd252", "as-written")
	if err := agrees(good, asInstalled(), neverTyped(t)); err != nil {
		t.Fatalf("the recording itself: %v", err)
	}
	drop := func(property string) string {
		var kept []string
		for _, line := range strings.Split(good, "\n") {
			if !strings.HasPrefix(line, property+"=") {
				kept = append(kept, line)
			}
		}
		return strings.Join(kept, "\n")
	}
	command := "ExecStart={ path=/usr/local/bin/6net ; argv[]=/usr/local/bin/6net serve --state-dir /var/lib/6net --interface ; ignore_errors=no ; start_time=[n/a] ; stop_time=[n/a] ; pid=0 ; code=(null) ; status=0/0 }"
	if !strings.Contains(good, command+"\n") {
		t.Fatalf("the recording has no such line:\n%s", good)
	}
	for name, answer := range map[string]string{
		"nothing":                         "",
		"an error on the output":          "Failed to connect to bus: No such file or directory\n",
		"a line that is no property":      good + "Warning: the unit file changed on disk\n",
		"a property that was not asked":   good + "ActiveState=active\n",
		"no LoadState":                    drop("LoadState"),
		"no FragmentPath":                 drop("FragmentPath"),
		"no Names":                        drop("Names"),
		"no DropInPaths":                  drop("DropInPaths"),
		"no ExecStart":                    drop("ExecStart"),
		"LoadState twice":                 good + "LoadState=loaded\n",
		"ExecStart twice":                 good + command + "\n",
		"FragmentPath twice":              good + "FragmentPath=/etc/systemd/system/" + recordedUnit + "\n",
		"NeedDaemonReload twice":          good + "NeedDaemonReload=no\n",
		"BindPaths twice":                 good + "BindPaths=\n",
		"an answer cut short":             good[:len(good)/2],
		"a command with more after it":    strings.Replace(good, command, command+" ; { path=/b }", 1),
		"a command with its words cut":    strings.Replace(good, " --interface ; ignore_errors=no", " ; ignore_errors=no", 1),
		"a command with words added":      strings.Replace(good, " --interface ; ignore_errors=no", " --interface --state-dir /b ; ignore_errors=no", 1),
		"words that spell out the fields": strings.Replace(good, " --interface ; ignore_errors=no", " --interface ; ignore_errors=no ; start_time=[n/a] ; stop_time=[n/a] ; pid=0 ; code=(null) ; status=0/0 } /b ; ignore_errors=no", 1),
		"a failure that is ignored":       strings.Replace(good, "ignore_errors=no", "ignore_errors=yes", 1),
		"another path than argv[0]":       strings.Replace(good, "path=/usr/local/bin/6net ;", "path=/bin/sh ;", 1),
	} {
		if err := agrees(answer, asInstalled(), neverTyped(t)); err == nil {
			t.Errorf("%s: taken for an answer", name)
		}
	}
	// A systemd from before a property leaves it out, and has no such
	// setting to make: that much less of an answer is still one.
	for _, property := range []string{"NeedDaemonReload", "MountImages", "ExtensionImages", "ExtensionDirectories", "LogNamespace", "DynamicUser", "PAMName", "InaccessiblePaths", "PrivateDevices", "ProtectKernelModules"} {
		if err := agrees(drop(property), asInstalled(), neverTyped(t)); err != nil {
			t.Errorf("an answer without %s: %v", property, err)
		}
	}
}

// Every setting that puts something else at a path, or changes the root all
// paths start from, is a refusal when it is set to anything at all,
// whichever of them it is. They are written out here and not read from
// mountProperties: one that is asked for and then not looked at fails here.
func TestEverySettingThatChangesWhatAPathLeadsToIsARefusal(t *testing.T) {
	good := recorded(t, "systemd252", "as-written")
	set := map[string]string{
		"BindPaths":            "/b:/var/lib/6net",
		"BindReadOnlyPaths":    "/b:/var/lib/6net",
		"RootDirectory":        "/b",
		"RootImage":            "/srv/root.raw",
		"MountImages":          "/srv/b.raw:/var/lib/6net",
		"TemporaryFileSystem":  "/var/lib/6net",
		"ExtensionImages":      "/srv/extension.raw",
		"ExtensionDirectories": "/srv/extension",
	}
	if len(mountProperties) != len(set) {
		t.Fatalf("%d settings are held to be unset, and %d are tried here", len(mountProperties), len(set))
	}
	for property, value := range set {
		unset := "\n" + property + "=\n"
		if !strings.Contains("\n"+good, unset) {
			t.Fatalf("the recording does not have %s unset", property)
		}
		answer := strings.Replace("\n"+good, unset, "\n"+property+"="+value+"\n", 1)[1:]
		err := agrees(answer, asInstalled(), neverTyped(t))
		if err == nil || !strings.Contains(err.Error(), property+"="+value) || !strings.Contains(err.Error(), "changes what a path leads to") {
			t.Errorf("%s=%s: %v", property, value, err)
		}
		// Unset, and then set on a second line.
		if err := agrees(good+property+"="+value+"\n", asInstalled(), neverTyped(t)); err == nil || !strings.Contains(err.Error(), property+"=") {
			t.Errorf("%s on a second line: %v", property, err)
		}
	}
}

// systemd 239, which RHEL 8 has, prints `[unprintable]` for three of the
// settings whether they are made or not. Each is then asked for as the bus
// has it, and only an empty list there is taken for unset.
func TestWhatSystemd239CannotPrintIsAskedForAgain(t *testing.T) {
	const (
		none      = "a(ssbt) 0\n"
		noneTmpfs = "a(ss) 0\n"
		bound     = `a(ssbt) 1 "/b" "/var/lib/6net" false 16384` + "\n"
		tmpfs     = `a(ss) 1 "/var/lib/6net" ""` + "\n"
	)
	bus := func(set map[string]string) (func(string) (string, error), *[]string) {
		var asked []string
		return func(property string) (string, error) {
			asked = append(asked, property)
			if value, ok := set[property]; ok {
				return value, nil
			}
			if property == "TemporaryFileSystem" {
				return noneTmpfs, nil
			}
			return none, nil
		}, &asked
	}

	typed, asked := bus(nil)
	if err := agrees(recorded(t, "systemd239", "as-written"), asInstalled(), typed); err != nil {
		t.Fatalf("the unit as it is written: %v", err)
	}
	if want := []string{"BindPaths", "BindReadOnlyPaths", "TemporaryFileSystem"}; !slices.Equal(*asked, want) {
		t.Fatalf("asked the bus for %v, want %v", *asked, want)
	}

	for recording, set := range map[string]map[string]string{
		"bind-paths":            {"BindPaths": bound},
		"bind-read-only-paths":  {"BindReadOnlyPaths": bound},
		"temporary-file-system": {"TemporaryFileSystem": tmpfs},
	} {
		typed, _ := bus(set)
		err := agrees(recorded(t, "systemd239", recording), asInstalled(), typed)
		if err == nil || !strings.Contains(err.Error(), "/var/lib/6net") || !strings.Contains(err.Error(), "changes what a path leads to") {
			t.Errorf("%s: %v", recording, err)
		}
	}

	// A bus that cannot be asked, or that answers something else, leaves the
	// setting unknown.
	for name, typed := range map[string]func(string) (string, error){
		"busctl is not there":    func(string) (string, error) { return "", errors.New("exec: busctl: not found") },
		"an error and an answer": func(string) (string, error) { return none, errors.New("exit status 1") },
		"nothing printed":        func(string) (string, error) { return "", nil },
		"not a list":             func(string) (string, error) { return "s \"\"\n", nil },
		"a list with no count":   func(string) (string, error) { return "a(ssbt)\n", nil },
		"more after the count":   func(string) (string, error) { return "a(ssbt) 0 0\n", nil },
	} {
		if err := agrees(recorded(t, "systemd239", "as-written"), asInstalled(), typed); err == nil {
			t.Errorf("%s: taken for unset", name)
		}
	}

	// The settings that give the daemon places of its own, as 239 has and
	// prints them. It has no LogNamespace, and a unit that sets one is a unit
	// with a line it does not know; and it does not print a path with a
	// space in it, so what such a list hides cannot be told.
	typed, _ = bus(nil)
	for recording, row := range map[string]struct {
		refusal string
		with    func(*loaded)
	}{
		"state-in-tmp":                     {"PrivateTmp=yes", on("/tmp/6net")},
		"protect-home-yes":                 {"ProtectHome=yes", on("/home/kay/6net")},
		"protect-home-tmpfs":               {"ProtectHome=tmpfs", on("/home/kay/6net")},
		"private-devices":                  {"PrivateDevices=yes", on("/dev/shm/6net")},
		"protect-kernel-modules":           {"ProtectKernelModules=yes", on("/usr/lib/modules/6net")},
		"inaccessible-directory":           {"which hides /var/lib/6net", nil},
		"inaccessible-parent":              {"which hides /var/lib from", nil},
		"inaccessible-with-a-space":        {"what that hides cannot be told", nil},
		"dynamic-user":                     {"DynamicUser=yes", nil},
		"pam-name":                         {"PAMName=login", nil},
		"log-namespace":                    {"", on("/run/systemd/journal/6net")},
		"state-in-tmp-no-private-tmp":      {"", on("/tmp/6net")},
		"state-in-tmpfoo":                  {"", on("/tmpfoo/6net")},
		"state-in-home":                    {"", on("/home/kay/6net")},
		"protect-home-read-only":           {"", on("/home/kay/6net")},
		"protect-home-yes-state-elsewhere": {"", nil},
		"inaccessible-elsewhere":           {"", nil},
	} {
		want := asInstalled()
		if row.with != nil {
			row.with(&want)
		}
		err := agrees(recorded(t, "systemd239", recording), want, typed)
		switch {
		case row.refusal == "" && err != nil:
			t.Errorf("%s: refused: %v", recording, err)
		case row.refusal != "" && (err == nil || !strings.Contains(err.Error(), row.refusal)):
			t.Errorf("%s: want a refusal with %q in it, got %v", recording, row.refusal, err)
		}
	}
	// Every recording from 239 is held to something in this test.
	if files, _ := filepath.Glob("testdata/systemd239/*.show"); len(files) != 27 {
		t.Errorf("%d recordings from systemd 239, and this test knows 27", len(files))
	}

	// The rest is held to the file as on any systemd.
	for recording, refusal := range map[string]string{
		"not-installed":                `LoadState is "not-found"`,
		"unit-only-in-run":             "runs the unit from /run/systemd/system/" + recordedUnit,
		"running-changed-since-loaded": "systemctl daemon-reload",
	} {
		if err := agrees(recorded(t, "systemd239", recording), asInstalled(), typed); err == nil || !strings.Contains(err.Error(), refusal) {
			t.Errorf("%s: want %q, got %v", recording, refusal, err)
		}
	}
	for recording, with := range map[string]func(*loaded){
		"running":            func(*loaded) {},
		"dollar-and-percent": on("/var/lib/$HOME/%h"),
		"dropin-harmless": func(l *loaded) {
			l.dropIns = []string{"/etc/systemd/system/" + recordedUnit + ".d/limits.conf"}
		},
	} {
		want := asInstalled()
		with(&want)
		if err := agrees(recorded(t, "systemd239", recording), want, typed); err != nil {
			t.Errorf("%s: %v", recording, err)
		}
	}
}

func TestTheObjectAUnitIsAtOnTheBus(t *testing.T) {
	for unit, want := range map[string]string{
		"6net-connector.service":      "/org/freedesktop/systemd1/unit/_36net_2dconnector_2eservice",
		"gentility-connector.service": "/org/freedesktop/systemd1/unit/gentility_2dconnector_2eservice",
		"a1_b.service":                "/org/freedesktop/systemd1/unit/a1_5fb_2eservice",
	} {
		if got := unitObjectPath(unit); got != want {
			t.Errorf("unitObjectPath(%q) = %s, want %s", unit, got, want)
		}
	}
}

// When systemd cannot be asked, or what it says does not fit the file, the
// unit's directory is not known, and the error names the unit file.
func TestUnitStateDirIsNotReadFromAUnitSystemdDoesNotAnswerFor(t *testing.T) {
	answerOf := func(recording string) func(string, []string) (string, error) {
		return func(string, []string) (string, error) { return recorded(t, "systemd252", recording), nil }
	}
	for name, c := range map[string]struct {
		show    func(unit string, properties []string) (string, error)
		refusal string
	}{
		"systemctl is not there": {func(string, []string) (string, error) {
			return "", errors.New(`exec: "systemctl": executable file not found in $PATH`)
		}, "systemd could not be asked"},
		"systemctl does not answer":   {func(string, []string) (string, error) { return "", errors.New("`systemctl show` did not answer in 5s") }, "did not answer"},
		"an answer that is not one":   {func(string, []string) (string, error) { return "Failed to connect to bus\n", nil }, "no property that was asked for"},
		"a unit loaded from /run":     {answerOf("unit-only-in-run"), "runs the unit from /run/systemd/system/"},
		"nothing loaded by that name": {answerOf("not-installed"), "not-found"},
	} {
		o := Options{GOOS: "linux", Root: t.TempDir(), StateDir: "/var/lib/6net", Interface: true, BinaryPath: "/usr/local/bin/6net"}
		unitPath := installUnit(t, o)
		startedBySystemd(t, o.Root)
		o.Show = c.show
		for what, read := range map[string]func() (any, error){
			"UnitStateDir": func() (any, error) { return UnitStateDir(o) },
			"RunsStateDir": func() (any, error) { return RunsStateDir(o) },
		} {
			got, err := read()
			if err == nil || !strings.Contains(err.Error(), unitPath) || !strings.Contains(err.Error(), c.refusal) {
				t.Errorf("%s, %s: %v, %v", name, what, got, err)
			}
		}
	}

	// systemd is asked for the unit by its name: first for the properties
	// that are compared with the file, and then for whether it is running.
	o := Options{GOOS: "linux", Root: t.TempDir(), StateDir: "/var/lib/6net", Interface: true, BinaryPath: "/usr/local/bin/6net"}
	installUnit(t, o)
	var askedUnits []string
	var askedProperties [][]string
	loaded := systemdtest.AsWritten(o.Root)
	o.Show = func(unit string, properties []string) (string, error) {
		askedUnits, askedProperties = append(askedUnits, unit), append(askedProperties, properties)
		return loaded(unit, properties)
	}
	if got, err := UnitStateDir(o); err != nil || got != "/var/lib/6net" {
		t.Fatalf("UnitStateDir = %q, %v", got, err)
	}
	want := [][]string{
		{"LoadState", "FragmentPath", "Names", "DropInPaths", "NeedDaemonReload", "ExecStart", "BindPaths", "BindReadOnlyPaths", "RootDirectory", "RootImage", "MountImages", "TemporaryFileSystem", "ExtensionImages", "ExtensionDirectories", "DynamicUser", "PAMName", "InaccessiblePaths", "PrivateTmp", "ProtectHome", "PrivateDevices", "ProtectKernelModules", "LogNamespace"},
		{"ActiveState", "MainPID", "Job"},
	}
	if !slices.Equal(askedUnits, []string{recordedUnit, recordedUnit}) || !slices.EqualFunc(askedProperties, want, slices.Equal[[]string]) {
		t.Fatalf("asked about %v for %v, want %s twice for %v", askedUnits, askedProperties, recordedUnit, want)
	}

	// launchd is asked nothing.
	d := Options{GOOS: "darwin", Root: t.TempDir(), StateDir: "/var/lib/6net", Interface: true, BinaryPath: "/usr/local/bin/6net"}
	installUnit(t, d)
	d.Show = func(string, []string) (string, error) {
		t.Error("systemd was asked about a launchd service")
		return "", errors.New("not asked")
	}
	if got, err := UnitStateDir(d); err != nil || got != "/var/lib/6net" {
		t.Fatalf("darwin: UnitStateDir = %q, %v", got, err)
	}
}

// A unit file that is a link is one systemd also knows by the name of the
// file it leads to, with that name's drop-ins, or one it has linked in from
// outside its directories. systemd 252 answers for the second kind exactly
// as for a file (testdata/systemd252/unit-is-a-link.show), so the file reader
// is what refuses it.
func TestUnitStateDirRefusesAUnitThatIsALink(t *testing.T) {
	for name, target := range map[string]func(root string) string{
		"to a unit beside it":      func(root string) string { return "real.service" },
		"to a file somewhere else": func(root string) string { return filepath.Join(root, "opt/real.service") },
	} {
		o := Options{GOOS: "linux", Root: t.TempDir(), StateDir: "/var/lib/6net", Interface: true, BinaryPath: "/usr/local/bin/6net"}
		unitPath := installUnit(t, o)
		to := target(o.Root)
		real := to
		if !filepath.IsAbs(real) {
			real = filepath.Join(filepath.Dir(unitPath), real)
		}
		if err := os.MkdirAll(filepath.Dir(real), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.Rename(unitPath, real); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink(to, unitPath); err != nil {
			t.Fatal(err)
		}
		got, err := RunsStateDir(asLoaded(o))
		if got || err == nil || !strings.Contains(err.Error(), unitPath) || !strings.Contains(err.Error(), "symbolic link") {
			t.Errorf("a link %s: %t, %v", name, got, err)
		}
	}
}

// A client before this one wrote the directory into the unit as it was
// given. One that is not a plain path is refused, with what to do about it,
// and `install` may then write the unit over: the daemon that unit starts
// keeps its identity by the plain path, so it is this directory's unit.
func TestAUnitThatNamesItsDirectoryByAPathThatIsNotPlainIsRefused(t *testing.T) {
	const plain = "/var/lib/6net"
	for _, goos := range []string{"linux", "darwin"} {
		for _, written := range []string{"/var/lib/6net/", "/var/lib/x/../6net", "/var/lib//6net", "/var/lib/./6net", "/var/lib/6net/."} {
			o := Options{GOOS: goos, Root: t.TempDir(), StateDir: plain, Interface: true, BinaryPath: "/usr/local/bin/6net"}
			unitPath := installUnit(t, o)
			text, err := os.ReadFile(unitPath)
			if err != nil {
				t.Fatal(err)
			}
			// As the older client's renderer wrote it: the path as given.
			older := strings.Replace(string(text), plain, written, 1)
			if older == string(text) {
				t.Fatalf("%s: the unit does not name %s:\n%s", goos, plain, text)
			}
			putUnit(t, unitPath, older)

			for what, read := range map[string]func() (any, error){
				"UnitStateDir": func() (any, error) { return UnitStateDir(asLoaded(o)) },
				"RunsStateDir": func() (any, error) { return RunsStateDir(asLoaded(o)) },
			} {
				got, err := read()
				if err == nil {
					t.Errorf("%s, %q: %s read %v", goos, written, what, got)
					continue
				}
				for _, want := range []string{unitPath, written, "6net install", "--state-dir " + plain} {
					if !strings.Contains(err.Error(), want) {
						t.Errorf("%s, %q: %s does not say %q: %v", goos, written, what, want, err)
					}
				}
			}

			if owns, err := OwnsState(o); err != nil || !owns {
				t.Errorf("%s, %q: install does not take the unit for this directory's: %t, %v", goos, written, owns, err)
			}
			other := o
			other.StateDir = "/var/lib/other"
			if owns, err := OwnsState(other); err != nil || owns {
				t.Errorf("%s, %q: install takes the unit for another directory's: %t, %v", goos, written, owns, err)
			}
		}
	}
}

// systemd looks for a unit in a dozen directories and `install` writes to
// one. A unit by the same name in any of the others, or one systemd has
// loaded from no file this could find, is a service this machine has that
// this program cannot read.
func TestAUnitWhereInstallDoesNotPutOneIsNotNoUnit(t *testing.T) {
	// Written out, and not read from unitLoadPath: a directory dropped from
	// the search fails here.
	elsewhere := []string{
		"etc/systemd/system.control",
		"run/systemd/system.control",
		"run/systemd/transient",
		"run/systemd/generator.early",
		"etc/systemd/system.attached",
		"run/systemd/system",
		"run/systemd/system.attached",
		"run/systemd/generator",
		"usr/local/lib/systemd/system",
		"usr/lib/systemd/system",
		"lib/systemd/system",
		"run/systemd/generator.late",
	}
	if len(unitLoadPath) != len(elsewhere)+1 {
		t.Fatalf("systemd's unit path is searched in %d places, and %d are tried here", len(unitLoadPath), len(elsewhere)+1)
	}
	notFound := func(unit string, properties []string) (string, error) {
		return systemdtest.Answer{Unit: unit, LoadState: "not-found"}.Show(properties), nil
	}
	const text = "[Service]\nExecStart=/usr/local/bin/6net serve --state-dir /b --interface\n"
	for _, dir := range elsewhere {
		// A whole unit there, and none where install puts one.
		o := Options{GOOS: "linux", Root: t.TempDir(), Show: notFound}
		path := filepath.Join(o.Root, dir, recordedUnit)
		putUnit(t, path, text)
		if err := NoUnitElsewhere(o); err == nil || !strings.Contains(err.Error(), path) {
			t.Errorf("a unit in /%s: %v", dir, err)
		}

		// A drop-in there, of the unit install wrote.
		o = Options{GOOS: "linux", Root: t.TempDir(), StateDir: "/var/lib/6net", Interface: true, BinaryPath: "/usr/local/bin/6net"}
		unitPath := installUnit(t, o)
		dropIn := filepath.Join(o.Root, dir, recordedUnit+".d", "override.conf")
		putUnit(t, dropIn, "[Service]\nExecStart=\nExecStart=/usr/local/bin/6net serve --state-dir /b --interface\n")
		if got, err := RunsStateDir(asLoaded(o)); got || err == nil || !strings.Contains(err.Error(), unitPath) || !strings.Contains(err.Error(), dropIn) {
			t.Errorf("a drop-in in /%s: %t, %v", dir, got, err)
		}
	}

	// No file anywhere. A machine systemd did not start has nothing loaded,
	// and nothing is asked.
	o := Options{GOOS: "linux", Root: t.TempDir()}
	o.Show = func(string, []string) (string, error) {
		t.Error("systemd was asked on a machine it did not start")
		return "", errors.New("not asked")
	}
	if err := NoUnitElsewhere(o); err != nil {
		t.Fatalf("no unit, no systemd: %v", err)
	}
	// One it did start is asked.
	if err := os.MkdirAll(filepath.Join(o.Root, "run/systemd/system"), 0o755); err != nil {
		t.Fatal(err)
	}
	// What was recorded is the answer to the first question. The second,
	// whether a service by the name runs, is answered here.
	second := func(first, running string) func(string, []string) (string, error) {
		return func(_ string, properties []string) (string, error) {
			if slices.Equal(properties, runningProperties) {
				return running, nil
			}
			return first, nil
		}
	}
	const stopped, runs = "MainPID=0\nActiveState=inactive\n", "MainPID=77\nActiveState=active\n"
	for name, c := range map[string]struct {
		show    func(string, []string) (string, error)
		refusal string
	}{
		"nothing by that name":   {notFound, ""},
		"as systemd 252 says it": {second(recorded(t, "systemd252", "not-installed"), stopped), ""},
		"as systemd 239 says it": {second(recorded(t, "systemd239", "not-installed"), stopped), ""},
		// A unit whose file was taken away, with systemd told to read its
		// units again while the daemon ran on: not found, and running.
		"not found, and running":                           {second(recorded(t, "systemd252", "not-installed"), runs), "still runs the service"},
		"not found on 239, and running":                    {second(recorded(t, "systemd239", "not-installed"), runs), "`systemctl stop " + recordedUnit + "`"},
		"not found, and between two starts":                {second(recorded(t, "systemd252", "not-installed"), "MainPID=0\nActiveState=activating\n"), "(it is activating)"},
		"not found, and failed":                            {second(recorded(t, "systemd252", "not-installed"), "MainPID=0\nActiveState=failed\n"), ""},
		"not found, and the second question has no answer": {second(recorded(t, "systemd252", "not-installed"), "Failed to connect to bus\n"), "could not be asked whether it still runs"},
		"a unit loaded from /run":                          {func(string, []string) (string, error) { return recorded(t, "systemd252", "unit-only-in-run"), nil }, "/run/systemd/system/" + recordedUnit},
		"a unit loaded from /usr/lib":                      {func(string, []string) (string, error) { return recorded(t, "systemd252", "unit-only-in-usr-lib"), nil }, "/usr/lib/systemd/system/" + recordedUnit},
		"a transient unit":                                 {func(string, []string) (string, error) { return recorded(t, "systemd252", "unit-transient"), nil }, "/run/systemd/transient/" + recordedUnit},
		"a unit with no file": {func(unit string, properties []string) (string, error) {
			return systemdtest.Answer{Unit: unit, LoadState: "loaded"}.Show(properties), nil
		}, "systemd has it loaded"},
		"systemd cannot be asked":     {func(string, []string) (string, error) { return "", errors.New("Failed to connect to bus") }, "could not be asked"},
		"an answer that is not one":   {func(string, []string) (string, error) { return "Failed to connect to bus\n", nil }, "cannot be told"},
		"an answer with no LoadState": {func(string, []string) (string, error) { return "FragmentPath=\n", nil }, "cannot be told"},
	} {
		o.Show = c.show
		err := NoUnitElsewhere(o)
		switch {
		case c.refusal == "" && err != nil:
			t.Errorf("%s: %v", name, err)
		case c.refusal != "" && (err == nil || !strings.Contains(err.Error(), c.refusal) || !strings.Contains(err.Error(), recordedUnit)):
			t.Errorf("%s: want %q, got %v", name, c.refusal, err)
		}
	}

	// launchd keeps a system daemon's plist in one place.
	d := Options{GOOS: "darwin", Root: t.TempDir()}
	putUnit(t, filepath.Join(d.Root, "run/systemd/system", recordedUnit), text)
	if err := NoUnitElsewhere(d); err != nil {
		t.Fatalf("darwin: %v", err)
	}
}

// The settings that give the daemon a place of its own are held to where the
// state directory is: a place is the directory named or one above it, by the
// names in the path and not by its letters, and the directory is where it is
// named and where its symbolic links lead.
func TestADirectoryInAPlaceTheDaemonHasToItselfIsARefusal(t *testing.T) {
	good := recorded(t, "systemd252", "as-written")
	set := func(property, value string) string {
		lines := strings.Split(good, "\n")
		for i, line := range lines {
			if strings.HasPrefix(line, property+"=") {
				lines[i] = property + "=" + value
				return strings.Join(lines, "\n")
			}
		}
		t.Fatalf("the recording has no %s", property)
		return ""
	}
	type row struct {
		answer  string
		dir     string
		found   string
		refusal string
	}
	rows := map[string]row{
		// PrivateTmp is on in the recording, as `install` writes it.
		"/tmp itself":                         {good, "/tmp", "", "PrivateTmp=yes"},
		"under /tmp":                          {good, "/tmp/a/b/6net", "", "PrivateTmp=yes"},
		"under /var/tmp":                      {good, "/var/tmp/6net", "", "PrivateTmp=yes"},
		"a name that starts as /tmp does":     {good, "/tmpfoo", "", ""},
		"a name that starts as /var/tmp does": {good, "/var/tmp.d/6net", "", ""},
		"tmp further down":                    {good, "/srv/tmp/6net", "", ""},
		"through a link into /tmp":            {good, "/data/6net", "/tmp/data/6net", "PrivateTmp=yes"},
		"through a link out of /tmp":          {good, "/tmp/link/6net", "/srv/6net", "PrivateTmp=yes"},
		"found where it is named":             {good, "/var/lib/6net", "/var/lib/6net", ""},
		"PrivateTmp off":                      {set("PrivateTmp", "no"), "/tmp/6net", "", ""},
		"PrivateTmp by a value not known":     {set("PrivateTmp", "disconnected"), "/tmp/6net", "", "PrivateTmp=disconnected"},
		"PrivateTmp twice":                    {good + "PrivateTmp=no\n", "/tmp/6net", "", "PrivateTmp=yes no"},

		"ProtectHome and /home":             {set("ProtectHome", "yes"), "/home", "", "ProtectHome=yes"},
		"ProtectHome and /root":             {set("ProtectHome", "yes"), "/root/.config/6net", "", "ProtectHome=yes"},
		"ProtectHome and /run/user":         {set("ProtectHome", "tmpfs"), "/run/user/1000/6net", "", "ProtectHome=tmpfs"},
		"ProtectHome and /run":              {set("ProtectHome", "yes"), "/run/6net", "", ""},
		"ProtectHome and /homes":            {set("ProtectHome", "yes"), "/homes/kay/6net", "", ""},
		"ProtectHome read-only":             {set("ProtectHome", "read-only"), "/home/kay/6net", "", ""},
		"ProtectHome by a value not known":  {set("ProtectHome", "strict"), "/home/kay/6net", "", "ProtectHome=strict"},
		"ProtectHome through a link":        {set("ProtectHome", "yes"), "/var/lib/6net", "/home/kay/6net", "ProtectHome=yes"},
		"PrivateDevices and /dev":           {set("PrivateDevices", "yes"), "/dev/shm/6net", "", "PrivateDevices=yes"},
		"PrivateDevices and /devices":       {set("PrivateDevices", "yes"), "/devices/6net", "", ""},
		"ProtectKernelModules and /lib":     {set("ProtectKernelModules", "yes"), "/lib/modules/6net", "", "ProtectKernelModules=yes"},
		"ProtectKernelModules and /usr/lib": {set("ProtectKernelModules", "yes"), "/usr/lib/6net", "", ""},
		"LogNamespace and the journal":      {set("LogNamespace", "x"), "/run/systemd/journal/6net", "", "LogNamespace=x"},
		"LogNamespace and /run/systemd":     {set("LogNamespace", "x"), "/run/systemd/6net", "", ""},
		"no LogNamespace":                   {good, "/run/systemd/journal/6net", "", ""},
		"DynamicUser":                       {set("DynamicUser", "yes"), "/var/lib/6net", "", "DynamicUser=yes"},
		"DynamicUser twice":                 {good + "DynamicUser=no\n", "/var/lib/6net", "", "DynamicUser=no no"},
		"PAMName":                           {set("PAMName", "sshd"), "/var/lib/6net", "", "PAMName=sshd"},
		"where credentials are mounted":     {good, "/run/credentials/6net-connector.service/6net", "", "LoadCredential"},
		"beside where credentials are":      {good, "/run/credentials.d/6net", "", ""},

		"InaccessiblePaths: the directory":       {set("InaccessiblePaths", "/var/lib/6net"), "/var/lib/6net", "", "hides /var/lib/6net"},
		"InaccessiblePaths: one above":           {set("InaccessiblePaths", "/srv /var"), "/var/lib/6net", "", "hides /var from"},
		"InaccessiblePaths: the root":            {set("InaccessiblePaths", "/"), "/var/lib/6net", "", "hides / from"},
		"InaccessiblePaths: one below":           {set("InaccessiblePaths", "/var/lib/6net/tailscale"), "/var/lib/6net", "", ""},
		"InaccessiblePaths: a longer name":       {set("InaccessiblePaths", "/var/lib/6network /var/li"), "/var/lib/6net", "", ""},
		"InaccessiblePaths: after - and +":       {set("InaccessiblePaths", "/srv -+/var/lib/6net"), "/var/lib/6net", "", "hides /var/lib/6net"},
		"InaccessiblePaths: not plain":           {set("InaccessiblePaths", "/var/lib/x/../6net/"), "/var/lib/6net", "", "hides /var/lib/6net"},
		"InaccessiblePaths: quoted":              {set("InaccessiblePaths", `"/var/lib" /srv`), "/var/lib/6net", "", "hides /var/lib from"},
		"InaccessiblePaths: quoted, with space":  {set("InaccessiblePaths", `/srv "/var/lib/6 net"`), "/var/lib/6 net", "", "hides /var/lib/6 net"},
		"InaccessiblePaths: through a link":      {set("InaccessiblePaths", "/data"), "/var/lib/6net", "/data/6net", "hides /data from"},
		"InaccessiblePaths: unprintable":         {set("InaccessiblePaths", "/srv [unprintable]"), "/var/lib/6net", "", "cannot be told"},
		"InaccessiblePaths: an escape":           {set("InaccessiblePaths", `/srv/a\x20b`), "/var/lib/6net", "", "cannot be told"},
		"InaccessiblePaths: a quote left open":   {set("InaccessiblePaths", `"/srv/a b`), "/var/lib/6net", "", "cannot be told"},
		"InaccessiblePaths: a quote in a word":   {set("InaccessiblePaths", `"/srv/a"b`), "/var/lib/6net", "", "cannot be told"},
		"InaccessiblePaths: twice":               {good + "InaccessiblePaths=\n", "/var/lib/6net", "", "InaccessiblePaths 2 times"},
		"InaccessiblePaths: elsewhere, unquoted": {set("InaccessiblePaths", "/srv /opt/x"), "/var/lib/6net", "", ""},
	}
	// leads is where each place that is a symbolic link leads, on the
	// machine of a row. systemd mounts over the place a path leads to, so a
	// directory there is the daemon's own whatever its path starts with.
	type linked struct {
		row
		leads map[string]string
	}
	ostree := map[string]string{"/home": "/var/home"}
	links := map[string]linked{
		"ProtectHome where /home is a link, as on an ostree system": {row{set("ProtectHome", "yes"), "/var/home/kay/6net", "", "gives it a /home (which leads to /var/home) of its own"}, ostree},
		"ProtectHome=tmpfs where /home is a link":                   {row{set("ProtectHome", "tmpfs"), "/var/home/kay/6net", "", "ProtectHome=tmpfs"}, ostree},
		"ProtectHome and the place /home leads to itself":           {row{set("ProtectHome", "yes"), "/var/home", "", "ProtectHome=yes"}, ostree},
		"ProtectHome off where /home is a link":                     {row{good, "/var/home/kay/6net", "", ""}, ostree},
		"ProtectHome read-only where /home is a link":               {row{set("ProtectHome", "read-only"), "/var/home/kay/6net", "", ""}, ostree},
		"ProtectHome and a name that starts as the place does":      {row{set("ProtectHome", "yes"), "/var/homes/kay/6net", "", ""}, ostree},
		"ProtectHome and what is above where /home leads":           {row{set("ProtectHome", "yes"), "/var/lib/6net", "", ""}, ostree},
		"ProtectHome by the name still, where /home is a link":      {row{set("ProtectHome", "yes"), "/home/kay/6net", "", "gives it a /home of its own"}, ostree},
		"ProtectHome where /root is the link":                       {row{set("ProtectHome", "yes"), "/var/roothome/6net", "", "/root (which leads to /var/roothome)"}, map[string]string{"/root": "/var/roothome"}},

		"PrivateTmp where /var/tmp is a link":                    {row{good, "/srv/realtmp/6net", "", "gives it a /var/tmp (which leads to /srv/realtmp) of its own"}, map[string]string{"/var/tmp": "/srv/realtmp"}},
		"PrivateTmp where /tmp is a link":                        {row{good, "/mnt/scratch/a/6net", "", "/tmp (which leads to /mnt/scratch)"}, map[string]string{"/tmp": "/mnt/scratch"}},
		"PrivateTmp off where /var/tmp is a link":                {row{set("PrivateTmp", "no"), "/srv/realtmp/6net", "", ""}, map[string]string{"/var/tmp": "/srv/realtmp"}},
		"PrivateTmp, the directory and the place both by a link": {row{good, "/data/6net", "/srv/realtmp/data/6net", "PrivateTmp=yes"}, map[string]string{"/var/tmp": "/srv/realtmp"}},
		"PrivateTmp and beside where /var/tmp leads":             {row{good, "/srv/realtmp.d/6net", "", ""}, map[string]string{"/var/tmp": "/srv/realtmp"}},

		"PrivateDevices where /dev is a link":                 {row{set("PrivateDevices", "yes"), "/srv/dev/6net", "", "/dev (which leads to /srv/dev)"}, map[string]string{"/dev": "/srv/dev"}},
		"ProtectKernelModules where /lib/modules is a link":   {row{set("ProtectKernelModules", "yes"), "/opt/modules/6net", "", "/lib/modules (which leads to /opt/modules)"}, map[string]string{"/lib/modules": "/opt/modules"}},
		"LogNamespace where the journal's place is a link":    {row{set("LogNamespace", "x"), "/srv/journal/6net", "", "/run/systemd/journal (which leads to /srv/journal)"}, map[string]string{"/run/systemd/journal": "/srv/journal"}},
		"no LogNamespace where the journal's place is a link": {row{good, "/srv/journal/6net", "", ""}, map[string]string{"/run/systemd/journal": "/srv/journal"}},
		"where credentials are mounted, through a link":       {row{good, "/srv/creds/unit/6net", "", "/run/credentials (which leads to /srv/creds) is where systemd mounts"}, map[string]string{"/run/credentials": "/srv/creds"}},

		"InaccessiblePaths: a link to above the directory":    {row{set("InaccessiblePaths", "/srv/link"), "/var/lib/6net", "", "hides /srv/link (which leads to /var/lib) from"}, map[string]string{"/srv/link": "/var/lib"}},
		"InaccessiblePaths: a link to the directory":          {row{set("InaccessiblePaths", "/opt/x /srv/link"), "/var/lib/6net", "", "hides /srv/link (which leads to /var/lib/6net) from"}, map[string]string{"/srv/link": "/var/lib/6net"}},
		"InaccessiblePaths: a link to somewhere else":         {row{set("InaccessiblePaths", "/srv/link"), "/var/lib/6net", "", ""}, map[string]string{"/srv/link": "/var/cache"}},
		"InaccessiblePaths: a link to below the directory":    {row{set("InaccessiblePaths", "/srv/link"), "/var/lib/6net", "", ""}, map[string]string{"/srv/link": "/var/lib/6net/tailscale"}},
		"InaccessiblePaths: a link, and the directory by one": {row{set("InaccessiblePaths", "/srv/link"), "/data/6net", "/var/lib/6net", "hides /srv/link (which leads to /var/lib) from"}, map[string]string{"/srv/link": "/var/lib"}},
	}
	for name, r := range rows {
		links[name] = linked{row: r}
	}
	for name, r := range links {
		want := asInstalled()
		on(r.dir)(&want)
		want.found = r.found
		want.follow = func(place string) string {
			if to, is := r.leads[place]; is {
				return to
			}
			return place
		}
		answer := strings.Replace(r.answer, "--state-dir /var/lib/6net ", "--state-dir "+r.dir+" ", 1)
		err := agrees(answer, want, neverTyped(t))
		switch {
		case r.refusal == "" && err != nil:
			t.Errorf("%s: refused: %v", name, err)
		case r.refusal != "" && (err == nil || !strings.Contains(err.Error(), r.refusal)):
			t.Errorf("%s: want a refusal with %q in it, got %v", name, r.refusal, err)
		case err != nil && strings.Contains(err.Error(), "the state directory, ") && !strings.Contains(err.Error(), "the state directory, "+r.dir):
			t.Errorf("%s: the refusal names another directory than %s: %v", name, r.dir, err)
		}
	}
}

// A place is followed on the machine itself when nothing stands in for it,
// and UnitStateDir hands the comparison the machine's own answer: with a
// link standing where a hidden path is named, a unit on the directory the
// link leads to is refused.
func TestAPlaceIsFoundThroughItsLinks(t *testing.T) {
	base, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(base, "real", "state"), 0o755); err != nil {
		t.Fatal(err)
	}
	link := filepath.Join(base, "link")
	if err := os.Symlink(filepath.Join(base, "real"), link); err != nil {
		t.Fatal(err)
	}
	dir := filepath.Join(base, "real", "state")
	if at, is := (loaded{}).under(dir, link); !is || at != filepath.Join(base, "real") {
		t.Fatalf("under(%q, %q) = %q, %t", dir, link, at, is)
	}
	if at, is := (loaded{}).under(filepath.Join(base, "other"), link); is {
		t.Fatalf("a directory beside the place is under it, at %q", at)
	}

	o := asLoaded(Options{GOOS: "linux", Root: t.TempDir(), StateDir: dir, Interface: true, BinaryPath: "/usr/local/bin/6net"})
	installUnit(t, o)
	show := o.Show
	o.Show = func(unit string, properties []string) (string, error) {
		answer, err := show(unit, properties)
		return strings.Replace(answer, "InaccessiblePaths=\n", "InaccessiblePaths="+link+"\n", 1), err
	}
	if got, err := UnitStateDir(o); err == nil || !strings.Contains(err.Error(), "hides "+link+" (which leads to "+filepath.Join(base, "real")+")") {
		t.Fatalf("UnitStateDir = %q, %v: want a refusal that says where the hidden path leads", got, err)
	}
	// And what stands in for the machine is asked in its place.
	o.Found = func(place string) string { return place }
	if got, err := UnitStateDir(o); err != nil || got != dir {
		t.Fatalf("UnitStateDir = %q, %v, with the link left unfollowed", got, err)
	}
}

// A state directory is found through the links in its path, as far as the
// path is there.
func TestAStateDirectoryIsFoundThroughItsLinks(t *testing.T) {
	base, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(base, "real", "state"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Join(base, "real"), filepath.Join(base, "link")); err != nil {
		t.Fatal(err)
	}
	for given, want := range map[string]string{
		filepath.Join(base, "real", "state"):               filepath.Join(base, "real", "state"),
		filepath.Join(base, "link", "state"):               filepath.Join(base, "real", "state"),
		filepath.Join(base, "link", "not", "there", "yet"): filepath.Join(base, "real", "not", "there", "yet"),
		filepath.Join(base, "nothing", "here"):             filepath.Join(base, "nothing", "here"),
		"/":                                                "/",
	} {
		if got := asFound(given); got != want {
			t.Errorf("asFound(%q) = %q, want %q", given, got, want)
		}
	}

	// And UnitStateDir hands the comparison both: a unit whose directory is
	// reached through a link into a place the daemon has to itself is
	// refused, where the same unit on the directory itself is read.
	o := asLoaded(Options{GOOS: "linux", Root: t.TempDir(), StateDir: filepath.Join(base, "link", "state"), Interface: true, BinaryPath: "/usr/local/bin/6net"})
	installUnit(t, o)
	if got, err := UnitStateDir(o); err != nil || got != filepath.Join(base, "link", "state") {
		t.Fatalf("UnitStateDir = %q, %v", got, err)
	}
	show := o.Show
	o.Show = func(unit string, properties []string) (string, error) {
		answer, err := show(unit, properties)
		return strings.Replace(answer, "InaccessiblePaths=\n", "InaccessiblePaths="+filepath.Join(base, "real")+"\n", 1), err
	}
	if got, err := UnitStateDir(o); err == nil || !strings.Contains(err.Error(), "once its symbolic links are followed") {
		t.Fatalf("UnitStateDir = %q, %v: want a refusal that says where the links lead", got, err)
	}
}
