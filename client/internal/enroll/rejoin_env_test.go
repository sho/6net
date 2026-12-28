package enroll

import (
	"context"
	"errors"
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
)

// rejoinEnvironment is environment() with its state directory a real one,
// holding a node.json when enrolled says so.
func rejoinEnvironment(t *testing.T, enrolled bool) map[string]string {
	t.Helper()

	vars := environment()
	vars[VarStateDir] = t.TempDir()
	if enrolled {
		store := &state.Store{Dir: vars[VarStateDir]}
		if err := store.SaveNode(state.Node{NodeID: "node-1", NodeCredential: "test-node-secret"}); err != nil {
			t.Fatal(err)
		}
	}
	return vars
}

// A first start has no node.json, so it needs all three one-shot variables,
// exactly as ReadEnv does.
func TestEnvOrRejoinWantsTheOneShotThreeOnAFirstStart(t *testing.T) {
	for _, name := range []string{VarPreauthKey, VarEnrollmentID, VarNonce} {
		vars := rejoinEnvironment(t, false)
		delete(vars, name)

		_, err := ReadEnvOrRejoin(lookupIn(vars))
		if err == nil {
			t.Fatalf("a first start with no %s was accepted", name)
		}
		if !strings.Contains(err.Error(), name) {
			t.Fatalf("the refusal for a missing %s does not name it: %v", name, err)
		}
		if code, fatal := exitcodes.Of(err); !fatal || code != exitcodes.Usage {
			t.Fatalf("%s missing exits (%d, %v), want (%d, true)", name, code, fatal, exitcodes.Usage)
		}
	}
}

// A restart has its node.json, so it starts with none of the three.
func TestEnvOrRejoinRestartsWithNoneOfTheOneShotThree(t *testing.T) {
	vars := rejoinEnvironment(t, true)
	for _, name := range []string{VarPreauthKey, VarEnrollmentID, VarNonce} {
		delete(vars, name)
	}

	env, err := ReadEnvOrRejoin(lookupIn(vars))
	if err != nil {
		t.Fatalf("a restart from its own node.json was refused: %v", err)
	}
	if env.GatewayAddr.String() != "[fd06:6e7:0:1::1]:443" {
		t.Fatalf("GatewayAddr = %s, want the hop the environment names", env.GatewayAddr)
	}
}

// A unit that still carries the spent three ignores them once node.json is
// there. An empty auth key is what arms tsnode.Up's rejoin refusal, so a node
// the head has forgotten exits EnrollRefused instead of waiting for a login.
func TestEnvOrRejoinIgnoresTheSpentThreeOnARestart(t *testing.T) {
	env, err := ReadEnvOrRejoin(lookupIn(rejoinEnvironment(t, true)))
	if err != nil {
		t.Fatalf("ReadEnvOrRejoin: %v", err)
	}
	if env.PreauthKey != "" || env.EnrollmentID != "" || env.Nonce != "" {
		t.Fatalf("a restart read the spent one-shot variables (key set %t, enrollment %q, nonce set %t)",
			env.PreauthKey != "", env.EnrollmentID, env.Nonce != "")
	}
}

// The hop is read on a restart as on a first start: rejoining is about the
// three, not about where Gentility answers.
func TestEnvOrRejoinStillWantsTheGatewayHop(t *testing.T) {
	vars := rejoinEnvironment(t, true)
	delete(vars, VarGatewayAddr)

	if _, err := ReadEnvOrRejoin(lookupIn(vars)); err == nil || !strings.Contains(err.Error(), VarGatewayAddr) {
		t.Fatalf("a restart with no %s gave %v, want a refusal naming it", VarGatewayAddr, err)
	}
}

