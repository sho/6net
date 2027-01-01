package thisbuild

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"runtime"
	"strings"
	"syscall"
	"time"
	"unsafe"

	"github.com/sho/6net/client/internal/sysenv"
)

const codesign = "/usr/bin/codesign"

// codesignTime is far more than a check of one program takes.
var codesignTime = time.Minute

// Running is the build this process is running.
//
// macOS has no name for the program itself, only the path it was started
// from, and a file can be written to while it runs. So what is opened here is
// whatever is at that path, and a copy of it is the running build only when
// Confirm says so.
func Running() (*Build, error) {
	path, err := os.Executable()
	if err != nil {
		return nil, fmt.Errorf("finding the program that is running: %w", err)
	}
	f, err := openRegular(path)
	if err != nil {
		return nil, fmt.Errorf("opening the file this program was started from: %w", err)
	}
	return &Build{File: f, Confirm: func(ctx context.Context, copied string) error {
		hash, err := codeHash()
		if err != nil {
			return noCodeHash(runtime.GOARCH, err)
		}
		return hasCodeHash(ctx, codesign, hash, copied)
	}}, nil
}

// codeHash is the hash of the code directory in the signature the kernel
// started this process on. The code directory holds a hash of every page of
// the program, so it is the hash of one build. A signature needs no identity
// for this: the one Go's linker puts in an arm64 build will do.
func codeHash() (hash [20]byte, err error) {
	const cdHash = 5 // CS_OPS_CDHASH, <sys/codesign.h>; pid 0 is this process
	if _, _, errno := syscall.Syscall6(syscall.SYS_CSOPS, 0, cdHash, uintptr(unsafe.Pointer(&hash)), uintptr(len(hash)), 0, 0); errno != 0 {
		return hash, errno
	}
	return hash, nil
}

// noCodeHash is what it means that the kernel gave no hash. EBADEXEC is a
// program without a signature, and Apple silicon starts none.
func noCodeHash(arch string, err error) error {
	if arch == "amd64" && errors.Is(err, syscall.EBADEXEC) {
		return ErrUnsigned
	}
	return fmt.Errorf("asking the system for the code hash of the program that is running: %w", err)
}

// hasCodeHash asks codesign whether the program at path is whole by its own
// signature, and whether that signature is the one with this hash. It is
// both or neither: a signature that was kept with other code is not whole.
func hasCodeHash(ctx context.Context, codesign string, hash [20]byte, path string) error {
	ctx, cancel := context.WithTimeout(ctx, codesignTime)
	defer cancel()
	cmd := exec.CommandContext(ctx, codesign, "--verify", "--strict", "-R", fmt.Sprintf(`=cdhash H"%x"`, hash), path)
	// Nothing of the caller's, who may be root with an environment root did
	// not choose, and a session of its own, which a Ctrl-C does not reach.
	cmd.Dir, cmd.Env = "/", sysenv.Env()
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	out, err := cmd.CombinedOutput()
	if err == nil {
		return nil
	}
	said := strings.Join(strings.Fields(strings.ReplaceAll(string(out), path+": ", "")), " ")
	var exit *exec.ExitError
	if errors.As(err, &exit) && (exit.ExitCode() == 1 || exit.ExitCode() == 3) {
		// 3 is a program that is whole and has another hash. 1 is every
		// other no, and says which.
		return fmt.Errorf("%w (codesign: %s)", ErrUnconfirmed, said)
	}
	if ctx.Err() != nil {
		err = ctx.Err()
	}
	return fmt.Errorf("asking codesign whether a copy is the program that is running: %w %s", err, said)
}
