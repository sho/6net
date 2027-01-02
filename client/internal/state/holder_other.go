//go:build !linux

package state

import (
	"errors"
	"os"
)

// holderOf is the process that holds a lock on the open directory d. This
// system keeps no table of locks to read, so none is ever named.
func holderOf(*os.File) LockHolder { return LockHolder{UID: -1} }

// holdersOf is every process that holds a lock on d: none here, as holderOf.
func holdersOf(*os.File) []LockHolder { return nil }

// lockedBy is LockedBy, which has nothing to read here.
func lockedBy(string) ([]LockHolder, error) {
	return nil, errors.New("this system keeps no table of locks that can be read")
}

// holderStands is asked on Linux alone.
func holderStands(*os.File) (LockHolder, standing) { return LockHolder{}, nobody }

// showsItsLock is asked on Linux alone.
func showsItsLock(*os.File) bool { return false }

// heldDirectories are the directories processes hold: none here, as
// holderOf.
func heldDirectories() []HeldDirectory { return nil }
