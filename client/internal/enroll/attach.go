package enroll

import (
	"bytes"
	"context"
	"crypto/sha256"
	"crypto/x509"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/origin"
	"github.com/sho/6net/client/internal/overlayhttp"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/version"
)

// AttachPath is where a device that is on 6net already presents a second
// tenant's enrolment.
const AttachPath = "/overlay/enroll/attach"

// Attached is the control plane's answer: this node, and the network it was
// given to.
type Attached struct {
	NodeID    string `json:"node_id"`
	NetworkID string `json:"network_id"`
}

// AttachError is the control plane refusing an attach, or answering with
// something this connector has no name for. Reason is one of a fixed set of
// words, never text from the response.
type AttachError struct {
	StatusCode int
	Reason     string
}

func (e *AttachError) Error() string {
	if e.Unsupported() {
		return fmt.Sprintf("this 6net cannot add a machine that is on it already to another organisation: it has nowhere to be asked (it answered %d); nothing was added and the enrolment was not used", e.StatusCode)
	}
	if e.StatusCode == http.StatusUnauthorized {
		// Answered before the enrolment was looked at, whatever the reason.
		const unused = "; nothing was added and the enrolment was not used"
		switch e.Reason {
		case "node_revoked":
			return "this machine has been removed from 6net, so there is nothing to add an organisation to" + unused
		case "no_credential", "bad_credential":
			return "6net did not accept this machine's credential, so it did not look at the enrolment" + unused
		case "":
			return "6net could not tell which machine was asking (it answered 401), so it did not look at the enrolment" + unused
		default:
			return fmt.Sprintf("6net could not tell which machine was asking (%s), so it did not look at the enrolment%s", e.Reason, unused)
		}
	}
	switch e.Reason {
	case "retry":
		return "6net was busy each time this machine asked, and did not take the enrolment. " +
			"Nothing was added and the enrolment was not used; run the same command again"
	case "refused":
		return "this enrolment cannot be used here: it may already have been used, have expired, or be for something else. Nothing was added"
	case "compromised":
		return "6net refused this enrolment: another device has used it"
	case "already_claimed":
		return "this machine already belongs there, by another enrolment; remove it there first to change that"
	case "organization_closed":
		return "the organisation this enrolment is for is closed"
	case "node_revoked":
		return "this machine has been removed from 6net, so there is nothing to add an organisation to"
	case "":
		return fmt.Sprintf("6net answered %d to the attach", e.StatusCode)
	default:
		return fmt.Sprintf("6net answered %d %s to the attach", e.StatusCode, e.Reason)
	}
}

// Definite reports whether the control plane said no in a way that settles it:
// the enrolment gave this device to nobody. A 401 and a 426 are among them:
// both are answered before the attach is reached, by whatever stands in front
// of it, so nothing was presented to anything that could spend it. A transport
// failure or a 5xx settles nothing, but for one: a 503 with the word `retry`
// is the control plane saying it wrote nothing down (Busy).
func (e *AttachError) Definite() bool {
	if e.Busy() {
		return true
	}
	switch e.StatusCode {
	case http.StatusForbidden, http.StatusConflict, http.StatusUnprocessableEntity, http.StatusBadRequest,
		http.StatusUnauthorized, http.StatusUpgradeRequired:
		return true
	default:
		return e.Unsupported()
	}
}

// Busy reports the control plane's 503 `retry`: the attach could not be done
// in its time, nothing was written and the enrolment is unspent, so the same
// attach may be sent again. Attach sends it again itself, a few times.
func (e *AttachError) Busy() bool {
	return e.StatusCode == http.StatusServiceUnavailable && e.Reason == "retry"
}

// Unsupported reports a control plane with no attach at all: one from before
// AttachPath existed answers that there is no such place, or no such way to
// ask. Nothing was presented to anything that could act on it, so the
// enrolment is unspent and the claim that was written down for it was never
// made.
func (e *AttachError) Unsupported() bool {
	switch e.StatusCode {
	case http.StatusNotFound, http.StatusMethodNotAllowed, http.StatusNotImplemented:
		return true
	default:
		return false
	}
}

// ErrOtherInstallation reports an enrolment that is not for the 6net this
// node is on. It is refused before it is presented, so it is never spent.
var ErrOtherInstallation = errors.New("this enrolment is for a different 6net installation than the one this machine is on")

