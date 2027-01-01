//go:build !linux && !darwin

package thisbuild

import "errors"

// Running is the build this process is running, which only Linux and macOS
// can tell.
func Running() (*Build, error) {
	return nil, errors.New("finding the program that is running: not on this system")
}
