package tsnode

import (
	"bytes"
	"errors"
	"fmt"
	"log"
	"net/netip"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"

	"github.com/sho/6net/client/internal/overlayingress"
)

// withIngress stands in a system that has the filter and answers install as
// given, and says what install was asked for. Trying again is stood in too,
// and gives no filter: retried records what it was asked to go on trying.
func withIngress(t *testing.T, supported bool, install error) *[]string {
	t.Helper()
	wasSupported, wasInstall, wasRetry := ingressSupported, installIngress, retryIngress
	t.Cleanup(func() { ingressSupported, installIngress, retryIngress = wasSupported, wasInstall, wasRetry })

	var asked []string
	retried = nil
	ingressSupported = supported
	installIngress = func(tun string, overlay netip.Prefix, _ func(string, ...any)) (*overlayingress.Filter, error) {
		asked = append(asked, tun+" "+overlay.String())
		return nil, install
	}
	retryIngress = func(tun string, overlay netip.Prefix, _ func(string, ...any), why error) *overlayingress.Filter {
		retried = append(retried, fmt.Sprintf("%s %s after %v", tun, overlay, why))
		return nil
	}
	return &asked
}

// retried is what the stand-in for trying again was asked, since the last
// withIngress.
var retried []string

var noFilter = fmt.Errorf("%w: operation not permitted", overlayingress.ErrUnavailable)

// The filter is asked for the interface and for the overlay's own range, which
// is the engine's to say.
func TestTheFilterIsForTheOverlaysRange(t *testing.T) {
	asked := withIngress(t, true, nil)

	if _, err := guardIngress(Options{AuthKey: "k"}, "6net0"); err != nil {
		t.Fatal(err)
	}
	if want := []string{"6net0 fd06:6e7::/48"}; len(*asked) != 1 || (*asked)[0] != want[0] {
		t.Fatalf("install was asked for %q, want %q", *asked, want)
	}
}

// A node that has never run can run in userspace mode instead, so a first
// join where the filter cannot be installed is refused, and says so.
func TestAFirstJoinIsRefusedWithoutTheFilter(t *testing.T) {
	withIngress(t, true, noFilter)

	guard, err := guardIngress(Options{AuthKey: "k"}, "6net0")
	if guard != nil || !errors.Is(err, ErrNoIngressFilter) {
		t.Fatalf("guardIngress = %v, %v, want ErrNoIngressFilter", guard, err)
	}
	// It names the mode that works, for the join and for every start after
	// it: a node that joined in userspace mode is not then started in
	// interface mode.
	for _, want := range []string{"operation not permitted", "a node is not joined in interface mode", "join with --userspace", "`6net serve --userspace` every time after"} {
		if !strings.Contains(err.Error(), want) {
			t.Errorf("the refusal does not say %q: %v", want, err)
		}
	}
	// It does not offer the switch that starts a joined node without the
	// filter: that switch joins nothing, and says so when it was given.
	if strings.Contains(err.Error(), "allow-unfiltered-interface") {
		t.Errorf("a first join is offered the switch for a node that has joined: %v", err)
	}
	withIngress(t, true, noFilter)
	guard, err = guardIngress(Options{AuthKey: "k", AllowUnfilteredInterface: true, Warnf: func(format string, args ...any) {
		t.Errorf("warned %q", fmt.Sprintf(format, args...))
	}}, "6net0")
	if guard != nil || !errors.Is(err, ErrNoIngressFilter) || !strings.Contains(err.Error(), "starts a node that has joined, and joins none") || len(retried) != 0 {
		t.Fatalf("a first join told to start without the filter: %v, %v, trying again %q; want it refused all the same", guard, err, retried)
	}
}

