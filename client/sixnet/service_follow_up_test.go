package sixnet

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/sysenv"

	"github.com/sho/6net/client/internal/state"
)

// An uninstall is root's, with whatever PATH and environment root was
// handed. The resolver cleanup that follows it finds resolvconf through its
// process's PATH, so it is run as a process of its own, with this program's
// environment and none of the caller's, and the caller's is left alone.
func TestUninstallRunsTheResolverCleanupApartWithItsOwnEnvironment(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "state")
	if err := os.Mkdir(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	root := t.TempDir()
	path := unitFor(t, "linux", root, dir)

	// The caller's PATH has a resolvconf of somebody's first in it.
	planted := t.TempDir()
	ran := filepath.Join(planted, "ran")
	if err := os.WriteFile(filepath.Join(planted, "resolvconf"), []byte("#!/bin/sh\necho ran > "+ran+"\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	callers := planted + string(os.PathListSeparator) + os.Getenv("PATH")
	t.Setenv("PATH", callers)
	t.Setenv("SIXNET_TEST_CALLERS", "the caller's")

	// This program, as far as the uninstall knows: it writes down how it was
	// run, and does what the cleanup does first, which is look for
	// resolvconf and run it.
	seen := t.TempDir()
	program := filepath.Join(t.TempDir(), "6net")
	script := "#!/bin/sh\n" +
		"echo \"$*\" > " + seen + "/args\n" +
		"echo \"$PATH\" > " + seen + "/path\n" +
		"echo \"${LC_ALL-unset}\" > " + seen + "/locale\n" +
		"echo \"${SIXNET_TEST_CALLERS-unset}\" > " + seen + "/callers\n" +
		"command -v resolvconf > " + seen + "/found\n" +
		"resolvconf --version >/dev/null 2>&1\n" +
		"exit \"$(cat " + seen + "/exit 2>/dev/null || echo 0)\"\n"
	if err := os.WriteFile(program, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	read := func(name string) string {
		t.Helper()
		text, err := os.ReadFile(filepath.Join(seen, name))
		if err != nil {
			t.Fatalf("the cleanup was not run as a program: %v", err)
		}
		return strings.TrimSpace(string(text))
	}

	var out strings.Builder
	service := serviceOn(dir)
	service.Output = &out
	service.Executable = func() (string, error) { return program, nil }
	if err := service.uninstall(t.Context(), "linux", root, 0, &ranCommands{}); err != nil {
		t.Fatalf("uninstall = %v\n%s", err, out.String())
	}
	if _, err := os.Stat(path); !os.IsNotExist(err) {
		t.Errorf("the unit is still there: %v", err)
	}
	if got := read("args"); got != "cleanup --interface" {
		t.Errorf("the cleanup was run as %q, want the unit's own `cleanup --interface`", got)
	}
	if got, want := "PATH="+read("path"), sysenv.Env()[0]; got != want {
		t.Errorf("the cleanup ran with %s, want %s", got, want)
	}
	if got := read("locale"); got != "C" {
		t.Errorf("the cleanup ran with LC_ALL %s, want C", got)
	}
	if got := read("callers"); got != "unset" {
		t.Errorf("the cleanup was handed the caller's environment: SIXNET_TEST_CALLERS=%s", got)
	}
	if got := read("found"); strings.HasPrefix(got, planted) {
		t.Errorf("the cleanup finds the caller's resolvconf, %s", got)
	}
	if _, err := os.Stat(ran); err == nil {
		t.Error("the resolvconf planted in the caller's PATH was run")
	}
	// And this process's own environment is as it was.
	if os.Getenv("PATH") != callers || os.Getenv("SIXNET_TEST_CALLERS") != "the caller's" {
		t.Errorf("the uninstall changed its own environment: PATH=%s", os.Getenv("PATH"))
	}

	// A cleanup that fails is said, with the command that runs it again, and
	// the service is still removed.
	unitFor(t, "linux", root, dir)
	if err := os.WriteFile(filepath.Join(seen, "exit"), []byte("3\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	err := service.uninstall(t.Context(), "linux", root, 0, &ranCommands{})
	var resolver *ResolverError
	if !errors.As(err, &resolver) || !strings.Contains(err.Error(), "`sudo 6net cleanup --interface`") || !strings.Contains(err.Error(), "was stopped and removed") || !strings.Contains(err.Error(), "exit status 3") {
		t.Errorf("uninstall with a cleanup that fails = %v", err)
	}
	if _, statErr := os.Stat(path); !os.IsNotExist(statErr) {
		t.Errorf("the unit is still there: %v", statErr)
	}
	// And a program that cannot find itself.
	unitFor(t, "linux", root, dir)
	service.Executable = func() (string, error) { return "", os.ErrNotExist }
	if err := service.uninstall(t.Context(), "linux", root, 0, &ranCommands{}); !errors.As(err, &resolver) || !strings.Contains(err.Error(), "could not find itself") {
		t.Errorf("uninstall by a program that cannot find itself = %v", err)
	}
	if _, statErr := os.Stat(path); !os.IsNotExist(statErr) {
		t.Errorf("the unit is still there: %v", statErr)
	}
	// And one whose file is gone by then.
	unitFor(t, "linux", root, dir)
	service.Executable = func() (string, error) { return filepath.Join(t.TempDir(), "removed"), nil }
	if err := service.uninstall(t.Context(), "linux", root, 0, &ranCommands{}); !errors.As(err, &resolver) || !strings.Contains(err.Error(), "`sudo 6net cleanup --interface`") {
		t.Errorf("uninstall by a program whose file is gone = %v", err)
	}
}

// A leave is told when the service went and only the resolver was not put
// back: with the unit gone, and with the error that says which.
func TestReleaseSaysWhenOnlyTheResolverWasNotRestored(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "state")
	if err := os.Mkdir(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	d := Client{Dir: dir}.Depart()
	defer d.Close()
	resolver := &ResolverError{Product: "6net", Err: errors.New("exit status 3")}
	service := &supervisor{installed: true, supervises: true, fails: resolver, removes: true}
	uninstalled, err := Release(t.Context(), d, service, io.Discard)
	var got *ResolverError
	if !uninstalled || !errors.As(err, &got) || got != resolver {
		t.Fatalf("Release = %t, %v", uninstalled, err)
	}
	if strings.Contains(err.Error(), "still on 6net") {
		t.Errorf("the error says what a leave that stopped says, and the leave is to go on:\n%v", err)
	}
}

// supervisor is a machine's service that fails its uninstall as told.
type supervisor struct {
	installed, supervises, removes bool
	fails                          error
}

func (s *supervisor) Installed() bool           { return s.installed }
func (s *supervisor) Supervises() (bool, error) { return s.supervises, nil }
func (s *supervisor) Uninstall(context.Context) error {
	if s.removes {
		s.installed = false
	}
	return s.fails
}

// A leave of a state directory that is not there has no device to withdraw.
// It says so, is no failure, and does not make the directory, or anything
// above it, on its way to finding that out.
func TestLeaveOfADirectoryThatIsNotThereMakesNone(t *testing.T) {
	base := t.TempDir()
	dir := filepath.Join(base, "mistyped", "6net")
	var said []string
	client := Client{Dir: dir, Log: func(format string, args ...any) { said = append(said, fmt.Sprintf(format, args...)) }}

	if err := client.Leave(t.Context()); err != nil {
		t.Fatalf("Leave of a directory that is not there = %v", err)
	}
	for _, path := range []string{dir, filepath.Dir(dir)} {
		if _, err := os.Lstat(path); !os.IsNotExist(err) {
			t.Errorf("the leave made %s (%v)", path, err)
		}
	}
	if len(said) != 1 || !strings.Contains(said[0], "There is no state directory at "+dir) || !strings.Contains(said[0], "nothing was made") {
		t.Errorf("the leave said %q", said)
	}
	if strings.Contains(strings.Join(said, "\n"), "No local identity remains") {
		t.Errorf("the leave says an identity was removed where there was no directory: %q", said)
	}

	// One that has appeared since the first look was never looked at:
	// nothing is done to it, whatever is in it.
	d := client.Depart()
	defer d.Close()
	if err := os.MkdirAll(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "enrollment.json"), []byte("{}"), 0o600); err != nil {
		t.Fatal(err)
	}
	err := d.Leave(t.Context())
	if err == nil || !strings.Contains(err.Error(), "was not there when this command began, and is there now") || !strings.Contains(err.Error(), "Run leave again") {
		t.Fatalf("Leave of a directory that appeared = %v", err)
	}
	if _, statErr := os.Stat(filepath.Join(dir, "enrollment.json")); statErr != nil {
		t.Errorf("the directory that appeared was emptied: %v", statErr)
	}
}

// A logout holds its directory as a leave does, with no departure: the
// service is asked about the directory that is open (On), by device and
// inode, and not about what its name has come to lead to.
func TestAServiceAskedOnAnOpenDirectoryIsNotAskedByItsName(t *testing.T) {
	for _, goos := range []string{"linux", "darwin"} {
		t.Run(goos, func(t *testing.T) {
			root, base := t.TempDir(), t.TempDir()
			a, b := filepath.Join(base, "a", "6net"), filepath.Join(base, "b", "6net")
			deviceIn(t, a, "https://control.example", "device-a")
			deviceIn(t, b, "https://control.example", "device-b")
			unitFor(t, goos, root, a)

			held, err := state.Hold(b)
			if err != nil {
				t.Fatal(err)
			}
			defer held.Close()
			opened, err := held.Info()
			if err != nil {
				t.Fatal(err)
			}
			if err := os.Rename(filepath.Join(base, "b"), filepath.Join(base, "moved")); err != nil {
				t.Fatal(err)
			}
			if err := os.Symlink(filepath.Join(base, "a"), filepath.Join(base, "b")); err != nil {
				t.Fatal(err)
			}
			// By the name, the service is this directory's now.
			if got, err := serviceOn(b).loaded(root).supervises(goos, root); err != nil || !got {
				t.Fatalf("by the name: supervises = %t, %v (the test set up nothing)", got, err)
			}
			// On what was opened, it is not.
			if got, err := serviceOn(b).loaded(root).On(opened).supervises(goos, root); err != nil || got {
				t.Fatalf("on the open directory: supervises = %t, %v", got, err)
			}
			// And the other way about: the service's own directory, open,
			// under a name that has come to lead to another.
			own, err := state.Hold(a)
			if err != nil {
				t.Fatal(err)
			}
			defer own.Close()
			theirs, err := own.Info()
			if err != nil {
				t.Fatal(err)
			}
			if got, err := serviceOn(filepath.Join(base, "moved", "6net")).loaded(root).On(theirs).supervises(goos, root); err != nil || !got {
				t.Fatalf("the service's own directory, open, asked under another's name: supervises = %t, %v", got, err)
			}
		})
	}
}
