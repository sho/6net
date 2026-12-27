package state

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"

	"golang.org/x/sys/unix"
)

// A device that is already on 6net is given to a second tenant by presenting
// that tenant's enrolment over the overlay, with the device's own credential.
// The process that holds the overlay session is the daemon, and the process a
// person types the enrolment into is not, so the enrolment crosses between
// them here: one file in, one file out.
//
//   - attachFile is the handoff. It holds a nonce, so it is created 0600, whole
//     and at once, and only where nothing is waiting already. The daemon takes
//     it by renaming it away, which is the one moment that decides whether it
//     was the daemon's or was withdrawn, and deletes it before it does anything
//     with what it read.
//   - attachOutcomeFile is the answer. It never holds the nonce.
//
// Only the owner of the state directory can put a file in it, and the owner
// can read the node's credential, so a handoff says nothing a credential
// holder could not say itself.
const (
	attachFile        = "attach.json"
	attachOfferFile   = ".attach.offer"
	attachTakenFile   = ".attach.taken"
	attachOutcomeFile = "attach-outcome.json"
)

// ErrAttachPending reports that a handoff is already waiting to be taken.
var ErrAttachPending = errors.New("an enrolment is already waiting for the daemon")

// AttachRequest is the handoff: an enrolment for the running daemon to present.
type AttachRequest struct {
	// ID ties the outcome to this request. It is not a secret.
	ID string `json:"id"`
	// Via is how the claim is to be recorded: ViaLogin or ViaEnrollment.
	Via        string     `json:"via"`
	Enrollment Enrollment `json:"enrollment"`
}

// String renders the request without the enrolment's secrets.
func (r AttachRequest) String() string {
	return fmt.Sprintf("attach request %s (%s, via %s)", r.ID, r.Enrollment, r.Via)
}

// How an attach ended.
const (
	// AttachAttached: the control plane gave this device to the enrolment's
	// tenant.
	AttachAttached = "attached"
	// AttachRefused: the control plane answered, and the answer was no.
	AttachRefused = "refused"
	// AttachDiscarded: the daemon would not present the enrolment. It was not
	// spent.
	AttachDiscarded = "discarded"
	// AttachFailed: the enrolment was presented and no answer came back that
	// settles it. It may have been spent.
	AttachFailed = "failed"
)

// AttachOutcome is what the daemon says happened. It has no field a nonce
// could be put in.
type AttachOutcome struct {
	ID           string `json:"id"`
	EnrollmentID string `json:"enrollment_id"`
	Result       string `json:"result"`
	// Reason is one word from a fixed vocabulary, or empty.
	Reason    string `json:"reason,omitempty"`
	Status    int    `json:"status,omitempty"`
	NodeID    string `json:"node_id,omitempty"`
	NetworkID string `json:"network_id,omitempty"`
	At        string `json:"at"`
}

// OfferAttach leaves an enrolment for the running daemon. It refuses when one
// is waiting already, and never replaces it.
func (s *Store) OfferAttach(request AttachRequest) error {
	// The whole file under a name nothing reads, then a link to the name the
	// daemon takes: a link fails where a rename would replace, so the file
	// appears complete, with its mode, and only where there was none.
	if err := s.writeJSON(attachOfferFile, request, filePerm); err != nil {
		return err
	}
	defer os.Remove(filepath.Join(s.Dir, attachOfferFile))

	err := os.Link(filepath.Join(s.Dir, attachOfferFile), filepath.Join(s.Dir, attachFile))
	if errors.Is(err, os.ErrExist) {
		return ErrAttachPending
	}
	if err != nil {
		return fmt.Errorf("leaving the enrolment for the daemon: %w", err)
	}
	return nil
}

// WithdrawAttach takes a handoff back. True means it was still waiting, so
// nothing presented it; false means it was gone, which is the daemon having
// taken it.
func (s *Store) WithdrawAttach() (bool, error) {
	err := os.Remove(filepath.Join(s.Dir, attachFile))
	if errors.Is(err, os.ErrNotExist) {
		return false, nil
	}
	if err != nil {
		return false, fmt.Errorf("withdrawing the enrolment: %w", err)
	}
	return true, nil
}

// TakeAttach is the daemon's: it takes the waiting handoff, if there is one,
// and deletes it before returning what it held. A handoff is taken once.
//
// One that is not a private regular file of this account's is deleted unread.
func (s *Store) TakeAttach() (AttachRequest, bool, error) {
	taken := filepath.Join(s.Dir, attachTakenFile)
	if err := os.Rename(filepath.Join(s.Dir, attachFile), taken); err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return AttachRequest{}, false, nil
		}
		return AttachRequest{}, false, fmt.Errorf("taking the enrolment: %w", err)
	}
	defer os.Remove(taken)

	var stat unix.Stat_t
	if err := unix.Lstat(taken, &stat); err != nil {
		return AttachRequest{}, false, fmt.Errorf("inspecting the enrolment: %w", err)
	}
	if stat.Mode&unix.S_IFMT != unix.S_IFREG || stat.Mode&0o077 != 0 || int(stat.Uid) != os.Geteuid() {
		return AttachRequest{}, false, errors.New("the enrolment left for the daemon was not a private file of this account's; it was deleted unread")
	}

	var request AttachRequest
	if err := s.readJSON(attachTakenFile, &request); err != nil {
		// The parse error could quote the file, and the file holds a nonce.
		return AttachRequest{}, false, errors.New("the enrolment left for the daemon could not be read; it was deleted")
	}
	if err := os.Remove(taken); err != nil {
		return AttachRequest{}, false, fmt.Errorf("deleting the enrolment before presenting it: %w", err)
	}
	return request, true, nil
}

// DiscardStaleAttach deletes what a process that stopped halfway left behind:
// a handoff a daemon had taken and not yet deleted, and one a command had
// written and not yet offered. Neither is presented.
func (s *Store) DiscardStaleAttach() error {
	for _, name := range []string{attachTakenFile, attachOfferFile} {
		if err := os.Remove(filepath.Join(s.Dir, name)); err != nil && !errors.Is(err, os.ErrNotExist) {
			return fmt.Errorf("removing %s: %w", name, err)
		}
	}
	return nil
}

// SaveAttachOutcome writes what happened to a handoff.
func (s *Store) SaveAttachOutcome(outcome AttachOutcome) error {
	return s.writeJSON(attachOutcomeFile, outcome, filePerm)
}

// LoadAttachOutcome reads the last outcome. None is os.ErrNotExist.
func (s *Store) LoadAttachOutcome() (AttachOutcome, error) {
	var outcome AttachOutcome
	if err := s.readJSON(attachOutcomeFile, &outcome); err != nil {
		return AttachOutcome{}, err
	}
	return outcome, nil
}

// ClearAttachOutcome forgets the last outcome.
func (s *Store) ClearAttachOutcome() error {
	if err := os.Remove(filepath.Join(s.Dir, attachOutcomeFile)); err != nil && !errors.Is(err, os.ErrNotExist) {
		return fmt.Errorf("removing %s: %w", attachOutcomeFile, err)
	}
	return nil
}
