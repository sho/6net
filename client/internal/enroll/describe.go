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

// Description is what the control plane says an enrolment is for, which is
// everything a person agrees to by presenting it.
//
// NetworkID, NetworkName and NetworkSlug are the organisation the enrolment was
// made in. Networks is every network the device would be put in now, that one
// among them. An enrolment that is a person's puts the device in every
// organisation the person belongs to, and the device then follows the person:
// one they join later has it too. Names and slugs are text for a person,
// cleaned here, and either may be empty.
type Description struct {
	NetworkID   string
	NetworkName string
	NetworkSlug string
	// Person reports an enrolment that is a person's and not a machine's.
	Person   bool
	Networks []DescribedNetwork
}

// DescribedNetwork is one network a description names.
type DescribedNetwork struct {
	ID   string
	Name string
	Slug string
}

const (
	// maxDescription bounds the answer read. A person in many organisations has
	// a long one, and it is still a list of names.
	maxDescription = 256 << 10
	// maxDescribedNetworks is the longest list taken for a description. A longer
	// one is not read as one: nothing is agreed to on a list cut short.
	maxDescribedNetworks = 512
)

// ErrNoDescription reports a control plane that has no way to say what an
// enrolment is for: one from before DescribePath existed. Nothing was spent,
// and nothing is known about what the enrolment grants, so nobody is asked to
// agree to it.
var ErrNoDescription = errors.New("this 6net cannot say what the enrolment grants, so this machine was not added with it; nothing was added and the enrolment was not used")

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

// ErrDescription is an answer that does not say, whole, what would be agreed
// to. It is not taken for a control plane that cannot be asked: that one is
// said to a person as such, and this one may have left something out.
var ErrDescription = errors.New("6net's answer about the enrolment could not be read, so what it would add this machine to is not known; the enrolment was not used")

// description reads the control plane's answer. It is an answer only when it
// says everything: whether the enrolment is a person's, and every network,
// with the enrolment's own among them.
func description(body io.Reader, nonce string) (Description, error) {
	var answer struct {
		NetworkID   string `json:"network_id"`
		NetworkName string `json:"network_name"`
		NetworkSlug string `json:"network_slug"`
		Person      *bool  `json:"person"`
		Networks    []struct {
			ID   string `json:"id"`
			Name string `json:"name"`
			Slug string `json:"slug"`
		} `json:"networks"`
	}
	raw, err := io.ReadAll(io.LimitReader(body, maxDescription+1))
	if err != nil || len(raw) > maxDescription || json.Unmarshal(raw, &answer) != nil {
		return Description{}, ErrDescription
	}
	if Plain(answer.NetworkID, nonce) == "" || answer.Person == nil ||
		len(answer.Networks) == 0 || len(answer.Networks) > maxDescribedNetworks {
		return Description{}, ErrDescription
	}

	described := Description{
		NetworkID:   answer.NetworkID,
		NetworkName: Label(answer.NetworkName, nonce),
		NetworkSlug: Label(answer.NetworkSlug, nonce),
		Person:      *answer.Person,
	}
	home, seen := false, map[string]bool{}
	for _, network := range answer.Networks {
		if Plain(network.ID, nonce) == "" || seen[network.ID] {
			return Description{}, ErrDescription
		}
		seen[network.ID] = true
		home = home || network.ID == answer.NetworkID
		described.Networks = append(described.Networks, DescribedNetwork{
			ID: network.ID, Name: Label(network.Name, nonce), Slug: Label(network.Slug, nonce),
		})
	}
	// A machine's enrolment is for its one network, and any enrolment is for
	// its own.
	if !home || (!described.Person && len(described.Networks) != 1) {
		return Description{}, ErrDescription
	}
	return described, nil
}

// Describe asks the control plane what an enrolment is for, as the node that
// would be added with it. The answer is authenticated the way an attach is: by
// the node's credential, over the node's own hop to the gateway, with the
// nonce to show the enrolment was handed to this device. Nothing is spent.
//
// A refusal is the control plane saying the enrolment cannot be used here: it
// says the same of one that was never made, one that has been used or has
// expired, and one that is for something else. ErrNoDescription is a control
// plane that cannot be asked.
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
		return description(response.Body, e.Nonce)

	case http.StatusNotFound, http.StatusMethodNotAllowed, http.StatusNotImplemented:
		return Description{}, ErrNoDescription

	case http.StatusForbidden:
		return Description{}, exitcodes.Wrap(exitcodes.EnrollRefused, attachRefusal(response))

	case http.StatusUpgradeRequired:
		return Description{}, exitcodes.Wrap(exitcodes.CapverTooOld, tooOld(response))

	case http.StatusConflict, http.StatusUnprocessableEntity, http.StatusBadRequest:
		return Description{}, exitcodes.Wrap(exitcodes.Usage, attachRefusal(response))

	default:
		return Description{}, attachRefusal(response)
	}
}
