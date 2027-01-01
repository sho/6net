package state

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
)

// enrollmentFile holds what `6net join --stage` was handed: the
// pre-exchange material a server needs to join, and nothing that identifies it
// yet. It lives only between that login and the first successful exchange —
// `serve` clears it once node.json exists — because it is a one-hour bearer of
// two secrets and a purged one is a re-enrollment, not a lost identity. Same
// directory, same 0711/0600 modes, same atomic write as the rest of the state.
const enrollmentFile = "enrollment.json"

// ErrNoEnrollment reports that this state directory holds no enrollment
// material: nobody has run `6net join --stage`, or the exchange already
// consumed it. It is deliberately not ErrNotEnrolled, which is the *other* side
// of the same moment — that one means "no node credential stored", and its
// answer is to exchange, where this one's is to log in again.
var ErrNoEnrollment = errors.New("no enrollment")

// IsNoEnrollment reports whether err means "no enrollment material stored".
func IsNoEnrollment(err error) bool { return errors.Is(err, ErrNoEnrollment) }

// Enrollment is the enrollment object the token response carries, as the
// server sent it.
//
// The preauth key and the nonce are the two secrets that buy a node identity,
// so this file is written 0600 in a 0711 directory and never logged — String
// redacts both, leaving an enrollment id and a head URL and nothing else. The
// gateway trio is present only when the organization has a placed gateway.
type Enrollment struct {
	// Origin is the trusted control origin for whole-device revocation.
	Origin       string `json:"origin,omitempty"`
	EnrollmentID string `json:"enrollment_id"`
	PreauthKey   string `json:"preauth_key"`
	Nonce        string `json:"nonce"`
	HeadURL      string `json:"head_url"`
	ExpiresAt    string `json:"expires_at"`
	GatewayAddr  string `json:"gateway_addr,omitempty"`
	GatewayPort  int    `json:"gateway_port,omitempty"`
	GatewayCA    string `json:"gateway_ca,omitempty"`
}

// String renders the enrollment without either secret.
//
// The receiver is a value so that %v on an Enrollment and on an *Enrollment
// both reach it — a redaction only one of the two spellings honours is a
// redaction that will be missed.
func (e Enrollment) String() string {
	return fmt.Sprintf(
		"enrollment %s (head %s, preauth key %s, nonce %s, expires %s)",
		e.EnrollmentID, e.HeadURL, redacted(e.PreauthKey), redacted(e.Nonce), e.ExpiresAt,
	)
}

// LoadEnrollment reads the stored enrollment material. A missing file, or one
// naming no preauth key, is ErrNoEnrollment.
func (s *Store) LoadEnrollment() (Enrollment, error) {
	var enrollment Enrollment
	if err := s.readJSON(enrollmentFile, &enrollment); err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return Enrollment{}, ErrNoEnrollment
		}
		return Enrollment{}, err
	}
	if enrollment.PreauthKey == "" {
		return Enrollment{}, ErrNoEnrollment
	}
	return enrollment, nil
}

// ErrEnrollmentNotAFile is enrollment material that is not a file in the
// state directory itself: a symbolic link by its name, a directory, a pipe, a
// socket, or a file that has another name as well.
var ErrEnrollmentNotAFile = errors.New("the staged enrollment is not a regular file in the state directory")

// maxEnrollment bounds what LoadStagedEnrollment reads. Real material is a
// few hundred bytes.
const maxEnrollment = 64 << 10

// EnrollmentReadable says whether e, as EnrollmentAnew writes it, is one
// LoadStagedEnrollment reads.
func EnrollmentReadable(e Enrollment) bool { return fits(e, maxEnrollment) }

// LoadStagedEnrollment is LoadEnrollment for a reader that is not the
// account the directory belongs to: an install, which runs as root and reads
// what is staged in the directory of the account the daemon runs as.
//
// What it reads is a regular file in the directory itself, with one name.
// Anything else by the file's name is ErrEnrollmentNotAFile: no link is
// followed, and no pipe is waited on. A file larger than any enrollment is
// not read to its end. One that does not parse is said to be no enrollment
// by where it stops being one, and with nothing of what is in it.
func (s *Store) LoadStagedEnrollment() (Enrollment, error) {
	path := filepath.Join(s.Dir, enrollmentFile)
	data, err := s.readRegular(enrollmentFile, maxEnrollment)
	// readRegular answers the error itself, never one that wraps it.
	other, notRegular := err.(*notRegularError)
	switch {
	case errors.Is(err, os.ErrNotExist):
		return Enrollment{}, ErrNoEnrollment
	case notRegular:
		return Enrollment{}, fmt.Errorf("%w: %s is %s", ErrEnrollmentNotAFile, path, other.kind)
	case errors.Is(err, errTooLarge):
		return Enrollment{}, fmt.Errorf("%s is larger than any enrollment", path)
	case err != nil:
		return Enrollment{}, err
	}
	var enrollment Enrollment
	if err := json.Unmarshal(data, &enrollment); err != nil {
		// Said without the decoder's own words, which quote what it read:
		// the file is another account's, and this is printed for root.
		return Enrollment{}, fmt.Errorf("parsing %s: it is not an enrollment as this program writes one%s", path, whereInJSON(err))
	}
	if enrollment.PreauthKey == "" {
		return Enrollment{}, ErrNoEnrollment
	}
	return enrollment, nil
}

// whereInJSON says where a document stopped being read, by its position
// alone, or nothing where the decoder does not say.
func whereInJSON(err error) string {
	switch at := err.(type) {
	case *json.SyntaxError:
		return fmt.Sprintf(" (it stops being JSON at byte %d)", at.Offset)
	case *json.UnmarshalTypeError:
		return fmt.Sprintf(" (a value of another kind than the field it is for, at byte %d)", at.Offset)
	}
	return ""
}

// SaveEnrollment writes the enrollment material, owner-readable only.
func (s *Store) SaveEnrollment(e Enrollment) error { return s.writeJSON(enrollmentFile, e, filePerm) }

// ClearEnrollment forgets the enrollment material, which `serve` does the
// moment the exchange has produced an identity. Forgetting what is already
// forgotten is not an error.
func (s *Store) ClearEnrollment() error {
	if err := s.remove(enrollmentFile); err != nil && !errors.Is(err, os.ErrNotExist) {
		return fmt.Errorf("removing %s: %w", enrollmentFile, err)
	}
	return s.clearUnfinishedEnrollments()
}

// clearUnfinishedEnrollments removes what a program that was stopped as it wrote
// an enrollment left of it, which holds the same secrets. The store writes files:
// a directory by such a name is not the store's, and is left with what is in it.
func (s *Store) clearUnfinishedEnrollments() error {
	names, err := s.names()
	if err != nil {
		return fmt.Errorf("looking for unfinished enrollments in %s: %w", s.Dir, err)
	}
	for _, name := range names {
		if of, ok := numbered(name); ok && of == "."+enrollmentFile {
			if err := s.unlink(name); err != nil {
				return fmt.Errorf("removing %s: %w", filepath.Join(s.Dir, name), err)
			}
		}
	}
	return nil
}

// Unexchanged requires an actual staged enrollment and an absent identity
// file. A damaged or unreadable node must still go through revocation.
func (s *Store) Unexchanged() bool {
	if err := s.lstat(nodeFile); !errors.Is(err, os.ErrNotExist) {
		return false
	}
	_, err := s.LoadEnrollment()
	return err == nil
}
