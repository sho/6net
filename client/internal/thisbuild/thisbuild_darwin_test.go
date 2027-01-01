package thisbuild

import (
	"bytes"
	"context"
	"errors"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"syscall"
	"testing"
	"time"
)

// The copy that is confirmed is a copy of the program this test is, and
// nothing else is: not another program that is whole by its own signature,
// not this one with other code under its signature, and not a file that was
// never signed.
func TestOnlyACopyOfTheRunningBuildIsConfirmed(t *testing.T) {
	if runtime.GOARCH != "arm64" {
		t.Skip("Go's linker signs the arm64 build and no other, and an unsigned test has no hash")
	}
	b, err := Running()
	if err != nil {
		t.Fatal(err)
	}
	defer b.File.Close()
	self, err := io.ReadAll(b.File)
	if err != nil {
		t.Fatal(err)
	}
	altered := bytes.Clone(self)
	altered[len(altered)/2] ^= 1
	other, err := os.ReadFile("/usr/bin/true")
	if err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		name    string
		content []byte
		want    error
	}{
		{"the running build", self, nil},
		{"the running build with one bit changed", altered, ErrUnconfirmed},
		{"another program, signed", other, ErrUnconfirmed},
		{"a file without a signature", []byte("#!/bin/sh\n"), ErrUnconfirmed},
	} {
		// As an install makes it: nobody but its owner can read it yet.
		copied := filepath.Join(t.TempDir(), "copy")
		if err := os.WriteFile(copied, tc.content, 0o600); err != nil {
			t.Fatal(err)
		}
		if err := b.Confirm(t.Context(), copied); !errors.Is(err, tc.want) {
			t.Errorf("Confirm of %s = %v, want %v", tc.name, err, tc.want)
		}
	}
}

// A codesign that cannot be started, or that ends in a way that is no answer,
// has not confirmed a copy, and has not said that it is another build either.
func TestACodesignThatDoesNotAnswerConfirmsNothing(t *testing.T) {
	dir := t.TempDir()
	script := func(name, text string) string {
		path := filepath.Join(dir, name)
		if err := os.WriteFile(path, []byte("#!/bin/sh\n"+text+"\n"), 0o755); err != nil {
			t.Fatal(err)
		}
		return path
	}
	calledOff, cancel := context.WithCancel(t.Context())
	cancel()
	for _, tc := range []struct {
		name, codesign string
		ctx            context.Context
	}{
		{"is not there", filepath.Join(dir, "nothing"), t.Context()},
		{"is used wrongly", script("usage", "exit 2"), t.Context()},
		{"is killed", script("killed", "kill -9 $$"), t.Context()},
		{"is called off", script("fine", "exit 0"), calledOff},
	} {
		err := hasCodeHash(tc.ctx, tc.codesign, [20]byte{}, filepath.Join(dir, "copy"))
		if err == nil || errors.Is(err, ErrUnconfirmed) || errors.Is(err, ErrUnsigned) {
			t.Errorf("with a codesign that %s: %v, want an error that says it could not be asked", tc.name, err)
		}
	}
}

// Root asks codesign, and root may have been handed somebody's environment.
func TestCodesignIsHandedNothingOfTheCallers(t *testing.T) {
	t.Setenv("PATH", "/somebody/elses")
	t.Setenv("SIXNET_TEST_CALLERS", "the caller's")
	dir := t.TempDir()
	codesign := filepath.Join(dir, "codesign")
	if err := os.WriteFile(codesign, []byte("#!/bin/sh\n/usr/bin/env > "+dir+"/env\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := hasCodeHash(t.Context(), codesign, [20]byte{}, "copy"); err != nil {
		t.Fatal(err)
	}
	env, err := os.ReadFile(filepath.Join(dir, "env"))
	if err != nil {
		t.Fatal(err)
	}
	if got := string(env); strings.Contains(got, "somebody") || strings.Contains(got, "CALLERS") || !strings.Contains(got, "PATH=/usr/bin:") {
		t.Errorf("codesign was started with the caller's environment:\n%s", got)
	}
}

// A build without a signature is one there is no telling of, and only Intel
// runs one. No hash on Apple silicon, or another error, is no such build: a
// copy is not waved through for it.
func TestOnlyAnIntelBuildMayHaveNoSignature(t *testing.T) {
	for _, tc := range []struct {
		arch     string
		err      error
		unsigned bool
	}{
		{"amd64", syscall.EBADEXEC, true},
		{"amd64", syscall.EINVAL, false},
		{"arm64", syscall.EBADEXEC, false},
	} {
		if got := noCodeHash(tc.arch, tc.err); got == nil || errors.Is(got, ErrUnsigned) != tc.unsigned {
			t.Errorf("noCodeHash(%s, %v) = %v, want unsigned %t", tc.arch, tc.err, got, tc.unsigned)
		}
	}
}

// codesign is asked about the whole of a copy, strictly, for the one hash. It
// is asked from a directory and in a session that are not the caller's.
func TestWhatCodesignIsAsked(t *testing.T) {
	dir := t.TempDir()
	codesign, copied := filepath.Join(dir, "codesign"), filepath.Join(dir, "copy")
	const script = `#!/bin/sh
[ "$(ps -o pgid= -p $$ | tr -d ' ')" = $$ ] && session=its-own
echo "$5: in $(pwd), session $session, $1 $2 $3 $4"
exit 1
`
	if err := os.WriteFile(codesign, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	err := hasCodeHash(t.Context(), codesign, [20]byte{0xab}, copied)
	const want = `(codesign: in /, session its-own, --verify --strict -R =cdhash H"ab00000000000000000000000000000000000000")`
	if !errors.Is(err, ErrUnconfirmed) || !strings.HasSuffix(err.Error(), want) || strings.Contains(err.Error(), copied) {
		t.Errorf("hasCodeHash = %v\nwant it to end with %s", err, want)
	}
}

// A codesign that does not end is given up on, and that is what is said.
func TestACodesignThatHangsIsGivenUpOn(t *testing.T) {
	was := codesignTime
	t.Cleanup(func() { codesignTime = was })
	codesignTime = 200 * time.Millisecond
	codesign := filepath.Join(t.TempDir(), "codesign")
	if err := os.WriteFile(codesign, []byte("#!/bin/sh\nexec /bin/sleep 20\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	began := time.Now()
	err := hasCodeHash(t.Context(), codesign, [20]byte{}, "copy")
	if !errors.Is(err, context.DeadlineExceeded) || errors.Is(err, ErrUnconfirmed) || time.Since(began) > 10*time.Second {
		t.Errorf("hasCodeHash = %v after %s, want it given up on", err, time.Since(began))
	}
}
