package state

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"time"
)

// SetAside is what the status file held when a program began to say there that
// 6net's gateway is not confirmed (StateGatewayUnconfirmed), to put back when it
// has no more to say. Only a program that holds the state directory makes one.
type SetAside struct {
	store *Store
	// held is the file, byte for byte, and nil where there was none to keep.
	held []byte
	// left says that the file held a mark that an earlier program left.
	left bool
	// update is what it said of a release, which the mark goes on saying: a
	// program that is killed puts nothing back, and that is kept nowhere else.
	update *UpdateStatus
}

// SetStatusAside reads the status file to put back later. A mark of this kind
// that an earlier program left, as one that was killed does, is not kept: that
// program's wait is over.
func (s *Store) SetStatusAside() (*SetAside, error) {
	aside := &SetAside{store: s}
	held, err := s.readFile(statusFile)
	if errors.Is(err, os.ErrNotExist) {
		return aside, nil
	}
	if err != nil {
		return nil, err
	}
	aside.held = held
	var last Status
	if json.Unmarshal(held, &last) != nil {
		return aside, nil
	}
	aside.update = last.Update
	if last.State == StateGatewayUnconfirmed && last.Stopped == nil {
		aside.left = true
		if aside.held = nil; last.Update != nil {
			aside.held, err = json.Marshal(Status{Revision: NoRevision, Update: last.Update})
		}
	}
	return aside, err
}

// Mark writes that the gateway is not confirmed at now, and why where there is a
// reason to give (Status.GatewayReason). It does not ask for an identity.
func (a *SetAside) Mark(now time.Time, connector, reason string, enrollments *EnrollmentsStatus) error {
	return a.store.SaveStatus(Status{
		WrittenAt: now, Revision: NoRevision, State: StateGatewayUnconfirmed, GatewayReason: reason,
		Connector: connector, Enrollments: enrollments, Update: a.update,
	})
}

// PutBack makes the status file what it was, or removes it where there was none.
func (a *SetAside) PutBack() error {
	if a.held != nil {
		return a.store.writeBytes(statusFile, a.held, publicFilePerm, false)
	}
	if err := a.store.remove(statusFile); err != nil && !errors.Is(err, os.ErrNotExist) {
		return fmt.Errorf("removing %s: %w", statusFile, err)
	}
	return nil
}

// ClearUnconfirmed takes away a mark that an earlier program left, as one that
// was killed does, and changes nothing else.
func (s *Store) ClearUnconfirmed() error {
	aside, err := s.SetStatusAside()
	if err != nil || !aside.left {
		return err
	}
	return aside.PutBack()
}
