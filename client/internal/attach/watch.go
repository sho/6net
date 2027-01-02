package attach

import (
	"context"
	"errors"
	"time"

	"github.com/sho/6net/client/internal/enroll"
	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/overlayhttp"
	"github.com/sho/6net/client/internal/state"
)

// Watcher is the daemon's half: it takes an enrolment the owner of the state
// directory left for it, presents it on the session it already holds, and
// writes down what happened.
//
// A handoff is taken once and deleted before anything is done with it, so a
// daemon that stops halfway leaves no nonce behind and presents nothing twice.
// What it writes down never holds the nonce: an outcome has no field for one,
// every identifier it copies is a UUID that is no part of the nonce, and the
// two pieces of text a description carries are cleaned of anything the nonce
// also holds (enroll.Plain, enroll.Label).
//
// A command leaves a handoff only in a directory whose holder says it runs
// one of these (state.Store.LockWatch), which is for whatever takes the
// directory to say and not for the watcher: the daemon says it from the
// moment it has the directory, before its node is up and this is started. What
// a command leaves from then on is this daemon's, and is presented once the
// node is up. What was there before is not, and the daemon takes it away
// before it says anything (DiscardWaiting).
type Watcher struct {
	Store *state.Store
	// HTTP and BaseURL are the node's own hop to the gateway.
	HTTP    overlayhttp.Client
	BaseURL string
	// Log is where the watcher says what it did. Nil is silence. A line names
	// the enrolment by id and never anything it holds.
	Log func(format string, args ...any)
	// Ticks is when to look. Nil is once a second.
	Ticks <-chan time.Time
	// Now is the clock. Nil is time.Now.
	Now func() time.Time

	// What the last look and the last sweep could not do, where the watcher
	// runs: each is said once, and again when it is something else.
	taking, sweeping *failing
}

// failing is the error something goes on ending with.
type failing struct{ said string }

func (w Watcher) failed(f *failing, err error) {
	now := ""
	if err != nil {
		now = err.Error()
	}
	if err != nil && (f == nil || f.said != now) {
		w.logf("attach: %v", err)
	}
	if f != nil {
		f.said = now
	}
}

func (w Watcher) logf(format string, args ...any) {
	if w.Log != nil {
		w.Log(format, args...)
	}
}

func (w Watcher) now() time.Time {
	if w.Now != nil {
		return w.Now()
	}
	return time.Now()
}

// Run looks for a handoff until ctx ends. One that is waiting when it begins
// was left for this daemon while its node was coming up, and is taken at the
// first look as any other is.
func (w Watcher) Run(ctx context.Context) {
	if w.Store == nil {
		return
	}
	w.taking, w.sweeping = new(failing), new(failing)
	// What a daemon that stopped between taking and deleting left. Whether it
	// was presented is not known, and it is not presented again.
	w.failed(w.sweeping, w.Store.DiscardStaleAttach())

	ticks := w.Ticks
	if ticks == nil {
		ticker := time.NewTicker(time.Second)
		defer ticker.Stop()
		ticks = ticker.C
	}
	// An offer a command left as it stopped is deleted once it is old enough
	// to be nobody's, which it may not have been when this daemon started.
	swept := time.Now()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticks:
			w.Once(ctx)
			if time.Since(swept) >= sweepEvery {
				swept = time.Now()
				w.failed(w.sweeping, w.Store.DiscardStaleAttach())
			}
		}
	}
}

// RunWithNoPlace is Run for a daemon whose device has no place in any
// organization, until ctx ends. Such a daemon has no address, so it has no hop
// to the gateway and nothing to present an enrolment from, and the control
// plane gives a device with no place to nobody. It takes each handoff as it
// finds it and answers at once that it presented nothing, so that the command
// that left it is told why and does not wait out its time. HTTP and BaseURL
// are not used.
func (w Watcher) RunWithNoPlace(ctx context.Context) {
	if w.Store == nil {
		return
	}
	w.taking, w.sweeping = new(failing), new(failing)
	w.failed(w.sweeping, w.Store.DiscardStaleAttach())
	w.discard(reasonNoPlace)

	ticks := w.Ticks
	if ticks == nil {
		ticker := time.NewTicker(time.Second)
		defer ticker.Stop()
		ticks = ticker.C
	}
	swept := time.Now()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticks:
			w.discard(reasonNoPlace)
			if time.Since(swept) >= sweepEvery {
				swept = time.Now()
				w.failed(w.sweeping, w.Store.DiscardStaleAttach())
			}
		}
	}
}

