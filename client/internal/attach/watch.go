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
// and the two identifiers it copies from the handoff are checked to be
// identifiers.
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

// Run looks for a handoff until ctx ends.
func (w Watcher) Run(ctx context.Context) {
	if w.Store == nil {
		return
	}
	// What a daemon that stopped between taking and deleting left. Whether it
	// was presented is not known, and it is not presented again.
	if err := w.Store.DiscardStaleAttach(); err != nil {
		w.logf("attach: %v", err)
	}

	ticks := w.Ticks
	if ticks == nil {
		ticker := time.NewTicker(time.Second)
		defer ticker.Stop()
		ticks = ticker.C
	}
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticks:
			w.Once(ctx)
		}
	}
}

// Once takes the waiting handoff, if there is one, and sees it through.
func (w Watcher) Once(ctx context.Context) {
	request, found, err := w.Store.TakeAttach()
	if err != nil {
		w.logf("attach: %v", err)
		return
	}
	if !found {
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
	outcome := state.AttachOutcome{
		ID:           identifier(request.ID, request.Enrollment.Nonce),
		EnrollmentID: identifier(request.Enrollment.EnrollmentID, request.Enrollment.Nonce),
		At:           now.UTC().Format(time.RFC3339),
	}
	discard := func(reason string) state.AttachOutcome {
		outcome.Result, outcome.Reason = state.AttachDiscarded, reason
		return outcome
	}

	if outcome.ID == "" || outcome.EnrollmentID == "" || request.Enrollment.Nonce == "" ||
		(request.Via != state.ViaLogin && request.Via != state.ViaEnrollment) {
		return discard(reasonInvalid)
	}
	// Read now and not from the session's start: the credential is the one on
	// disk, and the gateway's trust root is whatever the last document said.
	identity, err := w.Store.LoadNode()
	if err != nil {
		return discard(reasonNoIdentity)
	}
	// A handoff that waited past the enrolment's own lifetime is not presented.
	if enroll.Unexpired(request.Enrollment, now) != nil {
		return discard(reasonExpired)
	}
	if enroll.SameInstallation(identity, request.Enrollment) != nil {
		return discard(reasonOtherInstallation)
	}

	attached, err := enroll.Spend(ctx, w.HTTP, w.BaseURL, w.Store, identity, request.Enrollment, request.Via, now)
	if err == nil {
		outcome.Result = state.AttachAttached
		outcome.NodeID, outcome.NetworkID = identifier(attached.NodeID, request.Enrollment.Nonce), identifier(attached.NetworkID, request.Enrollment.Nonce)
		return outcome
	}

	var refused *enroll.AttachError
	code, _ := exitcodes.Of(err)
	switch {
	case errors.Is(err, enroll.ErrClaimNotRecorded):
		return discard(reasonState)
	case errors.Is(err, enroll.ErrAttachAnswer):
		outcome.Result, outcome.Reason = state.AttachFailed, reasonUnanswered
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

// identifier passes a value that is shaped like an identifier and is not the
// nonce, and nothing else: what the outcome carries is copied from a file, and
// the outcome must never be a way for the nonce to reach a second file.
func identifier(value, nonce string) string {
	if value == nonce || !enroll.Identifier(value) {
		return ""
	}
	return value
}
