package sixnet

import (
	"bytes"
	"context"
	"errors"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/sho/6net/client/internal/thisbuild"
)

// The program an uninstall starts to clean up is the build that is running.
// Here a copy of this program is the one that uninstalls, and its file is
// another by the time it cleans up. Linux starts the running build all the
// same. macOS knows that the file is not that build, runs nothing, and says
// what is left to do. The service is gone in every case.
func TestUninstallCleansUpWithTheRunningBuildAndNoOther(t *testing.T) {
	const stage = "SIXNET_TEST_UNINSTALLS"
	if root := os.Getenv(stage); root != "" {
		service := serviceOn(filepath.Join(root, "state"))
		service.Output = os.Stdout
		os.Stdout.WriteString("started\n")
		if _, err := io.ReadFull(os.Stdin, make([]byte, 1)); err != nil {
			t.Fatal(err)
		}
		err := service.uninstall(t.Context(), "darwin", root, 0, &ranCommands{})
		var resolver *ResolverError
		if err != nil && !errors.As(err, &resolver) {
			os.Stdout.WriteString("not a ResolverError: ")
		}
		if err != nil {
			os.Stdout.WriteString(err.Error() + "\n")
			os.Exit(7)
		}
		os.Exit(0)
	}
	if runtime.GOOS == "darwin" && runtime.GOARCH != "arm64" {
		t.Skip("Go's linker signs the arm64 build and no other, and an unsigned test has no hash")
	}
	self, err := os.ReadFile(os.Args[0])
	if err != nil {
		t.Fatal(err)
	}
	const replaced = "the system's resolver configuration was not restored: the copy made of this program could not be confirmed as the build that is running (codesign: "
	for _, tc := range []struct {
		name   string
		become func(program string, another []byte) error
		mac    string
	}{
		{"untouched", func(string, []byte) error { return nil }, ""},
		{"renamed over", func(program string, another []byte) error {
			if err := os.WriteFile(program+".new", another, 0o755); err != nil {
				return err
			}
			return os.Rename(program+".new", program)
		}, replaced},
		{"written to", func(program string, another []byte) error {
			err := os.WriteFile(program, another, 0o755)
			if runtime.GOOS == "linux" && errors.Is(err, syscall.ETXTBSY) {
				return nil
			}
			return err
		}, replaced},
		{"removed", func(program string, _ []byte) error { return os.Remove(program) }, "could not find itself to run its cleanup"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			root := t.TempDir()
			unit := unitFor(t, "darwin", root, filepath.Join(root, "state"))
			program := filepath.Join(root, "6net")
			if err := os.WriteFile(program, self, 0o755); err != nil {
				t.Fatal(err)
			}
			ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
			defer cancel()
			cmd := exec.CommandContext(ctx, program, "-test.run=^TestUninstallCleansUpWithTheRunningBuildAndNoOther$")
			cmd.Env = append(os.Environ(), stage+"="+root, "TMPDIR="+root)
			cmd.Stderr = os.Stderr
			in, err := cmd.StdinPipe()
			if err != nil {
				t.Fatal(err)
			}
			says, err := cmd.StdoutPipe()
			if err != nil {
				t.Fatal(err)
			}
			if err := cmd.Start(); err != nil {
				t.Fatal(err)
			}
			if _, err := io.ReadFull(says, make([]byte, len("started\n"))); err != nil {
				t.Fatal(err)
			}
			if err := tc.become(program, []byte("#!/bin/sh\necho ran > "+root+"/another\n")); err != nil {
				t.Errorf("the file could not be made another: %v", err)
			}
			if _, err := in.Write([]byte("g")); err != nil {
				t.Fatal(err)
			}
			out, _ := io.ReadAll(says)
			err = cmd.Wait()

			if _, err := os.Lstat(filepath.Join(root, "another")); err == nil {
				t.Error("the uninstall ran another program")
			}
			if _, err := os.Lstat(unit); !os.IsNotExist(err) {
				t.Errorf("the unit is still there: %v", err)
			}
			_, as, ran := strings.Cut(string(out), cleanedUpAs)
			if runtime.GOOS == "darwin" && tc.mac != "" {
				if err == nil || ran || !strings.Contains(string(out), tc.mac) || strings.Contains(string(out), "`sudo 6net cleanup --interface`") == (tc.mac == replaced) || strings.Contains(string(out), "not a ResolverError") {
					t.Fatalf("the uninstall ended with %v:\n%s", err, out)
				}
				return
			}
			if err != nil || !ran {
				t.Fatalf("the uninstall ended with %v, and did not clean up with the running build:\n%s", err, out)
			}
			if as, _, _ = strings.Cut(as, "\n"); runtime.GOOS == "darwin" {
				if !strings.HasPrefix(as, "/private/tmp/6net-") || filepath.Base(as) != "6net" {
					t.Errorf("the cleanup was started as %s, want a copy by the program's name under /private/tmp, whatever TMPDIR says", as)
				}
				if _, err := os.Lstat(filepath.Dir(as)); !os.IsNotExist(err) {
					t.Errorf("the copy at %s was not removed: %v", as, err)
				}
			}
		})
	}
}

