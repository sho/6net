package thisbuild

import (
	"context"
	"fmt"
	"os"
)

// Running is the build this process is running.
//
// /proc/self/exe is the program itself and not a path to it: it opens the
// file this process was started from whatever has become of its name, and
// the kernel lets nobody write to that file while it runs. So a copy of it
// needs no confirming. Without /proc there is no Running.
func Running() (*Build, error) {
	f, err := os.Open("/proc/self/exe")
	if err != nil {
		return nil, fmt.Errorf("opening the program that is running: %w", err)
	}
	return &Build{File: f, Confirm: func(context.Context, string) error { return nil }}, nil
}
