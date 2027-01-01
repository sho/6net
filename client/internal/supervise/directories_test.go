package supervise

import (
	"context"
	"errors"
	"fmt"
	"go/ast"
	"go/parser"
	"go/token"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/state"
)

// rootsInstall is root's install on macOS with an enrollment to stage, whose
// two directories are two levels down and there already, with everything in
// them that has to be looked at.
func rootsInstall(t *testing.T) (opts Options, top string) {
	t.Helper()
	opts = options(t, "darwin")
	opts.Euid = func() int { return 0 }
	seedEnrollment(t, opts.SourceStateDir)
	top = filepath.Dir(opts.StateDir)
	opts.StateDir, opts.LogDir = filepath.Join(top, "lib", "6net"), filepath.Join(top, "logs", "6net")
	for dir, mode := range map[string]os.FileMode{
		opts.LogDir: 0o755, opts.StateDir: 0o711, filepath.Join(opts.StateDir, state.TSNetDir, "profile-data", "1"): 0o700,
	} {
		if err := os.MkdirAll(dir, mode); err != nil {
			t.Fatal(err)
		}
	}
	for path, mode := range map[string]os.FileMode{
		outLog(opts): 0o644, errLog(opts): 0o644,
		filepath.Join(opts.StateDir, "status.json"):                         0o644,
		filepath.Join(opts.StateDir, state.TSNetDir, "tailscaled.state"):    0o600,
		filepath.Join(opts.StateDir, state.TSNetDir, "profile-data/1/some"): 0o600,
	} {
		if err := os.WriteFile(path, []byte("{}"), mode); err != nil {
			t.Fatal(err)
		}
	}
	return opts, top
}

func outLog(o Options) string { return filepath.Join(o.LogDir, "io.6net.connector.out.log") }
func errLog(o Options) string { return filepath.Join(o.LogDir, "io.6net.connector.err.log") }

// another gives path to another account: in fact where the test runs as root,
// and as the look is told where it does not.
func another(t *testing.T, opts Options, path string) {
	t.Helper()
	if os.Geteuid() == 0 {
		if err := os.Lchown(path, person, person); err != nil {
			t.Fatal(err)
		}
		return
	}
	was := opts.look.owner
	opts.look.owner = func(at string, uid uint32) uint32 {
		if at == path {
			return person
		}
		return was(at, uid)
	}
}

func must(t *testing.T, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}

// replace puts a link to target where path is.
func replace(t *testing.T, path, target string) {
	t.Helper()
	must(t, os.RemoveAll(path))
	must(t, os.Symlink(target, path))
}

