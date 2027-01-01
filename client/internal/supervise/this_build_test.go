package supervise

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

	"github.com/sho/6net/client/internal/exitcodes"
	"github.com/sho/6net/client/internal/thisbuild"
)

// inPlace is an install that has run already: the daemon is on a binary that
// an earlier one placed, and is running.
func inPlace(t *testing.T, opts Options) (Options, string) {
	t.Helper()
	opts = placing(t, opts, "the build in place")
	exchanged(t, opts.StateDir)
	if err := Install(t.Context(), opts, &fakeRunner{}); err != nil {
		t.Fatalf("the install before: %v", err)
	}
	return opts, filepath.Join(opts.Root, "usr/local/bin/6net")
}

// leftAlone fails the test where a refused install changed something: the
// binary in place, the unit, what is beside the binary, or the daemon.
func leftAlone(t *testing.T, opts Options, unit string, runner *fakeRunner) {
	t.Helper()
	target := filepath.Join(opts.Root, "usr/local/bin/6net")
	if got := read(t, target); got != "the build in place" {
		t.Errorf("the binary in place is now %.40q", got)
	}
	if entries, err := os.ReadDir(filepath.Dir(target)); err != nil || len(entries) != 1 {
		t.Errorf("beside the binary there is %v (%v), want nothing", entries, err)
	}
	if got := read(t, filepath.Join(opts.Root, "Library/LaunchDaemons/io.6net.connector.plist")); got != unit {
		t.Errorf("the unit was changed")
	}
	for _, argv := range runner.calls {
		if argv[0] == "launchctl" && argv[1] != "print" {
			t.Errorf("a refused install ran %v", argv)
		}
	}
}

// stillThere is a build of the test's own, from a file, that Confirm says
// err of.
func stillThere(path string, err error) func() (*thisbuild.Build, error) {
	return func() (*thisbuild.Build, error) {
		b, openErr := thisbuild.Named(path)
		if openErr == nil {
			b.Confirm = func(context.Context, string) error { return err }
		}
		return b, openErr
	}
}

// What is not known to be the build that is running is not placed, whether it
// is known to be another or could not be asked about, and a program that was
// named is not placed unless it is a file. The daemon runs on as it was, and
// the command ends with the status of any failure.
func TestARefusedPlacementLeavesTheDaemonAndItsBinaryAlone(t *testing.T) {
	for _, tc := range []struct {
		name string
		set  func(t *testing.T, opts *Options, newer string)
		says string
	}{
		{"another build", func(_ *testing.T, o *Options, newer string) {
			o.Executable, o.thisBuild = nil, stillThere(newer, thisbuild.ErrUnconfirmed)
		}, "supervise: the copy made of this program could not be confirmed as the build that is running; nothing was placed. If the program was updated meanwhile, run the install again. A program that is a universal binary, or the main executable of an app bundle, has to name its file (Options.Executable)"},
		{"no answer", func(_ *testing.T, o *Options, newer string) {
			o.Executable, o.thisBuild = nil, stillThere(newer, errors.New("codesign does not run"))
		}, "supervise: codesign does not run; nothing was placed"},
		{"no build to be had", func(_ *testing.T, o *Options, newer string) {
			o.Executable, o.thisBuild = nil, func() (*thisbuild.Build, error) { return nil, errors.New("no /proc") }
		}, "supervise: no /proc. Nothing was placed"},
		{"a pipe that was named", func(t *testing.T, o *Options, newer string) {
			pipe := newer + ".pipe"
			if err := syscall.Mkfifo(pipe, 0o644); err != nil {
				t.Fatal(err)
			}
			o.Executable = func() (string, error) { return pipe, nil }
		}, "not a regular file"},
	} {
		for _, mode := range []struct {
			name          string
			iface, staged bool
		}{
			{"userspace", false, false},
			{"interface", true, false},
			{"interface, with an enrollment to stage", true, true},
		} {
			staged := mode.staged
			t.Run(tc.name+", "+mode.name, func(t *testing.T) {
				opts := options(t, "darwin")
				opts.Interface = mode.iface
				opts, _ = inPlace(t, opts)
				unit := read(t, filepath.Join(opts.Root, "Library/LaunchDaemons/io.6net.connector.plist"))
				if staged {
					seedEnrollment(t, opts.SourceStateDir)
					opts.ReplaceIdentity = true
				}
				newer := filepath.Join(t.TempDir(), "newer")
				if err := os.WriteFile(newer, []byte("a newer build"), 0o755); err != nil {
					t.Fatal(err)
				}
				tc.set(t, &opts, newer)
				runner := &fakeRunner{loaded: true}

				done := make(chan error, 1)
				go func() { done <- Install(t.Context(), opts, runner) }()
				var err error
				select {
				case err = <-done:
				case <-time.After(20 * time.Second):
					t.Fatal("the install is still waiting after 20s")
				}
				if err == nil || !strings.Contains(err.Error(), tc.says) {
					t.Fatalf("Install = %v, want %q", err, tc.says)
				}
				if code, ok := exitcodes.Of(err); ok {
					t.Errorf("the refusal asks for exit status %d, want none of its own, which is 1", code)
				}
				leftAlone(t, opts, unit, runner)
				if staged {
					if got := loadEnrollment(t, opts.SourceStateDir); got.EnrollmentID != enrollment().EnrollmentID {
						t.Errorf("the enrollment is no longer where it was staged")
					}
				}
			})
		}
	}
}

