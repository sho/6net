package egress_test

import (
	"net/http"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/config"
	"github.com/sho/6net/client/internal/egress/egresstest"
	"github.com/sho/6net/client/internal/version"
)

const (
	inAcme = egresstest.InAcme
	inBeta = egresstest.InBeta
)

var acme, beta, document, allowing = egresstest.Acme, egresstest.Beta, egresstest.Document, egresstest.Allowing

// The set of relays by itself, with nothing around it.
func TestTheRelaysFollowTheirDocuments(t *testing.T) {
	egresstest.Follow(t, func(_ *testing.T, rig *egresstest.Rig) egresstest.Runner {
		return egresstest.Runner{
			Give:      func(document *config.Document) { rig.Relays.Apply(document) },
			Unchanged: rig.Relays.Retry,
		}
	})
}

// A changed list reaches every running relay, and a list is changed when what
// is on it is, however many that is: with two exits serving, a document that
// swaps one literal for another has both refuse the old and let the new by.
func TestAChangedLiteralAllowlistReachesEveryRunningRelay(t *testing.T) {
	rig := egresstest.New(t)
	const one, other = "2606:4700::1111", "2606:4700::2222"

	both := []string{inAcme, inBeta}

	rig.Relays.Apply(allowing(document(acme, beta), one))
	for _, exit := range both {
		rig.Open(exit, 8443, "["+one+"]:443").Flows("to the literal the document allows, through " + exit)
		rig.Refused(exit, 8443, "["+other+"]:443", "a literal the document does not allow, through "+exit)
	}

	rig.Relays.Apply(allowing(document(acme, beta), other))
	for _, exit := range both {
		rig.Refused(exit, 8443, "["+one+"]:443", "the literal that was swapped out, through "+exit)
		rig.Open(exit, 8443, "["+other+"]:443").Flows("to the literal that was swapped in, through " + exit)
	}
	if said := rig.Said("the literals this node's exits may be asked for changed"); said != 1 {
		t.Errorf("the node said %d times that the list changed, and it changed once after the exits were up: %q", said, rig.Lines())
	}
	for _, exit := range both {
		if binds := rig.Binds(exit, 8443); binds != 1 {
			t.Errorf("the exit on %s was bound %d times for a change of its list, want once", exit, binds)
		}
	}
}

// A relay's onward work ends when the relay is shut, so a request that has
// no answer yet does not keep a document from being applied: with a request
// waiting in its dial through one exit, a document that withdraws that exit
// and approves another is applied, and the other is bound and serving.
func TestARequestWithNoAnswerYetDoesNotKeepADocumentFromBeingApplied(t *testing.T) {
	rig := egresstest.New(t)

	rig.Relays.Apply(document(acme))
	reached := rig.HoldDials()

	// Answered when the exit is closed under it, and not before.
	answered := make(chan int, 1)
	go func() {
		_, status := rig.Asked(inAcme, 8443, "example.test:443")
		answered <- status
	}()
	select {
	case <-reached:
	case <-time.After(5 * time.Second):
		t.Fatal("the request never reached its dial")
	}

	applied := make(chan struct{})
	began := time.Now()
	go func() {
		defer close(applied)
		rig.Relays.Apply(document(beta))
	}()
	select {
	case <-applied:
	case <-time.After(3 * time.Second):
		t.Fatal("the document was not applied three seconds on, with a request waiting in its dial through the exit it withdraws")
	}
	if took := time.Since(began); took > 2*time.Second {
		t.Errorf("the document took %s to apply with a request waiting in its dial", took.Round(time.Millisecond))
	}

	rig.ReleaseDials()
	if binds := rig.Binds(inBeta, 8443); binds != 1 {
		t.Errorf("the newly approved exit was bound %d times, want once", binds)
	}
	rig.Open(inBeta, 8443, "example.test:443").Flows("through the newly approved exit")
	rig.Gone(inAcme, 8443, "the exit the document withdrew")
	select {
	case status := <-answered:
		if status == http.StatusOK {
			t.Error("the request that was waiting in its dial was let through an exit that was closed")
		}
	case <-time.After(5 * time.Second):
		t.Error("the request that was waiting in its dial was never answered or closed")
	}
}

// Every listener that cannot be bound is said, each with its own reason: once,
// however often it is tried, and again when the reason is another. Of two
// exits a document newly names, the one that cannot be bound does not keep
// the other from being bound, whichever comes first.
func TestAListenerThatCannotBeBoundIsSaidOnceForEachReason(t *testing.T) {
	rig := egresstest.New(t)
	rig.Unbindable(inAcme, 8443, "reason one")
	rig.Unbindable(inBeta, 8443, "reason two")

	said := func(want map[string]int) {
		t.Helper()
		for words, times := range want {
			if got := rig.Said(words); got != times {
				t.Errorf("the node said %q %d time(s), want %d: %q", words, got, times, rig.Lines())
			}
		}
	}

	rig.Relays.Apply(document(acme, beta))
	said(map[string]int{"reason one": 1, "reason two": 1, "is not bound": 2, "acme [" + inAcme + "]:8443 is not bound": 1, "beta [" + inBeta + "]:8443 is not bound": 1})

	// Tried again, and named again by another document, for the same reasons.
	rig.Relays.Retry()
	rig.Relays.Apply(allowing(document(acme, beta), "2606:4700::1111"))
	rig.Relays.Retry()
	said(map[string]int{"is not bound": 2})

	rig.Unbindable(inAcme, 8443, "reason three")
	rig.Relays.Retry()
	rig.Relays.Retry()
	said(map[string]int{"reason three": 1, "reason two": 1, "is not bound": 3})

	rig.Unbindable(inAcme, 8443, "")
	rig.Relays.Retry()
	rig.Open(inAcme, 8443, "example.test:443").Flows("through the exit that could be bound at last")
	rig.Open(inAcme, 8443, "[2606:4700::1111]:443").Flows("to a literal the document allows, through an exit bound after it")
	rig.Gone(inBeta, 8443, "the exit that still cannot be bound")
	said(map[string]int{"is not bound": 3, "egress: serving acme": 1})

	for _, c := range []struct{ failing, working string }{{inAcme, inBeta}, {inBeta, inAcme}} {
		rig := egresstest.New(t)
		rig.Unbindable(c.failing, 8443, "not up")
		rig.Relays.Apply(document(acme, beta))
		rig.Open(c.working, 8443, "example.test:443").Flows("through the exit that could be bound")
		rig.Gone(c.failing, 8443, "the exit that could not be bound")
	}
}