// Root's install on macOS takes the daemon's directories only from a path that
// root alone can change, and refuses before it writes or stops anything. What
// it says names the path, and CheckDirectories says the same.
func TestInstallAsRootRefusesDirectoriesAnotherAccountCouldChange(t *testing.T) {
	type broken struct{ path, why string }
	for name, breaks := range map[string]func(t *testing.T, o Options, top string) broken{
		"a state directory that is another account's": func(t *testing.T, o Options, top string) broken {
			another(t, o, o.StateDir)
			return broken{o.StateDir, "owned by uid 65534, not root"}
		},
		"a log directory that is another account's": func(t *testing.T, o Options, top string) broken {
			another(t, o, o.LogDir)
			return broken{o.LogDir, "owned by uid 65534, not root"}
		},
		"a directory above the state directory": func(t *testing.T, o Options, top string) broken {
			another(t, o, filepath.Dir(o.StateDir))
			return broken{filepath.Dir(o.StateDir), "owned by uid 65534, not root"}
		},
		"a directory above the log directory": func(t *testing.T, o Options, top string) broken {
			another(t, o, filepath.Dir(o.LogDir))
			return broken{filepath.Dir(o.LogDir), "owned by uid 65534, not root"}
		},
		"a directory above both": func(t *testing.T, o Options, top string) broken {
			another(t, o, top)
			return broken{top, "owned by uid 65534, not root"}
		},
		"the one every path starts from": func(t *testing.T, o Options, top string) broken {
			another(t, o, o.look.top)
			return broken{o.look.top, "owned by uid 65534, not root"}
		},
		"a directory that is not there, in one that is another account's": func(t *testing.T, o Options, top string) broken {
			must(t, os.RemoveAll(o.LogDir))
			another(t, o, filepath.Dir(o.LogDir))
			return broken{filepath.Dir(o.LogDir), "owned by uid 65534, not root"}
		},
		"a state directory its group can write": func(t *testing.T, o Options, top string) broken {
			must(t, os.Chmod(o.StateDir, 0o770))
			return broken{o.StateDir, "it is drwxrwx---, writable by accounts other than root"}
		},
		"a directory above, as /tmp is": func(t *testing.T, o Options, top string) broken {
			must(t, os.Chmod(filepath.Dir(o.LogDir), 0o777|os.ModeSticky))
			return broken{filepath.Dir(o.LogDir), "it is drwxrwxrwt, writable by accounts other than root"}
		},
		"a link on the way that is another account's": func(t *testing.T, o Options, top string) broken {
			must(t, os.Rename(filepath.Join(top, "logs"), filepath.Join(top, "real")))
			must(t, os.Symlink("real", filepath.Join(top, "logs")))
			another(t, o, filepath.Join(top, "logs"))
			return broken{filepath.Join(top, "logs"), "a symbolic link owned by uid 65534, not root"}
		},
		"a link that is root's into a directory that is not": func(t *testing.T, o Options, top string) broken {
			elsewhere := filepath.Join(top, "elsewhere")
			must(t, os.MkdirAll(elsewhere, 0o755))
			replace(t, o.LogDir, elsewhere)
			another(t, o, elsewhere)
			return broken{elsewhere, "owned by uid 65534, not root"}
		},
		"a log file that is a link": func(t *testing.T, o Options, top string) broken {
			replace(t, outLog(o), filepath.Join(top, "anything"))
			return broken{outLog(o), "a symbolic link"}
		},
		"the other log file with a second name": func(t *testing.T, o Options, top string) broken {
			must(t, os.Link(errLog(o), filepath.Join(top, "second")))
			return broken{errLog(o), "another name as well"}
		},
		"a log file that is another account's": func(t *testing.T, o Options, top string) broken {
			another(t, o, errLog(o))
			return broken{errLog(o), "owned by uid 65534, not root"}
		},
		"a log file everybody can write": func(t *testing.T, o Options, top string) broken {
			must(t, os.Chmod(outLog(o), 0o666))
			return broken{outLog(o), "writable by accounts other than root"}
		},
		"a log file that is a pipe": func(t *testing.T, o Options, top string) broken {
			must(t, os.Remove(outLog(o)))
			must(t, unix.Mkfifo(outLog(o), 0o644))
			return broken{outLog(o), "not a regular file"}
		},
		"a state file that is a link": func(t *testing.T, o Options, top string) broken {
			path := filepath.Join(o.StateDir, "mode.json")
			replace(t, path, filepath.Join(top, "anything"))
			return broken{path, "a symbolic link"}
		},
		"a state file that is another account's": func(t *testing.T, o Options, top string) broken {
			path := filepath.Join(o.StateDir, "status.json")
			another(t, o, path)
			return broken{path, "owned by uid 65534, not root"}
		},
		"the engine's directory as a link": func(t *testing.T, o Options, top string) broken {
			path := filepath.Join(o.StateDir, state.TSNetDir)
			replace(t, path, top)
			return broken{path, "not a directory"}
		},
		"a link deep in the engine's directory": func(t *testing.T, o Options, top string) broken {
			path := filepath.Join(o.StateDir, state.TSNetDir, "profile-data", "1", "some")
			replace(t, path, filepath.Join(top, "anything"))
			return broken{path, "a symbolic link"}
		},
		"a directory in the engine's that is another account's": func(t *testing.T, o Options, top string) broken {
			path := filepath.Join(o.StateDir, state.TSNetDir, "profile-data")
			another(t, o, path)
			return broken{path, "owned by uid 65534, not root"}
		},
	} {
		for _, iface := range []bool{true, false} {
			t.Run(fmt.Sprintf("%s, interface %t", name, iface), func(t *testing.T) {
				opts, top := rootsInstall(t)
				opts.Interface = iface
				// The binary is asked about first, and is not the question.
				opts.BinaryPath = rootsBinary(t)
				wrong := breaks(t, opts, top)
				before, runner := everything(t, top), &fakeRunner{loaded: true, printed: launchdRunning}

				err := Install(context.Background(), opts, runner)
				if !errors.Is(err, ErrUntrustedDirectory) || errors.Is(err, ErrDirectoryUnread) {
					t.Fatalf("Install = %v, want ErrUntrustedDirectory", err)
				}
				says(t, err, wrong.path+": ", wrong.why, "Nothing was written, and nothing was stopped")
				if len(runner.calls) != 0 {
					t.Errorf("a refused install ran %v", runner.argv())
				}
				if after := everything(t, top); after != before {
					t.Errorf("a refused install changed something:\n%s\nwas:\n%s", after, before)
				}
				asked := CheckDirectories(opts)
				if asked == nil || asked.Error()+". Nothing was written, and nothing was stopped" != err.Error() {
					t.Errorf("CheckDirectories = %v, and Install = %v", asked, err)
				}
				// Not root's install, and not macOS: no such question.
				linux := opts
				linux.GOOS = "linux"
				if err := CheckDirectories(linux); err != nil {
					t.Errorf("CheckDirectories on Linux = %v", err)
				}
			})
		}
	}
}