// DiscardWaiting takes the handoff a starting daemon finds and presents
// nothing: it was left for an earlier daemon, or by a command that has gone. A
// command that is still waiting is told so.
//
// It is for a program that has the state directory and has not yet said that
// it takes handoffs (state.Store.LockWatch), which is what tells the two
// apart: a command leaves nothing for this daemon before that. HTTP and BaseURL
// are not used.
//
// It deletes as well what an earlier daemon had taken, and what a stopped command
// left behind (state.Store.DiscardStaleAttach).
//
// It answers the names that are still there of those a handoff has
// (state.Store.AttachLeft), and none where there is nothing in the way. Where there
// is one the program does not say that it takes handoffs and runs no Watcher: what
// waits would be taken for one that was left for it, and what is by the other name
// keeps any from being taken.
func (w Watcher) DiscardWaiting() (left []string) {
	if w.Store == nil {
		return nil
	}
	// First, so that what was taken is not in the way of what waits.
	w.failed(nil, w.Store.DiscardStaleAttach())
	w.discard(reasonDaemonStarted)
	left, err := w.Store.AttachLeft()
	w.failed(nil, err)
	return left
}

// discard takes the waiting handoff, if there is one, presents nothing, and
// writes down why.
func (w Watcher) discard(reason string) {
	request, found, err := w.Store.TakeAttach()
	w.failed(w.taking, err)
	if err != nil || !found {
		return
	}
	nonce := request.Enrollment.Nonce
	outcome := state.AttachOutcome{
		ID:           enroll.Plain(request.ID, nonce),
		EnrollmentID: enroll.Plain(request.Enrollment.EnrollmentID, nonce),
		Result:       state.AttachDiscarded,
		Reason:       reason,
		At:           w.now().UTC().Format(time.RFC3339),
	}
	if err := w.Store.SaveAttachOutcome(outcome); err != nil {
		w.logf("attach: could not write down what happened to enrolment %s: %v", outcome.EnrollmentID, err)
	}
	w.logf("attach: enrolment %s: %s %s", outcome.EnrollmentID, outcome.Result, outcome.Reason)
}

// sweepEvery is how often a running daemon looks for what a stopped command
// left behind.
const sweepEvery = time.Minute

// Once takes the waiting handoff, if there is one, and sees it through.
func (w Watcher) Once(ctx context.Context) {
	request, found, err := w.Store.TakeAttach()
	w.failed(w.taking, err)
	if err != nil || !found {
		return
	}

	outcome := w.present(ctx, request)
	if err := w.Store.SaveAttachOutcome(outcome); err != nil {
		w.logf("attach: could not write down what happened to enrolment %s: %v", outcome.EnrollmentID, err)
	}
	w.logf("attach: enrolment %s: %s %s", outcome.EnrollmentID, outcome.Result, outcome.Reason)
}

