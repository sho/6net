//go:build !linux

package supervise

import (
	"os"

	"golang.org/x/sys/unix"
)

// walkFlags is how a name is opened where there is no way to open one only
// to look at it: for reading. No process's root is walked on such a system
// (there is no /proc), and a test's is the test's own.
const walkFlags = unix.O_RDONLY

// inProc reports whether the open directory dir is in a proc file system,
// which no system but Linux has one of that a process's root is walked in.
func inProc(dir *os.File) (bool, error) { return false, nil }