// What root alone can change is taken, whatever it looks like, and so are names
// that are not this program's.
func TestInstallAsRootTakesDirectoriesOnlyRootCanChange(t *testing.T) {
	for name, arrange := range map[string]func(t *testing.T, o *Options, top string){
		"directories that are there": func(*testing.T, *Options, string) {},
		"directories that are not": func(t *testing.T, o *Options, top string) {
			must(t, os.RemoveAll(filepath.Join(top, "lib")))
			must(t, os.RemoveAll(filepath.Join(top, "logs")))
		},
		// /var is a link to private/var on every Mac.
		"a link on the way, as /var is": func(t *testing.T, o *Options, top string) {
			must(t, os.MkdirAll(filepath.Join(top, "private", "var"), 0o755))
			must(t, os.Symlink("private/var", filepath.Join(top, "var")))
			o.StateDir, o.LogDir = filepath.Join(top, "var/lib/6net"), filepath.Join(top, "var/log/6net")
		},
		"links that go up, and from the top": func(t *testing.T, o *Options, top string) {
			must(t, os.Symlink("../lib/../logs/./6net", filepath.Join(top, "logs", "up")))
			must(t, os.Symlink(filepath.Join(top, "logs", "up"), filepath.Join(top, "whole")))
			o.LogDir = filepath.Join(top, "whole")
		},
		"names that are not this program's": func(t *testing.T, o *Options, top string) {
			for _, dir := range []string{o.StateDir, o.LogDir} {
				must(t, os.Symlink(top, filepath.Join(dir, "jobs")))
				must(t, os.WriteFile(filepath.Join(dir, "discovery.json"), nil, 0o666))
				must(t, os.Chmod(filepath.Join(dir, "discovery.json"), 0o666))
				another(t, *o, filepath.Join(dir, "discovery.json"))
			}
		},
	} {
		t.Run(name, func(t *testing.T) {
			opts, top := rootsInstall(t)
			arrange(t, &opts, top)
			if err := CheckDirectories(opts); err != nil {
				t.Errorf("CheckDirectories = %v", err)
			}
			opts.BinaryPath = rootsBinary(t)
			if err := Install(context.Background(), opts, &fakeRunner{}); err != nil {
				t.Fatalf("Install = %v", err)
			}
			// And again over what that one left.
			if err := CheckDirectories(opts); err != nil {
				t.Errorf("CheckDirectories after an install = %v", err)
			}
		})
	}
}

