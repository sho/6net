package main

import (
	"os"
	"testing"
	"unsafe"

	"golang.org/x/sys/unix"
)

// openTerminal makes a terminal: the end a person's window holds, and the one a
// program is run on. Closing the first is the window closing.
func openTerminal(t *testing.T) (window, program *os.File) {
	t.Helper()
	window, err := os.OpenFile("/dev/ptmx", os.O_RDWR|unix.O_NOCTTY, 0)
	mustDo(t, err)
	t.Cleanup(func() { window.Close() })
	mustDo(t, unix.IoctlSetInt(int(window.Fd()), unix.TIOCPTYGRANT, 0))
	mustDo(t, unix.IoctlSetInt(int(window.Fd()), unix.TIOCPTYUNLK, 0))
	var name [128]byte
	if _, _, errno := unix.Syscall(unix.SYS_IOCTL, window.Fd(), unix.TIOCPTYGNAME, uintptr(unsafe.Pointer(&name[0]))); errno != 0 {
		t.Fatal(errno)
	}
	program, err = os.OpenFile(unix.ByteSliceToString(name[:]), os.O_RDWR|unix.O_NOCTTY, 0)
	mustDo(t, err)
	return window, program
}
