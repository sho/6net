package main

import (
	"errors"
	"fmt"
	"io/fs"
)

// unreadIdentity is what `join` and `login` answer when the state directory
// has an identity they could not load, for any reason but there being none.
//
// Both go on as for a machine that is not on 6net when there is no identity.
// One that is there and cannot be read is not that: the machine may be on
// 6net as another account's device, as it is when the service keeps its
// state as root and the command is run without sudo. Nothing gets such an
// account further (the directory, the service and the interface each refuse
// it before anything is written or sent), so the answer is the one a person
// can act on, given first: whose the identity is, and to run as its owner.
func unreadIdentity(dir string, err error) error {
	if errors.Is(err, fs.ErrPermission) {
		return fmt.Errorf("the state directory %s holds an identity this account may not read (%w). Run this as the account that owns it, or give a state directory of your own with --state-dir. Nothing was changed", dir, err)
	}
	return fmt.Errorf("the state directory %s holds an identity that could not be read: %w. Nothing was changed", dir, err)
}