func (w Watcher) present(ctx context.Context, request state.AttachRequest) state.AttachOutcome {
	now := w.now()
	nonce := request.Enrollment.Nonce
	outcome := state.AttachOutcome{
		ID:           enroll.Plain(request.ID, nonce),
		EnrollmentID: enroll.Plain(request.Enrollment.EnrollmentID, nonce),
		At:           now.UTC().Format(time.RFC3339),
	}
	discard := func(reason string) state.AttachOutcome {
		outcome.Result, outcome.Reason = state.AttachDiscarded, reason
		return outcome
	}

	describe := request.Kind == state.AttachKindDescribe
	if outcome.ID == "" || outcome.EnrollmentID == "" || nonce == "" || enroll.Plain(request.NodeID, nonce) == "" ||
		(request.Via != state.ViaLogin && request.Via != state.ViaEnrollment) ||
		(!describe && request.Kind != "" && request.Kind != state.AttachKindPresent) {
		return discard(reasonInvalid)
	}
	// Read now and not from the session's start: the credential is the one on
	// disk, and the gateway's trust root is whatever the last document said.
	identity, err := w.Store.LoadNode()
	if err != nil {
		return discard(reasonNoIdentity)
	}
	// A handoff is acted on while the command that left it is waiting, and
	// not after. One that does not say how long that is has nobody waiting.
	notAfter, err := time.Parse(time.RFC3339, request.NotAfter)
	if err != nil || now.After(notAfter) {
		return discard(reasonLate)
	}
	// And no command waits longer than MaxWait. The time is the command's
	// word, so it is held to what a command can mean by it: a handoff that
	// claims a longer wait is not presented on the strength of that.
	if notAfter.After(now.Add(MaxWait + handoffMargin)) {
		return discard(reasonInvalid)
	}
	// The handoff is for the node a person was shown. It is not for whichever
	// node this directory holds by the time a daemon reads it.
	if identity.NodeID != request.NodeID {
		return discard(reasonOtherIdentity)
	}
	// A handoff that waited past the enrolment's own lifetime is not presented.
	if enroll.Unexpired(request.Enrollment, now) != nil {
		return discard(reasonExpired)
	}
	switch err := enroll.SameInstallation(identity, request.Enrollment); {
	case errors.Is(err, enroll.ErrUncheckedInstallation):
		return discard(reasonUnchecked)
	case errors.Is(err, enroll.ErrOtherCertificates):
		return discard(reasonOtherCertificates)
	case err != nil:
		return discard(reasonOtherInstallation)
	}

	if describe {
		described, err := enroll.Describe(ctx, w.HTTP, w.BaseURL, identity, request.Enrollment)
		switch {
		case err == nil:
			outcome.Result = state.AttachDescribed
			outcome.NetworkID = enroll.Plain(described.NetworkID, nonce)
			outcome.NetworkName, outcome.NetworkSlug = described.NetworkName, described.NetworkSlug
			outcome.Person = described.Person
			for _, network := range described.Networks {
				// Describe cleaned each of these against the nonce already.
				outcome.Networks = append(outcome.Networks, state.AttachNetwork{ID: network.ID, Name: network.Name, Slug: network.Slug})
			}
			return outcome
		case errors.Is(err, enroll.ErrNoDescription):
			outcome.Result, outcome.Reason = state.AttachUndescribed, reasonNoDescription
			return outcome
		case errors.Is(err, enroll.ErrDescription):
			// An answer that left something out. It is not passed on as a
			// description of less.
			outcome.Result, outcome.Reason = state.AttachFailed, reasonBadDescription
			return outcome
		}
		return w.unsuccessful(outcome, err)
	}

	attached, err := enroll.Spend(ctx, w.HTTP, w.BaseURL, w.Store, identity, request.NodeID, request.Enrollment, request.Via, now)
	if err == nil {
		outcome.Result = state.AttachAttached
		outcome.NodeID, outcome.NetworkID = enroll.Plain(attached.NodeID, nonce), enroll.Plain(attached.NetworkID, nonce)
		return outcome
	}
	if errors.Is(err, enroll.ErrClaimNotRecorded) {
		return discard(reasonState)
	}
	if errors.Is(err, enroll.ErrOtherIdentity) {
		return discard(reasonOtherIdentity)
	}
	return w.unsuccessful(outcome, err)
}

// unsuccessful writes down a call to the control plane that did not succeed.
func (w Watcher) unsuccessful(outcome state.AttachOutcome, err error) state.AttachOutcome {
	var refused *enroll.AttachError
	code, _ := exitcodes.Of(err)
	switch {
	case errors.Is(err, enroll.ErrAttachAnswer):
		outcome.Result, outcome.Reason = state.AttachFailed, reasonUnanswered
	case errors.As(err, &refused) && refused.Unsupported():
		outcome.Result, outcome.Reason, outcome.Status = state.AttachRefused, reasonUnsupported, refused.StatusCode
	case errors.As(err, &refused) && refused.Definite():
		outcome.Result, outcome.Reason, outcome.Status = state.AttachRefused, known(refused.Reason), refused.StatusCode
	case errors.As(err, &refused):
		outcome.Result, outcome.Reason, outcome.Status = state.AttachFailed, known(refused.Reason), refused.StatusCode
		if refused.Reason == "" {
			outcome.Reason = reasonUnanswered
		}
	case code == exitcodes.CapverTooOld:
		outcome.Result, outcome.Reason, outcome.Status = state.AttachRefused, reasonCapver, 426
	default:
		outcome.Result, outcome.Reason = state.AttachFailed, reasonUnreachable
	}
	return outcome
}
