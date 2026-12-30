//go:build linux

package supervise

import (
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"testing"
)

// startsWith is the commands systemd says it starts the service with: the
// argv of each ExecStart it has for the unit, in order.
func startsWith(t *testing.T) string {
	t.Helper()
	out, err := exec.Command("systemctl", "show", "--no-pager", "-p", "ExecStart", "--", realUnit).Output()
	if err != nil {
		t.Fatalf("systemctl show: %v", err)
	}
	var commands []string
	for _, line := range strings.Split(strings.TrimSpace(string(out)), "\n") {
		if _, rest, found := strings.Cut(line, "argv[]="); found {
			argv, _, _ := strings.Cut(rest, " ; ")
			commands = append(commands, argv)
		}
	}
	return strings.Join(commands, "\n")
}

// What an install reads of a unit's drop-ins, held against what systemd
// makes of the same files: each row is put on the machine, systemd is told
// to read its units, and it is asked for the command it starts the service
// with, and to enable the unit, as an install does. Where the command is no
// longer the unit's own, or the unit is not enabled, the install must refuse.
// Where neither is so, the install must go on, except in the rows marked as
// ones where releases of systemd differ or where a file is refused because
// it cannot be read as systemd reads it.
func TestRealSystemdReadsADropInAsTheInstallDoes(t *testing.T) {
	const (
		dir      = "/run/sixnet-test-dropins/6net"
		etc      = "/etc/systemd/system/" + realUnit + ".d/"
		run      = "/run/systemd/system/" + realUnit + ".d/"
		vendor   = "/usr/lib/systemd/system/" + realUnit + ".d/"
		prefix   = "/etc/systemd/system/6net-.service.d/"
		every    = "/etc/systemd/system/service.d/"
		alias    = "/etc/systemd/system/sixnet-test-alias.service"
		aliasDir = alias + ".d/"
		sets     = "[Service]\nExecStart=\nExecStart=/usr/local/bin/6net serve --state-dir /srv/elsewhere\n"
		harmless = "[Service]\nEnvironment=A=b\n"
	)
	for _, row := range []struct {
		name  string
		files []file
		// may is a row the install may refuse though this systemd starts
		// the unit's own command: another release reads it as ExecStart,
		// or the file cannot be read as systemd reads it.
		may bool
	}{
		{name: "a drop-in that sets it", files: []file{{at: etc + "override.conf", text: sets}}},
		{name: "one that adds a command", files: []file{{at: etc + "override.conf", text: "[Service]\nExecStart=/usr/local/bin/6net serve --state-dir /srv/elsewhere\n"}}},
		{name: "one that takes the command away", files: []file{{at: etc + "override.conf", text: "[Service]\nExecStart=\n"}}},
		{name: "the key split from its = by a line end", files: []file{{at: etc + "override.conf", text: "[Service]\nExecStart=\nExecStart\\\n=/usr/local/bin/6net serve --state-dir /srv/elsewhere\n"}}},
		{name: "in /run", files: []file{{at: run + "override.conf", text: sets}}},
		{name: "a vendor's", files: []file{{at: vendor + "override.conf", text: sets}}},
		{name: "for every unit named 6net-", files: []file{{at: prefix + "override.conf", text: sets}}},
		{name: "for every service", files: []file{{at: every + "override.conf", text: sets}}, may: true},
		{name: "a second file after one that sets nothing", files: []file{{at: etc + "10-limits.conf", text: harmless}, {at: etc + "20-command.conf", text: sets}}},
		{name: "the first of a name, where a later one sets nothing", files: []file{{at: etc + "override.conf", text: sets}, {at: vendor + "override.conf", text: harmless}}},
		{name: "under another name of the unit", files: []file{{at: alias, link: "/etc/systemd/system/" + realUnit}, {at: aliasDir + "override.conf", text: sets}}},

		{name: "the key in [Unit]", files: []file{{at: etc + "override.conf", text: "[Unit]\nExecStart=\nExecStart=/x\n"}}},
		{name: "the key in [Install]", files: []file{{at: etc + "override.conf", text: "[Install]\nExecStart=\nExecStart=/x\n"}}},
		{name: "the key before any section", files: []file{{at: etc + "override.conf", text: "ExecStart=\nExecStart=/x\n[Service]\nEnvironment=A=b\n"}}},
		{name: "the key on a line an Environment= runs on into", files: []file{{at: etc + "override.conf", text: "[Service]\nEnvironment=A=b \\\nExecStart=\n"}}},
		{name: "after a heading that does not end", files: []file{{at: etc + "override.conf", text: "[Service]\nEnvironment=A=b\n[Unit\nExecStart=\n"}}},
		{name: "a heading that does not end, by the newer systemd's reading", may: true, files: []file{{at: etc + "override.conf", text: "# a comment \\\n[Unit\n[Service]\nEnvironment=A=b\n"}}},
		{name: "a heading that does not end, by the older systemd's reading", may: true, files: []file{{at: etc + "override.conf", text: "[Service]\nEnvironment=A=b \\\n# a comment\n[Unit\n"}}},
		{name: "a heading that does not end, for every unit named 6net-", files: []file{{at: prefix + "override.conf", text: "[Unit\n"}}},
		{name: "a name that starts with a dot", files: []file{{at: etc + ".a.conf", text: sets}}},
		{name: "a name that does not end in .conf", files: []file{{at: etc + "override.conf.bak", text: sets}}},
		{name: "a vendor's, masked by a link to /dev/null", files: []file{{at: etc + "override.conf", link: "/dev/null"}, {at: vendor + "override.conf", text: sets}}},
		{name: "a vendor's, masked by an empty file", files: []file{{at: etc + "override.conf", text: ""}, {at: vendor + "override.conf", text: sets}}},
		{name: "a vendor's, masked from /run", files: []file{{at: run + "override.conf", link: "/dev/null"}, {at: vendor + "override.conf", text: sets}}},
		{name: "one for a shorter name, behind the unit's own of its name", files: []file{{at: etc + "override.conf", text: harmless}, {at: prefix + "override.conf", text: sets}}},
		{name: "one for every service, behind the unit's own of its name", files: []file{{at: vendor + "override.conf", text: harmless}, {at: every + "override.conf", text: sets}}},
		{name: "a link to nothing", files: []file{{at: etc + "override.conf", link: "/nonexistent/sixnet-test"}}},
		{name: "a link to nothing, before a vendor's of its name", files: []file{{at: etc + "override.conf", link: "/nonexistent/sixnet-test"}, {at: vendor + "override.conf", text: sets}}},
		{name: "a link that leads round to itself", files: []file{{at: etc + "override.conf", link: "override.conf"}}},
		{name: "a link that leads through a file", files: []file{{at: etc + "override.conf", link: "/etc/passwd/sixnet-test"}}},
		{name: "a directory by a drop-in's name", files: []file{{at: etc + "override.conf", dir: true}}},
		{name: "a link to a directory", files: []file{{at: etc + "override.conf", link: "/srv"}}},
		{name: "a link to /dev/null", files: []file{{at: etc + "override.conf", link: "/dev/null"}}},
		{name: "a link to nothing, for every unit named 6net-", files: []file{{at: prefix + "override.conf", link: "/nonexistent/sixnet-test"}}},
		{name: "a link to nothing, for every service", files: []file{{at: every + "override.conf", link: "/nonexistent/sixnet-test"}}},
		{name: "a directory by a drop-in's name, for every unit named 6net-", files: []file{{at: prefix + "override.conf", dir: true}}},
		{name: "a link to nothing by a name that starts with a dot", files: []file{{at: etc + ".a.conf", link: "/nonexistent/sixnet-test"}}},
		{name: "a vendor's link to nothing, masked by a file", files: []file{{at: etc + "override.conf", text: harmless}, {at: vendor + "override.conf", link: "/nonexistent/sixnet-test"}}},
		{name: "a vendor's directory, masked by a link to /dev/null", files: []file{{at: etc + "override.conf", link: "/dev/null"}, {at: vendor + "override.conf", dir: true}}},
		{name: "a vendor's link to nothing, behind one for a shorter name", files: []file{{at: prefix + "override.conf", text: harmless}, {at: vendor + "override.conf", link: "/nonexistent/sixnet-test"}}},
		{name: "under another name of the unit, a link to nothing", files: []file{{at: alias, link: "/etc/systemd/system/" + realUnit}, {at: aliasDir + "override.conf", link: "/nonexistent/sixnet-test"}}},
		{name: "one for a shorter name, before a vendor's for the unit", files: []file{{at: prefix + "override.conf", text: harmless}, {at: vendor + "override.conf", text: sets}}},
		{name: "one for a shorter name that sets it, before a vendor's for the unit", files: []file{{at: prefix + "override.conf", text: sets}, {at: vendor + "override.conf", text: harmless}}},

		{name: "names with characters of the shell's", files: []file{{at: etc + "a$b.conf", text: harmless}, {at: etc + `c\x2dd.conf`, text: harmless}, {at: etc + `e"f'g.conf`, text: harmless}, {at: etc + "h`(i)*.conf", text: harmless}}},
		{name: "a name with a dollar, under another name of the unit", files: []file{{at: alias, link: "/etc/systemd/system/" + realUnit}, {at: aliasDir + "a$b.conf", text: harmless}}},
		{name: "a name with a backslash that sets it, under another name of the unit", files: []file{{at: alias, link: "/etc/systemd/system/" + realUnit}, {at: aliasDir + `a\x2db.conf`, text: sets}}},
		// systemd 239 answers `[unprintable]` for this name.
		{name: "a name with a space", files: []file{{at: etc + "a b.conf", text: harmless}}, may: true},
		{name: "under another name of the unit, setting nothing", files: []file{{at: alias, link: "/etc/systemd/system/" + realUnit}, {at: aliasDir + "override.conf", text: harmless}}},

		{name: "a comment inside a line that runs on, before it", files: []file{{at: etc + "override.conf", text: "[Service]\nEnvironment=A=b \\\n# a comment\nExecStart=\n"}}, may: true},
		{name: "a comment that ends in a backslash, before it", files: []file{{at: etc + "override.conf", text: "[Service]\n# a comment \\\nExecStart=\n"}}, may: true},
		{name: "Windows line ends, setting nothing", files: []file{{at: etc + "override.conf", text: "[Service]\r\nEnvironment=A=b\r\n"}}, may: true},
	} {
		t.Run(row.name, func(t *testing.T) {
			unitPath := realSystemd(t)
			fresh(t, dir)
			var made []string
			t.Cleanup(func() {
				// The deepest first, and only what the test made.
				sort.Sort(sort.Reverse(sort.StringSlice(made)))
				for _, path := range made {
					os.Remove(path)
				}
				os.Remove(unitPath)
				reload(t)
				exec.Command("systemctl", "reset-failed", realUnit).Run()
			})
			o := rendered(t, unitPath, dir)
			own := startsWith(t)
			if own == "" {
				t.Fatalf("systemd has no command for the unit as written")
			}
			if err := o.withDefaults().dropInsLeaveCommand(unitPath); err != nil {
				t.Fatalf("with no drop-in at all: %v", err)
			}

			for _, f := range row.files {
				if _, err := os.Lstat(f.at); err == nil {
					t.Fatalf("%s is there already", f.at)
				}
				made = append(made, f.at)
				made = append(made, absentAbove(f.at)...)
				f.put(t, "/")
			}
			reload(t)
			now := startsWith(t)
			err := o.withDefaults().dropInsLeaveCommand(unitPath)
			changed := now != own
			said, failed := exec.Command("systemctl", "enable", realUnit).CombinedOutput()
			enabled := failed == nil
			if enabled {
				exec.Command("systemctl", "disable", realUnit).Run()
			}
			t.Logf("systemd starts the service with %q (the unit's own: %t), enables it: %t %s, and the install says: %v", now, !changed, enabled, strings.TrimSpace(string(said)), err)
			switch {
			case changed && err == nil:
				t.Errorf("systemd starts the service with\n\t%s\nand not with the unit's own\n\t%s\nand an install with an enrollment would go on", now, own)
			case !enabled && err == nil:
				t.Errorf("systemd does not enable the unit (%s), and an install with an enrollment would go on", strings.TrimSpace(string(said)))
			case !changed && enabled && err != nil && !row.may:
				t.Errorf("systemd starts the service with the unit's own command, and the install is refused: %v", err)
			}
		})
	}
}

