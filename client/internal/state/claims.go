package state

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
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
	// ViaUnknown stands for whatever made an identity that had no record when
	// it was first added to something else: an identity from before the
	// record existed. It is never what `6net login` is taken to have made.
	ViaUnknown = "unknown"
)

// ErrNoClaims reports that the directory holds no claims record for the node
// asked about.
var ErrNoClaims = errors.New("no claims record")

// Claim is one time this device was given to somebody.
type Claim struct {
	// Via is ViaLogin, ViaEnrollment or ViaUnknown.
	Via string `json:"via"`
	// EnrollmentID is the enrolment that made the claim. It is not a secret.
	EnrollmentID string `json:"enrollment_id,omitempty"`
	// NetworkID is the network the control plane said the device joined, once
	// it has said so.
	NetworkID string `json:"network_id,omitempty"`
	// At is when the claim was written down here, RFC 3339.
	At string `json:"at,omitempty"`
	// Uncertain marks a claim written down before its enrolment was presented
	// that the control plane has not yet said it made. It is read as a claim
	// that stands: the answer may have been lost on the way back.
	Uncertain bool `json:"uncertain,omitempty"`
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
		if claim.Via != ViaLogin && claim.Via != ViaEnrollment && claim.Via != ViaUnknown {
			return nil, fmt.Errorf("%s names a claim made in a way this program does not know", claimsFile)
		}
	}
	return document.Claims, nil
}

// The record is what decides whether a key is deleted, so every write of it is
// on disk before it is relied on.
func (s *Store) saveClaims(nodeID string, claims []Claim) error {
	return s.writeDurable(claimsFile, claimsDocument{Version: claimsVersion, NodeID: nodeID, Claims: claims}, filePerm)
}

// StartClaims begins the record for a new identity with the join that made
// it, replacing whatever an earlier identity left.
func (s *Store) StartClaims(nodeID string, first Claim) error {
	return s.saveClaims(nodeID, []Claim{first})
}

// RecordClaim writes a claim down before its enrolment is presented, as one
// the control plane has not confirmed, and reports whether this call is what
// put it there. A claim by the same enrolment that is on record already is
// left exactly as it is, and inserted is false: whatever made it, it was not
// this attempt, and this attempt has no business taking it back.
//
// An identity with no record gets one that begins with ViaUnknown, since what
// made it is not known and a record that began with this claim would say less
// than is true. A record that cannot be read is an error, and nothing is
// written over it.
func (s *Store) RecordClaim(nodeID string, claim Claim) (inserted bool, err error) {
	if nodeID == "" || claim.EnrollmentID == "" {
		return false, errors.New("a claim names a node and an enrolment")
	}
	claims, err := s.LoadClaims(nodeID)
	switch {
	case errors.Is(err, ErrNoClaims):
		claims = []Claim{{Via: ViaUnknown}}
	case err != nil:
		return false, err
	}
	for _, known := range claims {
		if known.EnrollmentID == claim.EnrollmentID {
			return false, nil
		}
	}
	claim.Uncertain = true
	if err := s.saveClaims(nodeID, append(claims, claim)); err != nil {
		return false, err
	}
	return true, nil
}

// ConfirmClaim marks a recorded claim as made, in the network the control
// plane named. A claim that is not there is left alone.
func (s *Store) ConfirmClaim(nodeID, enrollmentID, networkID string) error {
	claims, err := s.LoadClaims(nodeID)
	if errors.Is(err, ErrNoClaims) {
		return nil
	}
	if err != nil {
		return err
	}
	changed := false
	for i := range claims {
		if claims[i].EnrollmentID == enrollmentID && (claims[i].Uncertain || claims[i].NetworkID != networkID) {
			claims[i].Uncertain, claims[i].NetworkID = false, networkID
			changed = true
		}
	}
	if !changed {
		return nil
	}
	return s.saveClaims(nodeID, claims)
}

// DropClaim takes back a claim RecordClaim inserted and the control plane then
// refused, in so many words: the enrolment gave this device to nobody. Only an
// unconfirmed claim goes, and never the one that made the identity. The caller
// calls this only for a claim its own attempt inserted.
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
		if i == 0 || !claim.Uncertain || claim.EnrollmentID != enrollmentID {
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
	if err := s.remove(claimsFile); err != nil && !errors.Is(err, os.ErrNotExist) {
		return fmt.Errorf("removing %s: %w", claimsFile, err)
	}
	return nil
}

// OnlyLogin reports whether the record says, positively, that 6net's own
// accounts are the only thing nodeID was ever given to: there is a record
// about this node, it can be read, it is not empty, and every claim in it,
// confirmed or not, was made by `6net login`.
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

// maxClaims bounds what ClaimedWith reads. A record is a few hundred bytes
// for each time the device was given to somebody.
const maxClaims = 1 << 20

// ClaimedWith reports whether the record says the enrolment enrollmentID
// made a claim on nodeID, and answers the claim: the one that made the
// identity, or one that gave it to somebody after. A claim that is marked
// Uncertain is answered as it is: its enrolment was presented, and whether
// the control plane took it is not on record.
//
// It is for one question, an install's: whether an enrolment it is offered
// was used already for the identity in this directory. The reader is root,
// in the directory of the account the daemon runs as, so the record is read
// as a regular file in the directory itself, with no link followed
// (readRegular). And it only ever answers yes to a record it can read whole:
// no file, one that is no regular file, one that cannot be read or parsed,
// one of a version or a shape this program does not know, and one about
// another node are all "no record", and false. Nothing an account can put
// by the record's name stops an install that has no such claim to find.
func (s *Store) ClaimedWith(nodeID, enrollmentID string) (Claim, bool) {
	if nodeID == "" || enrollmentID == "" {
		return Claim{}, false
	}
	data, err := s.readRegular(claimsFile, maxClaims)
	if err != nil {
		return Claim{}, false
	}
	var document claimsDocument
	if json.Unmarshal(data, &document) != nil || document.Version != claimsVersion || document.NodeID != nodeID {
		return Claim{}, false
	}
	var found *Claim
	for i, claim := range document.Claims {
		if claim.Via != ViaLogin && claim.Via != ViaEnrollment && claim.Via != ViaUnknown {
			return Claim{}, false
		}
		// A claim that stands is answered before one that may.
		if claim.EnrollmentID == enrollmentID && (found == nil || found.Uncertain && !claim.Uncertain) {
			found = &document.Claims[i]
		}
	}
	if found == nil {
		return Claim{}, false
	}
	return *found, true
}
