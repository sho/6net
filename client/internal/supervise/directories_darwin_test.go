package supervise

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"syscall"
	"testing"

	"github.com/sho/6net/client/internal/product"
)

// The directories an install has when nobody names any, on the Mac this runs
// on, with the system's own root and from the system's own /. Nothing stands in
// for anything, and nothing is written. A Mac on which this fails is one that
// no default install works on.
func TestTheDefaultDirectoriesOfThisMacAreOnesOnlyRootCanChange(t *testing.T) {
	another := product.Default()
	another.Name, another.Label, another.ServiceUser = "another", "com.example.another", "another"
	another.StateDir, another.LogDir = "/var/lib/another", "/var/log/another"
	for _, p := range []product.ProductConfig{product.Default(), another} {
		for _, iface := range []bool{true, false} {
			err := CheckDirectories(Options{Product: p, GOOS: "darwin", Interface: iface})
			if errors.Is(err, ErrDirectoryUnread) && errors.Is(err, fs.ErrPermission) && os.Geteuid() != 0 {
				t.Logf("%s is installed here, and only root can look into its directories: %v", p.Name, err)
				continue
			}
			if err != nil {
				t.Errorf("the default directories of %s, %s and %s: %v", p.Name, p.StateDir, p.LogDir, err)
			}
		}
	}
	// Each on its own, so that what is there is seen to have been looked at.
	l := &rootsLook{top: "/", owner: func(_ string, uid uint32) uint32 { return uid }}
	for _, path := range []string{"/", "/var", "/private", "/private/var", "/private/var/log", "/var/log"} {
		looked := false
		if err := l.in(path, func(*os.File) error { looked = true; return nil }); err != nil || !looked {
			t.Errorf("%s: %v, and looked at %t", path, err, looked)
		}
	}
	// These may be another account's on a Mac, or not there. Two of them are on
	// another volume than / is, and the names lead where the whole path does.
	for _, path := range []string{"/usr/local", "/Users", "/opt"} {
		if _, err := os.Stat(path); errors.Is(err, fs.ErrNotExist) {
			t.Logf("%s is not there", path)
			continue
		}
		looked := false
		err := l.in(path, func(*os.File) error { looked = true; return nil })
		var not *notRoots
		switch {
		case errors.As(err, &not):
			t.Logf("%s is not one only root can change here: %v", path, err)
		case err != nil || !looked:
			t.Errorf("%s: %v, and looked at %t", path, err, looked)
		}
	}
}

// Below a path macOS takes whole, where it finds nothing either way, there is
// nobody's directory an install could make one in, and that is no refusal. Where
// it says anything else of a part of the path, that is no pass.
func TestAPathThatMacOSTakesWholeAndFindsNothingBy(t *testing.T) {
	l := rootsLook{top: "/", owner: func(_ string, uid uint32) uint32 { return uid }}
	for _, name := range []string{"/.nofollow/6net-none/deeper", "/.vol/1/2/none", "/.resolve/1/6net-none/deeper"} {
		// What the system answers of the longest part of the path it does not
		// say is missing.
		at, err := name, fs.ErrNotExist
		for errors.Is(err, fs.ErrNotExist) {
			at = filepath.Dir(at)
			_, err = os.Stat(at)
		}
		looked := l.in(name, func(*os.File) error { return errors.New("it was looked into") })
		asked := CheckDirectories(Options{GOOS: "darwin", LogDir: name})
		switch {
		case err != nil:
			var why syscall.Errno
			if !errors.As(err, &why) || !errors.Is(looked, why) || !errors.Is(asked, ErrDirectoryUnread) {
				t.Errorf("%s, of which the system says %v: the look = %v and CheckDirectories = %v", name, err, looked, asked)
			}
		case at == "/" || filepath.Dir(at) == "/":
			if looked != nil {
				t.Errorf("%s, of which there is %s: the look = %v, want nil", name, at, looked)
			}
		default:
			t.Logf("%s is there on this Mac", at)
		}
	}
}

