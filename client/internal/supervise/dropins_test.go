package supervise

import (
	"cmp"
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/exitcodes"
)

// systemd puts lines together before it reads a key: one that ends in a
// backslash runs on into the next. The key split from its `=` that way,
//
//	ExecStart\
//	=<command>
//
// is ExecStart to systemd, and was passed by a reading that took each line
// as it stood. A file is read as conf-parser.c reads it: lines joined, the
// key counted only in [Service], and by both of the ways systemd has read a
// comment inside a line that runs on.
func TestADropInsTextIsReadAsSystemdReadsIt(t *testing.T) {
	const command = "/usr/local/bin/6net serve --state-dir /srv/elsewhere"
	for name, tc := range map[string]struct {
		text string
		sets bool
		// only names the one reading that finds ExecStart, where the two
		// differ: "new" is systemd 252 and 257, "old" is 239.
		only string
	}{
		"the key and its value":                  {text: "[Service]\nExecStart=" + command + "\n", sets: true},
		"the key split from its = by a line end": {text: "[Service]\nExecStart\\\n=" + command + "\n", sets: true},
		"the key itself split":                   {text: "[Service]\nExec\\\nStart=" + command + "\n"},
		"a value that runs on":                   {text: "[Service]\nExecStart=/usr/local/bin/6net \\\n  serve --state-dir /srv/elsewhere\n", sets: true},
		"indented, with spaces round the =":      {text: "[Service]\n \t ExecStart \t = " + command + "\n", sets: true},
		"emptied, which takes the unit's away":   {text: "[Service]\nExecStart=\n", sets: true},
		"with no line end after it":              {text: "[Service]\nExecStart=" + command, sets: true},
		"running on at the end of the file":      {text: "[Service]\nExecStart=" + command + " \\", sets: true},
		"after other keys":                       {text: "[Unit]\nDescription=x\n\n[Service]\nEnvironment=A=b\nExecStart=" + command + "\n", sets: true},

		"in [Unit]":                          {text: "[Unit]\nExecStart=" + command + "\n"},
		"in [Install]":                       {text: "[Install]\nExecStart=" + command + "\n"},
		"before any section":                 {text: "ExecStart=" + command + "\n[Service]\nEnvironment=A=b\n"},
		"in a section a service has none of": {text: "[Service]\n[X-Mine]\nExecStart=" + command + "\n"},
		"in [Service] after such a section":  {text: "[X-Mine]\nA=b\n[Service]\nExecStart=" + command + "\n", sets: true},
		"under a heading with spaces in it":  {text: "[ Service ]\nExecStart=" + command + "\n"},
		"under [service]":                    {text: "[service]\nExecStart=" + command + "\n"},
		"after a heading that does not end":  {text: "[Service]\nEnvironment=A=b\n[Unit\nExecStart=" + command + "\n"},
		"before a heading that does not end": {text: "[Service]\nExecStart=" + command + "\n[Unit\n", sets: true},

		"on the line an Environment= runs on into": {text: "[Service]\nEnvironment=A=b \\\nExecStart=" + command + "\n"},
		"after a backslash that is itself escaped": {text: "[Service]\nEnvironment=A=b\\\\\nExecStart=" + command + "\n", sets: true},
		"the key, an escaped backslash, and the =": {text: "[Service]\nExecStart\\\\\n=" + command + "\n"},

		"a comment":                   {text: "[Service]\n# ExecStart=" + command + "\n;ExecStart=" + command + "\n  # ExecStart=x\n"},
		"other keys that start so":    {text: "[Service]\nExecStartPre=/x\nExecStartPost=/x\nExecStop=/x\nExecReload=/x\n"},
		"the key in another case":     {text: "[Service]\nexecstart=" + command + "\nEXECSTART=" + command + "\n"},
		"a vertical tab before the =": {text: "[Service]\nExecStart\v=" + command + "\n"},
		"a value that names the key":  {text: "[Service]\nEnvironment=ExecStart=" + command + "\n"},
		"nothing":                     {text: ""},

		// A comment inside a line that runs on: dropped by the newer
		// systemd, which then joins the next line, and read as the end of
		// what runs on by the older.
		"after a comment inside a line that runs on": {text: "[Service]\nEnvironment=A=b \\\n# a comment\nExecStart=" + command + "\n", sets: true, only: "old"},
		// And a comment that ends in a backslash: nothing to the newer
		// systemd, and the start of a line that runs on to the older.
		"after a comment that ends in a backslash": {text: "[Service]\n# a comment \\\nExecStart=" + command + "\n", sets: true, only: "new"},
	} {
		t.Run(name, func(t *testing.T) {
			if got := readsAsExecStart(tc.text); got != tc.sets {
				t.Errorf("readsAsExecStart = %t, want %t, of:\n%s", got, tc.sets, tc.text)
			}
			wantNew, wantOld := tc.sets && tc.only != "old", tc.sets && tc.only != "new"
			if got, _ := parseDropIn(tc.text, true); got != wantNew {
				t.Errorf("as the newer systemd reads it: %t, want %t", got, wantNew)
			}
			if got, _ := parseDropIn(tc.text, false); got != wantOld {
				t.Errorf("as the older systemd reads it: %t, want %t", got, wantOld)
			}
		})
	}
}