// A path that cannot be looked at is neither a pass nor a fault of the path's.
// One that is known to be wrong is said before it.
func TestWhatCannotBeLookedAtIsNoPass(t *testing.T) {
	opts, top := rootsInstall(t)
	opts.BinaryPath = rootsBinary(t) // asked about first
	loop := filepath.Join(top, "loop")
	must(t, os.Symlink("loop", loop))
	opts.StateDir = filepath.Join(loop, "6net")
	err := CheckDirectories(opts)
	if !errors.Is(err, ErrDirectoryUnread) || errors.Is(err, ErrUntrustedDirectory) || !errors.Is(err, unix.ELOOP) {
		t.Errorf("CheckDirectories through a loop = %v, want ErrDirectoryUnread", err)
	}
	runner := &fakeRunner{}
	if err := Install(context.Background(), opts, runner); !errors.Is(err, ErrDirectoryUnread) || len(runner.calls) != 0 {
		t.Errorf("Install through a loop = %v, and ran %v", err, runner.argv())
	}
	another(t, opts, opts.LogDir)
	if err := CheckDirectories(opts); !errors.Is(err, ErrUntrustedDirectory) || errors.Is(err, ErrDirectoryUnread) {
		t.Errorf("CheckDirectories = %v, want the directory that is known to be wrong", err)
	}

	opts, _ = rootsInstall(t)
	must(t, os.RemoveAll(opts.LogDir))
	must(t, os.WriteFile(opts.LogDir, nil, 0o600))
	if err := CheckDirectories(opts); !errors.Is(err, ErrDirectoryUnread) || !errors.Is(err, unix.ENOTDIR) {
		t.Errorf("CheckDirectories of a file = %v, want ErrDirectoryUnread", err)
	}
	if os.Geteuid() == 0 {
		return // who may look into anything
	}
	opts, _ = rootsInstall(t)
	closed := filepath.Join(opts.StateDir, state.Names()[0])
	must(t, os.WriteFile(closed, nil, 0))
	if err := CheckDirectories(opts); !errors.Is(err, ErrDirectoryUnread) || !errors.Is(err, fs.ErrPermission) {
		t.Errorf("CheckDirectories of a closed file = %v, want ErrDirectoryUnread", err)
	}
	another(t, opts, filepath.Join(opts.StateDir, "status.json"))
	if err := CheckDirectories(opts); !errors.Is(err, ErrUntrustedDirectory) || errors.Is(err, ErrDirectoryUnread) {
		t.Errorf("CheckDirectories = %v, want the file that is known to be wrong", err)
	}
	opts, _ = rootsInstall(t)
	must(t, os.Chmod(opts.StateDir, 0))
	t.Cleanup(func() { os.Chmod(opts.StateDir, 0o700) })
	if err := CheckDirectories(opts); !errors.Is(err, ErrDirectoryUnread) || !errors.Is(err, fs.ErrPermission) {
		t.Errorf("CheckDirectories of a closed directory = %v, want ErrDirectoryUnread", err)
	}
}

// The first look is beside a daemon that runs, whose engine writes a file under
// a name of its own and renames it over the old one. A name that goes between
// the look at it and the open is a name that is missing.
func TestAFileThatGoesWhileItIsLookedAtIsMissing(t *testing.T) {
	for _, name := range []string{"tailscaled.state.tmp1", "profile-data"} {
		opts, _ := rootsInstall(t)
		going := filepath.Join(opts.StateDir, state.TSNetDir, name)
		if name != "profile-data" {
			must(t, os.WriteFile(going, nil, 0o600))
		}
		was, gone := opts.look.owner, false
		opts.look.owner = func(at string, uid uint32) uint32 {
			if at == going {
				must(t, os.RemoveAll(going))
				gone = true
			}
			return was(at, uid)
		}
		if err := CheckDirectories(opts); err != nil || !gone {
			t.Errorf("CheckDirectories = %v with %s gone %t, want nil", err, name, gone)
		}
	}
}

// A volume that ignores ownership says of every owner that it is one it may
// not be.
func TestAVolumeThatIgnoresOwnershipIsRefused(t *testing.T) {
	was := ignoresOwners
	t.Cleanup(func() { ignoresOwners = was })
	opts, _ := rootsInstall(t)
	ignoresOwners = func(f *os.File) (bool, error) { return f.Name() == opts.LogDir, nil }
	err := CheckDirectories(opts)
	if !errors.Is(err, ErrUntrustedDirectory) {
		t.Fatalf("CheckDirectories = %v, want ErrUntrustedDirectory", err)
	}
	says(t, err, opts.LogDir+": ", "ignores ownership")
}

