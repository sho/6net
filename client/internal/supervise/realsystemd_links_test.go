//go:build linux

package supervise

import (
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"
)

// A link in the state directory can lead the daemon somewhere else than it
// leads a command with nothing stale at all: the unit as `install` writes
// it, loaded, and the service started from it. Each row is refused, and the
// refusal says that it is the link, which one, and what clears it. A
// restart, which is what the refusal for a stale setting says to do, clears
// none of them; the file itself in place of the link clears every one.
//
// The first row is the one a walk that read every link as text got wrong:
// `self` in /proc reads as this command's process, and `cwd` as this
// command's working directory, where the daemon goes to its own. With a
// node.json where this command stands, the link led both to that file, and
// the daemon was running whatever is in its own working directory.
func TestRealSystemdSaysWhatALinkThatCannotBeComparedIs(t *testing.T) {
	unitPath := realSystemd(t)
	putProgram(t, "/usr/local/bin/6net")
	const (
		a     = "/srv/sixnet-test-cmp/6net"
		aside = "/srv/sixnet-test-cmp-aside"
		inTmp = "/tmp/sixnet-test-cmp"
	)
	for name, c := range map[string]struct {
		link, target string
		// followed is a link that is followed for both and leads them
		// apart; one that is not is a link that cannot be followed.
		followed bool
		says     []string
		// passes is a link that leads both to one thing, and no refusal.
		passes bool
	}{
		"through the first process's root, to a file everybody has": {"node.json", "/proc/1/root" + aside + "/node.json", false, nil, true},
		"through the daemon's own root, to a file everybody has":    {"node.json", "/proc/self/root" + aside + "/node.json", false, nil, true},
		"through this command's working directory in /proc":         {"node.json", "/proc/self/cwd/node.json", false, []string{"a link in /proc"}, false},
		"through a file":                         {"node.json", aside + "/file/node.json", false, []string{"not a directory"}, false},
		"a loop":                                 {"node.json", "node.json", false, []string{"too many"}, false},
		"into /tmp":                              {"node.json", inTmp + "/node.json", true, nil, false},
		"to /":                                   {"certs", "/", true, []string{`what the daemon has at "` + a + `/certs/`}, false},
		"to /var":                                {"certs", "/var", true, []string{`what the daemon has at "` + a + `/certs/`}, false},
		"through the first process's root, to /": {"certs", "/proc/1/root/", true, []string{`what the daemon has at "` + a + `/certs/`}, false},
	} {
		t.Run(name, func(t *testing.T) {
			fresh(t, a)
			fresh(t, aside)
			fresh(t, inTmp)
			for _, file := range []string{aside + "/node.json", aside + "/file", inTmp + "/node.json"} {
				write(t, file, "{}\n")
			}
			t.Chdir(aside)
			link := filepath.Join(a, c.link)
			if err := os.Symlink(c.target, link); err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() {
				stopped(t, a)
				os.Remove(unitPath)
				reload(t)
			})
			o := rendered(t, unitPath, a)
			if where, argv := started(t, a); where != a {
				t.Fatalf("the daemon was started on %q with %q (%s)", where, argv, systemdSays(t))
			}
			if c.passes {
				if got, err := UnitStateDir(o); err != nil || got != a {
					t.Fatalf("UnitStateDir = %q, %v, and the link leads the daemon where it leads everybody", got, err)
				}
				if runs, err := RunsStateDir(o); err != nil || !runs {
					t.Fatalf("RunsStateDir = %t, %v", runs, err)
				}
				return
			}
			refused := func(when string) {
				t.Helper()
				got, err := UnitStateDir(o)
				if err == nil {
					t.Fatalf("%s: UnitStateDir = %q, with a link in the directory that cannot be compared", when, got)
				}
				t.Logf("%s, refused: %v", when, err)
				pieces := append([]string{strconv.Quote(link), "has a link in it", "in place of the link", "`systemctl stop 6net-connector`"}, c.says...)
				if c.followed {
					pieces = append(pieces, "to something else than it leads this command", "PrivateTmp", "A restart changes none of that", "If the unit was changed and loaded")
				} else {
					pieces = append(pieces, "cannot be followed as that process follows it", "A restart does not change that")
					if strings.Contains(err.Error(), "systemctl restart") {
						t.Errorf("%s: the refusal says to restart, which does not clear it:\n%v", when, err)
					}
				}
				for _, piece := range pieces {
					if !strings.Contains(err.Error(), piece) {
						t.Errorf("%s: the refusal has no %q:\n%v", when, piece, err)
					}
				}
				if runs, err := RunsStateDir(o); runs || err == nil {
					t.Fatalf("%s: RunsStateDir = %t, %v", when, runs, err)
				}
				if state := is(t, "active"); state != "active" {
					t.Fatalf("%s: the service is %s", when, state)
				}
			}
			refused("with nothing stale")

			// A restart does not clear it.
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
			refused("after a restart")

			// The thing itself in place of the link does, with the service
			// running on.
			if err := os.Remove(link); err != nil {
				t.Fatal(err)
			}
			if c.link == "node.json" {
				write(t, link, "{}\n")
			} else if err := os.Mkdir(link, 0o700); err != nil {
				t.Fatal(err)
			}
			if got, err := UnitStateDir(o); err != nil || got != a {
				t.Fatalf("with the thing itself in place of the link, UnitStateDir = %q, %v (%s)", got, err, systemdSays(t))
			}
			if runs, err := RunsStateDir(o); err != nil || !runs {
				t.Fatalf("RunsStateDir = %t, %v", runs, err)
			}
		})
	}
}
