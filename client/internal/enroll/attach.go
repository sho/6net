package enroll

import (
	"bytes"
	"context"
	"encoding/json"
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
	switch e.Reason {
	case "refused":
		return "6net refused this enrolment: it does not exist, is spent, expired or ended, or is not one a device can be added with"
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
// the enrolment gave this device to nobody, and asking again will not change
// that. A transport failure, a gateway's 401 or a 5xx settle nothing.
func (e *AttachError) Definite() bool {
	switch e.StatusCode {
	case http.StatusForbidden, http.StatusConflict, http.StatusUnprocessableEntity, http.StatusBadRequest, http.StatusUpgradeRequired:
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

// Identifier reports whether value is shaped like an identifier: short, and
// made of letters, digits, hyphens and underscores.
func Identifier(value string) bool {
	if value == "" || len(value) > 64 {
		return false
	}
	for _, r := range value {
		switch {
		case r >= '0' && r <= '9', r >= 'a' && r <= 'z', r >= 'A' && r <= 'Z', r == '-', r == '_':
		default:
			return false
		}
	}
	return true
}

// ErrClaimNotRecorded reports that the machine's record of who holds it could
// not be written, so the enrolment was not presented.
var ErrClaimNotRecorded = errors.New("enroll: could not write down the claim before making it, so the enrolment was not presented")

// ErrAttachExpired reports an enrolment past its own lifetime. It is not
// presented.
var ErrAttachExpired = errors.New("this enrolment has expired")

// SameInstallation checks that an enrolment is for the 6net this node is on:
// the same head, the same revocation origin where both name one, and the same
// gateway trust root and port where both name them.
//
// The gateway's address is not compared. It is the gateway's address in the
// enrolment's own network, which is by design not one this node has yet.
func SameInstallation(node state.Node, e state.Enrollment) error {
	if canonical(node.HeadURL) == "" || canonical(node.HeadURL) != canonical(e.HeadURL) {
		return ErrOtherInstallation
	}
	if node.Origin != "" && e.Origin != "" && canonical(node.Origin) != canonical(e.Origin) {
		return ErrOtherInstallation
	}
	if node.CAPEM != "" && e.GatewayCA != "" && strings.TrimSpace(node.CAPEM) != strings.TrimSpace(e.GatewayCA) {
		return ErrOtherInstallation
	}
	if node.GatewayPort != 0 && e.GatewayPort != 0 && node.GatewayPort != e.GatewayPort {
		return ErrOtherInstallation
	}
	return nil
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
// One attempt. Asking again with the same enrolment answers the same, so a
// lost response can be retried by whoever still holds the material.
func Attach(ctx context.Context, client overlayhttp.Client, base string, identity state.Node, e state.Enrollment) (Attached, error) {
	if e.EnrollmentID == "" || e.Nonce == "" {
		return Attached{}, exitcodes.Wrap(exitcodes.Usage, errors.New("incomplete enrolment"))
	}
	if identity.NodeID == "" || identity.NodeCredential == "" {
		return Attached{}, exitcodes.Wrap(exitcodes.Usage, state.ErrNotEnrolled)
	}

	ctx, cancel := context.WithTimeout(ctx, exchangeTimeout)
	defer cancel()

	body, err := json.Marshal(map[string]string{"enrollment_id": e.EnrollmentID, "nonce": e.Nonce})
	if err != nil {
		return Attached{}, errors.New("enroll: encoding the attach")
	}
	request, err := http.NewRequestWithContext(ctx, http.MethodPost, base+AttachPath, bytes.NewReader(body))
	if err != nil {
		return Attached{}, errors.New("enroll: building the attach")
	}
	request.Header.Set("Content-Type", "application/json")
	request.Header.Set("Accept", "application/json")
	request.Header.Set("Authorization", "Bearer "+identity.NodeCredential)
	request.Header.Set("X-Node-Capver", strconv.Itoa(version.NodeCapver))

	response, err := client.Do(request)
	if err != nil {
		// A transport error names the URL and never the body or a header.
		return Attached{}, fmt.Errorf("enroll: attaching at %s: %w", base+AttachPath, err)
	}
	defer response.Body.Close()

	switch response.StatusCode {
	case http.StatusOK:
		// The network is written down beside the claim, so it has to be an
		// identifier and nothing an answer could smuggle the request back in.
		var answer Attached
		raw, err := io.ReadAll(io.LimitReader(response.Body, maxErrorBody))
		if err != nil || json.Unmarshal(raw, &answer) != nil || !Identifier(answer.NetworkID) || answer.NetworkID == e.Nonce {
			return Attached{}, ErrAttachAnswer
		}
		if answer.NodeID != identity.NodeID {
			return Attached{}, fmt.Errorf("%w: it names a different node than this one", ErrAttachAnswer)
		}
		return answer, nil

	case http.StatusForbidden:
		return Attached{}, exitcodes.Wrap(exitcodes.EnrollRefused, attachRefusal(response))

	case http.StatusUpgradeRequired:
		return Attached{}, exitcodes.Wrap(exitcodes.CapverTooOld, capverTooOld(response))

	case http.StatusConflict, http.StatusUnprocessableEntity, http.StatusBadRequest:
		return Attached{}, exitcodes.Wrap(exitcodes.Usage, attachRefusal(response))

	default:
		return Attached{}, attachRefusal(response)
	}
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
		"no_credential", "bad_credential", "node_revoked":
		return &AttachError{StatusCode: response.StatusCode, Reason: body.Error}
	default:
		return &AttachError{StatusCode: response.StatusCode}
	}
}

// Spend presents an enrolment for a node that has its identity, and keeps the
// machine's record of who holds it true on either side of the call.
//
// The claim is written down before the enrolment is presented. A record that
// names a claim the control plane never made costs nothing: `6net logout`
// keeps a key it could have deleted. A claim made and not written down would
// let logout delete the key of a device another tenant holds. The claim is
// taken back only when the control plane says, definitely, that it gave the
// device to nobody.
//
// It refuses, without presenting anything, an enrolment that has expired or
// that is for another installation.
func Spend(ctx context.Context, client overlayhttp.Client, base string, store *state.Store, identity state.Node, e state.Enrollment, via string, now time.Time) (Attached, error) {
	if via != state.ViaLogin && via != state.ViaEnrollment {
		return Attached{}, exitcodes.Wrap(exitcodes.Usage, errors.New("enroll: an attach must say how the claim is made"))
	}
	if err := Unexpired(e, now); err != nil {
		return Attached{}, err
	}
	if err := SameInstallation(identity, e); err != nil {
		return Attached{}, exitcodes.Wrap(exitcodes.Usage, err)
	}

	claim := state.Claim{Via: via, EnrollmentID: e.EnrollmentID, At: now.UTC().Format(time.RFC3339)}
	if err := store.AddClaim(identity.NodeID, claim); err != nil {
		// A record that cannot be read already says "another tenant may hold
		// it", which is the safe reading, so this does not stop the attach.
		// One that cannot be written is the disk, and the attach would end with
		// a claim nothing here remembers.
		if _, loadErr := store.LoadClaims(identity.NodeID); loadErr == nil {
			return Attached{}, fmt.Errorf("%w: %v", ErrClaimNotRecorded, err)
		}
	}

	attached, err := Attach(ctx, client, base, identity, e)
	if err != nil {
		var refused *AttachError
		if errors.As(err, &refused) && refused.Definite() && refused.Reason != "already_claimed" {
			_ = store.DropClaim(identity.NodeID, e.EnrollmentID)
		}
		return Attached{}, err
	}

	// The network is a nicety for what a person is told later. The claim is
	// already on record.
	_ = store.SetClaimNetwork(identity.NodeID, e.EnrollmentID, attached.NetworkID)
	return attached, nil
}