// The directories are looked at again once the daemon is stopped and the state
// directory is held, before an identity is discarded: the install ends there
// with the identity whole and the daemon started again.
func TestTheDirectoriesAreLookedAtAgainBeforeAnythingInThemChanges(t *testing.T) {
	opts, runner := served(t, "darwin")
	opts.Euid = func() int { return 0 }
	opts.BinaryPath = rootsBinary(t)
	writeUnit(t, opts, unitOf(opts))
	opts.ReplaceIdentity = true
	node := exchanged(t, opts.StateDir)
	seedEnrollment(t, opts.SourceStateDir)
	runner.before = func(line string) error {
		if strings.HasPrefix(line, "launchctl bootout") {
			return os.Chmod(opts.LogDir, 0o777)
		}
		return nil
	}
	err := Install(context.Background(), opts, runner)
	if !errors.Is(err, ErrUntrustedDirectory) {
		t.Fatalf("Install = %v, want ErrUntrustedDirectory", err)
	}
	says(t, err, opts.LogDir+": ", "is whole")
	if kept, err := (&state.Store{Dir: opts.StateDir}).LoadNode(); err != nil || kept.NodeID != node.NodeID {
		t.Errorf("the identity is %v (%v), want %s", kept.NodeID, err, node.NodeID)
	}
	if last := runner.argv(); len(last) == 0 || !strings.HasPrefix(last[len(last)-1], "launchctl bootstrap") {
		t.Errorf("the install ended with %v, want the daemon started again", last)
	}
}

// Every name the state store has is one the look knows.
func TestTheLookKnowsEveryNameOfTheStateStore(t *testing.T) {
	files, err := filepath.Glob("../state/*.go")
	must(t, err)
	found := 0
	for _, file := range files {
		if strings.HasSuffix(file, "_test.go") {
			continue
		}
		tree, err := parser.ParseFile(token.NewFileSet(), file, nil, 0)
		must(t, err)
		ast.Inspect(tree, func(n ast.Node) bool {
			spec, ok := n.(*ast.ValueSpec)
			if !ok {
				return true
			}
			for i, name := range spec.Names {
				if !strings.HasSuffix(name.Name, "File") || i >= len(spec.Values) {
					continue
				}
				lit, ok := spec.Values[i].(*ast.BasicLit)
				if !ok || lit.Kind != token.STRING {
					continue
				}
				value, _ := strconv.Unquote(lit.Value)
				found++
				if !slices.Contains(state.Names(), value) {
					t.Errorf("%s in %s is %q, which state.Names does not have", name.Name, file, value)
				}
			}
			return true
		})
	}
	if found != len(state.Names()) {
		t.Errorf("%d names are in the package, and state.Names has %d", found, len(state.Names()))
	}
}

// The log directory that is looked at and made is the one the plist names,
// however the path to it is written.
func TestTheLogDirectoryLookedAtIsTheOneThePlistNames(t *testing.T) {
	opts, top := rootsInstall(t)
	opts.BinaryPath = rootsBinary(t)
	// Out of a link and up again is not where the names alone lead.
	must(t, os.MkdirAll(filepath.Join(top, "private", "tmp"), 0o755))
	must(t, os.Symlink("private/tmp", filepath.Join(top, "tmp")))
	opts.LogDir = top + "/tmp/../logs/6net"

	another(t, opts, filepath.Join(top, "logs", "6net"))
	if err := CheckDirectories(opts); !errors.Is(err, ErrUntrustedDirectory) {
		t.Errorf("CheckDirectories = %v, want the directory the plist names refused", err)
	}
	opts, top = rootsInstall(t)
	opts.BinaryPath = rootsBinary(t)
	must(t, os.MkdirAll(filepath.Join(top, "private", "tmp"), 0o755))
	must(t, os.Symlink("private/tmp", filepath.Join(top, "tmp")))
	opts.LogDir = top + "/tmp/../logs/6net"
	must(t, os.RemoveAll(filepath.Join(top, "logs")))
	must(t, Install(t.Context(), opts, &fakeRunner{}))
	if _, err := os.Stat(filepath.Join(top, "logs", "6net")); err != nil {
		t.Errorf("the directory the plist names was not made: %v", err)
	}
	if _, err := os.Lstat(filepath.Join(top, "private", "logs")); !os.IsNotExist(err) {
		t.Errorf("a directory was made where nothing is kept: %v", err)
	}
}