// A build without a signature cannot be told from another, and is placed: the
// person is told so, once, whether or not the bytes are new.
func TestInstallSaysWhenABuildHasNoSignatureToCheck(t *testing.T) {
	opts, target := inPlace(t, options(t, "darwin"))
	newer := filepath.Join(t.TempDir(), "newer")
	if err := os.WriteFile(newer, []byte("a newer build"), 0o755); err != nil {
		t.Fatal(err)
	}
	opts.Executable, opts.thisBuild = nil, stillThere(newer, thisbuild.ErrUnsigned)
	for range 2 {
		var out bytes.Buffer
		opts.Out = &out
		if err := Install(t.Context(), opts, &fakeRunner{loaded: true}); err != nil {
			t.Fatalf("Install = %v", err)
		}
		if got := read(t, target); got != "a newer build" {
			t.Errorf("placed %q", got)
		}
		const says = "note: this build has no code signature, so it could not be confirmed that the binary placed at /usr/local/bin/6net is the one that is running\n"
		if strings.Count(out.String(), says) != 1 {
			t.Errorf("the install does not say once that the build has no signature:\n%s", out.String())
		}
	}
	// And nothing of it where there is a signature.
	var out bytes.Buffer
	opts.Out, opts.thisBuild = &out, stillThere(newer, nil)
	if err := Install(t.Context(), opts, &fakeRunner{loaded: true}); err != nil || strings.Contains(out.String(), "signature") {
		t.Errorf("Install of a build that was confirmed = %v\n%s", err, out.String())
	}
}

// What is compared, copied and confirmed is the file that was opened, and
// its path is not gone back to.
func TestInstallReadsTheProgramOnce(t *testing.T) {
	opts, target := inPlace(t, options(t, "darwin"))
	path := filepath.Join(t.TempDir(), "program")
	asked := 0
	opts.Executable = nil
	opts.thisBuild = func() (*thisbuild.Build, error) {
		asked++
		if err := os.WriteFile(path, []byte("the program"), 0o755); err != nil {
			return nil, err
		}
		b, err := thisbuild.Named(path)
		if err != nil {
			return nil, err
		}
		b.Confirm = func(_ context.Context, copied string) error {
			if got := read(t, copied); got != "the program" {
				t.Errorf("the copy to confirm is %q", got)
			}
			if info, err := os.Stat(copied); err != nil || info.Mode().Perm() != 0o600 || filepath.Dir(copied) != filepath.Dir(target) {
				t.Errorf("the copy to confirm is %s, %v (%v), want it beside its place and its owner's alone", copied, info, err)
			}
			return nil
		}
		if err := os.WriteFile(path+".new", []byte("another"), 0o755); err != nil {
			return nil, err
		}
		return b, os.Rename(path+".new", path)
	}
	if err := Install(t.Context(), opts, &fakeRunner{loaded: true}); err != nil {
		t.Fatalf("Install = %v", err)
	}
	if got := read(t, target); got != "the program" || asked != 1 {
		t.Errorf("placed %q, opened %d times", got, asked)
	}
}