// A program that presents its key at every start is not joining for the
// first time once its node has run: where it is known to have run in
// interface mode, the key does not make it a first join.
func TestAKeyAtEveryStartIsNotAFirstJoinForANodeThatRanInInterfaceMode(t *testing.T) {
	withIngress(t, true, noFilter)

	var warned []string
	guard, err := guardIngress(Options{
		AuthKey: "k", RanOnInterface: true, LastMode: "the program that runs it says so",
		Warnf: func(format string, args ...any) { warned = append(warned, fmt.Sprintf(format, args...)) },
	}, "6net0")
	if err != nil || guard == nil {
		t.Fatalf("guardIngress = %v, %v, want a node started without the filter", guard, err)
	}
	if len(warned) != 1 || !strings.Contains(warned[0], "it last ran in interface mode") || len(retried) != 1 {
		t.Fatalf("warned %q and asked to go on trying %q, want one warning and one filter being tried", warned, retried)
	}
}

// Having an identity is not having run in interface mode. A node that has
// its identity and did not last come up in interface mode joined, or has been
// running, in userspace mode: started in interface mode where the filter
// cannot be installed, it is refused as a first join is, with the command
// that starts it as it has run until now. Nothing is warned and nothing is
// tried again: there is no node.
func TestANodeThatDidNotRunInInterfaceModeIsRefusedWithoutTheFilter(t *testing.T) {
	withIngress(t, true, noFilter)

	var warned []string
	guard, err := guardIngress(Options{
		Warnf: func(format string, args ...any) { warned = append(warned, fmt.Sprintf(format, args...)) },
	}, "6net0")
	if guard != nil || !errors.Is(err, ErrNoIngressFilter) {
		t.Fatalf("guardIngress = %v, %v, want ErrNoIngressFilter", guard, err)
	}
	// What stopped the filter, that there is no record, both remedies in
	// their order, and last of all the switch that starts it regardless.
	said := err.Error()
	at := -1
	for _, want := range []string{
		"operation not permitted",
		"nothing says this node last ran in interface mode: there is no record of how it last ran",
		"If it has run in userspace mode, start it that way, with `6net serve --userspace`",
		"If it did run in interface mode, mend what stops the filter",
		"`6net serve --allow-unfiltered-interface` starts it in interface mode without the filter",
	} {
		next := strings.Index(said, want)
		if next < 0 {
			t.Errorf("the refusal does not say %q: %v", want, err)
		} else if next < at {
			t.Errorf("the refusal says %q out of its order: %v", want, err)
		}
		at = max(at, next)
	}
	if !strings.HasSuffix(said, "without the filter") {
		t.Errorf("the switch is not what the refusal names last: %v", err)
	}
	if len(warned) != 0 || len(retried) != 0 {
		t.Errorf("warned %q and asked to go on trying %q, want neither for a node that is refused", warned, retried)
	}

	// What was looked for and what was found is the caller's to say, and is
	// carried word for word.
	withIngress(t, true, noFilter)
	const found = "there is no record of it on a kernel interface: no mode.json, and status.json names no interface"
	if _, err := guardIngress(Options{LastMode: found}, "6net0"); err == nil || !strings.Contains(err.Error(), "last ran in interface mode: "+found+". If it has run") {
		t.Errorf("the refusal does not carry what was found: %v", err)
	}
}

