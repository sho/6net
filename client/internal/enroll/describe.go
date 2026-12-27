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
	"unicode"
	"unicode/utf8"

	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/overlayhttp"
	"github.com/sho/6net/client/internal/state"
	"github.com/sho/6net/client/internal/version"
)

// DescribePath is where a device that is on 6net already asks what an
// enrolment is for, before deciding to present it. Asking spends nothing.
const DescribePath = "/overlay/enroll/describe"

// Description is what the control plane says an enrolment is for: the
// organisation's network. The name and slug are text for a person, cleaned
// here, and either may be empty.
type Description struct {
	NetworkID   string
	NetworkName string
	NetworkSlug string
}

// ErrNoDescription reports a control plane that has no way to say what an
// enrolment is for: one from before DescribePath existed. Nothing was spent,
// and nothing is known about the enrolment's organisation.
var ErrNoDescription = errors.New("this 6net does not say which organisation an enrolment is for")

const labelLength = 80

// Label cleans text a control plane sent for a person to read: one line of
// printable characters, of a bounded length, that shares nothing of any size
// with the nonce. Text that is not that is dropped whole.
func Label(value, nonce string) string {
	value = strings.TrimSpace(value)
	if value == "" || !utf8.ValidString(value) || utf8.RuneCountInString(value) > labelLength {
		return ""
	}
	for _, r := range value {
		if !unicode.IsPrint(r) {
			return ""
		}
	}
	if sharesWith(value, nonce) {
		return ""
	}
	return value
}

// sharesWith reports whether value holds eight bytes in a row that the nonce
// also holds. A label is not a way for a piece of a nonce to reach a file.
func sharesWith(value, nonce string) bool {
	const run = 8
	for i := 0; i+run <= len(value); i++ {
		if strings.Contains(nonce, value[i:i+run]) {
			return true
		}
	}
	return false
}

// Describe asks the control plane what an enrolment is for, as the node that
// would be added with it. The answer is authenticated the way an attach is: by
// the node's credential, over the node's own hop to the gateway, with the
// nonce to show the enrolment was handed to this device. Nothing is spent.
//
// A refusal is the control plane saying the enrolment would not be accepted
// either. ErrNoDescription is a control plane that cannot be asked.
func Describe(ctx context.Context, client overlayhttp.Client, base string, identity state.Node, e state.Enrollment) (Description, error) {
	if !UUID(e.EnrollmentID) || e.Nonce == "" {
		return Description{}, exitcodes.Wrap(exitcodes.Usage, errors.New("incomplete enrolment"))
	}
	if identity.NodeID == "" || identity.NodeCredential == "" {
		return Description{}, exitcodes.Wrap(exitcodes.Usage, state.ErrNotEnrolled)
	}

	ctx, cancel := context.WithTimeout(ctx, exchangeTimeout)
	defer cancel()

	body, err := json.Marshal(map[string]string{"enrollment_id": e.EnrollmentID, "nonce": e.Nonce})
	if err != nil {
		return Description{}, errors.New("enroll: encoding the question")
	}
	request, err := http.NewRequestWithContext(ctx, http.MethodPost, base+DescribePath, bytes.NewReader(body))
	if err != nil {
		return Description{}, errors.New("enroll: building the question")
	}
	request.Header.Set("Content-Type", "application/json")
	request.Header.Set("Accept", "application/json")
	request.Header.Set("Authorization", "Bearer "+identity.NodeCredential)
	request.Header.Set("X-Node-Capver", strconv.Itoa(version.NodeCapver))

	response, err := client.Do(request)
	if err != nil {
		// A transport error names the URL and never the body or a header.
		return Description{}, fmt.Errorf("enroll: asking what the enrolment is for at %s: %w", base+DescribePath, err)
	}
	defer response.Body.Close()

	switch response.StatusCode {
	case http.StatusOK:
		var answer struct {
			NetworkID   string `json:"network_id"`
			NetworkName string `json:"network_name"`
			NetworkSlug string `json:"network_slug"`
		}
		raw, err := io.ReadAll(io.LimitReader(response.Body, maxErrorBody))
		if err != nil || json.Unmarshal(raw, &answer) != nil || Plain(answer.NetworkID, e.Nonce) == "" {
			return Description{}, errors.New("enroll: the answer about the enrolment could not be read")
		}
		return Description{
			NetworkID:   answer.NetworkID,
			NetworkName: Label(answer.NetworkName, e.Nonce),
			NetworkSlug: Label(answer.NetworkSlug, e.Nonce),
		}, nil

	case http.StatusNotFound, http.StatusMethodNotAllowed, http.StatusNotImplemented:
		return Description{}, ErrNoDescription

	case http.StatusForbidden:
		return Description{}, exitcodes.Wrap(exitcodes.EnrollRefused, attachRefusal(response))

	case http.StatusUpgradeRequired:
		return Description{}, exitcodes.Wrap(exitcodes.CapverTooOld, capverTooOld(response))

	case http.StatusConflict, http.StatusUnprocessableEntity, http.StatusBadRequest:
		return Description{}, exitcodes.Wrap(exitcodes.Usage, attachRefusal(response))

	default:
		return Description{}, attachRefusal(response)
	}
}
