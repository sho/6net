package thisbuild

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
)

// copies is where Program makes its directory. It is not TMPDIR, which is the
// caller's word; anybody can write here, and nobody can rename or remove what
// is another's (the sticky bit).
var copies = "/private/tmp"

// Program is the build this process is running as something to start, and what
// to call once it has ended.
//
// On macOS it is a copy by this name, in a directory that only this process's
// user can enter, and it is confirmed before it is handed over: the path this
// process was started from starts whatever is there by now. A build without a
// signature is handed over all the same, and out is told.
func Program(ctx context.Context, name string, out io.Writer) (program string, done func(), err error) {
	b, err := Running()
	if err != nil {
		return "", nil, err
	}
	return b.program(ctx, name, out)
}

func (b *Build) program(ctx context.Context, name string, out io.Writer) (program string, done func(), err error) {
	defer b.File.Close()
	dir, err := os.MkdirTemp(copies, name+"-")
	if err != nil {
		return "", nil, err
	}
	defer func() {
		if err != nil {
			os.RemoveAll(dir)
		}
	}()
	program = filepath.Join(dir, name)
	to, err := os.OpenFile(program, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o700)
	if err != nil {
		return "", nil, err
	}
	_, err = io.Copy(to, b.File)
	if err = errors.Join(err, to.Close()); err != nil {
		return "", nil, fmt.Errorf("copying the program that is running: %w", err)
	}
	if err = b.Confirm(ctx, program); errors.Is(err, ErrUnsigned) {
		fmt.Fprintf(out, "note: this build has no code signature, so it could not be confirmed that the copy of it that is started to clean up is the one that is running\n")
		err = nil
	}
	if err != nil {
		return "", nil, err
	}
	return program, func() { os.RemoveAll(dir) }, nil
}