// The switch that decides, whatever the record says: a node told to start in
// interface mode without the filter does, whatever is known of how it last
// ran, with the warning every such start has, and the filter is still tried
// for.
func TestANodeToldToStartsWithoutTheFilterWhateverItsRecord(t *testing.T) {
	withIngress(t, true, noFilter)

	var warned []string
	guard, err := guardIngress(Options{
		AllowUnfilteredInterface: true, LastMode: "it last came up in userspace mode, on 2026-09-06T11:00:00Z",
		Warnf: func(format string, args ...any) { warned = append(warned, fmt.Sprintf(format, args...)) },
	}, "6net0")
	if err != nil || guard == nil {
		t.Fatalf("guardIngress = %v, %v, want a node started without the filter", guard, err)
	}
	if got := guard.state(); !got.Applies || got.Installed || !strings.Contains(got.Reason, "operation not permitted") {
		t.Fatalf("state = %+v, want one that applies, is not installed and says why", got)
	}
	if len(warned) != 1 || len(retried) != 1 {
		t.Fatalf("warned %q and asked to go on trying %q, want one warning and one filter being tried", warned, retried)
	}
	for _, want := range []string{"WARNING", "not installed", "operation not permitted", "every interface", "it was told to (--allow-unfiltered-interface)"} {
		if !strings.Contains(warned[0], want) {
			t.Errorf("the warning does not say %q: %s", want, warned[0])
		}
	}
	// Its state, which is what status is written from, says why it was
	// started so, in the warning's words.
	const told = "it was told to (--allow-unfiltered-interface), whatever is known of how it last ran"
	if got := guard.state().StartedWithout; got != told || !strings.HasSuffix(warned[0], "because "+told) {
		t.Errorf("started without the filter because %q, and warned %q; want both to say %q", got, warned[0], told)
	}
	// Every start says it, not the first alone.
	again, err := guardIngress(Options{
		AllowUnfilteredInterface: true, LastMode: "it last came up in userspace mode, on 2026-09-06T11:00:00Z",
		Warnf: func(format string, args ...any) { warned = append(warned, fmt.Sprintf(format, args...)) },
	}, "6net0")
	if err != nil || again == nil || len(warned) != 2 || warned[1] != warned[0] || again.state().StartedWithout != told {
		t.Fatalf("a second start: %v, %v, warned %q; want the same warning again and the same state", again, err, warned)
	}

	// It changes nothing where the filter goes in, and is refused beside the
	// switch that says the opposite, whether or not the filter would go in.
	withIngress(t, true, nil)
	if _, err := guardIngress(Options{AllowUnfilteredInterface: true, Warnf: func(format string, args ...any) {
		t.Errorf("warned %q with the filter installed", fmt.Sprintf(format, args...))
	}}, "6net0"); err != nil {
		t.Fatalf("with the filter installed: %v", err)
	}
	for _, installs := range []error{nil, noFilter} {
		asked := withIngress(t, true, installs)
		guard, err := guardIngress(Options{AllowUnfilteredInterface: true, RequireIngressFilter: true, RanOnInterface: true}, "6net0")
		if guard != nil || !errors.Is(err, ErrNoIngressFilter) || !strings.Contains(err.Error(), "and not both") || len(*asked) != 0 {
			t.Fatalf("both switches: %v, %v, and the filter was asked for %q; want it refused before anything is installed", guard, err, *asked)
		}
	}
}

// Where the operator has said a missing filter is fatal, it is: for a first
// join, and for a node that last ran in interface mode and would otherwise
// start without it.
func TestARequiredFilterIsFatalInEveryCase(t *testing.T) {
	for what, opts := range map[string]Options{
		"a first join":                        {AuthKey: "k", RequireIngressFilter: true},
		"a node that ran in interface mode":   {RanOnInterface: true, RequireIngressFilter: true},
		"a node that ran in userspace mode":   {RequireIngressFilter: true},
		"a first join said to have run there": {AuthKey: "k", RanOnInterface: true, RequireIngressFilter: true},
	} {
		withIngress(t, true, noFilter)
		opts.Warnf = func(format string, args ...any) { t.Errorf("%s: warned %q", what, fmt.Sprintf(format, args...)) }
		guard, err := guardIngress(opts, "6net0")
		if guard != nil || !errors.Is(err, ErrNoIngressFilter) || !strings.Contains(err.Error(), "set to run only behind it") || len(retried) != 0 {
			t.Errorf("%s: guardIngress = %v, %v, trying again %q; want it refused as required, and nothing tried", what, guard, err, retried)
		}
		// All but a first join are for a supervisor to start again.
		if first := what == "a first join"; errors.Is(err, ErrIngressFilterAwaited) == first {
			t.Errorf("%s: %v; want a node to be started again: %v", what, err, !first)
		}
	}
	// Nor is one whose filter was asked for wrongly: the next start asks the same.
	withIngress(t, true, errors.New("not an interface name"))
	if _, err := guardIngress(Options{RanOnInterface: true, RequireIngressFilter: true}, "6net0"); !errors.Is(err, ErrNoIngressFilter) || errors.Is(err, ErrIngressFilterAwaited) {
		t.Errorf("a filter asked for wrongly: %v, want a refusal that no later start mends", err)
	}
	// And it changes nothing where the filter goes in.
	withIngress(t, true, nil)
	if _, err := guardIngress(Options{RequireIngressFilter: true}, "6net0"); err != nil {
		t.Fatalf("with the filter installed: %v", err)
	}
}

