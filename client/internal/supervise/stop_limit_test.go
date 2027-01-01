package supervise

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/serve"
)

// What a service manager allows the daemon to stop in is longer than the
// daemon's own limits add up to, with time over, and shorter than what waits
// for that stop. A limit in the daemon that grows past it fails here.
func TestAServiceAllowsTheDaemonItsWholeStop(t *testing.T) {
	const over = 5 * time.Second
	for name, c := range map[string]struct {
		allows, waited time.Duration
	}{
		"launchd": {launchdStopSeconds * time.Second, unloadGrace},
		"systemd": {systemdStopSeconds * time.Second, finishTime},
	} {
		if c.allows < serve.StopLimit+over {
			t.Errorf("%s allows a stop %s, and the daemon may take %s: want %s over", name, c.allows, serve.StopLimit, over)
		}
		if c.allows+over > c.waited {
			t.Errorf("%s allows a stop %s, and an install waits %s for it: want %s over", name, c.allows, c.waited, over)
		}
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

// A plist as a client up to v0.3.3 wrote it has no ExitTimeOut, and is read as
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
