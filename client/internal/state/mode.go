package state

import (
	"errors"
	"fmt"
	"os"
	"time"
)

// modeFile is the mode this node last came up in: with the overlay on a
// kernel interface, or in userspace. The daemon writes it each time the node
// is up, and it goes with the identity (ClearIdentity).
//
// It is what a start without the overlay ingress filter is decided on. A node
// that was running in interface mode may be a machine that is reached only
// over the overlay, and is started without the filter, saying so, where the
// filter cannot be installed. A node that was not is refused: it has run in
// userspace mode until now, and can go on doing so.
const modeFile = "mode.json"

// ErrNoMode is no mode file.
var ErrNoMode = errors.New("no mode has been written")

// Mode is how a node last came up.
type Mode struct {
	// Interface is the kernel device the overlay was on, and empty for a node
	// that came up in userspace mode.
	Interface string `json:"interface"`
	// NodeID is the identity that came up. A record for another identity is
	// not this node's.
	NodeID string    `json:"node_id"`
	At     time.Time `json:"at"`
	// Changed is when an install had the node, which ran in userspace mode until
	// then, run in interface mode, and zero once the node has come up since. An
	// install writes it with no Interface: in that mode the node has not run.
	Changed time.Time `json:"changed,omitzero"`
}

// SaveMode writes how this node came up.
func (s *Store) SaveMode(mode Mode) error {
	return s.writeDurable(modeFile, mode, filePerm)
}

// LoadMode reads how this node last came up, or ErrNoMode.
func (s *Store) LoadMode() (Mode, error) {
	var mode Mode
	if err := s.readJSON(modeFile, &mode); err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return Mode{}, ErrNoMode
		}
		return Mode{}, err
	}
	if mode.At.IsZero() {
		return Mode{}, ErrNoMode
	}
	return mode, nil
}

// ClearMode removes the record. Removing what is not there is not an error.
func (s *Store) ClearMode() error {
	if err := s.remove(modeFile); err != nil && !errors.Is(err, os.ErrNotExist) {
		return fmt.Errorf("removing %s: %w", modeFile, err)
	}
	return nil
}

// RanOnInterface says whether this node last came up with the overlay on a
// kernel interface, and what says so.
//
// The mode file decides where there is one for this identity. Where there is
// no mode file the last status snapshot stands in: it has the interface's
// name, and none in userspace mode.
//
// The snapshot is written once a config document has been applied, so a node
// with neither file is taken for one that has not run in interface mode, and
// so is one whose snapshot is the mark of a revoked device. A file that cannot
// be read is no evidence, and the answer is no. That holds for a mode file
// that is there and cannot be read even where the last snapshot names an
// interface: the newer record is the one that counts, and the evidence then
// says that this is why.
//
// The evidence names the files looked in and what was found, for the person
// who has to decide what to do about a refusal.
func (s *Store) RanOnInterface() (ran bool, evidence string) {
	node, err := s.LoadNode()
	if err != nil {
		return false, "this node has no identity"
	}
	switch mode, err := s.LoadMode(); {
	case err == nil && mode.NodeID == node.NodeID:
		if mode.Interface == "" && !mode.Changed.IsZero() {
			return false, "it was changed from userspace mode on " + mode.Changed.UTC().Format(time.RFC3339) + ", and has not come up in interface mode since"
		}
		if mode.Interface == "" {
			return false, "it last came up in userspace mode, on " + mode.At.UTC().Format(time.RFC3339)
		}
		return true, "it last came up on " + mode.Interface + ", on " + mode.At.UTC().Format(time.RFC3339)
	case err == nil:
		return false, modeFile + ", the record of how it last came up, is another identity's"
	case !errors.Is(err, ErrNoMode):
		why := modeFile + ", the record of how it last came up, cannot be read (" + err.Error() + ")"
		if last, statusErr := s.LoadStatus(); statusErr == nil && last.State != StateRevoked && last.Interface != "" {
			why += "; its last status has it on " + last.Interface + ", which is not taken in place of a record that is there and unreadable"
		}
		return false, why
	}
	last, err := s.LoadStatus()
	switch {
	case errors.Is(err, ErrNoStatus):
		return false, "there is no record of it on a kernel interface: no " + modeFile + " and no " + statusFile
	case err != nil:
		return false, "there is no record of it on a kernel interface: no " + modeFile + ", and " + statusFile + " cannot be read"
	case last.State == StateRevoked:
		return false, "there is no record of it on a kernel interface: no " + modeFile + ", and " + statusFile + " is the mark of a revoked device"
	case last.Interface == "":
		return false, "there is no record of it on a kernel interface: no " + modeFile + ", and " + statusFile + " names no interface"
	}
	return true, "there is no " + modeFile + ", and its last status, of " + last.WrittenAt.UTC().Format(time.RFC3339) + ", has it on " + last.Interface
}