// ErrAttachAnswer reports a success whose answer this connector could not
// use. The claim may have been made.
var ErrAttachAnswer = errors.New("enroll: the attach succeeded but its answer could not be read")

// UUID reports whether value is a UUID written the usual way: thirty-two hex
// digits in groups of 8, 4, 4, 4 and 12. Every identifier this connector
// copies from one place to another is one, and nothing else is copied.
func UUID(value string) bool {
	if len(value) != 36 {
		return false
	}
	for i := 0; i < len(value); i++ {
		c := value[i]
		switch i {
		case 8, 13, 18, 23:
			if c != '-' {
				return false
			}
		default:
			if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f' || c >= 'A' && c <= 'F') {
				return false
			}
		}
	}
	return true
}

// Plain passes an identifier that is a UUID and is no part of the nonce, and
// nothing else. What is copied into a log, an outcome or a record comes from a
// file or an answer, and neither may be a way for a nonce, or a piece of one,
// to get there.
func Plain(value, nonce string) string {
	if !UUID(value) || (nonce != "" && strings.Contains(nonce, value)) {
		return ""
	}
	return value
}

// ErrOtherIdentity reports that the node here is not the one a person agreed
// to add: the identity changed between the question and the answer's use.
var ErrOtherIdentity = errors.New("this machine's 6net identity is not the one that was agreed to be added; nothing was added and the enrolment was not used")

// ErrUncheckedInstallation reports an enrolment, or a node, that does not say
// which gateway it is for, so that the two cannot be shown to be on the same
// 6net. It is refused before it is presented.
var ErrUncheckedInstallation = errors.New("this enrolment cannot be shown to be for the 6net this machine is on: one of them names no gateway certificate or port")

// ErrOtherCertificates reports an enrolment that names a gateway certificate
// this node does not hold. 6net replaces its gateway's root now and then, and
// a node holds the old and the new one while it does; an enrolment made at
// any point of that names ones the node has. One that names another is for
// another 6net, or this node has not been told of a replacement yet. It is
// refused before it is presented.
var ErrOtherCertificates = errors.New("this enrolment names different gateway certificates than this machine holds; if 6net's were replaced, run `6net serve` once or get a new enrolment; it was not used")

// ErrClaimNotRecorded reports that the machine's record of who holds it could
// not be written, so the enrolment was not presented.
var ErrClaimNotRecorded = errors.New("enroll: could not write down the claim before making it, so the enrolment was not presented")

// ErrAttachExpired reports an enrolment past its own lifetime. It is not
// presented.
var ErrAttachExpired = errors.New("this enrolment has expired")

// SameInstallation checks that an enrolment is for the 6net this node is on:
// the same head, and gateway certificates this node holds. Both must name the
// gateway's certificates and a port. An enrolment that leaves them out is not
// taken to match.
//
// The certificates are compared as the sets of certificates the two PEM texts
// hold, not as text, and every one the enrolment names must be one the node
// holds: the node may hold more, which it does while 6net is replacing its
// root. The gateway's address and port are not compared. They are the
// gateway's in the enrolment's own network, which is by design not one this
// node has yet.
//
// The origin is not compared either, and e.Origin is not read. It is no part
// of an enrolment: it is what the person who brought the enrolment typed
// beside it, and it is where a tenant's people sign in, so two tenants of one
// 6net have two. A device that joined with `6net login` holds the accounts
// service's, and an organization of another tenant hands its enrolment over
// with its own. Adding a node that has its identity stores no origin and
// sends nothing to one: the node keeps the one it has.
func SameInstallation(node state.Node, e state.Enrollment) error {
	if canonical(node.HeadURL) == "" || canonical(node.HeadURL) != canonical(e.HeadURL) {
		return ErrOtherInstallation
	}
	ours, theirs := certificates(node.CAPEM), certificates(e.GatewayCA)
	if len(ours) == 0 || len(theirs) == 0 || node.GatewayPort == 0 || e.GatewayPort == 0 {
		return ErrUncheckedInstallation
	}
	for sum := range theirs {
		if !ours[sum] {
			return ErrOtherCertificates
		}
	}
	return nil
}