// One of the unit's own drop-ins that is a link to nothing, a directory or a
// file with a heading that does not end:
// systemd runs the service with it there and does not enable the unit. An
// install enables the unit once the service is stopped and the enrollment
// staged, so it is refused before that, with the daemon still running on its
// identity. A link to /dev/null is a drop-in as systemd has them masked, and
// the install goes through.
func TestRealSystemdInstallRefusesADropInThatIsNoFileUnderARunningService(t *testing.T) {
	for name, tc := range map[string]struct {
		file file
		says string
	}{
		"a link to nothing":   {file{link: "/nonexistent/sixnet-test"}, "is a link that leads nowhere"},
		"a directory":         {file{dir: true}, "is a directory"},
		"an unclosed heading": {file{text: "[Unit\n"}, "has a section heading that does not end"},
		"a link to /dev/null": {file{link: "/dev/null"}, ""},
	} {
		t.Run(name, func(t *testing.T) {
			m := machine(t).served(t, false)
			tc.file.at = m.unitPath + ".d/override.conf"
			tc.file.put(t, "/")
			t.Cleanup(func() { os.RemoveAll(filepath.Dir(tc.file.at)) })
			before, daemon := everything(t, m.dir), mainPID(t)

			runner := &between{}
			err := m.install(t, runner)
			if tc.says == "" {
				if err != nil {
					t.Fatalf("Install: %v", err)
				}
				m.recorded(t, "start [] "+identity, "stop [] "+identityRunOn, "start [] "+enrolmentAlone)
				return
			}
			plainFailure(t, err)
			if !errors.Is(err, ErrUnitDropIn) {
				t.Fatalf("Install = %v, want ErrUnitDropIn", err)
			}
			says(t, err, "its drop-in "+tc.file.at+" "+tc.says, "`systemctl enable` refuses a unit with such a drop-in", "Nothing was written, and nothing was stopped")
			if len(runner.lines) != 0 {
				t.Errorf("the refused install ran %q", runner.lines)
			}
			if got := mainPID(t); got != daemon {
				t.Errorf("the daemon is process %s, and was %s before the refused install", got, daemon)
			}
			if everything(t, m.dir) != before {
				t.Error("the state directory changed")
			}
			whole(t, m.dir, m.node)
		})
	}
}

