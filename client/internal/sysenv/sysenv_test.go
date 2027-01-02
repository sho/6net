package sysenv

import (
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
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

// FixPath is for a program that goes on with what it was told.
func TestFixPathChangesThePathAndNothingElse(t *testing.T) {
	keepEnvironment(t)
	planted := t.TempDir()
	if err := os.WriteFile(filepath.Join(planted, "resolvconf"), []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	os.Setenv("PATH", planted)
	os.Setenv("SOMEBODYS", "kept")
	want := slices.DeleteFunc(os.Environ(), func(entry string) bool { return strings.HasPrefix(entry, "PATH=") })
	want = append(want, Env()[0])
	slices.Sort(want)

	FixPath()

	got := os.Environ()
	slices.Sort(got)
	if !slices.Equal(got, want) {
		t.Fatalf("after FixPath the environment is %q, want %q", got, want)
	}
	if found, err := exec.LookPath("resolvconf"); err == nil && filepath.Dir(found) == planted {
		t.Fatalf("after FixPath resolvconf is still found in the caller's PATH, at %s", found)
	}
}

func TestElsewhereIsWhatIsInThePathBesidesTheSystemsDirectories(t *testing.T) {
	keepEnvironment(t)
	for _, tc := range []struct {
		path string
		want []string
	}{
		{"/usr/bin:/sbin", nil},
		{"", nil},
		{"/usr/local/bin:/usr/bin::/opt/somebodys/bin", []string{"/usr/local/bin", "", "/opt/somebodys/bin"}},
	} {
		os.Setenv("PATH", tc.path)
		if got := Elsewhere(); !slices.Equal(got, tc.want) {
			t.Errorf("with PATH %q, elsewhere is %q, want %q", tc.path, got, tc.want)
		}
		FixPath()
		if got := Elsewhere(); len(got) != 0 {
			t.Errorf("after FixPath, elsewhere is %q", got)
		}
	}
}

// The system's own commands are in four directories on macOS. NixOS has them in
// one more, which is no directory of the system's on a Mac.
func TestTheSystemsDirectoriesAreTheSystemsOwn(t *testing.T) {
	four := []string{"/usr/bin", "/bin", "/usr/sbin", "/sbin"}
	if got := dirs("darwin"); !slices.Equal(got, four) {
		t.Errorf("on macOS: %q, want %q", got, four)
	}
	if got, want := dirs("linux"), append(four, "/run/current-system/sw/bin"); !slices.Equal(got, want) {
		t.Errorf("on Linux: %q, want %q", got, want)
	}
	if !slices.Equal(Dirs, dirs(runtime.GOOS)) {
		t.Errorf("Dirs = %q, which is not this system's", Dirs)
	}
}

func TestEnvIsAPathOfTheSystemsDirectoriesAndALocale(t *testing.T) {
	want := []string{"PATH=" + strings.Join(dirs(runtime.GOOS), ":"), "LC_ALL=C"}
	if got := Env(); !slices.Equal(got, want) {
		t.Fatalf("Env = %q, want %q", got, want)
	}
}

// A program can be started with entries in its environment that have no
// name, or no "=" at all. Nothing takes such an entry out by its name, and
// it would be handed on to every command run from there, so Fix leaves
// none: here a copy of this program is started with both, and says what
// its environment was before Fix and after.
func TestFixTakesOutEntriesThatHaveNoName(t *testing.T) {
	const helper = "SYSENV_TEST_FIXES"
	if os.Getenv(helper) == "1" {
		before := strings.Join(os.Environ(), "\x00")
		Fix()
		os.Stdout.WriteString(before + "\x01" + strings.Join(os.Environ(), "\x00") + "\x01")
		os.Exit(0)
	}
	cmd := exec.Command(os.Args[0], "-test.run=^"+t.Name()+"$")
	cmd.Env = []string{helper + "=1", "=nameless", "NOEQUALS", "PATH=/somebody/elses", "SOMEBODYS=theirs"}
	out, err := cmd.Output()
	if err != nil {
		t.Fatalf("the helper: %v\n%s", err, out)
	}
	parts := strings.Split(string(out), "\x01")
	if len(parts) != 3 {
		t.Fatalf("the helper said %q", out)
	}
	before, after := strings.Split(parts[0], "\x00"), strings.Split(parts[1], "\x00")
	for _, entry := range []string{"=nameless", "NOEQUALS"} {
		if !slices.Contains(before, entry) {
			t.Fatalf("the helper was not started with %q in its environment (%q), and the test shows nothing", entry, before)
		}
	}
	slices.Sort(after)
	want := Env()
	slices.Sort(want)
	if !slices.Equal(after, want) {
		t.Fatalf("after Fix the environment is %q, want %q", after, want)
	}
}
