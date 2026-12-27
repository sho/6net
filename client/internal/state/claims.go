package state

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
)

// claimsFile records how this machine's one identity came to be held: the
// join that made it, and every enrolment it was given to afterwards. A device
// is one node however many tenants have it, and the control plane does not
// tell one tenant about another, so this file is the only thing on the
// machine that can say whether ending one membership ends the device.
//
// It is read for one decision, and read conservatively: `6net logout` deletes
// the node key only when this file says, positively, that 6net's own accounts
// are all that ever held the device. A file that is missing (an identity from
// before the file existed), unreadable, about another node, or that names
// anything else means another tenant may hold it, and the key stays.
//
// It holds no secret. It is written 0600 like the rest because nothing reads
// it but this program.
const claimsFile = "claims.json"

const claimsVersion = 1

// How a claim on this device was made.
const (
	// ViaLogin is `6net login`: 6net's own accounts service enrolled or
	// attached the device.
	ViaLogin = "login"
	// ViaEnrollment is an enrolment handed to the device by anything else: an
	// enrolment file, or an embedding product.
	ViaEnrollment = "enrollment"
)

// ErrNoClaims reports that the directory holds no claims record for the node
// asked about.
var ErrNoClaims = errors.New("no claims record")

// Claim is one time this device was given to somebody.
type Claim struct {
	// Via is ViaLogin or ViaEnrollment.
	Via string `json:"via"`
	// EnrollmentID is the enrolment that made the claim. It is not a secret.
	EnrollmentID string `json:"enrollment_id,omitempty"`
	// NetworkID is the network the control plane said the device joined, once
	// it has said so.
	NetworkID string `json:"network_id,omitempty"`
	// At is when the claim was written down here, RFC 3339.
	At string `json:"at,omitempty"`
}

type claimsDocument struct {
	Version int `json:"version"`
	// NodeID is the node the record is about. A record about another node is
	// what an identity that went left behind, and says nothing about this one.
	NodeID string  `json:"node_id"`
	Claims []Claim `json:"claims"`
}

// LoadClaims reads the record for nodeID. A missing file, or one about another
// node, is ErrNoClaims; a file this program cannot read, or of a version or
// shape it does not know, is an error. Callers deciding whether to delete
// anything must treat every error the same way: as not knowing.
func (s *Store) LoadClaims(nodeID string) ([]Claim, error) {
	var document claimsDocument
	if err := s.readJSON(claimsFile, &document); err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil, ErrNoClaims
		}
		return nil, err
	}
	if document.Version != claimsVersion {
		return nil, fmt.Errorf("%s is version %d, which this program does not read", claimsFile, document.Version)
	}
	if nodeID == "" || document.NodeID != nodeID {
		return nil, ErrNoClaims
	}
	for _, claim := range document.Claims {
		if claim.Via != ViaLogin && claim.Via != ViaEnrollment {
			return nil, fmt.Errorf("%s names a claim made in a way this program does not know", claimsFile)
		}
	}
	return document.Claims, nil
}

func (s *Store) saveClaims(nodeID string, claims []Claim) error {
	return s.writeJSON(claimsFile, claimsDocument{Version: claimsVersion, NodeID: nodeID, Claims: claims}, filePerm)
}

// StartClaims begins the record for a new identity with the join that made
// it, replacing whatever an earlier identity left.
func (s *Store) StartClaims(nodeID string, first Claim) error {
	return s.saveClaims(nodeID, []Claim{first})
}

// AddClaim appends a claim to nodeID's record, once per enrolment.
//
// An identity with no record gets none here: the claim that made it is not
// known, and a record that began with this one would say less than is true.
// It stays without, which reads as "another tenant may hold it".
func (s *Store) AddClaim(nodeID string, claim Claim) error {
	claims, err := s.LoadClaims(nodeID)
	if errors.Is(err, ErrNoClaims) {
		return nil
	}
	if err != nil {
		return err
	}
	for _, known := range claims {
		if claim.EnrollmentID != "" && known.EnrollmentID == claim.EnrollmentID {
			return nil
		}
	}
	return s.saveClaims(nodeID, append(claims, claim))
}

// SetClaimNetwork fills in the network a recorded claim joined, once the
// control plane has answered. A claim that is not there is left alone.
func (s *Store) SetClaimNetwork(nodeID, enrollmentID, networkID string) error {
	claims, err := s.LoadClaims(nodeID)
	if errors.Is(err, ErrNoClaims) {
		return nil
	}
	if err != nil {
		return err
	}
	changed := false
	for i := range claims {
		if claims[i].EnrollmentID == enrollmentID && claims[i].NetworkID != networkID {
			claims[i].NetworkID = networkID
			changed = true
		}
	}
	if !changed {
		return nil
	}
	return s.saveClaims(nodeID, claims)
}

// DropClaim takes back a claim that was written down and then refused: the
// control plane said, in so many words, that the enrolment gave this device to
// nobody. The claim that made the identity is never dropped this way.
func (s *Store) DropClaim(nodeID, enrollmentID string) error {
	claims, err := s.LoadClaims(nodeID)
	if errors.Is(err, ErrNoClaims) {
		return nil
	}
	if err != nil {
		return err
	}
	kept := make([]Claim, 0, len(claims))
	for i, claim := range claims {
		if i == 0 || claim.EnrollmentID != enrollmentID {
			kept = append(kept, claim)
		}
	}
	if len(kept) == len(claims) {
		return nil
	}
	return s.saveClaims(nodeID, kept)
}

// ClearClaims forgets the record. Forgetting what is already forgotten is not
// an error.
func (s *Store) ClearClaims() error {
	if err := os.Remove(filepath.Join(s.Dir, claimsFile)); err != nil && !errors.Is(err, os.ErrNotExist) {
		return fmt.Errorf("removing %s: %w", claimsFile, err)
	}
	return nil
}

// OnlyLogin reports whether the record says, positively, that 6net's own
// accounts are the only thing nodeID was ever given to: there is a record
// about this node, it can be read, it is not empty, and every claim in it was
// made by `6net login`.
//
// False is not "another tenant holds it". It is "this program cannot say
// nobody else does", which is the answer for an identity older than the
// record and for a record that cannot be read.
func (s *Store) OnlyLogin(nodeID string) bool {
	claims, err := s.LoadClaims(nodeID)
	if err != nil || len(claims) == 0 {
		return false
	}
	for _, claim := range claims {
		if claim.Via != ViaLogin {
			return false
		}
	}
	return true
}