// A drop-in that is gone since systemd read its units: systemd still names it
// and still has its command, and an install has systemd read its units again
// before it starts the service. It goes through, and what runs is the unit's
// own command on the directory the install was given.
func TestRealSystemdInstallGoesOnWhereADropInIsGone(t *testing.T) {
	m := machine(t).served(t, false)
	own := startsWith(t)
	dropIn := m.unitPath + ".d/override.conf"
	write(t, dropIn, "[Service]\nExecStart=\nExecStart=/usr/local/bin/6net serve --state-dir "+installTop+"/other\n")
	t.Cleanup(func() { os.RemoveAll(filepath.Dir(dropIn)) })
	reload(t)
	if out, err := exec.Command("systemctl", "stop", realUnit).CombinedOutput(); err != nil {
		t.Fatalf("systemctl stop: %v: %s", err, out)
	}
	if err := os.RemoveAll(filepath.Dir(dropIn)); err != nil {
		t.Fatal(err)
	}
	if now := startsWith(t); now == own {
		t.Fatalf("systemd starts the service with %q already: the test set up nothing", now)
	}

	if err := m.install(t, &between{}); err != nil {
		t.Fatalf("Install where a drop-in is gone: %v", err)
	}
	if now := startsWith(t); now != own {
		t.Errorf("systemd starts the service with %q, want the unit's own %q", now, own)
	}
	m.recorded(t, "start [] "+identity, "stop [] "+identityRunOn, "start [] "+enrolmentAlone)
}

