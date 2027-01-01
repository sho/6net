//go:build !darwin

package supervise

import "os"

// The check is macOS's (Options.directories). A test runs it on another
// system, which has neither of these to ask about.

var ignoresOwners = func(*os.File) (bool, error) { return false, nil }

var listAllowsChange = func(*os.File) (bool, error) { return false, nil }