// A label may have a slash in it, and its log files are then in a directory
// below the one that is named.
func TestTheDirectoryOfTheLogFilesIsLookedAtWhateverTheLabel(t *testing.T) {
	opts, _ := rootsInstall(t)
	opts.Label = "theirs/connector"
	below := filepath.Join(opts.LogDir, "theirs")
	must(t, os.Mkdir(below, 0o755))
	must(t, CheckDirectories(opts))
	another(t, opts, below)
	err := CheckDirectories(opts)
	if !errors.Is(err, ErrUntrustedDirectory) {
		t.Fatalf("CheckDirectories = %v, want ErrUntrustedDirectory", err)
	}
	says(t, err, below+": it is owned by")
}

// A path leads through a link to where the system says it does: up from where
// the link is, and on with the names that follow the link. What is another
// account's there is refused.
func TestTheLookEndsWhereThePathDoes(t *testing.T) {
	for name, arrange := range map[string]func(t *testing.T, o *Options, top string) (wrong string){
		"up, in a link's target": func(t *testing.T, o *Options, top string) string {
			must(t, os.Symlink("../theirs", filepath.Join(top, "lib", "up")))
			o.LogDir = filepath.Join(top, "lib", "up")
			return filepath.Join(top, "theirs")
		},
		"the names after a link": func(t *testing.T, o *Options, top string) string {
			must(t, os.Symlink("lib", filepath.Join(top, "link")))
			o.LogDir = filepath.Join(top, "link", "theirs")
			return filepath.Join(top, "lib", "theirs")
		},
	} {
		t.Run(name, func(t *testing.T) {
			opts, top := rootsInstall(t)
			wrong := arrange(t, &opts, top)
			must(t, os.MkdirAll(wrong, 0o755))
			another(t, opts, wrong)
			err := CheckDirectories(opts)
			if !errors.Is(err, ErrUntrustedDirectory) {
				t.Fatalf("CheckDirectories = %v, want ErrUntrustedDirectory", err)
			}
			says(t, err, wrong+": it is owned by")
		})
	}
}

// A name that is not there and up from it again is where it began, and the
// names after that are looked at.
func TestTheLookGoesUpOutOfWhatIsNotThere(t *testing.T) {
	opts, top := rootsInstall(t)
	another(t, opts, opts.LogDir)
	var not *notRoots
	dir, _, err := opts.look.walk(top + "/none/deeper/../../logs/6net")
	if !errors.As(err, &not) || not.path != opts.LogDir {
		t.Errorf("walk = %v, %v, want %s refused", dir, err, opts.LogDir)
	}
}

// What everybody can write and its group cannot is refused as well.
func TestWhatOnlyOthersCanWriteIsRefused(t *testing.T) {
	opts, _ := rootsInstall(t)
	for _, path := range []string{opts.StateDir, opts.LogDir, outLog(opts), filepath.Join(opts.StateDir, "status.json")} {
		was, err := os.Stat(path)
		must(t, err)
		must(t, os.Chmod(path, was.Mode().Perm()|0o002))
		err = CheckDirectories(opts)
		if !errors.Is(err, ErrUntrustedDirectory) {
			t.Errorf("CheckDirectories with %s = %v, want ErrUntrustedDirectory", path, err)
		} else {
			says(t, err, path+": ", "writable by accounts other than root")
		}
		must(t, os.Chmod(path, was.Mode().Perm()))
	}
}

// everythingLookedAt is each path of an install that is asked about.
func everythingLookedAt(o Options, top string) []string {
	engine := filepath.Join(o.StateDir, state.TSNetDir)
	return []string{
		o.look.top, top, o.StateDir, o.LogDir, outLog(o), errLog(o), filepath.Join(o.StateDir, "status.json"),
		engine, filepath.Join(engine, "tailscaled.state"), filepath.Join(engine, "profile-data/1/some"),
	}
}

