//go:build linux

package supervise

import (
	"os"
	"os/exec"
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
// with. Where that is no longer the unit's own, the install must refuse.
// Where it still is, the install must go on, except in the rows marked as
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
		{name: "a name that starts with a dot", files: []file{{at: etc + ".a.conf", text: sets}}},
		{name: "a name that does not end in .conf", files: []file{{at: etc + "override.conf.bak", text: sets}}},
		{name: "a vendor's, masked by a link to /dev/null", files: []file{{at: etc + "override.conf", link: "/dev/null"}, {at: vendor + "override.conf", text: sets}}},
		{name: "a vendor's, masked by an empty file", files: []file{{at: etc + "override.conf", text: ""}, {at: vendor + "override.conf", text: sets}}},
		{name: "a vendor's, masked from /run", files: []file{{at: run + "override.conf", link: "/dev/null"}, {at: vendor + "override.conf", text: sets}}},
		{name: "one for a shorter name, behind the unit's own of its name", files: []file{{at: etc + "override.conf", text: harmless}, {at: prefix + "override.conf", text: sets}}},
		{name: "one for every service, behind the unit's own of its name", files: []file{{at: vendor + "override.conf", text: harmless}, {at: every + "override.conf", text: sets}}},
		{name: "a link to nothing", files: []file{{at: etc + "override.conf", link: "/nonexistent/sixnet-test"}}},
		{name: "a link to nothing, before a vendor's of its name", files: []file{{at: etc + "override.conf", link: "/nonexistent/sixnet-test"}, {at: vendor + "override.conf", text: sets}}},
		{name: "a directory by a drop-in's name", files: []file{{at: etc + "override.conf", dir: true}}},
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
			t.Logf("systemd starts the service with %q (the unit's own: %t), and the install says: %v", now, !changed, err)
			switch {
			case changed && err == nil:
				t.Errorf("systemd starts the service with\n\t%s\nand not with the unit's own\n\t%s\nand an install with an enrollment would go on", now, own)
			case !changed && err != nil && !row.may:
				t.Errorf("systemd starts the service with the unit's own command, and the install is refused: %v", err)
			}
		})
	}
}