// A listener that could not be bound is tried again for as long as the
// document names it, and no longer: not once another document does not, not
// below the floor, and not once the node has stopped.
func TestAListenerIsNotTriedAgainOnceNothingAsksForIt(t *testing.T) {
	withdrawn := beta
	withdrawn.State = "declared"
	floored := document(acme, beta)
	floored.CapverFloor = version.NodeCapver + 1

	for what, then := range map[string]func(*egresstest.Rig){
		"its approval was withdrawn": func(rig *egresstest.Rig) { rig.Relays.Apply(document(acme, withdrawn)) },
		"the floor rose":             func(rig *egresstest.Rig) { rig.Relays.Apply(floored) },
		"the node closed every exit": func(rig *egresstest.Rig) { rig.Relays.StopAll() },
	} {
		rig := egresstest.New(t)
		rig.Unbindable(inBeta, 8443, "not up")
		rig.Relays.Apply(document(acme, beta))
		then(rig)
		rig.Unbindable(inBeta, 8443, "")
		rig.Relays.Retry()
		if binds := rig.Binds(inBeta, 8443); binds != 0 {
			t.Errorf("after %s the exit that had not been bound was bound", what)
		}
	}
}

// An approved exit in an organization this node holds no address in is not
// bound to a guessed one. The node says so, and its other exits serve.
func TestAnExitWithNoAddressIsNotBound(t *testing.T) {
	rig := egresstest.New(t)
	d := document(acme, beta)
	d.Grants = d.Grants[:1]

	rig.Relays.Apply(d)
	rig.Open(inAcme, 8443, "example.test:443").Flows("through the exit that has an address")
	if binds := rig.Binds(inBeta, 8443); binds != 0 {
		t.Errorf("an exit with no address was bound %d time(s)", binds)
	}
	if rig.Said("no overlay address for org \"beta\"") != 1 {
		t.Errorf("the node did not say once that the exit has no address: %q", rig.Lines())
	}
}

// A listener is closed before another is bound: the address and port one
// gives up may be the very ones another takes, as when an organization is
// given another name and keeps its address.
func TestAnExitGivenUpIsClosedBeforeTheOneThatTakesItsAddressIsBound(t *testing.T) {
	rig := egresstest.New(t)
	renamed := acme
	renamed.Org = "acme-renamed"

	rig.Relays.Apply(document(acme))
	held := rig.Open(inAcme, 8443, "example.test:443")
	held.Flows("through the exit under the organization's first name")

	rig.Relays.Apply(document(renamed))
	held.Ends("after its exit was given up for one under the organization's new name")
	rig.Open(inAcme, 8443, "example.test:443").Flows("through the exit under the organization's new name")
	if binds := rig.Binds(inAcme, 8443); binds != 2 {
		t.Errorf("the address and port were bound %d times, want once under each name", binds)
	}
}

// Below the control plane's floor no listener is bound and none is closed,
// whatever the document says of them. The literals follow the document all
// the same. When the floor is met again the document is carried out.
func TestBelowTheFloorTheExitsAreLeftAsTheyAre(t *testing.T) {
	rig := egresstest.New(t)
	const literal = "2606:4700::1111"

	if below := rig.Relays.Apply(document(acme)); below {
		t.Error("a document with no floor was taken as one this binary is below")
	}
	held := rig.Open(inAcme, 8443, "example.test:443")
	held.Flows("through the one exit there is")

	withdrawn := acme
	withdrawn.State = "declared"
	asked := allowing(document(withdrawn, beta), literal)
	asked.CapverFloor = version.NodeCapver + 1

	if below := rig.Relays.Apply(asked); !below {
		t.Error("a document whose floor is above this binary was not said to be")
	}
	held.Flows("below the floor, after its exit's approval was withdrawn")
	if binds := rig.Binds(inBeta, 8443); binds != 0 {
		t.Errorf("below the floor a newly approved exit was bound %d time(s)", binds)
	}
	rig.Open(inAcme, 8443, "["+literal+"]:443").Flows("below the floor, to a literal the document now allows")

	asked.CapverFloor = 0
	rig.Relays.Apply(asked)
	held.Ends("with the floor met again, after its exit's approval was withdrawn")
	rig.Open(inBeta, 8443, "example.test:443").Flows("with the floor met again, through the newly approved exit")
}

// When the node stops, every exit is closed, and every tunnel.
func TestStoppingClosesEveryExit(t *testing.T) {
	rig := egresstest.New(t)
	rig.Relays.Apply(document(acme, beta))
	first := rig.Open(inAcme, 8443, "example.test:443")
	second := rig.Open(inBeta, 8443, "example.test:443")
	first.Flows("through the first exit")
	second.Flows("through the second exit")

	rig.Relays.StopAll()
	first.Ends("after the node stopped")
	second.Ends("after the node stopped")
	rig.Gone(inAcme, 8443, "an exit of a node that stopped")
	rig.Gone(inBeta, 8443, "an exit of a node that stopped")
}
