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
	const replaced = "the system's resolver configuration was not restored: the file this program was started from has been replaced since"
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
				if err == nil || ran || !strings.Contains(string(out), tc.mac) || !strings.Contains(string(out), "`sudo 6net cleanup --interface`") || strings.Contains(string(out), "not a ResolverError") {
					t.Fatalf("the uninstall ended with %v:\n%s", err, out)
				}
				return
			}
			if err != nil || !ran {
				t.Fatalf("the uninstall ended with %v, and did not clean up with the running build:\n%s", err, out)
			}
			if as, _, _ = strings.Cut(as, "\n"); runtime.GOOS == "darwin" {
				if as == program || filepath.Base(as) != "6net" {
					t.Errorf("the cleanup was started as %s, want a copy by the program's name", as)
				}
				if _, err := os.Lstat(filepath.Dir(as)); !os.IsNotExist(err) {
					t.Errorf("the copy at %s was not removed: %v", as, err)
				}
			}
		})
	}
}

// A file that was replaced is named as the reason, and as not having been run.
func TestUninstallSaysWhenItsOwnFileWasReplaced(t *testing.T) {
	root := t.TempDir()
	dir := filepath.Join(root, "state")
	unitFor(t, "darwin", root, dir)
	var out bytes.Buffer
	service := serviceOn(dir)
	service.Output = &out
	service.self = func() (string, error) { return "", thisbuild.ErrReplaced }
	err := service.uninstall(t.Context(), "darwin", root, 0, &ranCommands{})
	var resolver *ResolverError
	const want = "the installed service was stopped and removed, and the system's resolver configuration was not restored: the file this program was started from has been replaced since, and what is there now was not run. Run `sudo 6net cleanup --interface` to restore it"
	if !errors.As(err, &resolver) || err.Error() != want {
		t.Errorf("uninstall = %v\nwant %s", err, want)
	}
}
