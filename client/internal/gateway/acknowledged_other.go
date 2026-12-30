//go:build !linux && !darwin

package gateway

// acknowledged cannot tell here, and a caller is then released when it ends
// its side or when its time is up.
func acknowledged(int) bool { return false }