// certificates is the set of certificates a PEM text holds, each by the digest
// of its encoding. Text that holds anything that is not a certificate holds
// none: a trust root this connector cannot read is not one it can compare.
func certificates(text string) map[[sha256.Size]byte]bool {
	set := map[[sha256.Size]byte]bool{}
	rest := []byte(strings.TrimSpace(text))
	for len(rest) > 0 {
		var block *pem.Block
		block, rest = pem.Decode(rest)
		if block == nil || block.Type != "CERTIFICATE" {
			return nil
		}
		if _, err := x509.ParseCertificate(block.Bytes); err != nil {
			return nil
		}
		set[sha256.Sum256(block.Bytes)] = true
		rest = bytes.TrimSpace(rest)
	}
	return set
}

func canonical(url string) string {
	if normal, err := origin.Normalize(url); err == nil {
		return normal
	}
	return strings.TrimRight(strings.TrimSpace(url), "/")
}

// Unexpired checks an enrolment against its own lifetime. A time this
// connector cannot read is expired: presenting material it does not understand
// would spend a nonce to learn nothing.
func Unexpired(e state.Enrollment, now time.Time) error {
	expires, err := time.Parse(time.RFC3339Nano, e.ExpiresAt)
	if err != nil || !expires.After(now) {
		return exitcodes.Wrap(exitcodes.MaterialExpired, ErrAttachExpired)
	}
	return nil
}

// Attach gives this device, which has its identity already, to the tenant an
// enrolment was minted by. The device keeps its one key and its one
// credential.
//
// The nonce is the tenant's word and the credential is the device's, and the
// control plane wants both: client must be the node's own hop to the gateway,
// so that the address the gateway attributes is this node's. Nothing here
// decides to attach. That is the caller's, and a caller reaches this only on
// a person's say-so.
//
// One attempt, unless the control plane answers that it is busy (503 `retry`):
// it wrote nothing then and the enrolment is unspent, so the attach is sent
// again after the time its Retry-After names, up to attachTries times in all,
// and the last such answer is returned as one to try again on
// (exitcodes.Temporary). Any other answer is returned from the ask it came
// to. Asking again with the same enrolment answers the same, so a lost
// response can be retried by whoever still holds the material.
//
// The whole of it, every ask and every wait between them, is inside
// attachWhole, which is the time one ask always had: a command that waits
// for a daemon to do this (attach.DefaultWait) is answered inside its wait
// whatever the control plane says. An ask is not sent with less than
// attachAskLeast of that left, since one cut short by the clock settles
// nothing; the attach ends there on the busy answer it has, which settles
// that nothing was spent.
func Attach(ctx context.Context, client overlayhttp.Client, base string, identity state.Node, e state.Enrollment) (Attached, error) {
	return attachWithin(ctx, client, base, identity, e, attachWhole, attachAskLeast)
}

// attachWithin is Attach in a time of the caller's choosing.
func attachWithin(
	ctx context.Context, client overlayhttp.Client, base string, identity state.Node, e state.Enrollment,
	whole, least time.Duration,
) (Attached, error) {
	if e.EnrollmentID == "" || e.Nonce == "" {
		return Attached{}, exitcodes.Wrap(exitcodes.Usage, errors.New("incomplete enrolment"))
	}
	if identity.NodeID == "" || identity.NodeCredential == "" {
		return Attached{}, exitcodes.Wrap(exitcodes.Usage, state.ErrNotEnrolled)
	}

	ends := time.Now().Add(whole)
	for try := 1; ; try++ {
		attached, pause, err := attachOnce(ctx, client, base, identity, e, time.Until(ends))
		var busy *AttachError
		if !errors.As(err, &busy) || !busy.Busy() {
			return attached, err
		}
		if try == attachTries || time.Until(ends) < pause+least {
			// Nothing is wrong with the enrolment or the command: the same
			// one works when the control plane is not busy.
			return Attached{}, exitcodes.Wrap(exitcodes.Temporary, err)
		}
		wait := time.NewTimer(pause)
		select {
		case <-ctx.Done():
			wait.Stop()
			return Attached{}, err
		case <-wait.C:
		}
	}
}

// AttachTime is the longest one Attach takes, whatever it is answered: what
// a caller that waits for somebody else's Attach has to outwait.
const AttachTime = exchangeTimeout

