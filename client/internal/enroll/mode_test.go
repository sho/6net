package enroll

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/tsnode"
)

// Whether a node last ran in interface mode is what its state says, unless
// the caller already says it did and there is a node to have run. What says
// so goes with the answer.
func TestWithLastModeIsTheStoresUnlessTheCallerSaysSo(t *testing.T) {
	store := &state.Store{Dir: t.TempDir()}
	if got := WithLastMode(Env{}, store); got.RanOnInterface || got.LastMode != "this node has no identity" {
		t.Fatalf("a node with no identity: %v, %q", got.RanOnInterface, got.LastMode)
	}
	// Without an identity there is no node to have run, whoever says so: a
	// program that says it at every start is on its first join here.
	if got := WithLastMode(Env{RanOnInterface: true}, store); got.RanOnInterface || got.LastMode != "this node has no identity" {
		t.Fatalf("a caller's word for a node with no identity: %v, %q", got.RanOnInterface, got.LastMode)
	}

	identity := state.Node{NodeID: "node", NodeCredential: "credential", LastRevision: state.NoRevision}
	if err := store.SaveNode(identity); err != nil {
		t.Fatal(err)
	}
	if got := WithLastMode(Env{}, store); got.RanOnInterface || !strings.Contains(got.LastMode, "no mode.json and no status.json") {
		t.Fatalf("a node with no record of its mode: %v, %q", got.RanOnInterface, got.LastMode)
	}
	// With an identity the caller is believed, over a store that says nothing.
	if got := WithLastMode(Env{RanOnInterface: true}, store); !got.RanOnInterface || got.LastMode != "the program that runs it says so" {
		t.Fatalf("a caller's word for a node that has its identity: %v, %q", got.RanOnInterface, got.LastMode)
	}

	// A node on no kernel interface, as a nil node is.
	if err := RecordMode(store, identity, nil, t.Logf); err != nil {
		t.Fatal(err)
	}
	mode, err := store.LoadMode()
	if err != nil || mode.NodeID != "node" || mode.Interface != "" || mode.At.IsZero() {
		t.Fatalf("the record is %+v (%v), want this node's, on no interface", mode, err)
	}
	if got := WithLastMode(Env{}, store); got.RanOnInterface {
		t.Fatal("a node that came up in userspace mode last ran in interface mode")
	}

	if err := store.SaveMode(state.Mode{Interface: "6net0", NodeID: "node", At: time.Now()}); err != nil {
		t.Fatal(err)
	}
	if got := WithLastMode(Env{}, store); !got.RanOnInterface || !strings.Contains(got.LastMode, "it last came up on 6net0") {
		t.Fatalf("a node that came up on 6net0: %v, %q", got.RanOnInterface, got.LastMode)
	}
}

// A record that cannot be written is said and no more, except where a node
// up in userspace mode would leave standing a record that says interface
// mode: that start fails, since the record would speak for a later one.
func TestAUserspaceStartThatCannotReplaceAnInterfaceRecordFails(t *testing.T) {
	identity := state.Node{NodeID: "node", NodeCredential: "credential", LastRevision: state.NoRevision}
	sealed := func(t *testing.T, mode *state.Mode) *state.Store {
		store := &state.Store{Dir: t.TempDir()}
		if err := store.SaveNode(identity); err != nil {
			t.Fatal(err)
		}
		if mode != nil {
			if err := store.SaveMode(*mode); err != nil {
				t.Fatal(err)
			}
		}
		return store
	}
	// Nothing more can be written, as on a disk that is full.
	was := saveMode
	t.Cleanup(func() { saveMode = was })
	saveMode = func(*state.Store, state.Mode) error { return errors.New("no space left on device") }
	var said []string
	logf := func(format string, args ...any) { said = append(said, fmt.Sprintf(format, args...)) }

	store := sealed(t, &state.Mode{Interface: "6net0", NodeID: "node", At: time.Now()})
	err := RecordMode(store, identity, nil, logf)
	if err == nil || !strings.Contains(err.Error(), "still says it last ran in interface mode (it last came up on 6net0") || !strings.Contains(err.Error(), "no space left on device") {
		t.Fatalf("a userspace start over an interface record it cannot replace: %v, want it to fail saying so", err)
	}
	if ran, _ := store.RanOnInterface(); !ran {
		t.Fatal("the record this test is about is not standing")
	}

	// With no such record standing, or one that says userspace mode, there is
	// nothing a later start could be misled by: said, and the node goes on.
	for what, mode := range map[string]*state.Mode{
		"no record":          nil,
		"a userspace record": {NodeID: "node", At: time.Now()},
	} {
		said = nil
		if err := RecordMode(sealed(t, mode), identity, nil, logf); err != nil || len(said) != 1 || !strings.Contains(said[0], "could not write down the mode") {
			t.Fatalf("%s: %v, said %q; want it said and the node left up", what, err, said)
		}
	}
}