// file is something a test puts where systemd looks for drop-ins: a file
// with text, a link, or a directory.
type file struct {
	// at is the path under the root, from a place on the load path on.
	at string
	// text is a file's; link is what a link leads to; dir is a directory.
	text string
	link string
	dir  bool
	// unreadable is a file nobody is let read.
	unreadable bool
}

func (f file) put(t *testing.T, root string) string {
	t.Helper()
	path := filepath.Join(root, f.at)
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	switch {
	case f.dir:
		if err := os.Mkdir(path, 0o755); err != nil {
			t.Fatal(err)
		}
	case f.link != "":
		if err := os.Symlink(f.link, path); err != nil {
			t.Fatal(err)
		}
	default:
		if err := os.WriteFile(path, []byte(f.text), 0o644); err != nil {
			t.Fatal(err)
		}
		if f.unreadable {
			if err := os.Chmod(path, 0); err != nil {
				t.Fatal(err)
			}
		}
	}
	return path
}

// The drop-ins an install reads are the ones systemd reads, and no others.
// A file systemd passes over (a name that starts with a dot, a drop-in masked
// by one of its name earlier on the load path) is no refusal, and nor is the
// key where systemd does not read it as one. One systemd does read is refused
// wherever on the load path it is. And a link to nothing or a directory among
// the unit's own drop-ins is refused, in words of its own: systemd reads
// nothing from it, and does not enable the unit.
func TestAnInstallReadsTheDropInsSystemdReads(t *testing.T) {
	const (
		etc      = "/etc/systemd/system/6net-connector.service.d/"
		run      = "/run/systemd/system/6net-connector.service.d/"
		vendor   = "/usr/lib/systemd/system/6net-connector.service.d/"
		prefix   = "/etc/systemd/system/6net-.service.d/"
		every    = "/etc/systemd/system/service.d/"
		sets     = "[Service]\nExecStart=\nExecStart=/usr/local/bin/6net serve --state-dir /srv/elsewhere\n"
		harmless = "[Service]\nEnvironment=A=b\n"
	)
	for name, tc := range map[string]struct {
		files []file
		// refused is the file the refusal names, and says what it says of
		// it: none is an install that goes through.
		refused, says string
		// asNobody is a row that needs an account the system refuses a
		// file to.
		asNobody bool
		// unenabled is a refusal for a drop-in systemd would not enable the
		// unit with, and says so and nothing of ExecStart.
		unenabled bool
		// remedy is what such a refusal says to do, where that is not to
		// remove the drop-in and nothing else.
		remedy string
	}{
		"the key split from its = by a line end": {files: []file{{at: etc + "override.conf", text: "[Service]\nExecStart\\\n=/usr/local/bin/6net serve --state-dir /srv/elsewhere\n"}},
			refused: etc + "override.conf", says: "sets ExecStart"},
		"a comment that ends in a backslash before it": {files: []file{{at: etc + "override.conf", text: "[Service]\n# x \\\nExecStart=/x\n"}},
			refused: etc + "override.conf", says: "sets ExecStart"},
		"a comment inside a line that runs on before it": {files: []file{{at: etc + "override.conf", text: "[Service]\nEnvironment=A=b \\\n# x\nExecStart=/x\n"}},
			refused: etc + "override.conf", says: "sets ExecStart"},
		"a second file, after one that sets nothing": {files: []file{{at: etc + "10-limits.conf", text: harmless}, {at: etc + "20-command.conf", text: sets}},
			refused: etc + "20-command.conf", says: "sets ExecStart"},
		"a vendor's, with another name than the one in /etc": {files: []file{{at: etc + "limits.conf", text: harmless}, {at: vendor + "override.conf", text: sets}},
			refused: vendor + "override.conf", says: "sets ExecStart"},
		"the first of a name, where a later one sets nothing": {files: []file{{at: etc + "override.conf", text: sets}, {at: vendor + "override.conf", text: harmless}},
			refused: etc + "override.conf", says: "sets ExecStart"},
		"a link to a file that sets it": {files: []file{{at: "/etc/elsewhere.conf", text: sets}, {at: etc + "override.conf", link: "../../../elsewhere.conf"}},
			refused: etc + "override.conf", says: "sets ExecStart"},
		"a file the account may not read": {files: []file{{at: etc + "override.conf", text: harmless, unreadable: true}},
			refused: etc + "override.conf", says: "cannot be read to see whether it sets ExecStart", asNobody: true},
		"one for a shorter name that sets it, before a vendor's for the unit": {files: []file{{at: prefix + "override.conf", text: sets}, {at: vendor + "override.conf", text: harmless}},
			refused: prefix + "override.conf", says: "sets ExecStart"},
		// systemd starts a service with one of these and does not enable it.
		"a link to nothing": {files: []file{{at: etc + "override.conf", link: "/nonexistent/sixnet-test"}},
			refused: etc + "override.conf", says: "is a link that leads nowhere", unenabled: true},
		"a link to nothing, before a vendor's": {files: []file{{at: etc + "override.conf", link: "/nonexistent/sixnet-test"}, {at: vendor + "override.conf", text: sets}},
			refused: etc + "override.conf", says: "is a link that leads nowhere", unenabled: true},
		"a vendor's link to nothing, behind one for a shorter name": {files: []file{{at: prefix + "override.conf", text: harmless}, {at: vendor + "override.conf", link: "/nonexistent/sixnet-test"}},
			refused: vendor + "override.conf", says: "is a link that leads nowhere", unenabled: true},
		"a link that leads round to itself": {files: []file{{at: etc + "override.conf", link: "override.conf"}},
			refused: etc + "override.conf", says: "is a link that leads nowhere", unenabled: true},
		"a link that leads through a file": {files: []file{{at: "/etc/a-file", text: harmless}, {at: etc + "override.conf", link: "../../../a-file/x"}},
			refused: etc + "override.conf", says: "is a link that leads nowhere", unenabled: true},
		"a directory by a drop-in's name": {files: []file{{at: etc + "override.conf", dir: true}},
			refused: etc + "override.conf", says: "is a directory", unenabled: true},
		"a link to a directory": {files: []file{{at: etc + "override.conf", link: "."}},
			refused: etc + "override.conf", says: "is a link to a directory", unenabled: true},
		"something that is no file": {files: []file{{at: etc + "override.conf", link: "/dev/zero"}},
			refused: etc + "override.conf", says: "cannot be read to see whether it sets ExecStart: it is neither a file nor a link to /dev/null"},
		"a heading that does not end": {files: []file{{at: etc + "override.conf", text: harmless + "[Unit\nDescription=x\n"}},
			refused: etc + "override.conf", says: "has a section heading that does not end, on line 3:", unenabled: true, remedy: "End the heading, or remove the drop-in, run `systemctl daemon-reload`"},
		"a heading that does not end, on the last line, which runs on": {files: []file{{at: etc + "override.conf", text: harmless + "[Unit\\"}},
			refused: etc + "override.conf", says: "has a section heading that does not end", unenabled: true, remedy: "End the heading, or remove the drop-in, run `systemctl daemon-reload`"},
		"a vendor's with one, behind one for a shorter name": {files: []file{{at: prefix + "override.conf", text: harmless}, {at: vendor + "override.conf", text: "[Unit\n"}},
			refused: vendor + "override.conf", says: "has a section heading that does not end", unenabled: true, remedy: "End the heading, or remove the drop-in, run `systemctl daemon-reload`"},

		// The two readings of a comment beside a line that runs on, each with
		// a heading that only it comes to.
		"a heading that does not end, by the newer systemd's reading": {files: []file{{at: etc + "override.conf", text: "# a comment \\\n[Unit\n" + harmless}},
			refused: etc + "override.conf", says: "has a section heading that does not end", unenabled: true, remedy: "End the heading, or remove the drop-in, run `systemctl daemon-reload`"},
		"a heading that does not end, by the older systemd's reading": {files: []file{{at: etc + "override.conf", text: "[Service]\nEnvironment=A=b \\\n# a comment\n[Unit\n"}},
			refused: etc + "override.conf", says: "has a section heading that does not end", unenabled: true, remedy: "End the heading, or remove the drop-in, run `systemctl daemon-reload`"},

		"a heading that does not end, for a shorter name":           {files: []file{{at: prefix + "override.conf", text: "[Unit\n"}}},
		"a heading that does not end, masked":                       {files: []file{{at: etc + "override.conf", text: harmless}, {at: vendor + "override.conf", text: "[Unit\n"}}},
		"a bracket that is in a value and no heading":               {files: []file{{at: etc + "override.conf", text: "[Service]\nEnvironment=A=b \\\n[Unit\n"}}},
		"a heading that does not end, in a comment":                 {files: []file{{at: etc + "override.conf", text: "# [Unit\n" + harmless}}},
		"the key in [Unit]":                                         {files: []file{{at: etc + "override.conf", text: "[Unit]\nExecStart=/x\n"}}},
		"the key in [Install]":                                      {files: []file{{at: etc + "override.conf", text: "[Install]\nExecStart=/x\n"}}},
		"the key before a section":                                  {files: []file{{at: etc + "override.conf", text: "ExecStart=/x\n[Service]\nEnvironment=A=b\n"}}},
		"the key on a line an Environment= runs on into":            {files: []file{{at: etc + "override.conf", text: "[Service]\nEnvironment=A=b \\\nExecStart=/x\n"}}},
		"a name that starts with a dot":                             {files: []file{{at: etc + ".a.conf", text: sets}}},
		"a name that does not end in .conf":                         {files: []file{{at: etc + "override.conf.bak", text: sets}, {at: etc + "override", text: sets}}},
		"a vendor's, masked by a link to /dev/null":                 {files: []file{{at: etc + "override.conf", link: "/dev/null"}, {at: vendor + "override.conf", text: sets}}},
		"a vendor's, masked by an empty file":                       {files: []file{{at: etc + "override.conf", text: ""}, {at: vendor + "override.conf", text: sets}}},
		"a vendor's, masked from /run":                              {files: []file{{at: run + "override.conf", link: "/dev/null"}, {at: vendor + "override.conf", text: sets}}},
		"one for every service, behind the unit's own of its name":  {files: []file{{at: vendor + "override.conf", text: harmless}, {at: every + "override.conf", text: sets}}},
		"one for a shorter name, behind the unit's own of its name": {files: []file{{at: etc + "override.conf", text: harmless}, {at: prefix + "override.conf", text: sets}}},
		"one for a shorter name, before a vendor's for the unit":    {files: []file{{at: prefix + "override.conf", text: harmless}, {at: vendor + "override.conf", text: sets}}},
		"a link to nothing, for a shorter name":                     {files: []file{{at: prefix + "override.conf", link: "/nonexistent/sixnet-test"}}},
		"a link to nothing, for every service":                      {files: []file{{at: every + "override.conf", link: "/nonexistent/sixnet-test"}}},
		"a directory by a drop-in's name, for a shorter name":       {files: []file{{at: prefix + "override.conf", dir: true}}},
		"a vendor's link to nothing, masked by a file":              {files: []file{{at: etc + "override.conf", text: harmless}, {at: vendor + "override.conf", link: "/nonexistent/sixnet-test"}}},
		"a vendor's directory, masked by a link to /dev/null":       {files: []file{{at: etc + "override.conf", link: "/dev/null"}, {at: vendor + "override.conf", dir: true}}},
		"a link to nothing by a name that starts with a dot":        {files: []file{{at: etc + ".a.conf", link: "/nonexistent/sixnet-test"}}},
		"a link to /dev/null, which masks nothing":                  {files: []file{{at: etc + "override.conf", link: "/dev/null"}}},
		"a file where a drop-in directory would be":                 {files: []file{{at: "/etc/systemd/system/6net-connector.service.d", text: sets}}},
	} {
		t.Run(name, func(t *testing.T) {
			if tc.asNobody && os.Geteuid() == 0 {
				t.Skip("root reads every file")
			}
			opts, runner, node := replacing(t, "linux")
			// Stopped: nothing runs, and nothing holds the directory.
			runner.letGo()
			asked := 0
			opts.Show = saysRunning("inactive", "0", &asked)
			for _, f := range tc.files {
				f.put(t, opts.Root)
			}
			unit, before := unitText(t, opts), everything(t, opts.StateDir)

			err := Install(context.Background(), opts, runner)
			if tc.refused == "" {
				if err != nil {
					t.Fatalf("Install = %v, and systemd reads no ExecStart from these", err)
				}
				if got := loadEnrollment(t, opts.StateDir); got != mintedEnrollment() {
					t.Errorf("staged %+v, want %+v", got, mintedEnrollment())
				}
				return
			}
			if !errors.Is(err, ErrUnitDropIn) {
				t.Fatalf("Install = %v, want ErrUnitDropIn", err)
			}
			says(t, err, "its drop-in "+filepath.Join(opts.Root, tc.refused)+" "+tc.says, "Nothing was written, and nothing was stopped")
			if tc.unenabled {
				says(t, err, "`systemctl enable` refuses a unit with such a drop-in", cmp.Or(tc.remedy, "Remove the drop-in, run `systemctl daemon-reload`"))
			}
			if strings.Contains(err.Error(), "ExecStart") == tc.unenabled {
				t.Errorf("a refusal for a unit systemd would not enable says so, and only another speaks of ExecStart:\n%v", err)
			}
			if code, coded := exitcodes.Of(err); coded {
				t.Errorf("the refusal carries exit code %d, want a plain failure", code)
			}
			nothingDone(t, opts, runner, unit, before, node)
		})
	}
}