// A drop-in with a heading that does not end, of the unit's own or for a
// shorter name, with systemd having read its units since. systemd 252 and 257
// go on saying the unit has changed on disk, and reading the state directory
// from the unit is then refused with the file and the line named. systemd 239
// does not, and the unit reads. With the heading ended, as the refusal says,
// it reads on every one.
func TestRealSystemdSaysWhichHeadingToEnd(t *testing.T) {
	for name, dir := range map[string]string{"the unit's own": realUnit + ".d", "for a shorter name": "6net-.service.d"} {
		t.Run(name, func(t *testing.T) {
			m := machine(t).served(t, false)
			dropIn := "/etc/systemd/system/" + dir + "/sixnet-test.conf"
			if _, err := os.Lstat(filepath.Dir(dropIn)); err == nil {
				t.Fatalf("%s is there already", filepath.Dir(dropIn))
			}
			t.Cleanup(func() { os.RemoveAll(filepath.Dir(dropIn)) })
			const text = "[Service]\nEnvironment=A=b\n"
			write(t, dropIn, text+"[Unit\n")
			reload(t)
			reload(t)
			out, err := exec.Command("systemctl", "show", "-p", "NeedDaemonReload", realUnit).Output()
			if err != nil {
				t.Fatal(err)
			}
			stale := strings.TrimSpace(string(out)) != "NeedDaemonReload=no"
			t.Logf("read again twice, systemd says %s", strings.TrimSpace(string(out)))

			got, err := UnitStateDir(m.opts)
			if stale {
				says(t, err, "its drop-in "+dropIn+" has a section heading that does not end, on line 3", "End the heading with `]`, or remove the drop-in, run `systemctl daemon-reload` as root, and try again")
				t.Logf("refused: %v", err)
			} else if err != nil || got != m.dir {
				t.Fatalf("UnitStateDir = %q, %v, and systemd says nothing has changed", got, err)
			}

			write(t, dropIn, text+"[Unit]\n")
			reload(t)
			if got, err := UnitStateDir(m.opts); err != nil || got != m.dir {
				t.Fatalf("with the heading ended, UnitStateDir = %q, %v (%s)", got, err, systemdSays(t))
			}
		})
	}
}