// The volume is asked about for everything that is looked at, and a volume that
// does not answer is no pass. So is the access list, and one that cannot be
// read.
func TestTheVolumeAndTheAccessListOfEverythingAreAskedAbout(t *testing.T) {
	for _, asked := range []struct {
		what, says string
		stand      *func(*os.File) (bool, error)
	}{{"volume", "ignores ownership", &ignoresOwners}, {"access list", "its access list", &listAllowsChange}} {
		t.Run(asked.what, func(t *testing.T) {
			was := *asked.stand
			t.Cleanup(func() { *asked.stand = was })
			opts, top := rootsInstall(t)
			for _, path := range everythingLookedAt(opts, top) {
				*asked.stand = func(f *os.File) (bool, error) { return f.Name() == path, nil }
				if err := CheckDirectories(opts); !errors.Is(err, ErrUntrustedDirectory) {
					t.Errorf("CheckDirectories with such a one at %s = %v, want ErrUntrustedDirectory", path, err)
				} else {
					says(t, err, path+": ", asked.says)
				}
				*asked.stand = func(f *os.File) (bool, error) {
					if f.Name() == path {
						return false, unix.EIO
					}
					return false, nil
				}
				if err := CheckDirectories(opts); !errors.Is(err, ErrDirectoryUnread) || !errors.Is(err, unix.EIO) {
					t.Errorf("CheckDirectories with one that does not answer at %s = %v, want ErrDirectoryUnread", path, err)
				}
			}
		})
	}
}

// CheckDirectories refuses a state directory that is named by a link, as an
// install does, though the link is root's.
func TestCheckDirectoriesRefusesAStateDirectoryThatIsALink(t *testing.T) {
	opts, top := rootsInstall(t)
	link := filepath.Join(top, "link")
	must(t, os.Symlink(opts.StateDir, link))
	opts.StateDir = link
	if err := CheckDirectories(opts); !errors.Is(err, state.ErrLinkedDir) {
		t.Errorf("CheckDirectories = %v, want ErrLinkedDir", err)
	}
}

// An install the second look refuses has let go of the state directory when it
// starts the daemon again, which holds it.
func TestTheSecondLookLetsGoOfTheStateDirectory(t *testing.T) {
	opts, runner := served(t, "darwin")
	opts.Euid = func() int { return 0 }
	opts.BinaryPath = rootsBinary(t)
	writeUnit(t, opts, unitOf(opts))
	opts.ReplaceIdentity = true
	exchanged(t, opts.StateDir)
	seedEnrollment(t, opts.SourceStateDir)
	started := false
	runner.before = func(line string) error {
		switch {
		case strings.HasPrefix(line, "launchctl bootout"):
			return os.Chmod(opts.LogDir, 0o777)
		case strings.HasPrefix(line, "launchctl bootstrap"):
			started = true
			if err := state.Exclusive(opts.StateDir, func(*state.Store) error { return nil }); err != nil {
				t.Errorf("the daemon that is started again cannot hold its state directory: %v", err)
			}
		}
		return nil
	}
	if err := Install(context.Background(), opts, runner); !errors.Is(err, ErrUntrustedDirectory) {
		t.Fatalf("Install = %v, want ErrUntrustedDirectory", err)
	}
	if !started {
		t.Error("the daemon was not started again")
	}
}

// A daemon that runs replaces and removes files while they are looked at, and
// a file that is gone is as one that was never there.
func TestFilesThatComeAndGoAreNoRefusal(t *testing.T) {
	opts, _ := rootsInstall(t)
	dir := filepath.Join(opts.StateDir, state.TSNetDir)
	stop, stopped := make(chan struct{}), make(chan struct{})
	go func() {
		defer close(stopped)
		for {
			select {
			case <-stop:
				return
			default:
			}
			if f, err := os.CreateTemp(dir, "tailscaled.state.tmp"); err == nil {
				f.Close()
				os.Rename(f.Name(), filepath.Join(dir, "tailscaled.state"))
			}
			below := filepath.Join(dir, "profile-data", "2")
			os.Mkdir(below, 0o700)
			os.WriteFile(filepath.Join(below, "some"), nil, 0o600)
			os.RemoveAll(below)
		}
	}()
	for end := time.Now().Add(time.Second); time.Now().Before(end); {
		if err := CheckDirectories(opts); err != nil {
			t.Errorf("CheckDirectories = %v", err)
			break
		}
	}
	close(stop)
	<-stopped
}

