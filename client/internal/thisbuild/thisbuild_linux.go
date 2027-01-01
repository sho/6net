package thisbuild

import (
	"context"
	"fmt"
	"os"
)

// Running is the build this process is running.
//
// /proc/self/exe is the program itself and not a path to it: it opens the
// file this process was started from whatever has become of its name. Most
// kernels refuse to have that file written to while it runs, and where one
// does not, what was written is what this process is running by then as well.
// So a copy of it needs no confirming. Without /proc there is no Running.
func Running() (*Build, error) {
	f, err := os.Open("/proc/self/exe")
	if err != nil {
		return nil, fmt.Errorf("opening the program that is running: %w", err)
	}
	return &Build{File: f, Confirm: func(context.Context, string) error { return nil }}, nil
}
