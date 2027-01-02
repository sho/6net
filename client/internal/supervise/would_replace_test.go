package supervise

import (
	"context"
	"errors"
	"fmt"
	"os"
	"runtime/debug"
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/state"
)

// wouldReplace is the refusal err is, as a caller takes it: by its type, and
// through whatever it has been wrapped in.
func wouldReplace(t *testing.T, err error) *WouldReplaceError {
	t.Helper()
	var would *WouldReplaceError
	if !errors.As(fmt.Errorf("install: %w", err), &would) {
		t.Fatalf("the refusal is %T (%v), want a *WouldReplaceError a caller can take with errors.As", err, err)
	}
	// The library says what it was not told to do. How a person asks for it
	// is the calling program's to say: `6net install` has no flag for it.
	if strings.Contains(err.Error(), "--") {
		t.Fatalf("the refusal names a command-line flag, which its reader may not have: %v", err)
	}
	return would
}

// `6net install` names the daemon's own directory as the place an enrollment
// comes from and hands over no environment (sixnet.Service.Install). An
// enrollment left beside an identity there, by a daemon that ended between
// writing the one and clearing the other, is then the offer that is refused.
// The refusal says so with the directory named once as both, and with when
// the enrollment runs out, which is what `6net install` tells its user to
// wait for; and once it has run out the same install is a reinstall that
// keeps the device.
func TestAnEnrollmentBesideAnIdentityInTheDaemonsOwnDirectoryIsTheSameRefusal(t *testing.T) {
	opts := options(t, "darwin")
	opts.SourceStateDir = opts.StateDir
	node := exchanged(t, opts.StateDir)
	seedEnrollment(t, opts.StateDir)
	runner := &fakeRunner{}

	err := Install(context.Background(), opts, runner)
	if err == nil {
		t.Fatal("Install on an identity with an unused enrollment beside it = nil error, want a refusal")
	}
	would := wouldReplace(t, err)
	if *would != (WouldReplaceError{StateDir: opts.StateDir, NodeID: node.NodeID, Offered: opts.StateDir, ExpiresAt: enrollment().ExpiresAt}) {
		t.Fatalf("the refusal carries %+v", *would)
	}
	if len(runner.calls) != 0 {
		t.Fatalf("a refused install ran commands: %v", runner.argv())
	}
	if _, err := os.Stat(opts.Root); !os.IsNotExist(err) {
		t.Fatalf("a refused install wrote under %s: %v", opts.Root, err)
	}
	if got, err := (&state.Store{Dir: opts.StateDir}).LoadNode(); err != nil || got != node {
		t.Fatalf("a refused install disturbed the identity: %+v (%v)", got, err)
	}
	if got := loadEnrollment(t, opts.StateDir); got != enrollment() {
		t.Fatalf("a refused install disturbed the enrollment: %+v", got)
	}

	// The enrollment has run out: it is no offer, and nothing is refused.
	save(t, opts.StateDir, expiredEnrollment())
	if err := Install(context.Background(), opts, runner); err != nil {
		t.Fatalf("Install once the enrollment has run out: %v", err)
	}
	if got, err := (&state.Store{Dir: opts.StateDir}).LoadNode(); err != nil || got != node {
		t.Fatalf("the reinstall did not keep the identity: %+v (%v)", got, err)
	}
}

// The node the refusal names is read from a file and printed on root's
// terminal: the terminal's controls are taken out. The error carries it as it
// is written.
func TestTheRefusalToReplacePrintsTheNodeSafely(t *testing.T) {
	opts, runner, node := replacing(t, "linux")
	opts.ReplaceIdentity = false
	node.NodeID = "node\x1b[2J\a_01"
	if err := (&state.Store{Dir: opts.StateDir}).SaveNode(node); err != nil {
		t.Fatal(err)
	}
	err := Install(context.Background(), opts, runner)
	if would := wouldReplace(t, err); would.NodeID != node.NodeID {
		t.Errorf("the refusal carries node %q, want %q", would.NodeID, node.NodeID)
	}
	if strings.ContainsAny(err.Error(), "\x1b\a") || !strings.Contains(err.Error(), "_01") {
		t.Errorf("the refusal carries the terminal's controls, or not the node: %q", err.Error())
	}
}

// So is the node an install discards, in the summary and in the failure of
// one that stopped after discarding it.
func TestADiscardedNodeIsPrintedSafely(t *testing.T) {
	s := staging{discard: true, node: &state.Node{NodeID: "node\x1b[2J\a_01"}}
	for _, said := range append(s.lines(Options{StateDir: "/var/lib/6net"}), s.identity()) {
		if strings.ContainsAny(said, "\x1b\a") {
			t.Errorf("%q carries the terminal's controls", said)
		}
	}
	if !strings.Contains(s.identity(), "_01") {
		t.Errorf("%q does not name the node", s.identity())
	}
}

// A refusal lets go of the person's directory, which the install opened to
// read the offer out of and would have cleared the offer through: the
// refusal of a second identity, and the refusal of an enrollment that was
// used. Finalizers are held off, so that a directory nobody closed stays
// open to be counted.
func TestARefusalToReplaceKeepsNoDirectoryOpen(t *testing.T) {
	for name, used := range map[string]bool{"a second identity": false, "a used enrollment": true} {
		t.Run(name, func(t *testing.T) { refusalKeepsNoDirectoryOpen(t, used) })
	}
}

func refusalKeepsNoDirectoryOpen(t *testing.T, used bool) {
	opts, runner := served(t, "linux")
	node := exchanged(t, opts.StateDir)
	seedEnrollment(t, opts.SourceStateDir)
	refused := func(err error) {
		t.Helper()
		if used {
			usedEnrollment(t, err)
		} else {
			wouldReplace(t, err)
		}
	}
	if used {
		if err := (&state.Store{Dir: opts.StateDir}).StartClaims(node.NodeID, state.Claim{Via: state.ViaEnrollment, EnrollmentID: enrollment().EnrollmentID}); err != nil {
			t.Fatal(err)
		}
	}
	leavesNothingOpen(t, func() { refused(Install(context.Background(), opts, runner)) })
}

// leavesNothingOpen fails where what is done over and over leaves a file open each time.
func leavesNothingOpen(t *testing.T, do func()) {
	t.Helper()
	open := func() int {
		entries, err := os.ReadDir("/dev/fd")
		if err != nil {
			t.Skipf("this machine does not list a process's open files: %v", err)
		}
		return len(entries)
	}
	defer debug.SetGCPercent(debug.SetGCPercent(-1))
	do()
	before := open()
	for range 25 {
		do()
	}
	if after := open(); after > before {
		t.Errorf("%d files are open after 25 times, and %d were before them: each time left one open", after, before)
	}
}
