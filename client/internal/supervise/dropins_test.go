package supervise

import (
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
		// differ: "new" is a systemd from 240 on.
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

		// A comment inside a line that runs on: dropped by a systemd from
		// 240 on, which then joins the next line, and read as the end of
		// what runs on by one before it.
		"after a comment inside a line that runs on": {text: "[Service]\nEnvironment=A=b \\\n# a comment\nExecStart=" + command + "\n", sets: true, only: "old"},
		// And a comment that ends in a backslash: nothing to a systemd from
		// 240 on, and the start of a line that runs on to one before it.
		"after a comment that ends in a backslash": {text: "[Service]\n# a comment \\\nExecStart=" + command + "\n", sets: true, only: "new"},
	} {
		t.Run(name, func(t *testing.T) {
			if got := readsAsExecStart(tc.text); got != tc.sets {
				t.Errorf("readsAsExecStart = %t, want %t, of:\n%s", got, tc.sets, tc.text)
			}
			wantNew, wantOld := tc.sets && tc.only != "old", tc.sets && tc.only != "new"
			if got := execStartIn(tc.text, true); got != wantNew {
				t.Errorf("as a systemd from 240 on reads it: %t, want %t", got, wantNew)
			}
			if got := execStartIn(tc.text, false); got != wantOld {
				t.Errorf("as a systemd before 240 reads it: %t, want %t", got, wantOld)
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
// A refusal for a file systemd passes over (a name that starts with a dot,
// a drop-in masked by one of its name earlier on the load path, a link to
// nothing, a directory) or for the key where systemd does not read it as
// one had a person take apart a machine that was in order. And one systemd
// does read is refused wherever on the load path it is.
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
		"something that is no file": {files: []file{{at: etc + "override.conf", link: "/dev/zero"}},
			refused: etc + "override.conf", says: "cannot be read to see whether it sets ExecStart: it is neither a file nor a link to /dev/null"},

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
		"a link to nothing":                                         {files: []file{{at: etc + "override.conf", link: "/nonexistent/sixnet-test"}}},
		"a link to nothing, before a vendor's":                      {files: []file{{at: etc + "override.conf", link: "/nonexistent/sixnet-test"}, {at: vendor + "override.conf", text: sets}}},
		"a link that leads round to itself":                         {files: []file{{at: etc + "override.conf", link: "override.conf"}}},
		"a directory by a drop-in's name":                           {files: []file{{at: etc + "override.conf", dir: true}}},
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
		fails  error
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
		"one that is not there any more": {listed: []string{alias + "override.conf"},
			refusal: []string{"which is not there now", "it has not read its units since the file went", "`systemctl daemon-reload`"}},
		"a name that cannot be told from the answer": {files: []file{{at: alias + "a b.conf", text: sets}}, listed: []string{alias + "a b.conf"},
			refusal: []string{"is not there now"}},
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
					paths = append(paths, filepath.Join(opts.Root, path))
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