const (
	// attachTries is the most times one Attach presents an enrolment to a
	// control plane that answers each time that it is busy: once, and three
	// times more.
	attachTries = 4
	// attachWhole is the longest one Attach takes, every ask and every wait
	// between them: what one ask is given. The control plane waits five
	// seconds before it says it is busy, so where it also asks to be left
	// alone for five the time runs out after three asks and not four.
	attachWhole = AttachTime
	// attachAskLeast is the least of attachWhole that must be left for
	// another ask to be sent: twice the five seconds a busy control plane
	// takes to say so.
	attachAskLeast = 10 * time.Second
	// attachPause is how long Attach waits before it asks again where the
	// answer's Retry-After is missing or unreadable, and attachPauseMost the
	// longest it waits whatever the answer says.
	attachPause     = time.Second
	attachPauseMost = 5 * time.Second
)

// retryAfter is how long a busy answer asks to be left alone: its Retry-After
// in whole seconds, no longer than attachPauseMost, and attachPause where it
// does not say. A date there is not read: the control plane sends seconds.
func retryAfter(response *http.Response) time.Duration {
	seconds, err := strconv.Atoi(strings.TrimSpace(response.Header.Get("Retry-After")))
	if err != nil || seconds < 0 {
		return attachPause
	}
	return min(time.Duration(seconds)*time.Second, attachPauseMost)
}

// attachOnce presents the enrolment once. pause is how long a busy answer
// asked to be left alone, and zero with any other.
func attachOnce(ctx context.Context, client overlayhttp.Client, base string, identity state.Node, e state.Enrollment, within time.Duration) (_ Attached, pause time.Duration, _ error) {
	ctx, cancel := context.WithTimeout(ctx, min(within, exchangeTimeout))
	defer cancel()

	body, err := json.Marshal(map[string]string{"enrollment_id": e.EnrollmentID, "nonce": e.Nonce})
	if err != nil {
		return Attached{}, 0, errors.New("enroll: encoding the attach")
	}
	request, err := http.NewRequestWithContext(ctx, http.MethodPost, base+AttachPath, bytes.NewReader(body))
	if err != nil {
		return Attached{}, 0, errors.New("enroll: building the attach")
	}
	request.Header.Set("Content-Type", "application/json")
	request.Header.Set("Accept", "application/json")
	request.Header.Set("Authorization", "Bearer "+identity.NodeCredential)
	request.Header.Set("X-Node-Capver", strconv.Itoa(version.NodeCapver))

	response, err := client.Do(request)
	if err != nil {
		// A transport error names the URL and never the body or a header.
		return Attached{}, 0, fmt.Errorf("enroll: attaching at %s: %w", base+AttachPath, err)
	}
	defer response.Body.Close()

	switch response.StatusCode {
	case http.StatusOK:
		// The network is written down beside the claim, so it has to be an
		// identifier and nothing an answer could smuggle the request back in.
		var answer Attached
		raw, err := io.ReadAll(io.LimitReader(response.Body, maxErrorBody))
		if err != nil || json.Unmarshal(raw, &answer) != nil || Plain(answer.NetworkID, e.Nonce) == "" {
			return Attached{}, 0, ErrAttachAnswer
		}
		if answer.NodeID != identity.NodeID {
			return Attached{}, 0, fmt.Errorf("%w: it names a different node than this one", ErrAttachAnswer)
		}
		return answer, 0, nil

	case http.StatusForbidden:
		return Attached{}, 0, exitcodes.Wrap(exitcodes.EnrollRefused, attachRefusal(response))

	case http.StatusUpgradeRequired:
		return Attached{}, 0, exitcodes.Wrap(exitcodes.CapverTooOld, tooOld(response))

	case http.StatusConflict, http.StatusUnprocessableEntity, http.StatusBadRequest:
		return Attached{}, 0, exitcodes.Wrap(exitcodes.Usage, attachRefusal(response))

	case http.StatusNotFound, http.StatusMethodNotAllowed, http.StatusNotImplemented:
		// No attach here at all. Whatever the body says is not a reason this
		// connector knows, so none of it is kept.
		return Attached{}, 0, exitcodes.Wrap(exitcodes.Usage, &AttachError{StatusCode: response.StatusCode})

	default:
		refused := attachRefusal(response)
		if refused.Busy() {
			return Attached{}, retryAfter(response), refused
		}
		return Attached{}, 0, refused
	}
}

