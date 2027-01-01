//go:build !linux && !darwin

package thisbuild

import (
	"context"
	"errors"
	"io"
)

var errNoBuild = errors.New("finding the program that is running: not on this system")

// Running is the build this process is running, which only Linux and macOS
// can tell.
func Running() (*Build, error) {
	return nil, errNoBuild
}

// Program is the build this process is running as something to start.
func Program(context.Context, string, io.Writer) (program string, done func(), err error) {
	return "", nil, errNoBuild
}