// listing has the test's systemd answer which drop-ins it has read.
func listing(opts *Options, answer func() (string, error)) {
	rest := opts.Show
	opts.Show = func(unit string, properties []string) (string, error) {
		if strings.Join(properties, ",") == "DropInPaths" {
			return answer()
		}
		return rest(unit, properties)
	}
}

// systemd reads the drop-ins of every name a unit has, and a unit gets a
// second name by a link to its file. The drop-ins under that name are not
// found by the unit's own: systemd is asked which it has read, and any the
// files did not give is read as the others are.
func TestAnInstallReadsTheDropInsSystemdSaysItReads(t *testing.T) {
	const (
		own   = "/etc/systemd/system/6net-connector.service.d/"
		alias = "/etc/systemd/system/another-name.service.d/"
		sets  = "[Service]\nExecStart=\nExecStart=/usr/local/bin/6net serve --state-dir /srv/elsewhere\n"
		none  = "[Service]\nEnvironment=A=b\n"
	)
	for name, tc := range map[string]struct {
		files []file
		// listed are what systemd says it reads, as paths under the root,
		// and raw is its answer as it stands, where that is the test.
		listed []string
		raw    *string
		// written is how systemd writes a path in its answer, where that is
		// not as the path stands.
		written func(path string) string
		fails   error
		// refusal is what the refusal says, and plain a refusal that is no
		// drop-in's: systemd did not answer.
		refusal []string
		plain   bool
	}{
		"one under another name of the unit, which sets it": {files: []file{{at: alias + "override.conf", text: sets}}, listed: []string{alias + "override.conf"},
			refusal: []string{"which systemd reads for it by another name of the unit, sets ExecStart"}},
		"one under another name, split over two lines": {files: []file{{at: alias + "override.conf", text: "[Service]\nExecStart\\\n=/x\n"}}, listed: []string{alias + "override.conf"},
			refusal: []string{"which systemd reads for it by another name of the unit, sets ExecStart"}},
		"one under another name, after the unit's own": {files: []file{{at: own + "limits.conf", text: none}, {at: alias + "override.conf", text: sets}},
			listed: []string{own + "limits.conf", alias + "override.conf"}, refusal: []string{"by another name of the unit, sets ExecStart"}},
		"one under another name that is no file": {files: []file{{at: alias + "override.conf", link: "/dev/zero"}}, listed: []string{alias + "override.conf"},
			refusal: []string{"by another name of the unit, cannot be read to see whether it sets ExecStart"}},
		"a name that cannot be told from the answer": {files: []file{{at: alias + "a b.conf", text: sets}}, listed: []string{alias + "a b.conf"},
			refusal: []string{"whose name cannot be told from its answer"}},
		"a name in quotes that do not end": {raw: ptr("DropInPaths=\"/etc/systemd/system/a.conf\n"),
			refusal: []string{"whose name cannot be told from its answer"}},
		"an escape in quotes that is none of systemd's": {raw: ptr("DropInPaths=\"/etc/systemd/system/\\q.conf\"\n"),
			refusal: []string{"whose name cannot be told from its answer"}},
		"one under another name, with a space, which sets it": {files: []file{{at: alias + "a b.conf", text: sets}}, listed: []string{alias + "a b.conf"}, written: quoted,
			refusal: []string{alias + "a b.conf, which systemd reads for it by another name of the unit, sets ExecStart"}},
		"one under another name, with a dollar, which sets it": {files: []file{{at: alias + "a$b.conf", text: sets}}, listed: []string{alias + "a$b.conf"}, written: quoted,
			refusal: []string{alias + "a$b.conf, which systemd reads for it by another name of the unit, sets ExecStart"}},
		"one under another name, with a backslash, which sets it": {files: []file{{at: alias + `a\x2db.conf`, text: sets}}, listed: []string{alias + `a\x2db.conf`}, written: quoted,
			refusal: []string{alias + `a\x2db.conf, which systemd reads for it by another name of the unit, sets ExecStart`}},
		"one with a backslash, as an older systemd writes it, which sets it": {files: []file{{at: alias + `a\x2db.conf`, text: sets}}, listed: []string{alias + `a\x2db.conf`},
			refusal: []string{alias + `a\x2db.conf, which systemd reads for it by another name of the unit, sets ExecStart`}},
		"one that is gone, before one that sets it": {files: []file{{at: alias + "b.conf", text: sets}}, listed: []string{alias + "a.conf", alias + "b.conf"},
			refusal: []string{alias + "b.conf, which systemd reads for it by another name of the unit, sets ExecStart"}},

		// systemd is told to read its units again before the service is
		// started.
		"one of the unit's own that is gone":       {listed: []string{own + "override.conf"}},
		"one under another name that is gone":      {listed: []string{alias + "override.conf"}},
		"the unit's own, in quotes, with a space":  {files: []file{{at: own + "my limits.conf", text: none}}, listed: []string{own + "my limits.conf"}, written: quoted},
		"the unit's own, in quotes, with a dollar": {files: []file{{at: own + "a$b.conf", text: none}}, listed: []string{own + "a$b.conf"}, written: quoted},
		"the unit's own, with a dollar, in none":   {files: []file{{at: own + "a$b.conf", text: none}}, listed: []string{own + "a$b.conf"}},
		"the unit's own, in quotes, with the rest": {files: []file{{at: own + "a\t\"\\`'(b)*.conf", text: none}}, listed: []string{own + "a\t\"\\`'(b)*.conf"}, written: quoted},
		"the unit's own, in quotes, one after another": {files: []file{{at: own + "a b.conf", text: none}, {at: own + "c d.conf", text: none}},
			listed: []string{own + "a b.conf", own + "c d.conf"}, written: quoted},
		"a piece that is no path": {raw: ptr("DropInPaths=override.conf\n"),
			refusal: []string{"whose name cannot be told from its answer"}},

		"one under another name, which sets nothing":     {files: []file{{at: alias + "override.conf", text: none}}, listed: []string{alias + "override.conf"}},
		"one under another name, with the key in [Unit]": {files: []file{{at: alias + "override.conf", text: "[Unit]\nExecStart=/x\n"}}, listed: []string{alias + "override.conf"}},
		"one under another name that leads nowhere":      {files: []file{{at: alias + "override.conf", link: "/nonexistent/sixnet-test"}}, listed: []string{alias + "override.conf"}},
		"one under another name that masks":              {files: []file{{at: alias + "override.conf", link: "/dev/null"}}, listed: []string{alias + "override.conf"}},
		"the unit's own, which were read":                {files: []file{{at: own + "limits.conf", text: none}}, listed: []string{own + "limits.conf"}},
		"the unit's own, with a space in its name":       {files: []file{{at: own + "my limits.conf", text: none}}, listed: []string{own + "my limits.conf"}},
		"none": {},

		"systemd cannot be asked":            {fails: errors.New("Failed to connect to bus"), plain: true, refusal: []string{"systemd could not be asked which drop-ins it reads for it", "Failed to connect to bus"}},
		"an answer that is another property": {raw: ptr("ActiveState=active\n"), plain: true, refusal: []string{"a line that is no property that was asked for"}},
		"an answer that has it twice":        {raw: ptr("DropInPaths=\nDropInPaths=\n"), plain: true, refusal: []string{"has DropInPaths 2 times"}},
		"an answer that says nothing at all": {raw: ptr(""), plain: true, refusal: []string{"a line that is no property that was asked for"}},
	} {
		t.Run(name, func(t *testing.T) {
			opts, runner, node := replacing(t, "linux")
			runner.letGo()
			asked := 0
			opts.Show = saysRunning("inactive", "0", &asked)
			for _, f := range tc.files {
				f.put(t, opts.Root)
			}
			listing(&opts, func() (string, error) {
				if tc.fails != nil {
					return "", tc.fails
				}
				if tc.raw != nil {
					return *tc.raw, nil
				}
				var paths []string
				for _, path := range tc.listed {
					path = filepath.Join(opts.Root, path)
					if tc.written != nil {
						path = tc.written(path)
					}
					paths = append(paths, path)
				}
				return "DropInPaths=" + strings.Join(paths, " ") + "\n", nil
			})
			unit, before := unitText(t, opts), everything(t, opts.StateDir)

			err := Install(context.Background(), opts, runner)
			if len(tc.refusal) == 0 {
				if err != nil {
					t.Fatalf("Install = %v, and systemd reads no ExecStart from these", err)
				}
				return
			}
			if err == nil {
				t.Fatal("Install = nil, want a refusal")
			}
			if errors.Is(err, ErrUnitDropIn) == tc.plain {
				t.Errorf("errors.Is(err, ErrUnitDropIn) = %t:\n%v", !tc.plain, err)
			}
			says(t, err, append(tc.refusal, "Nothing was written, and nothing was stopped")...)
			if code, coded := exitcodes.Of(err); coded {
				t.Errorf("the refusal carries exit code %d, want a plain failure", code)
			}
			nothingDone(t, opts, runner, unit, before, node)
		})
	}

	// Under a root that is not this machine's there is no systemd to ask
	// about the units under it, and nobody is asked.
	t.Run("nobody is asked about units under another root", func(t *testing.T) {
		opts, _ := options(t, "linux"), 0
		opts.Show = nil
		if err := opts.withDefaults().loadedDropInsSetNoExecStart("6net-connector.service", nil); err != nil {
			t.Errorf("under %s: %v", opts.Root, err)
		}
	})
}

