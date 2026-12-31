package state

import (
	"errors"
	"fmt"
	"os"
	"time"
)

// ingressFile is the overlay ingress filter as the daemon last knew it. It is
// a file of its own and not a field of status.json: that snapshot is written
// only once a config document has been applied, and the filter is in place,
// or missing, from the moment the node is up. Like status.json it holds no
// secret and anyone may read it.
const ingressFile = "ingress.json"

// ErrNoIngress is no ingress file: a node that is not running, or one with no
// such filter (userspace mode, a system that is not Linux).
var ErrNoIngress = errors.New("no overlay ingress filter status has been written")

// IngressStatus is the overlay ingress filter: the rules that accept traffic
// for the overlay's addresses, or from them, only from the overlay interface.
// Interface mode on Linux has it.
type IngressStatus struct {
	WrittenAt time.Time `json:"written_at"`
	// Installed says the rules are in the kernel. Reason says why not.
	Installed bool   `json:"installed"`
	Reason    string `json:"reason,omitempty"`
	// StartedWithout says, while the rules are not in the kernel, why the
	// daemon was started without them: it last ran in interface mode, or it
	// was told to (--allow-unfiltered-interface).
	StartedWithout string `json:"started_without,omitempty"`
	// Tables says which of the filter's two tables the rules are in: "both",
	// "owned" for the second alone, which the daemon's own socket owns, or
	// "first" for the first alone, which is the whole filter on a kernel
	// without table owners (before Linux 5.12). Lacking says why one of the
	// two is not there, where the kernel has both to give.
	Tables  string `json:"tables,omitempty"`
	Lacking string `json:"lacking,omitempty"`
	// What the rules have dropped since the daemon started: packets addressed
	// to the overlay, packets from it, and ICMPv6 errors about either, that
	// arrived on another interface; and packets for the overlay that this
	// machine was sending or forwarding out by another.
	DroppedToOverlay    uint64 `json:"dropped_to_overlay"`
	DroppedFromOverlay  uint64 `json:"dropped_from_overlay"`
	DroppedAboutOverlay uint64 `json:"dropped_about_overlay"`
	DroppedLeaving      uint64 `json:"dropped_leaving"`
	// Restored counts the times the daemon found the rules missing or changed
	// and put them back.
	Restored uint64 `json:"restored,omitempty"`
}

// SaveIngress writes the filter's status, readable by anyone.
func (s *Store) SaveIngress(status IngressStatus) error {
	return s.writeJSON(ingressFile, status, publicFilePerm)
}

// LoadIngress reads the filter's status, or ErrNoIngress.
func (s *Store) LoadIngress() (IngressStatus, error) {
	var status IngressStatus
	if err := s.readJSON(ingressFile, &status); err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return IngressStatus{}, ErrNoIngress
		}
		return IngressStatus{}, err
	}
	if status.WrittenAt.IsZero() {
		return IngressStatus{}, ErrNoIngress
	}
	return status, nil
}

// ClearIngress removes the filter's status: the node that wrote it has
// stopped, or has no filter. Removing what is not there is not an error.
func (s *Store) ClearIngress() error {
	if err := s.remove(ingressFile); err != nil && !errors.Is(err, os.ErrNotExist) {
		return fmt.Errorf("removing %s: %w", ingressFile, err)
	}
	return nil
}
