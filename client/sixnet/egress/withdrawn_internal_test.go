package egress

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
		enroll.VarHeadURL:      "https://head.example",
		enroll.VarPreauthKey:   "tskey-auth-abc",
		enroll.VarEnrollmentID: "0198f0a2-0000-7000-8000-00000000000e",
		enroll.VarNonce:        "nonce-shhh",
		enroll.VarGatewayAddr:  "[fd06:6e7:0:1::1]:443",
		enroll.VarStateDir:     t.TempDir(),
		enroll.VarHostname:     "case-17",
	}
	if set {
		vars[enroll.VarLeaveWithdrawnOpen] = leave
	}
	return func(name string) (string, bool) {
		value, ok := vars[name]
		return value, ok
	}
}

// A relay and a proxy each say, once and before the node comes up, that the
// node leaves open the connections whose access is withdrawn, and name what
// set that: the variable where the program read its own environment, which
// is how a relay that inherited the variable comes to run that way, and the
// option where it was handed an Env. Where the node closes them they say
// nothing of it.
func TestARelayAndAProxySayThatTheirNodeLeavesWithdrawnConnectionsOpenAndWhatSetIt(t *testing.T) {
	const rest = " is set: a connection that is open when access to it is withdrawn is left open"
	type start struct {
		lookup func(string) (string, bool)
		env    Env
	}
	programs := map[string]func(t *testing.T, s start, log func(string, ...any)) error{
		"RunRelay": func(t *testing.T, s start, log func(string, ...any)) error {
			return RunRelay(t.Context(), RelayOptions{Env: s.env, LookupEnv: s.lookup, Log: log})
		},
		"RunProxy": func(t *testing.T, s start, log func(string, ...any)) error {
			return RunProxy(t.Context(), ProxyOptions{Env: s.env, LookupEnv: s.lookup, Log: log})
		},
	}
	for name, program := range programs {
		for _, c := range []struct {
			name  string
			start func(t *testing.T) start
			line  string
		}{
			{"the variable is 1 in the environment it reads", func(t *testing.T) start { return start{lookup: environment(t, "1", true)} },
				"OVERLAY_LEAVE_WITHDRAWN_OPEN" + rest},
			{"the variable is 0", func(t *testing.T) start { return start{lookup: environment(t, "0", true)} }, ""},
			{"the variable is empty", func(t *testing.T) start { return start{lookup: environment(t, "", true)} }, ""},
			{"the variable is not set", func(t *testing.T) start { return start{lookup: environment(t, "", false)} }, ""},
			{"an Env that was handed in has the option", func(t *testing.T) start {
				return start{env: Env{StateDir: t.TempDir(), Hostname: "box", LeaveWithdrawnOpen: true}, lookup: func(string) (string, bool) { return "", false }}
			}, "Env.LeaveWithdrawnOpen" + rest},
			{"an Env that was handed in does not", func(t *testing.T) start {
				return start{env: Env{StateDir: t.TempDir(), Hostname: "box"}, lookup: func(string) (string, bool) { return "", false }}
			}, ""},
		} {
			t.Run(name+", "+c.name, func(t *testing.T) {
				s := c.start(t)
				before, said, left := started(t, func(log func(string, ...any)) error { return program(t, s, log) })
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
				s = c.start(t)
				_, _, left = started(t, func(func(string, ...any)) error { return program(t, s, nil) })
				if !left {
					t.Fatal("with no Log the node was brought up to close them")
				}
			})
		}
	}
}