// An access list that lets somebody change a directory, or a file in it, is
// seen, and one that only denies or only lets somebody read is no reason to
// refuse.
func TestAnAccessListThatLetsSomebodyChangeIsRefused(t *testing.T) {
	list := func(t *testing.T, path string, entries ...string) {
		t.Helper()
		for _, entry := range entries {
			if out, err := exec.Command("/bin/chmod", "+a", entry, path).CombinedOutput(); err != nil {
				t.Fatalf("chmod +a %q: %v %s", entry, err, out)
			}
		}
		// A list may deny the test its own clean-up.
		t.Cleanup(func() { exec.Command("/bin/chmod", "-N", path).Run() })
	}
	for name, tc := range map[string]struct {
		entries []string
		refused bool
	}{
		"denies":                     {[]string{"everyone deny delete"}, false},
		"reads":                      {[]string{"everyone allow list,search,readattr,readextattr,readsecurity"}, false},
		"denies and reads":           {[]string{"everyone allow list", "everyone deny delete,add_file"}, false},
		"adds a file":                {[]string{"everyone allow add_file"}, true},
		"adds a directory":           {[]string{"everyone allow add_subdirectory"}, true},
		"deletes from it":            {[]string{"everyone allow delete_child"}, true},
		"deletes it":                 {[]string{"everyone allow delete"}, true},
		"changes its attributes":     {[]string{"everyone allow writeattr"}, true},
		"changes its extended ones":  {[]string{"everyone allow writeextattr"}, true},
		"changes its list":           {[]string{"everyone allow writesecurity"}, true},
		"takes it":                   {[]string{"everyone allow chown"}, true},
		"for what is made in it":     {[]string{"everyone allow add_file,file_inherit,only_inherit"}, true},
		"after one that only denies": {[]string{"everyone allow add_file", "everyone deny delete"}, true},
	} {
		t.Run(name, func(t *testing.T) {
			for what, path := range map[string]func(Options) string{
				"the log directory":           func(o Options) string { return o.LogDir },
				"the one above it":            func(o Options) string { return filepath.Dir(o.LogDir) },
				"the state directory":         func(o Options) string { return o.StateDir },
				"a directory of the engine's": func(o Options) string { return filepath.Join(o.StateDir, "tailscale", "profile-data") },
			} {
				opts, _ := rootsInstall(t)
				list(t, path(opts), tc.entries...)
				err := CheckDirectories(opts)
				if tc.refused != errors.Is(err, ErrUntrustedDirectory) || (!tc.refused && err != nil) {
					t.Errorf("%s: CheckDirectories = %v, want a refusal %t", what, err, tc.refused)
				}
				if tc.refused && err != nil {
					says(t, err, path(opts)+": its access list")
				}
			}
		})
	}
	t.Run("of a log file", func(t *testing.T) {
		opts, _ := rootsInstall(t)
		list(t, errLog(opts), "everyone allow append")
		if err := CheckDirectories(opts); !errors.Is(err, ErrUntrustedDirectory) {
			t.Errorf("CheckDirectories = %v, want ErrUntrustedDirectory", err)
		}
	})
}

func TestAnAccessListThatCannotBeReadIsAnError(t *testing.T) {
	f, err := os.Open(t.TempDir())
	must(t, err)
	f.Close()
	if allows, err := listAllowsChange(f); err == nil {
		t.Errorf("listAllowsChange of a closed file = %t, nil", allows)
	}
}

// A file or a directory that goes once it is open is still one that can be
// asked about, and is no reason to refuse.
func TestAFileThatGoesOnceItIsOpenIsNoReasonToRefuse(t *testing.T) {
	was := ignoresOwners
	t.Cleanup(func() { ignoresOwners = was })
	for _, name := range []string{"tailscaled.state", "profile-data"} {
		opts, _ := rootsInstall(t)
		going, gone := filepath.Join(opts.StateDir, "tailscale", name), false
		ignoresOwners = func(f *os.File) (bool, error) {
			if f.Name() == going {
				must(t, os.RemoveAll(going))
				gone = true
			}
			return was(f)
		}
		if err := CheckDirectories(opts); err != nil || !gone {
			t.Errorf("CheckDirectories = %v with %s gone %t, want nil", err, name, gone)
		}
	}
}