// A node that last came up in interface mode starts without it, and says why
// for as long as it runs: to Warnf, which a caller does not drop, and not to
// Logf, which it may.
func TestARejoinStartsWithoutTheFilterAndSaysSo(t *testing.T) {
	withIngress(t, true, noFilter)

	var warned, chatter []string
	guard, err := guardIngress(Options{
		RanOnInterface: true,
		Logf:           func(format string, args ...any) { chatter = append(chatter, fmt.Sprintf(format, args...)) },
		Warnf:          func(format string, args ...any) { warned = append(warned, fmt.Sprintf(format, args...)) },
	}, "6net0")
	if err != nil {
		t.Fatalf("a rejoin was refused: %v", err)
	}
	got := guard.state()
	if !got.Applies || got.Installed || !strings.Contains(got.Reason, "operation not permitted") {
		t.Fatalf("state = %+v, want one that applies, is not installed and says why", got)
	}
	if len(warned) != 1 || len(chatter) != 0 {
		t.Fatalf("warned %q and chattered %q, want one warning and no chatter", warned, chatter)
	}
	for _, want := range []string{"WARNING", "not installed", "operation not permitted", "every interface", "it last ran in interface mode"} {
		if !strings.Contains(warned[0], want) {
			t.Errorf("the warning does not say %q: %s", want, warned[0])
		}
	}
	// And it goes on being tried, for the same interface and range, from
	// what refused it.
	if want := []string{"6net0 fd06:6e7::/48 after " + noFilter.Error()}; len(retried) != 1 || retried[0] != want[0] {
		t.Fatalf("asked to go on trying %q, want %q", retried, want)
	}
	if err := guard.close(); err != nil {
		t.Fatal(err)
	}
}

// A filter that was asked for wrongly is not tried again: no later attempt
// would be asked any better. A first join is refused before any of that.
func TestOnlyAFilterThatCouldNotBeInstalledIsTriedAgain(t *testing.T) {
	withIngress(t, true, errors.New("overlayingress: \"\" is not an interface name"))
	guard, err := guardIngress(Options{RanOnInterface: true, Warnf: func(string, ...any) {}}, "")
	if err != nil || guard.state().Installed || len(retried) != 0 {
		t.Fatalf("guardIngress = %+v, %v, and asked to go on trying %q; want a node without the filter and nothing tried again", guard.state(), err, retried)
	}

	withIngress(t, true, noFilter)
	if _, err := guardIngress(Options{AuthKey: "k"}, "6net0"); !errors.Is(err, ErrNoIngressFilter) || len(retried) != 0 {
		t.Fatalf("a first join: %v, and asked to go on trying %q; want it refused and nothing tried", err, retried)
	}
}

// A caller that gave nowhere to warn is warned on the process's standard
// logger: an embedding program that passes no logger still hears it.
func TestTheWarningIsNeverSilent(t *testing.T) {
	withIngress(t, true, noFilter)

	var std bytes.Buffer
	was, flags := log.Writer(), log.Flags()
	log.SetOutput(&std)
	log.SetFlags(0)
	t.Cleanup(func() { log.SetOutput(was); log.SetFlags(flags) })

	if _, err := guardIngress(Options{RanOnInterface: true}, "6net0"); err != nil {
		t.Fatal(err)
	}
	if got := std.String(); !strings.Contains(got, "WARNING: the overlay ingress filter is not installed") {
		t.Fatalf("the standard logger heard %q", got)
	}
}

