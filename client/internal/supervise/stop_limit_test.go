package supervise

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/selfupdate"
	"github.com/sho/6net/client/internal/serve"
)

// What a service manager allows the daemon to stop in is longer than the
// daemon's own limits add up to, with time over. A whole stop is shorter, with
// time over, than what waits for it: an install waits for launchd to let go of
// the label, and an update waits for the restart. Under systemd a whole stop has
// the limit once for the daemon, and for each ExecStopPost twice: until it is
// told to end, and until it is killed.
func TestAServiceAllowsTheDaemonItsWholeStop(t *testing.T) {
	const over = 5 * time.Second
	holds := func(name string, allows, whole, waited time.Duration) {
		t.Helper()
		if allows < serve.StopLimit+over {
			t.Errorf("%s allows the daemon %s to stop, and it may take %s: want %s over", name, allows, serve.StopLimit, over)
		}
		if whole+over > waited {
			t.Errorf("%s: a whole stop may take %s, and is waited for %s: want %s over", name, whole, waited, over)
		}
	}
	const launchd = launchdStopSeconds * time.Second
	holds("launchd", launchd, launchd, min(unloadGrace, selfupdate.RestartTimeout))
	for _, iface := range []bool{true, false} {
		unit, err := RenderSystemd(Unit{Label: DefaultLabel, BinaryPath: "/usr/local/bin/6net", StateDir: "/var/lib/6net", LogDir: "/var/log/6net", Interface: iface})
		if err != nil {
			t.Fatal(err)
		}
		cleanups := strings.Count(unit, "\nExecStopPost=")
		if iface != (cleanups == 1) {
			t.Fatalf("interface %t: the unit has %d commands after a stop:\n%s", iface, cleanups, unit)
		}
		const systemd = systemdStopSeconds * time.Second
		holds(fmt.Sprintf("systemd, interface %t", iface), systemd, systemd*time.Duration(1+2*cleanups), selfupdate.RestartTimeout)
	}
}

// Each service file names its own limits, in the section that they are read
// from, and so none of them is the host's.
func TestAServiceFileNamesItsStopAndStartLimits(t *testing.T) {
	for _, iface := range []bool{true, false} {
		u := Unit{Label: DefaultLabel, BinaryPath: "/usr/local/bin/6net", StateDir: "/var/lib/6net", LogDir: "/var/log/6net", Interface: iface}
		unit, err := RenderSystemd(u)
		if err != nil {
			t.Fatal(err)
		}
		head, service, found := strings.Cut(unit, "[Service]\n")
		if !found {
			t.Fatalf("interface %t: no [Service] section:\n%s", iface, unit)
		}
		if !strings.Contains(head, "\nStartLimitIntervalSec=0\n") {
			t.Errorf("interface %t: [Unit] does not say that there is no start limit:\n%s", iface, unit)
		}
		if !strings.Contains(service, fmt.Sprintf("\nTimeoutStopSec=%d\n", systemdStopSeconds)) {
			t.Errorf("interface %t: [Service] does not say how long a stop may take:\n%s", iface, unit)
		}
		plist, err := RenderLaunchd(u)
		if err != nil {
			t.Fatal(err)
		}
		if strings.Count(plist, launchdStop) != 1 {
			t.Errorf("interface %t: the plist does not say once how long a stop may take:\n%s", iface, plist)
		}
	}
}

// A plist as clients before this one wrote it has no ExitTimeOut, and is read as
// this program's own. One with another limit than this client's is not.
func TestAPlistWithoutAStopLimitIsRead(t *testing.T) {
	for _, release := range []string{"v0.3.2", "v0.3.3"} {
		for _, name := range []string{"interface", "userspace"} {
			data, err := os.ReadFile(filepath.Join("testdata", "released", release, name+".plist"))
			if err != nil {
				t.Fatal(err)
			}
			text := string(data)
			if strings.Contains(text, "ExitTimeOut") {
				t.Fatalf("%s %s names an ExitTimeOut", release, name)
			}
			u, err := launchdUnit(text)
			if err != nil || u.StateDir == "" {
				t.Errorf("%s %s: the plist reads as %+v, %v", release, name, u, err)
			}
			const end = "</dict>\n</plist>\n"
			if !strings.HasSuffix(text, end) {
				t.Fatalf("%s %s does not end as expected:\n%s", release, name, text)
			}
			other := strings.TrimSuffix(text, end) + "\t<key>ExitTimeOut</key>\n\t<integer>1</integer>\n" + end
			if u, err := launchdUnit(other); err == nil {
				t.Errorf("%s %s: a plist with another stop limit reads as %+v", release, name, u)
			}
		}
	}
}