// A node closes a connection that is open when access to it is withdrawn
// unless its environment says, in so many words, not to. Every reader reads
// it: a first join and a rejoin, with a gateway in front or without.
func TestEveryReaderReadsWhetherToLeaveWithdrawnConnectionsOpen(t *testing.T) {
	readers := map[string]struct {
		read     func(func(string) (string, bool)) (Env, error)
		enrolled bool
	}{
		"ReadEnv":                     {ReadEnv, false},
		"ReadEnvOrRejoin, first":      {ReadEnvOrRejoin, false},
		"ReadEnvOrRejoin, a restart":  {ReadEnvOrRejoin, true},
		"ReadJoin":                    {ReadJoin, false},
		"ReadJoinOrRejoin, first":     {ReadJoinOrRejoin, false},
		"ReadJoinOrRejoin, a restart": {ReadJoinOrRejoin, true},
	}
	for name, reader := range readers {
		for _, c := range []struct {
			set   bool
			value string
			leave bool
		}{
			{false, "", false},
			{true, "", false},
			{true, "0", false},
			{true, "1", true},
		} {
			vars := rejoinEnvironment(t, reader.enrolled)
			if c.set {
				vars[VarLeaveWithdrawnOpen] = c.value
			}
			env, err := reader.read(lookupIn(vars))
			if err != nil {
				t.Fatalf("%s, set %t to %q: %v", name, c.set, c.value, err)
			}
			if env.LeaveWithdrawnOpen != c.leave {
				t.Errorf("%s, set %t to %q: leaves them open %t, want %t", name, c.set, c.value, env.LeaveWithdrawnOpen, c.leave)
			}
		}

		// Any other word is refused, with the variable named: a node that
		// took "true" for unset would go on closing what its operator had
		// just told it to leave.
		for _, value := range []string{"true", "yes", "on", "2", " 1", "false", "no"} {
			vars := rejoinEnvironment(t, reader.enrolled)
			vars[VarLeaveWithdrawnOpen] = value
			_, err := reader.read(lookupIn(vars))
			if err == nil {
				t.Errorf("%s took %q", name, value)
				continue
			}
			if code, fatal := exitcodes.Of(err); !fatal || code != exitcodes.Usage {
				t.Errorf("%s, %q: exits (%d, %v), want (%d, true)", name, value, code, fatal, exitcodes.Usage)
			}
			if !strings.Contains(err.Error(), VarLeaveWithdrawnOpen) {
				t.Errorf("%s, %q: the refusal does not name the variable: %v", name, value, err)
			}
		}
	}
}

// What the environment says of this start is what the node is started with:
// whether its connections outlive a withdrawal, and the mode, both ways.
func TestJoinStartsTheNodeWithWhatTheEnvironmentSays(t *testing.T) {
	for _, leave := range []bool{true, false} {
		for _, iface := range []bool{true, false} {
			env := Env{HeadURL: "https://head.example", Hostname: "shipyard", StateDir: "/var/lib/x", PreauthKey: "k",
				Ephemeral: true, Interface: iface, LeaveWithdrawnOpen: leave}
			got := options(env, nil, nil)
			if got.LeaveWithdrawnOpen != leave || got.Interface != iface {
				t.Errorf("leave open %t, interface %t: the node is started with %t and %t", leave, iface, got.LeaveWithdrawnOpen, got.Interface)
			}
			if got.NoAddress != nil {
				t.Error("a join that was not asked to wait for an address starts a node that waits")
			}

			// A join that waits for an address starts the same node, and
			// one that waits.
			waits := options(env, nil, func(context.Context) bool { return false })
			if waits.LeaveWithdrawnOpen != leave || waits.Interface != iface || waits.NoAddress == nil {
				t.Errorf("leave open %t, interface %t, waiting: the node is started with %t and %t, waiting %t",
					leave, iface, waits.LeaveWithdrawnOpen, waits.Interface, waits.NoAddress != nil)
			}
			if got.ControlURL != env.HeadURL || got.Hostname != env.Hostname || got.AuthKey != "k" || !got.Ephemeral ||
				got.Dir != "/var/lib/x/"+state.TSNetDir {
				t.Errorf("the rest of the start is %+v", got)
			}
		}
	}
}

// And the join hands the engine those options, on the path that waits for an
// address as on the one that does not.
func TestJoinAndJoinOrWaitStartTheNodeWithWhatTheEnvironmentSays(t *testing.T) {
	stop := errors.New("far enough")
	var got []tsnode.Options
	real := up
	t.Cleanup(func() { up = real })
	up = func(_ context.Context, opts tsnode.Options) (*tsnode.Node, error) {
		got = append(got, opts)
		return nil, stop
	}

	for _, leave := range []bool{true, false} {
		env := Env{HeadURL: "https://head.example", Hostname: "shipyard", StateDir: "/var/lib/x", LeaveWithdrawnOpen: leave}
		got = nil
		if _, _, err := Join(t.Context(), env, nil); !errors.Is(err, stop) {
			t.Fatalf("Join = %v", err)
		}
		if _, _, err := JoinOrWait(t.Context(), env, nil, func(context.Context) bool { return false }); !errors.Is(err, stop) {
			t.Fatalf("JoinOrWait = %v", err)
		}
		if len(got) != 2 || got[0].LeaveWithdrawnOpen != leave || got[1].LeaveWithdrawnOpen != leave {
			t.Fatalf("leave open %t: the engine was started with %+v", leave, got)
		}
		if got[0].NoAddress != nil || got[1].NoAddress == nil {
			t.Errorf("Join waits for an address: %t, JoinOrWait: %t; want false and true", got[0].NoAddress != nil, got[1].NoAddress != nil)
		}
	}
}
