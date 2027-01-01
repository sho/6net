package state

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"

	"golang.org/x/sys/unix"
)

// What an install keeps of a state directory that it gives root. What is kept
// was written by another account, which may have any of its files open still. So
// what it says is read, checked by the install, and written into a file that
// root makes and that takes the old one's name: no file of that account's is
// root's afterwards. All of it goes through the directory the store holds.

// ToRewrite is the store for an install that writes what it reads anew, and lets
// go of the file it read. Everything it reads is a plain file in the directory
// itself: no link is followed and nothing is waited on. Another name of such a
// file stays with the old one, and is no reason not to read it.
func (s *Store) ToRewrite() *Store {
	to := *s
	to.rewrites = true
	return &to
}

// anew writes value as name, in a new file that is on disk before it has the
// name.
func (s *Store) anew(name string, value any, mode os.FileMode) error {
	if s.held == nil {
		return errNotHeld
	}
	data, err := json.Marshal(value)
	if err != nil {
		return fmt.Errorf("encoding %s: %w", name, err)
	}
	return WriteAnew(s.held, name, data, mode)
}

var errNotHeld = errors.New("the state directory is not held")

// WriteAnew has name be a new file with data in it, in the open directory in. A
// link by the name is replaced and not followed, and so is anything else. A
// directory is removed first, with what is in it.
func WriteAnew(in *os.File, name string, data []byte, mode os.FileMode) error {
	dir := int(in.Fd())
	tmp, unfinished, err := createIn(dir, in.Name(), "."+name+".")
	if err != nil {
		return fmt.Errorf("creating a temp file in %s: %w", in.Name(), err)
	}
	err = errors.Join(tmp.Chmod(mode), wrote(tmp, data), tmp.Sync(), tmp.Close())
	if err == nil {
		if err = unix.Renameat(dir, unfinished, dir, name); err == unix.EISDIR {
			if err = removeAllAt(dir, name); err == nil {
				err = unix.Renameat(dir, unfinished, dir, name)
			}
		}
	}
	if err != nil {
		unix.Unlinkat(dir, unfinished, 0)
		return fmt.Errorf("writing %s: %w", filepath.Join(in.Name(), name), err)
	}
	if err := in.Sync(); err != nil {
		return fmt.Errorf("writing %s to disk: %w", name, err)
	}
	return nil
}

func wrote(f *os.File, data []byte) error {
	_, err := f.Write(data)
	return err
}

// NodeAnew writes the identity.
func (s *Store) NodeAnew(node Node) error { return s.anew(nodeFile, node, filePerm) }

// EnrollmentAnew writes an enrollment that is staged in the directory already.
func (s *Store) EnrollmentAnew(e Enrollment) error { return s.anew(enrollmentFile, e, filePerm) }

// ClaimsAnew writes the record of who nodeID was given to.
func (s *Store) ClaimsAnew(nodeID string, claims []Claim) error {
	return s.anew(claimsFile, claimsDocument{Version: claimsVersion, NodeID: nodeID, Claims: claims}, filePerm)
}

// ModeAnew writes how the node last came up.
func (s *Store) ModeAnew(mode Mode) error { return s.anew(modeFile, mode, filePerm) }

// UpdateAnew writes a status file that holds where a release is told of, and
// nothing else: no daemon has written it, so it says nothing of one. It has no
// instant, which makes it no snapshot to whoever reads it (LoadStatus), and
// LoadUpdate reads what it does say.
func (s *Store) UpdateAnew(update UpdateStatus) error {
	return s.anew(statusFile, Status{Revision: NoRevision, Update: &update}, publicFilePerm)
}

// RemoveIn removes what is by name in the open directory in, with everything
// below it, and follows no link.
func RemoveIn(in *os.File, name string) error {
	if err := removeAllAt(int(in.Fd()), name); err != nil {
		return fmt.Errorf("removing %s: %w", filepath.Join(in.Name(), name), err)
	}
	return nil
}

