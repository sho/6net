// Package listeningtest has a test's process run out of files, for what a
// listener does then.
package listeningtest

import (
	"net"
	"net/netip"
	"os"
	"runtime"
	"syscall"
	"testing"
	"time"
)

// Later connects to the listener at address while this process can open no
// file, so that the connection cannot be accepted. It waits until said, which
// is whether the listener's owner has spoken of it, and lets files be opened
// again. What it answers is the caller's end of a connection that is accepted
// if anybody still accepts: on Linux the same one, which the system has kept
// waiting, and on macOS, where the system has closed that one, the next.
//
// The limit is the whole process's: nothing else is to run beside it.
func Later(t *testing.T, address string, said func() bool) *net.TCPConn {
	t.Helper()
	to, err := netip.ParseAddrPort(address)
	if err != nil {
		t.Fatal(err)
	}
	// The caller's own is opened first.
	fd, err := syscall.Socket(syscall.AF_INET, syscall.SOCK_STREAM, 0)
	if err != nil {
		t.Fatal(err)
	}
	caller := os.NewFile(uintptr(fd), "caller")
	defer caller.Close()

	var was syscall.Rlimit
	if err := syscall.Getrlimit(syscall.RLIMIT_NOFILE, &was); err != nil {
		t.Fatal(err)
	}
	// A new file has the lowest number that is free, and 0, 1 and 2 are taken.
	if err := syscall.Setrlimit(syscall.RLIMIT_NOFILE, &syscall.Rlimit{Cur: 3, Max: was.Max}); err != nil {
		t.Fatal(err)
	}
	restore := func() {
		if err := syscall.Setrlimit(syscall.RLIMIT_NOFILE, &was); err != nil {
			t.Error(err)
		}
	}
	defer restore()
	if file, err := os.Open(os.DevNull); err == nil {
		file.Close()
		t.Fatal("a file could be opened")
	}
	if err := syscall.Connect(fd, &syscall.SockaddrInet4{Addr: to.Addr().As4(), Port: int(to.Port())}); err != nil {
		t.Fatal(err)
	}
	for deadline := time.Now().Add(10 * time.Second); !said(); time.Sleep(2 * time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatal("nothing was said of a connection that cannot be accepted")
		}
	}
	restore()

	conn, err := net.FileConn(caller)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { conn.Close() })
	if runtime.GOOS == "darwin" {
		_ = conn.SetReadDeadline(time.Now().Add(10 * time.Second))
		if n, err := conn.Read(make([]byte, 1)); n != 0 || err == nil || os.IsTimeout(err) {
			t.Fatalf("a connection there was no file for read %d byte(s) and %v, want it closed", n, err)
		}
		if conn, err = net.Dial("tcp", address); err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { conn.Close() })
	}
	return conn.(*net.TCPConn)
}
