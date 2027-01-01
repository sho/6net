//go:build !linux

package supervise

import "os"

// Only Linux has a service user to give anything to. A test runs the handing
// over on another system, where it records what it would change.

func openToGive(in *os.File, name string) (*os.File, error) { return openToLook(in, name, 0) }

func giveOpen(f *os.File, uid, gid int) error { return f.Chown(uid, gid) }

func inheritsNothing(*os.File) error { return nil }
