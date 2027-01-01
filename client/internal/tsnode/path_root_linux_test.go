//go:build linux && interface_root

package tsnode

import (
	"context"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/sysenv"
)

// Every command the engine runs in interface mode it finds through the
// process's PATH as it is then: with the system's directories for a PATH it
// runs none from anywhere else.
//
// The start it is seen in fails, for there is no head. By then the resolver
// has been restored, the router and the resolver configurator made, and the
// router asked to come up.
func TestAFailedStartRanTheSystemsCommandsAlone(t *testing.T) {
	if os.Geteuid() != 0 || !JoinAsked {
		t.Skip("needs root, and OVERLAY_INGRESS_JOIN=1 on a machine that is thrown away")
	}
	// Each start has its own, for the engine of one that failed can run a last
	// command after it. They say that they were run, and nothing else.
	plant := func() (planted, ran string) {
		t.Helper()
		planted, ran = t.TempDir(), t.TempDir()
		for _, name := range []string{
			"iptables", "ip6tables", "ip", "modprobe", "resolvconf", "systemctl", "getenforce", "apk", "dpkg", "opkg", "find", "ping",
		} {
			script := "#!/bin/sh\n: > '" + filepath.Join(ran, name) + "'\n"
			if err := os.WriteFile(filepath.Join(planted, name), []byte(script), 0o755); err != nil {
				t.Fatal(err)
			}
		}
		return planted, ran
	}
	start := func(ran string) (names []string) {
		t.Helper()
		ctx, cancel := context.WithTimeout(t.Context(), 2*time.Second)
		defer cancel()
		node, err := Up(ctx, Options{
			ControlURL: "http://127.0.0.1:1", AuthKey: "test", Hostname: "node", Dir: t.TempDir(), Interface: true, Warnf: t.Logf,
			RanOnInterface: NoTablesHere,
		})
		if err == nil {
			node.Close()
			t.Fatal("the start did not fail")
		}
		entries, err := os.ReadDir(ran)
		if err != nil {
			t.Fatal(err)
		}
		for _, entry := range entries {
			names = append(names, entry.Name())
		}
		return names
	}

	was := os.Getenv("PATH")
	planted, ran := plant()
	t.Setenv("PATH", planted+":"+was)
	if names := start(ran); len(names) == 0 {
		t.Fatal("with the stand-ins first in PATH none was run, and the test shows nothing")
	} else {
		t.Logf("with the stand-ins first in PATH the start runs %q", names)
	}
	planted, ran = plant()
	t.Setenv("PATH", planted+":"+was)
	sysenv.FixPath()
	if names := start(ran); len(names) != 0 {
		t.Errorf("with the system's PATH the start still runs %q from elsewhere", names)
	}
}
