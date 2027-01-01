// Package thisbuild is the build this process is running: its bytes, for an
// install that places them, and the means to tell that a copy made of them is
// that build and no other.
//
// The path a program was started from is no answer to either. Whatever is at
// that path now is another file once an update, or anybody who can write
// there, has put one in its place.
package thisbuild

import (
	"context"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"syscall"
)

var (
	// ErrUnconfirmed is a copy that was asked about and not confirmed. The
	// file it was read from is not the one this process was started from any
	// more, or the program is of a kind that no copy of can be confirmed: a
	// universal binary, or the main executable of an app bundle.
	ErrUnconfirmed = errors.New("the copy made of this program could not be confirmed as the build that is running")
	// ErrUnsigned is a copy nobody can answer for, because the build that is
	// running has no code signature to know it by. Only macOS on Intel runs
	// such a build.
	ErrUnsigned = errors.New("this build has no code signature")
)

// Build is a program to copy, open once: everything that is read of it is
// read from File.
type Build struct {
	File *os.File
	// Confirm answers for a copy that was made of File, at a path that
	// nobody but this process's user can change: nil when it is the build it
	// should be, ErrUnconfirmed when that is not so, ErrUnsigned when there is no
	// telling, and another error when the question could not be asked.
	Confirm func(ctx context.Context, copied string) error
}

// Named is a program that somebody chose by its path. It is whatever that
// path leads to when it is opened, a symbolic link followed, and there is
// nothing else to hold a copy of it to.
func Named(path string) (*Build, error) {
	f, err := openRegular(path)
	if err != nil {
		return nil, err
	}
	return &Build{File: f, Confirm: func(context.Context, string) error { return nil }}, nil
}

// openRegular opens a regular file and nothing else. It is the open file that
// is looked at, and not the path again. A pipe is opened without waiting for
// somebody to write to it, and then refused.
func openRegular(path string) (*os.File, error) {
	f, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NONBLOCK, 0)
	if err != nil {
		return nil, err
	}
	info, err := f.Stat()
	if err == nil && !info.Mode().IsRegular() {
		err = &fs.PathError{Op: "open", Path: path, Err: fmt.Errorf("not a regular file (%s)", info.Mode().Type())}
	}
	if err != nil {
		f.Close()
		return nil, err
	}
	return f, nil
}
