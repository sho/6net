package main

import (
	"bytes"
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/sixnet"
)

// `6net serve` reads the one switch that leaves a connection open when access
// to it is withdrawn, as the gateway and an embedding program do. A value
// that is neither 1 nor 0 is refused before anything is asked of the machine,
// and a daemon that runs with the switch set says so as it starts.
func TestServeHonoursTheSwitchThatLeavesWithdrawnConnectionsOpen(t *testing.T) {
	asked := false
	check := func(sixnet.Service) error { asked = true; return nil }

	for _, cmd := range []string{"serve", "daemon"} {
		t.Setenv("SIXNET_STATE_DIR", t.TempDir())

		t.Setenv(enroll.VarLeaveWithdrawnOpen, "yes")
		for _, args := range [][]string{{cmd}, {cmd, "--userspace"}} {
			var out bytes.Buffer
			err := command(t.Context(), args, nil, &out, &out, check, accountDeps{})
			if err == nil || !strings.Contains(err.Error(), enroll.VarLeaveWithdrawnOpen) || !strings.Contains(err.Error(), `"yes"`) {
				t.Fatalf("%v with the switch mistyped: %v", args, err)
			}
			if code, _ := exitcodes.Of(err); code != exitcodes.Usage {
				t.Errorf("%v with the switch mistyped: exit code %d, want the usage code", args, code)
			}
			if asked || out.Len() != 0 {
				t.Fatalf("%v with the switch mistyped went on: the machine asked %t, said %q", args, asked, out.String())
			}
		}

		for value, said := range map[string]bool{"1": true, "0": false, "": false} {
			t.Setenv(enroll.VarLeaveWithdrawnOpen, value)
			var out bytes.Buffer
			err := command(t.Context(), []string{cmd, "--userspace"}, nil, &out, &out, check, accountDeps{})
			if err == nil || !strings.Contains(err.Error(), "not enrolled") {
				t.Fatalf("%s with the switch %q did not reach the device's state: %v", cmd, value, err)
			}
			line := enroll.VarLeaveWithdrawnOpen + " is set: a connection that is open when access to it is withdrawn is left open"
			if got := strings.Contains(out.String(), line); got != said {
				t.Errorf("%s with the switch %q: said it is set %t, want %t (%q)", cmd, value, got, said, out.String())
			}
		}
	}
}
