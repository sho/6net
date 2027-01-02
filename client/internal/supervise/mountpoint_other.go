//go:build !linux

package supervise

// mountedOn is false: macOS mounts on directories alone (mount(2)).
func mountedOn(string) bool { return false }