// No directory can be made through a link that leads nowhere, so an install
// would not get past it, and it is said before anything is written.
func TestALinkThatLeadsNowhereIsNoPass(t *testing.T) {
	for _, log := range []string{"dangling", "dangling/6net", "through/6net", "half", "half/6net"} {
		opts, top := rootsInstall(t)
		opts.BinaryPath = rootsBinary(t)
		must(t, os.Symlink("not-there", filepath.Join(top, "dangling")))
		must(t, os.Symlink("dangling", filepath.Join(top, "through")))
		// By a link that leads to what is there, and on to what is not.
		must(t, os.Symlink("logs", filepath.Join(top, "there")))
		must(t, os.Symlink("there/not-there", filepath.Join(top, "half")))
		opts.LogDir = filepath.Join(top, log)
		if err := CheckDirectories(opts); !errors.Is(err, ErrDirectoryUnread) {
			t.Errorf("CheckDirectories by way of %s = %v, want ErrDirectoryUnread", log, err)
		} else {
			says(t, err, "leads nowhere")
		}
		runner := &fakeRunner{}
		if err := Install(t.Context(), opts, runner); !errors.Is(err, ErrDirectoryUnread) || len(runner.calls) != 0 {
			t.Errorf("Install by way of %s = %v, and ran %v", log, err, runner.argv())
		}
	}
	// A link that leads to what is there is followed, and what is missing after
	// it is made.
	opts, top := rootsInstall(t)
	opts.BinaryPath = rootsBinary(t)
	must(t, os.Symlink("logs", filepath.Join(top, "there")))
	must(t, os.Symlink("there", filepath.Join(top, "through")))
	opts.LogDir = filepath.Join(top, "through", "new", "6net")
	must(t, Install(t.Context(), opts, &fakeRunner{}))
	if _, err := os.Stat(filepath.Join(top, "logs", "new", "6net")); err != nil {
		t.Errorf("the directory after the link was not made: %v", err)
	}
}

// A directory is what was walked to only when its whole path leads there too,
// and one that was not found is missing only when its whole path comes no
// further than the walk did.
func TestTheWholePathHasToLeadWhereItsNamesDo(t *testing.T) {
	here, other := t.TempDir(), t.TempDir()
	dir, err := os.Open(here)
	must(t, err)
	defer dir.Close()
	below := filepath.Join(here, "below")
	must(t, os.Mkdir(below, 0o755))
	must(t, os.Symlink("loop", filepath.Join(here, "loop")))
	for _, tc := range []struct {
		name      string
		there, ok bool
	}{
		{here, true, true},
		{other, true, false},
		{filepath.Join(here, "none"), true, false},
		{filepath.Join(here, "none"), false, true},
		{filepath.Join(here, "none", "deeper"), false, true},
		{below, false, false},
		{filepath.Join(below, "none"), false, false},
		{filepath.Join(below, "none", "deeper"), false, false},
		{filepath.Join(other, "none"), false, false},
		// What could not be told is not missing.
		{filepath.Join(here, "loop", "none"), false, false},
	} {
		err := leadsTo(tc.name, dir, tc.there)
		if (err == nil) != tc.ok {
			t.Errorf("leadsTo(%s, %s, %t) = %v", tc.name, here, tc.there, err)
		}
		// Who can change that other place was not looked at.
		if _, not := err.(*notRoots); not {
			t.Errorf("leadsTo(%s, %s, %t) = %v, which says whose it is", tc.name, here, tc.there, err)
		}
	}
}

// A directory that is not there has nothing in it: what is in the one it would
// be made in is not the daemon's, whatever its name.
func TestADirectoryThatIsNotThereHasNothingInIt(t *testing.T) {
	opts, _ := rootsInstall(t)
	above := outLog(opts)
	opts.LogDir = filepath.Join(opts.LogDir, "not", "there")
	must(t, os.Chmod(above, 0o666))
	must(t, CheckDirectories(opts))
}