// watched stands in a node's overlay ingress filter: what it says when read,
// and the one watcher it has.
type watched struct {
	now     tsnode.Ingress
	watcher func(tsnode.Ingress)
	set     int
}

func (w *watched) Ingress() tsnode.Ingress { return w.now }
func (w *watched) WatchIngress(fn func(tsnode.Ingress)) {
	w.watcher = fn
	w.set++
}

// A session whose node is set to run only behind the filter is ended when
// the filter is lost, with ErrIngressFilterLost and why, and not before: not
// for a filter that is in place with one table, nor one out of place for the
// moment a removal takes. It is lost when read at the start, too. Without
// the setting nothing is watched.
func TestUntilIngressLostEndsTheSessionWhenARequiredFilterIsLost(t *testing.T) {
	in := tsnode.Ingress{Applies: true, Installed: true, Tables: "both"}
	out := tsnode.Ingress{Applies: true, Reason: "its table is gone"}
	lost := tsnode.Ingress{Applies: true, Lost: true, Reason: "its table is gone, and it could not be put back: operation not permitted"}

	node := &watched{now: in}
	ctx, stop := UntilIngressLost(t.Context(), node, true)
	if node.watcher == nil || ctx.Err() != nil || LostIngress(ctx, ctx.Err()) != nil {
		t.Fatalf("with the filter in place: watcher %v, ended %v", node.watcher != nil, context.Cause(ctx))
	}
	for what, state := range map[string]tsnode.Ingress{
		"one table of two":     {Applies: true, Installed: true, Tables: "owned", Lacking: "the lock is held"},
		"out of place for now": out,
		"in place again":       in,
	} {
		node.watcher(state)
		if ctx.Err() != nil {
			t.Fatalf("%s ended the session: %v", what, context.Cause(ctx))
		}
	}
	node.watcher(lost)
	if err := LostIngress(ctx, ctx.Err()); ctx.Err() == nil || !errors.Is(err, ErrIngressFilterLost) || !strings.Contains(err.Error(), "operation not permitted") {
		t.Fatalf("with the filter lost: ended %v, LostIngress %v; want ErrIngressFilterLost saying why", ctx.Err(), err)
	}
	// The watcher is given back, and a session stopped is not one lost.
	stop()
	if node.watcher != nil {
		t.Error("the node's watcher was not given back")
	}
	ctx, stop = UntilIngressLost(t.Context(), &watched{now: in}, true)
	stop()
	if ctx.Err() == nil || LostIngress(ctx, ctx.Err()) != nil {
		t.Fatalf("stopped: ended %v, LostIngress %v; want ended and not lost", ctx.Err(), LostIngress(ctx, ctx.Err()))
	}

	// Lost already when the session begins.
	ctx, stop = UntilIngressLost(t.Context(), &watched{now: lost}, true)
	defer stop()
	if !errors.Is(LostIngress(ctx, ctx.Err()), ErrIngressFilterLost) {
		t.Fatalf("with the filter lost at the start: %v", context.Cause(ctx))
	}

	// Without the setting: the caller's own context, and nothing watched.
	node = &watched{now: lost}
	parent := t.Context()
	ctx, stop = UntilIngressLost(parent, node, false)
	stop()
	if ctx != parent || node.set != 0 {
		t.Fatalf("without the setting: another context %v, and the watcher was set %d times", ctx != parent, node.set)
	}
}

// A wait for the gateway that the lost filter ended is both.
func TestALostFilterTakesNothingFromWhatItEnded(t *testing.T) {
	lost := IngressLost(true, tsnode.Ingress{Applies: true, Lost: true, Reason: "its table is gone"})
	ctx, end := context.WithCancelCause(t.Context())
	end(lost)
	err := LostIngress(ctx, fmt.Errorf("reaching 6net: %w", unconfirmed(ctx)))
	if !errors.Is(err, ErrIngressFilterLost) || !errors.Is(err, ErrGatewayUnconfirmed) {
		t.Errorf("LostIngress = %v, want ErrIngressFilterLost and ErrGatewayUnconfirmed", err)
	}
	if err := LostIngress(ctx, context.Canceled); err != lost {
		t.Errorf("LostIngress of what was only stopped = %v, want %v", err, lost)
	}
}