// A caller may name the file through a link: it is the file that is placed,
// not the link.
func TestInstallFollowsALinkToANamedProgram(t *testing.T) {
	opts, target := inPlace(t, options(t, "darwin"))
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "program"), []byte("the program"), 0o755); err != nil {
		t.Fatal(err)
	}
	link := filepath.Join(dir, "link")
	if err := os.Symlink("program", link); err != nil {
		t.Fatal(err)
	}
	opts.Executable = func() (string, error) { return link, nil }
	if err := Install(t.Context(), opts, &fakeRunner{loaded: true}); err != nil {
		t.Fatalf("Install = %v", err)
	}
	if info, err := os.Lstat(target); err != nil || !info.Mode().IsRegular() || read(t, target) != "the program" {
		t.Errorf("placed %v (%v)", info, err)
	}
}

// The program may be the one that is in place already. It is a file with the
// right bytes, and is still given the owner and the mode a placed binary has.
func TestInstallFromThePlacedPathRepairsItsOwnerAndMode(t *testing.T) {
	opts, target := inPlace(t, options(t, "darwin"))
	if err := os.Chmod(target, 0o777); err != nil {
		t.Fatal(err)
	}
	root := os.Geteuid() == 0
	if root {
		if err := os.Chown(target, 1000, 1000); err != nil {
			t.Fatal(err)
		}
		opts.Euid = func() int { return 0 }
	}
	opts.Executable = func() (string, error) { return target, nil }
	changed, err := placeBinary(t.Context(), opts)
	if err != nil || changed {
		t.Fatalf("placing the binary that is in place = changed %t, %v", changed, err)
	}
	info, err := os.Lstat(target)
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode() != 0o755 || read(t, target) != "the build in place" {
		t.Errorf("the binary in place is %v", info.Mode())
	}
	if owner := info.Sys().(*syscall.Stat_t).Uid; root && owner != 0 {
		t.Errorf("the binary in place is account %d's, want root's", owner)
	}
}

// A binary that another install put in place while this one was making its
// copy is replaced, and that is a change, also where this one's bytes are
// those that were there when it began: the daemon is on the other's by then.
func TestABinaryPlacedMeanwhileIsAChange(t *testing.T) {
	opts, target := inPlace(t, options(t, "darwin"))
	program := filepath.Join(t.TempDir(), "program")
	if err := os.WriteFile(program, []byte("the build in place"), 0o755); err != nil {
		t.Fatal(err)
	}
	opts.Executable = nil
	for _, meanwhile := range []bool{false, true} {
		opts.thisBuild = func() (*thisbuild.Build, error) {
			b, err := thisbuild.Named(program)
			if err != nil {
				return nil, err
			}
			b.Confirm = func(context.Context, string) error {
				if !meanwhile {
					return nil
				}
				other := filepath.Join(t.TempDir(), "other")
				if err := os.WriteFile(other, []byte("another build"), 0o755); err != nil {
					return err
				}
				return os.Rename(other, target)
			}
			return b, nil
		}
		changed, err := placeBinary(t.Context(), opts)
		if err != nil || changed != meanwhile || read(t, target) != "the build in place" {
			t.Errorf("with another placed meanwhile %t: changed = %t, %v, and %q is there", meanwhile, changed, err, read(t, target))
		}
	}
}