// The engine is shut down once however many times, and from however many
// goroutines, Close is called, and every call returns only after it has been.
func TestCloseShutsTheEngineDownOnce(t *testing.T) {
	var closes atomic.Int32
	var down atomic.Bool
	n := &Node{close: func() {
		closes.Add(1)
		time.Sleep(50 * time.Millisecond)
		down.Store(true)
	}}

	var early atomic.Int32
	var wg sync.WaitGroup
	for range 8 {
		wg.Go(func() {
			n.Close()
			if !down.Load() {
				early.Add(1)
			}
		})
	}
	wg.Wait()
	n.Close()
	if closes.Load() != 1 || early.Load() != 0 {
		t.Fatalf("the engine was shut down %d times, and %d calls returned before it was", closes.Load(), early.Load())
	}
	if err := n.CloseErr(); err != nil {
		t.Fatalf("CloseErr = %v", err)
	}
}

// However long the engine takes to close, and it may be for ever, the filter is
// there until it has.
func TestAnEngineThatDoesNotFinishClosingKeepsTheFilter(t *testing.T) {
	was := closeIngress
	t.Cleanup(func() { closeIngress = was })
	synctest.Test(t, func(t *testing.T) {
		var removed atomic.Bool
		closeIngress = func(*overlayingress.Filter) error { removed.Store(true); return nil }
		ending := make(chan struct{})
		n := interfaceNode(nil, "tun0", func() { <-ending })
		n.ingress = &ingressGuard{filter: &overlayingress.Filter{}, warnf: t.Logf}
		var returned atomic.Bool
		go func() { n.Close(); returned.Store(true) }()
		time.Sleep(time.Hour)
		if removed.Load() || returned.Load() {
			t.Errorf("an hour into an engine's closing the filter is removed (%v) and Close has returned (%v)", removed.Load(), returned.Load())
		}
		close(ending)
		synctest.Wait()
		if !removed.Load() || !returned.Load() {
			t.Errorf("after the engine closed the filter is removed (%v) and Close has returned (%v), want both", removed.Load(), returned.Load())
		}
	})
}

// In interface mode the node's dials end first, then the engine closes, and
// the filter is removed once it has, which is when the interface has none of
// the node's addresses, and before anything that waits for the node to be down
// (AfterClose), which may be another node that takes the filter's lock. While
// the engine is closing the filter stays, and so does every caller of Close.
func TestTheFilterIsRemovedBetweenTheEngineAndWhatWaitsForIt(t *testing.T) {
	was := closeIngress
	t.Cleanup(func() { closeIngress = was })
	var mu sync.Mutex
	var did []string
	do := func(what string) { mu.Lock(); defer mu.Unlock(); did = append(did, what) }
	done := func() string { mu.Lock(); defer mu.Unlock(); return strings.Join(did, ", ") }
	refused := errors.New("refused")
	closeIngress = func(*overlayingress.Filter) error { do("filter removed"); return refused }

	closing, ending := make(chan struct{}), make(chan struct{})
	var n *Node
	n = interfaceNode(nil, "tun0", func() {
		n.mu.Lock()
		if n.dialsLocked().Err() != nil {
			do("dials ended")
		}
		n.mu.Unlock()
		close(closing)
		<-ending
		do("engine closed")
	})
	var warned atomic.Int32
	n.ingress = &ingressGuard{filter: &overlayingress.Filter{}, warnf: func(string, ...any) { warned.Add(1) }}

	var returned atomic.Int32
	var callers, after sync.WaitGroup
	callers.Go(func() { n.Close(); returned.Add(1) })
	<-closing
	callers.Go(func() { n.Close(); returned.Add(1) })
	after.Add(1)
	n.AfterClose(func() { do("what waited ran"); after.Done() })
	time.Sleep(50 * time.Millisecond)
	if got := done(); got != "dials ended" || returned.Load() != 0 {
		t.Fatalf("while the engine was closing: %q, and %d calls of Close returned; want the dials ended and none returned", got, returned.Load())
	}

	close(ending)
	callers.Wait()
	after.Wait()
	if got, want := done(), "dials ended, engine closed, filter removed, what waited ran"; got != want {
		t.Errorf("did %q, want %q", got, want)
	}
	// One that could not be removed is said once, and is what CloseErr says.
	n.Close()
	if err := n.CloseErr(); !errors.Is(err, refused) || warned.Load() != 1 {
		t.Errorf("CloseErr = %v and %d warnings, want what refused the removal and one", err, warned.Load())
	}
}