func ptr(s string) *string { return &s }

// quoted is a path as systemd 252 and 257 write one that has a character of
// the shell's in it.
func quoted(path string) string {
	return `"` + strings.NewReplacer(`\`, `\\`, `"`, `\"`, "$", `\$`, "`", "\\`", "\t", `\t`).Replace(path) + `"`
}

// The names of a systemd's own answer, as 239, 252 and 257 gave it for files
// by these names. 239 writes a path with a space in it as `[unprintable]`,
// and that one is not here.
func TestADropInsNameIsReadBackFromHowSystemdWritesIt(t *testing.T) {
	const dir = "/etc/systemd/system/zz-one.service.d/"
	names := []string{"c(x).conf", "d$x.conf", `e\x2df.conf`, `g"h.conf`, "i'j.conf", "k`l.conf", "mé.conf", "n*o.conf", "p%q.conf"}
	for systemd, tc := range map[string]struct {
		names  []string
		answer string
	}{
		"239": {names, dir + "c(x).conf " + dir + "d$x.conf " + dir + `e\x2df.conf ` + dir + `g"h.conf ` + dir + "i'j.conf " + dir + "k`l.conf " + dir + "mé.conf " + dir + "n*o.conf " + dir + "p%q.conf"},
		"252 and 257": {append([]string{"a b.conf"}, append(names[:len(names):len(names)], "r\ttab.conf")...),
			`"` + dir + `a b.conf" "` + dir + `c(x).conf" "` + dir + `d\$x.conf" "` + dir + `e\\x2df.conf" "` + dir + `g\"h.conf" "` + dir + `i'j.conf" "` + dir + "k\\`l.conf\" " +
				dir + "mé.conf \"" + dir + `n*o.conf" ` + dir + `p%q.conf "` + dir + `r\ttab.conf"`},
	} {
		got, err := dropInPaths(tc.answer)
		if err != nil {
			t.Errorf("systemd %s: %v", systemd, err)
			continue
		}
		var want []string
		for _, name := range tc.names {
			want = append(want, dir+name)
		}
		if strings.Join(got, "\n") != strings.Join(want, "\n") {
			t.Errorf("systemd %s wrote\n\t%s\nwhich was read as\n\t%s\nwant\n\t%s", systemd, tc.answer, strings.Join(got, "\n\t"), strings.Join(want, "\n\t"))
		}
	}
}

// Every command that reads the unit holds the drop-ins systemd lists to the
// ones that were read here, by the name each file has: a newer systemd writes
// some names between quotes, and an older one does not print a name with a
// space in it.
func TestTheDropInsSystemdListsAreHeldToTheOnesThatWereRead(t *testing.T) {
	const d = "/etc/systemd/system/6net-connector.service.d/"
	for name, tc := range map[string]struct {
		listed  string
		read    []string
		refused string
	}{
		"none":                           {"", nil, ""},
		"none listed, one read":          {"", []string{d + "a.conf"}, ""},
		"two, as they are":               {d + "a.conf " + d + "b.conf", []string{d + "b.conf", d + "a.conf"}, ""},
		"one that was not read":          {d + "a.conf " + d + "b.conf", []string{d + "a.conf"}, "that was not read here: " + d + "b.conf"},
		"quoted, with a dollar":          {quoted(d + "a$b.conf"), []string{d + "a$b.conf"}, ""},
		"quoted, with a backslash":       {quoted(d + `a\x2db.conf`), []string{d + `a\x2db.conf`}, ""},
		"quoted, with a space":           {quoted(d+"a b.conf") + " " + d + "c.conf", []string{d + "a b.conf", d + "c.conf"}, ""},
		"quoted, that was not read":      {quoted(d + "a b.conf"), []string{d + "a.conf"}, "that was not read here: " + d + "a b.conf"},
		"a dollar, in none":              {d + "a$b.conf", []string{d + "a$b.conf"}, ""},
		"a backslash, in none":           {d + `a\x2db.conf`, []string{d + `a\x2db.conf`}, ""},
		"a space, by an older systemd":   {"[unprintable]", []string{d + "a b.conf"}, "does not print the name of a drop-in"},
		"quotes that do not end":         {`"` + d + "a.conf", []string{d + "a.conf"}, "whose name cannot be told from its answer"},
		"one with a control in its name": {quoted(d + "a\ab.conf"), nil, d + "a\ufffdb.conf"},
	} {
		t.Run(name, func(t *testing.T) {
			err := allRead(tc.listed, tc.read)
			if tc.refused == "" {
				if err != nil {
					t.Fatalf("allRead = %v", err)
				}
				return
			}
			says(t, err, tc.refused)
		})
	}

	// And through the reader the commands use, with a name in quotes.
	answer := strings.Replace(recorded(t, "systemd252", "as-written"), "DropInPaths=", "DropInPaths="+quoted(d+"a$b.conf"), 1)
	want := asInstalled()
	want.dropIns = []string{d + "a$b.conf"}
	if err := agrees(answer, want, neverTyped(t)); err != nil {
		t.Errorf("agrees = %v, with a drop-in that was read", err)
	}
	want.dropIns = nil
	says(t, agrees(answer, want, neverTyped(t)), "that was not read here: "+d+"a$b.conf")
}

// The line of the heading that does not end is where a person finds it in the
// file: the one it begins on, whatever is joined to it or was dropped before.
func TestTheLineOfAHeadingThatDoesNotEnd(t *testing.T) {
	for name, tc := range map[string]struct {
		text string
		line int
	}{
		"none":                                  {"[Service]\nEnvironment=A=b\n", 0},
		"an empty file":                         {"", 0},
		"the first line":                        {"[Unit\n", 1},
		"the last line, with no end":            {"[Service]\n\n[Unit", 3},
		"one that runs on":                      {"[Service]\n[Unit\\\nx\n", 2},
		"one that runs on to the end":           {"[Service]\n[Unit\\", 2},
		"after a line that runs on":             {"[Service]\nEnvironment=A=b \\\nc\n[Unit\n", 4},
		"after blanks that run on into it":      {"[Service]\n \\\n\t\\\n[Unit\n", 4},
		"the first of two":                      {"[Service\n[Unit\n", 1},
		"by the newer systemd's reading alone":  {"# a comment \\\n[Unit\n[Service]\n", 2},
		"by the older systemd's reading alone":  {"[Service]\nEnvironment=A=b \\\n# a comment\n[Unit\n", 4},
		"another in each, of which the newer's": {"# a comment \\\n[Unit\n[Service\n", 2},
		"in a value, which is none":             {"[Service]\nEnvironment=A=b \\\n[Unit\n", 0},
	} {
		t.Run(name, func(t *testing.T) {
			if got := headingUnclosed(tc.text); got != tc.line {
				t.Errorf("headingUnclosed = %d, want %d, of:\n%s", got, tc.line, tc.text)
			}
		})
	}
}

// Where systemd says the unit has changed on disk and a drop-in has a heading
// that does not end, the refusal names the file and the line: reading the
// units again is no remedy while the heading is there. Where there is none it
// is, and where systemd says nothing of the kind the unit reads.
func TestAUnitThatStaysChangedOnDiskSaysWhichHeadingToEnd(t *testing.T) {
	const own, shorter = "/etc/systemd/system/6net-connector.service.d/override.conf", "/etc/systemd/system/6net-.service.d/override.conf"
	for name, tc := range map[string]struct {
		file  file
		stale bool
		says  []string
	}{
		"one of the unit's own":  {file{at: own, text: "[Service]\nLimitNOFILE=4096\n[Unit\n"}, true, []string{"on line 3", "End the heading with `]`, or remove the drop-in, run `systemctl daemon-reload` as root, and try again"}},
		"for a shorter name":     {file{at: shorter, text: "[Unit\n"}, true, []string{"on line 1", "End the heading"}},
		"no such heading":        {file{at: own, text: "[Service]\nLimitNOFILE=4096\n"}, true, nil},
		"systemd holds it fresh": {file{at: own, text: "[Unit\n"}, false, nil},
	} {
		t.Run(name, func(t *testing.T) {
			o := Options{GOOS: "linux", Root: t.TempDir(), StateDir: "/var/lib/6net", Interface: true, BinaryPath: "/usr/local/bin/6net"}
			installUnit(t, o)
			path := tc.file.put(t, o.Root)
			o = asRunning(o, func() (string, error) { return "MainPID=0\nActiveState=inactive\n", nil }, nil)
			show := o.Show
			o.Show = func(unit string, properties []string) (string, error) {
				answer, err := show(unit, properties)
				if tc.stale {
					fresh := answer
					answer = strings.Replace(answer, "NeedDaemonReload=no\n", "NeedDaemonReload=yes\n", 1)
					if len(properties) > 2 && answer == fresh {
						t.Fatalf("the answer has no NeedDaemonReload=no in it:\n%s", answer)
					}
				}
				return answer, err
			}
			got, err := UnitStateDir(o)
			if !tc.stale {
				if err != nil || got != "/var/lib/6net" {
					t.Fatalf("UnitStateDir = %q, %v", got, err)
				}
				return
			}
			const changed = "has changed on disk since systemd loaded it. Run `systemctl daemon-reload` as root, and try again"
			if tc.says == nil {
				says(t, err, changed)
				return
			}
			says(t, err, append(tc.says, "its drop-in "+path+" has a section heading that does not end")...)
			if strings.Contains(err.Error(), changed) {
				t.Errorf("the refusal gives a reload as all there is to do:\n%v", err)
			}
		})
	}
}