// Real volumes, from a disk image anybody may mount: one that holds to
// ownership is taken, and one that does not is refused by the place it is
// mounted at, also for a directory on it that is not there yet.
func TestARealVolumeThatIgnoresOwnershipIsRefused(t *testing.T) {
	if testing.Short() {
		t.Skip("it makes a disk image and mounts it")
	}
	hdiutil := func(args ...string) {
		t.Helper()
		if out, err := exec.Command("/usr/bin/hdiutil", args...).CombinedOutput(); err != nil {
			t.Fatalf("hdiutil %v: %v %s", args, err, out)
		}
	}
	image := filepath.Join(t.TempDir(), "image.dmg")
	hdiutil("create", "-quiet", "-size", "4m", "-fs", "HFS+", "-volname", "sixnet-test", image)
	for _, owners := range []string{"on", "off"} {
		t.Run("owners "+owners, func(t *testing.T) {
			opts, top := rootsInstall(t)
			at := filepath.Join(top, "volume")
			must(t, os.Mkdir(at, 0o755))
			// Registered before the attach, which may mount it and still fail,
			// and run before the directory it is in is removed.
			t.Cleanup(func() {
				out, err := exec.Command("/usr/bin/hdiutil", "detach", "-quiet", "-force", at).CombinedOutput()
				if err != nil && !t.Failed() {
					t.Errorf("hdiutil detach %s: %v %s", at, err, out)
				}
			})
			hdiutil("attach", "-quiet", "-nobrowse", "-owners", owners, "-mountpoint", at, image)
			opts.LogDir = filepath.Join(at, "not", "there")
			err := CheckDirectories(opts)
			if owners == "on" {
				if err != nil {
					t.Errorf("CheckDirectories on a volume that holds to ownership = %v", err)
				}
				return
			}
			if !errors.Is(err, ErrUntrustedDirectory) {
				t.Fatalf("CheckDirectories on a volume that ignores ownership = %v, want ErrUntrustedDirectory", err)
			}
			says(t, err, at+": ", "ignores ownership")
		})
	}
}

// macOS has paths it does not take name by name. By each of them, a directory
// that is there is no pass, and nor is one that is not there, which an install
// would make in the directory the whole path leads to.
func TestAPathThatMacOSTakesWholeIsNoPass(t *testing.T) {
	here, err := filepath.EvalSymlinks(t.TempDir())
	must(t, err)
	at, err := os.Stat(here)
	must(t, err)
	st := at.Sys().(*syscall.Stat_t)
	for _, whole := range []string{
		fmt.Sprintf("/.vol/%d/%d", st.Dev, st.Ino), "/.nofollow" + here, "/.resolve/1" + here,
	} {
		if same, err := os.Stat(whole); err != nil || !os.SameFile(at, same) {
			t.Logf("%s does not lead to the directory here (%v)", whole, err)
			continue
		}
		for _, name := range []string{whole, whole + "/none", whole + "/none/deeper"} {
			l := rootsLook{top: "/", owner: func(_ string, uid uint32) uint32 { return uid }}
			if err := l.in(name, func(*os.File) error { return nil }); err == nil {
				t.Errorf("the look at %s = nil", name)
			} else {
				says(t, err, "leads somewhere else")
			}
			if err := CheckDirectories(Options{GOOS: "darwin", LogDir: name}); !errors.Is(err, ErrDirectoryUnread) {
				t.Errorf("CheckDirectories of %s = %v, want ErrDirectoryUnread", name, err)
			}
		}
	}
}