// ReadIn is all of the plain file by name in the open directory in, which may be
// no longer than max. No link is followed and nothing is waited on.
func ReadIn(in *os.File, name string, max int) ([]byte, error) {
	return Opened(in, in.Name()).ToRewrite().readRegular(name, max)
}

// RemoveOwn removes one of the client's own names from the directory the store
// holds, with everything below it. A link is removed and not followed. A name
// that is not there is no error, and one that is not the client's is.
func (s *Store) RemoveOwn(name string) error {
	if !daemons(name) && name != LoginDir {
		return fmt.Errorf("%s is not one of the client's own names", name)
	}
	if s.held == nil {
		return errNotHeld
	}
	return RemoveIn(s.held, name)
}

// ErrClaimsNotRead is a record of who a node was given to (claims.json) that is
// there and cannot be kept: it is no plain file, or not a record this program
// reads.
var ErrClaimsNotRead = errors.New("the record of who this device was given to cannot be read")

// LoadClaimsInPlace is LoadClaims for an install that is to write the record
// anew. What it reads is a plain file in the directory itself, and no link is
// followed. A record that is not there, or is about another node, is
// ErrNoClaims, and one that cannot be kept is ErrClaimsNotRead: without it the
// device would be taken for one that others may hold too.
func (s *Store) LoadClaimsInPlace(nodeID string) ([]Claim, error) {
	path := filepath.Join(s.Dir, claimsFile)
	data, err := s.readRegular(claimsFile, maxClaims)
	// readRegular answers the error itself, never one that wraps it.
	other, notRegular := err.(*notRegularError)
	switch {
	case errors.Is(err, os.ErrNotExist):
		return nil, ErrNoClaims
	case notRegular:
		return nil, fmt.Errorf("%w: %s is %s", ErrClaimsNotRead, path, other.kind)
	case errors.Is(err, errTooLarge):
		return nil, fmt.Errorf("%w: %s is larger than any this program writes", ErrClaimsNotRead, path)
	case err != nil:
		return nil, err
	}
	var document claimsDocument
	if err := json.Unmarshal(data, &document); err != nil {
		return nil, fmt.Errorf("%w: %s is not one as this program writes it%s", ErrClaimsNotRead, path, whereInJSON(err))
	}
	if document.Version != claimsVersion {
		return nil, fmt.Errorf("%w: %s is version %d, which this program does not read", ErrClaimsNotRead, path, document.Version)
	}
	if nodeID == "" || document.NodeID != nodeID {
		return nil, ErrNoClaims
	}
	for _, claim := range document.Claims {
		if !claim.plain() {
			return nil, fmt.Errorf("%w: %s holds a claim this program does not write", ErrClaimsNotRead, path)
		}
	}
	if !fits(document, maxClaims) {
		return nil, fmt.Errorf("%w: %s is larger than any this program writes", ErrClaimsNotRead, path)
	}
	return document.Claims, nil
}

// maxClaimField is more than any field of a claim is long.
const maxClaimField = 256

// plain says whether the claim is one this program could have written down.
func (c Claim) plain() bool {
	if c.Via != ViaLogin && c.Via != ViaEnrollment && c.Via != ViaUnknown {
		return false
	}
	for _, field := range []string{c.EnrollmentID, c.NetworkID, c.At} {
		if len(field) > maxClaimField {
			return false
		}
		for _, r := range field {
			if r < 0x20 || r == 0x7f {
				return false
			}
		}
	}
	return true
}

// LoadUpdateInPlace is LoadUpdate for an install: a plain file in the directory
// itself, and nil for anything else. What it answers has been checked by nobody.
func (s *Store) LoadUpdateInPlace() *UpdateStatus {
	data, err := s.readRegular(statusFile, maxStatus)
	if err != nil {
		return nil
	}
	var status struct {
		Update *UpdateStatus `json:"update"`
	}
	if json.Unmarshal(data, &status) != nil {
		return nil
	}
	return status.Update
}

// maxStatus bounds what LoadUpdateInPlace reads. A snapshot names a node's peers
// and its services.
const maxStatus = 16 << 20
