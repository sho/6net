package join

import (
	"context"
	"errors"
	"fmt"
	"net/netip"
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/tsnode"
)

// started runs one start of a program over a stand-in for bringing the node
// up, and says what the program had said by then, what it said in all, and
// whether the node was to leave withdrawn connections open.
func started(t *testing.T, run func(log func(string, ...any)) error) (before, said []string, left bool) {
	t.Helper()
	join := joinOverlay
	t.Cleanup(func() { joinOverlay = join })
	reached := errors.New("reached the overlay")
	joinOverlay = func(_ context.Context, env enroll.Env, _ func(string, ...any), _ func(string, ...any)) (*tsnode.Node, []netip.Addr, error) {
		before = append([]string(nil), said...)
		left = env.LeaveWithdrawnOpen
		return nil, nil, reached
	}
	if err := run(func(format string, args ...any) { said = append(said, fmt.Sprintf(format, args...)) }); !errors.Is(err, reached) {
		t.Fatalf("the program ended with %v before it brought a node up", err)
	}
	return before, said, left
}

// environment is what a first start is handed, with the switch as given.
func environment(t *testing.T, leave string, set bool) func(string) (string, bool) {
	vars := map[string]string{
		VarHeadURL:      "https://head.example",
		VarPreauthKey:   "tskey-auth-abc",
		VarEnrollmentID: "0198f0a2-0000-7000-8000-00000000000e",
		VarNonce:        "nonce-shhh",
		VarGatewayAddr:  "[fd06:6e7:0:1::1]:443",
		VarStateDir:     t.TempDir(),
		VarHostname:     "case-17",
	}
	if set {
		vars[VarLeaveWithdrawnOpen] = leave
	}
	return func(name string) (string, bool) {
		value, ok := vars[name]
		return value, ok
	}
}

// Run says, once and before its node comes up, that the node leaves open the
// connections whose access is withdrawn, and names what set that: the
// variable where Run read its own environment, which is how a program that
// inherited the variable comes to run that way, and the option where it was
// handed an Env. Where the node closes them it says nothing of it.
func TestRunSaysThatItsNodeLeavesWithdrawnConnectionsOpenAndWhatSetIt(t *testing.T) {
	const rest = " is set: a connection that is open when access to it is withdrawn is left open"
	for _, c := range []struct {
		name string
		opts func(t *testing.T) Options
		line string
	}{
		{"the variable is 1 in the environment Run reads", func(t *testing.T) Options {
			return Options{LookupEnv: environment(t, "1", true)}
		}, "OVERLAY_LEAVE_WITHDRAWN_OPEN" + rest},
		{"the variable is 0", func(t *testing.T) Options { return Options{LookupEnv: environment(t, "0", true)} }, ""},
		{"the variable is empty", func(t *testing.T) Options { return Options{LookupEnv: environment(t, "", true)} }, ""},
		{"the variable is not set", func(t *testing.T) Options { return Options{LookupEnv: environment(t, "", false)} }, ""},
		{"an Env that was handed in has the option", func(t *testing.T) Options {
			return Options{Env: Env{StateDir: t.TempDir(), Hostname: "box", LeaveWithdrawnOpen: true}}
		}, "Env.LeaveWithdrawnOpen" + rest},
		{"an Env that was handed in does not", func(t *testing.T) Options {
			return Options{Env: Env{StateDir: t.TempDir(), Hostname: "box"}}
		}, ""},
	} {
		t.Run(c.name, func(t *testing.T) {
			opts := c.opts(t)
			before, said, left := started(t, func(log func(string, ...any)) error {
				opts.Log = log
				return Run(t.Context(), opts)
			})
			if left != (c.line != "") {
				t.Fatalf("the node was brought up to leave them open: %t, want %t", left, c.line != "")
			}
			var lines []string
			for _, line := range said {
				if strings.Contains(line, "is left open") {
					lines = append(lines, line)
				}
			}
			if c.line == "" {
				if len(lines) != 0 {
					t.Fatalf("said of a node that closes them: %q", lines)
				}
				return
			}
			if len(lines) != 1 || lines[0] != c.line {
				t.Fatalf("said %q, want once %q", lines, c.line)
			}
			if len(before) == 0 || before[len(before)-1] != c.line {
				t.Fatalf("not said before the node was brought up: %q by then", before)
			}

			// And with nowhere to say it, the node is started the same way.
			opts = c.opts(t)
			_, _, left = started(t, func(func(string, ...any)) error { return Run(t.Context(), opts) })
			if !left {
				t.Fatal("with no Log the node was brought up to close them")
			}
		})
	}
}