// tooOld is a 426: this connector is older than the control plane takes. The
// version is checked before the attach is reached, so the enrolment is unspent.
func tooOld(response *http.Response) error {
	return fmt.Errorf("%w; nothing was added and the enrolment was not used", capverTooOld(response))
}

// Unspent reports an answer that settles that the enrolment was not used: a
// refusal the control plane gave (AttachError.Definite), or its 426.
func Unspent(err error) bool {
	var refused *AttachError
	if errors.As(err, &refused) {
		return refused.Definite()
	}
	code, _ := exitcodes.Of(err)
	return code == exitcodes.CapverTooOld
}

// attachRefusal keeps the control plane's one-word reason when it is a word
// this connector knows, and nothing of the response otherwise: a proxy or a
// malformed answer may echo what was sent, and what was sent holds a nonce.
func attachRefusal(response *http.Response) *AttachError {
	raw, _ := io.ReadAll(io.LimitReader(response.Body, maxErrorBody))
	var body struct {
		Error string `json:"error"`
	}
	_ = json.Unmarshal(raw, &body)

	switch body.Error {
	case "refused", "compromised", "already_claimed", "organization_closed", "invalid_request",
		"unknown_peer", "no_overlay_peer", "ambiguous_peer", "peer_unverified",
		"no_credential", "bad_credential", "node_revoked", "retry":
		return &AttachError{StatusCode: response.StatusCode, Reason: body.Error}
	default:
		return &AttachError{StatusCode: response.StatusCode}
	}
}

// Spend presents an enrolment for a node that has its identity, and keeps the
// machine's record of who holds it true on either side of the call.
//
// approved is the node a person agreed to add. It is checked against the
// identity here, at the last moment before anything is written or presented:
// agreement to add one node is not agreement to add whichever node the
// directory holds by the time the enrolment is used.
//
// The claim is written down, on disk, before the enrolment is presented, as
// one the control plane has not confirmed. If it cannot be written the
// enrolment is not presented: a claim made and not written down would let
// `6net logout` delete the key of a device another tenant holds. Afterwards the
// claim is confirmed, or, when the control plane says definitely that it gave
// the device to nobody, taken back. Only a claim this call put there is taken
// back. One that was on record already was made by an earlier attempt, whose
// answer may have been the one that was lost, and a refusal now says nothing
// about it.
//
// It refuses, without presenting anything, an enrolment that has expired or
// that is for another installation.
func Spend(ctx context.Context, client overlayhttp.Client, base string, store *state.Store, identity state.Node, approved string, e state.Enrollment, via string, now time.Time) (Attached, error) {
	if via != state.ViaLogin && via != state.ViaEnrollment {
		return Attached{}, exitcodes.Wrap(exitcodes.Usage, errors.New("enroll: an attach must say how the claim is made"))
	}
	if approved == "" || identity.NodeID != approved {
		return Attached{}, exitcodes.Wrap(exitcodes.Usage, ErrOtherIdentity)
	}
	if !UUID(e.EnrollmentID) || Plain(e.EnrollmentID, e.Nonce) == "" {
		return Attached{}, exitcodes.Wrap(exitcodes.Usage, errors.New("incomplete enrolment"))
	}
	if err := Unexpired(e, now); err != nil {
		return Attached{}, err
	}
	if err := SameInstallation(identity, e); err != nil {
		return Attached{}, exitcodes.Wrap(exitcodes.Usage, err)
	}

	claim := state.Claim{Via: via, EnrollmentID: e.EnrollmentID, At: now.UTC().Format(time.RFC3339)}
	inserted, err := store.RecordClaim(identity.NodeID, claim)
	if err != nil {
		return Attached{}, fmt.Errorf("%w: %v", ErrClaimNotRecorded, err)
	}

	attached, err := Attach(ctx, client, base, identity, e)
	if err != nil {
		var refused *AttachError
		standing := errors.As(err, &refused) && refused.Reason == "already_claimed"
		if inserted && Unspent(err) && !standing {
			_ = store.DropClaim(identity.NodeID, e.EnrollmentID)
		}
		return Attached{}, err
	}

	// The claim is on record either way. One that could not be marked as made
	// stays unconfirmed, which is read as a claim that stands.
	_ = store.ConfirmClaim(identity.NodeID, e.EnrollmentID, attached.NetworkID)
	return attached, nil
}