// A copy that was not confirmed is not run, and nobody is sent to the file it
// was made of.
func TestUninstallSaysWhenItsCopyWasNotConfirmed(t *testing.T) {
	root := t.TempDir()
	dir := filepath.Join(root, "state")
	unitFor(t, "darwin", root, dir)
	var out bytes.Buffer
	service := serviceOn(dir)
	service.Output = &out
	service.Executable = func() (string, error) { return "", thisbuild.ErrUnconfirmed }
	err := service.uninstall(t.Context(), "darwin", root, 0, &ranCommands{})
	var resolver *ResolverError
	const want = "the installed service was stopped and removed, and the system's resolver configuration was not restored: the copy made of this program could not be confirmed as the build that is running, and it was not run. A program that is a universal binary, or the main executable of an app bundle, has to name its file (Service.Executable). To restore it, install `6net` again from a source you trust, and run its `cleanup --interface` as root"
	if !errors.As(err, &resolver) || err.Error() != want {
		t.Errorf("uninstall = %v\nwant %s", err, want)
	}
}

// A program that names its file has it used for the install and for the
// cleanup, by every way the service is asked about a directory.
func TestAServiceUsesTheProgramThatWasNamed(t *testing.T) {
	root := t.TempDir()
	dir := filepath.Join(root, "state")
	unitFor(t, "darwin", root, dir)
	program := filepath.Join(root, "theirs")
	if err := os.WriteFile(program, []byte("#!/bin/sh\necho \"$0 $*\"\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	held, err := os.Stat(dir)
	if err != nil {
		t.Fatal(err)
	}
	var out bytes.Buffer
	service := serviceOn(dir)
	service.Output = &out
	service.Executable = func() (string, error) { return program, nil }
	service = service.On(held)
	service.ExpectHeadURL = "https://head.example"
	opts := service.installing(service.Product.Resolve(), "/usr/local/bin/6net")
	if opts.ExpectHeadURL != service.ExpectHeadURL {
		t.Errorf("the install is told to expect %q", opts.ExpectHeadURL)
	}
	if opts.Executable == nil {
		t.Error("the install is not told of the program")
	} else if got, err := opts.Executable(); err != nil || got != program {
		t.Errorf("the install is told of %s (%v), want %s", got, err, program)
	}
	if err := service.uninstall(t.Context(), "darwin", root, 0, &ranCommands{}); err != nil {
		t.Fatalf("uninstall = %v", err)
	}
	if want := program + " cleanup --interface\n"; !strings.Contains(out.String(), want) {
		t.Errorf("the uninstall said %q, want it to have run %q", out.String(), want)
	}

	// A bare name is not looked for in the caller's PATH.
	t.Setenv("PATH", root)
	unitFor(t, "darwin", root, dir)
	out.Reset()
	service.Executable = func() (string, error) { return "theirs", nil }
	var resolver *ResolverError
	if err := service.uninstall(t.Context(), "darwin", root, 0, &ranCommands{}); !errors.As(err, &resolver) || strings.Contains(out.String(), "cleanup --interface\n") {
		t.Errorf("uninstall by a program named without its directory = %v\n%s", err, out.String())
	}
}
