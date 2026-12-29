package state

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"

	"golang.org/x/sys/unix"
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
// socket.
var ErrEnrollmentNotAFile = errors.New("the staged enrollment is not a regular file in the state directory")

// maxEnrollment bounds what LoadStagedEnrollment reads. Real material is a
// few hundred bytes.
const maxEnrollment = 64 << 10

// LoadStagedEnrollment is LoadEnrollment for a reader that is not the
// account the directory belongs to: an install, which runs as root and reads
// what is staged in the directory of the account the daemon runs as.
//
// What it reads is a regular file in the directory itself. A symbolic link by
// the file's name is not followed, and is ErrEnrollmentNotAFile, as is
// anything else there that is no regular file. The account whose directory
// it is can put a link there to any file on the machine, and a reader that
// followed it would read that file as root and take what it said for the
// enrollment staged here. A pipe is not waited on, and a file larger than any
// enrollment is not read to its end.
func (s *Store) LoadStagedEnrollment() (Enrollment, error) {
	path := filepath.Join(s.Dir, enrollmentFile)
	const flags = unix.O_RDONLY | unix.O_NOFOLLOW | unix.O_NONBLOCK
	var fd int
	var err error
	if dir, ok := s.at(); ok {
		fd, err = openat(dir, enrollmentFile, flags)
	} else {
		fd, err = openat(unix.AT_FDCWD, path, flags)
	}
	switch {
	case err == unix.ENOENT:
		return Enrollment{}, ErrNoEnrollment
	case err == unix.ELOOP || err == unix.EMLINK:
		// What an open that follows no link answers for a link.
		return Enrollment{}, fmt.Errorf("%w: %s is a symbolic link", ErrEnrollmentNotAFile, path)
	case err == unix.ENXIO || err == unix.EOPNOTSUPP:
		// What an open answers for a socket: the first on Linux, the second
		// on macOS.
		return Enrollment{}, fmt.Errorf("%w: %s is a socket", ErrEnrollmentNotAFile, path)
	case err != nil:
		return Enrollment{}, &os.PathError{Op: "open", Path: path, Err: err}
	}
	f := os.NewFile(uintptr(fd), path)
	defer f.Close()
	info, err := f.Stat()
	if err != nil {
		return Enrollment{}, err
	}
	if !info.Mode().IsRegular() {
		return Enrollment{}, fmt.Errorf("%w: %s is %s", ErrEnrollmentNotAFile, path, kindOf(info.Mode()))
	}
	data, err := io.ReadAll(io.LimitReader(f, maxEnrollment+1))
	if err != nil {
		return Enrollment{}, fmt.Errorf("reading %s: %w", path, err)
	}
	if len(data) > maxEnrollment {
		return Enrollment{}, fmt.Errorf("%s is larger than any enrollment", path)
	}
	var enrollment Enrollment
	if err := json.Unmarshal(data, &enrollment); err != nil {
		return Enrollment{}, fmt.Errorf("parsing %s: %w", path, err)
	}
	if enrollment.PreauthKey == "" {
		return Enrollment{}, ErrNoEnrollment
	}
	return enrollment, nil
}

// kindOf says what a thing that is no regular file is.
func kindOf(mode os.FileMode) string {
	switch {
	case mode.IsDir():
		return "a directory"
	case mode&os.ModeNamedPipe != 0:
		return "a pipe"
	case mode&os.ModeDevice != 0:
		return "a device"
	}
	return "not a regular file"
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
