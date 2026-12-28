package sysenv

import (
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

// keepEnvironment puts the test process's environment back when the test is
// over: Fix does not.
func keepEnvironment(t *testing.T) {
	t.Helper()
	was := os.Environ()
	t.Cleanup(func() {
		os.Clearenv()
		for _, entry := range was {
			if name, value, ok := strings.Cut(entry, "="); ok && name != "" {
				os.Setenv(name, value)
			}
		}
	})
}

func TestFixLeavesNothingOfTheCallersEnvironment(t *testing.T) {
	keepEnvironment(t)
	planted := t.TempDir()
	if err := os.WriteFile(filepath.Join(planted, "resolvconf"), []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	os.Setenv("PATH", planted+string(os.PathListSeparator)+os.Getenv("PATH"))
	os.Setenv("DBUS_SYSTEM_BUS_ADDRESS", "unix:path=/tmp/somebody-elses")
	os.Setenv("LC_ALL", "tr_TR.UTF-8")
	os.Setenv("EMPTY", "")
	if found, err := exec.LookPath("resolvconf"); err != nil || filepath.Dir(found) != planted {
		t.Fatalf("before: resolvconf is found at %q (%v), and the test wants the planted one found", found, err)
	}

	Fix()

	got := os.Environ()
	slices.Sort(got)
	want := Env()
	slices.Sort(want)
	if !slices.Equal(got, want) {
		t.Fatalf("after Fix the environment is %q, want %q", got, want)
	}
	if found, err := exec.LookPath("resolvconf"); err == nil && filepath.Dir(found) == planted {
		t.Fatalf("after Fix resolvconf is still found in the caller's PATH, at %s", found)
	}
}

func TestEnvIsAPathOfTheSystemsDirectoriesAndALocale(t *testing.T) {
	want := []string{"PATH=/usr/bin:/bin:/usr/sbin:/sbin:/run/current-system/sw/bin", "LC_ALL=C"}
	if got := Env(); !slices.Equal(got, want) {
		t.Fatalf("Env = %q, want %q", got, want)
	}
}