// Clean-up leaves the filter a running node is keeping, and says so; any
// other failure to remove a leftover is its error.
func TestCleanUpLeavesARunningNodesFilter(t *testing.T) {
	was := removeIngress
	t.Cleanup(func() { removeIngress = was })

	var said []string
	logf := func(format string, args ...any) { said = append(said, fmt.Sprintf(format, args...)) }

	removeIngress = func(string) error { return overlayingress.ErrBusy }
	if err := removeLeftoverIngress(logf, "6net0"); err != nil || len(said) != 1 || !strings.Contains(said[0], "left in place") {
		t.Fatalf("a filter in use: %v, said %q", err, said)
	}
	refused := errors.New("refused")
	removeIngress = func(string) error { return refused }
	if err := removeLeftoverIngress(logf, "6net0"); err != refused {
		t.Fatalf("a leftover that could not be removed: %v", err)
	}
	removeIngress = func(string) error { return nil }
	if err := removeLeftoverIngress(logf, "6net0"); err != nil || len(said) != 1 {
		t.Fatalf("a leftover removed: %v, said %q", err, said)
	}
}

// Where there is no such filter, nothing is asked for and nothing applies.
func TestThereIsNoFilterWhereTheSystemHasNone(t *testing.T) {
	asked := withIngress(t, false, noFilter)

	guard, err := guardIngress(Options{AuthKey: "k"}, "utun")
	if guard != nil || err != nil {
		t.Fatalf("guardIngress = %v, %v, want nil, nil", guard, err)
	}
	if len(*asked) != 0 {
		t.Fatalf("install was asked for %q", *asked)
	}
	if got := guard.state(); got != (Ingress{}) {
		t.Fatalf("state = %+v, want zero", got)
	}
	if err := guard.close(); err != nil {
		t.Fatal(err)
	}
}

// A userspace node has no filter, and asking it is safe.
func TestAUserspaceNodeHasNoFilter(t *testing.T) {
	if got := (&Node{}).Ingress(); got != (Ingress{}) {
		t.Fatalf("Ingress = %+v, want zero", got)
	}
}

// Why a node was started without the filter is said for as long as the
// filter is not in, on every reading of its state and in every change its
// watcher is told of, and not once it is: a node that started behind the
// filter has nothing to say here, whatever becomes of the filter after.
func TestAStateSaysWhyTheNodeWasStartedWithoutTheFilterWhileItIsOut(t *testing.T) {
	const ran = "it last ran in interface mode and may be reachable no other way"
	started := &ingressGuard{because: ran}
	out := overlayingress.State{Reason: "operation not permitted", Lost: true}
	if got := started.of(out); !got.Applies || got.Installed || got.Reason != out.Reason || !got.Lost || got.StartedWithout != ran {
		t.Errorf("out: %+v, want it to say why the node was started without it", got)
	}
	if got := started.of(overlayingress.State{Installed: true, Tables: overlayingress.TablesBoth}); !got.Installed || got.StartedWithout != "" {
		t.Errorf("in: %+v, want nothing said of a start without it", got)
	}
	if got := (&ingressGuard{}).of(out); got.Installed || got.StartedWithout != "" {
		t.Errorf("a node that started behind the filter, and lost it: %+v", got)
	}

	// The node that last ran in interface mode says that, and not the other.
	withIngress(t, true, noFilter)
	guard, err := guardIngress(Options{RanOnInterface: true, Warnf: func(string, ...any) {}}, "6net0")
	if err != nil || guard.state().StartedWithout != ran {
		t.Fatalf("a node that last ran in interface mode: %v, state %+v", err, guard.state())
	}
}