// An install places the build that is running. Here it is a copy of this
// program that installs itself, whose file is another by the time it is
// placed. Linux has the running build in hand whatever became of the file;
// macOS knows that what it copied is not the build, and refuses.
func TestInstallPlacesTheRunningBuildAndNoOther(t *testing.T) {
	const stage = "SIXNET_TEST_PLACES_ITSELF"
	if root := os.Getenv(stage); root != "" {
		opts := options(t, "darwin")
		opts.Root, opts.BinaryPath, opts.PlaceBinary, opts.Out = root, "", "/usr/local/bin/6net", os.Stdout
		opts.Interface = os.Getenv(stage+"_INTERFACE") != ""
		exchanged(t, opts.StateDir)
		if runtime.GOOS == "linux" {
			opts.Euid = os.Geteuid
		}
		os.Stdout.WriteString("started\n")
		if _, err := io.ReadFull(os.Stdin, make([]byte, 1)); err != nil {
			t.Fatal(err)
		}
		if err := placedBy(t, opts); err != nil {
			os.Stdout.WriteString("refused: " + err.Error() + "\n")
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
	const refused, gone = "refused: supervise: the copy made of this program could not be confirmed as the build that is running (codesign: ", "refused: supervise: opening the file this program was started from"
	renamedOver := func(program, _ string) error {
		if err := os.WriteFile(program+".new", []byte("another program"), 0o755); err != nil {
			return err
		}
		return os.Rename(program+".new", program)
	}
	for _, tc := range []struct {
		name   string
		become func(program, target string) error
		mac    string
	}{
		{"untouched", func(string, string) error { return nil }, ""},
		{"untouched, interface mode", func(string, string) error { return nil }, ""},
		{"renamed over", renamedOver, refused},
		{"renamed over, interface mode", renamedOver, refused},
		{"written to", func(program, _ string) error {
			err := os.WriteFile(program, []byte("another program"), 0o755)
			if runtime.GOOS == "linux" && errors.Is(err, syscall.ETXTBSY) {
				return nil
			}
			return err
		}, refused},
		{"a link to the build in place", func(program, target string) error {
			if err := os.Remove(program); err != nil {
				return err
			}
			return os.Symlink(target, program)
		}, refused},
		{"the build in place itself", func(program, target string) error {
			if err := os.Remove(program); err != nil {
				return err
			}
			return os.Link(target, program)
		}, refused},
		{"removed", func(program, _ string) error { return os.Remove(program) }, gone},
		{"a pipe", func(program, _ string) error {
			if err := os.Remove(program); err != nil {
				return err
			}
			return syscall.Mkfifo(program, 0o644)
		}, gone},
	} {
		t.Run(tc.name, func(t *testing.T) {
			dir, err := filepath.EvalSymlinks(t.TempDir())
			if err != nil {
				t.Fatal(err)
			}
			program, root := filepath.Join(dir, "6net"), filepath.Join(dir, "root")
			target := filepath.Join(root, "usr/local/bin/6net")
			if err := os.MkdirAll(filepath.Dir(target), 0o755); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(target, []byte("the build in place"), 0o755); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(program, self, 0o755); err != nil {
				t.Fatal(err)
			}
			ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
			defer cancel()
			cmd := exec.CommandContext(ctx, program, "-test.run=^TestInstallPlacesTheRunningBuildAndNoOther$")
			// It ends without tidying up, so its own directories are in this one.
			cmd.Env = append(os.Environ(), stage+"="+root, "TMPDIR="+dir)
			if strings.HasSuffix(tc.name, "interface mode") {
				cmd.Env = append(cmd.Env, stage+"_INTERFACE=1")
			}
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
			if err := tc.become(program, target); err != nil {
				t.Errorf("the file could not be made another: %v", err)
			}
			if _, err := in.Write([]byte("g")); err != nil {
				t.Fatal(err)
			}
			out, _ := io.ReadAll(says)
			err = cmd.Wait()
			got := read(t, target)
			if runtime.GOOS == "darwin" && tc.mac != "" {
				if err == nil || !strings.Contains(string(out), tc.mac) || got != "the build in place" {
					t.Fatalf("Install ended with %v and placed %.40q:\n%s", err, got, out)
				}
				return
			}
			if err != nil || got != string(self) {
				t.Fatalf("Install ended with %v and did not place the build that is running (%d bytes, want %d):\n%s", err, len(got), len(self), out)
			}
		})
	}
}

// placedBy is the install, and where root runs the tests the placing alone:
// the directories above a test's root need not be root's alone.
func placedBy(t *testing.T, opts Options) error {
	if opts.Euid() == 0 {
		_, err := placeBinary(t.Context(), opts.withDefaults())
		return err
	}
	return Install(t.Context(), opts, &fakeRunner{loaded: true})
}
