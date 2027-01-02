package state

import (
	"errors"
	"fmt"
	"go/ast"
	"go/parser"
	"go/token"
	"go/types"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/exitcodes"
)

const remedy = "Do this"

// listed is every name under dir.
func listed(t *testing.T, dir string) []string {
	t.Helper()
	var names []string
	err := filepath.WalkDir(dir, func(path string, _ os.DirEntry, err error) error {
		names = append(names, strings.TrimPrefix(path, dir))
		return err
	})
	if err != nil {
		t.Fatal(err)
	}
	return names
}

// kept is a state directory with something by every name the client keeps, and
// two of another program's.
func kept(t *testing.T) string {
	t.Helper()
	dir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(dir, 0o711); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"tailscale/profile-data/1", "jobs", "sessions"} {
		if err := os.MkdirAll(filepath.Join(dir, name), 0o700); err != nil {
			t.Fatal(err)
		}
	}
	names := append(Names(), "tailscale/tailscaled.state", "tailscale/profile-data/1/some", "jobs/1", "sessions/1")
	for _, name := range names {
		// The locks are made by what takes them, and say here that nothing was.
		if !strings.HasSuffix(name, ".lock") {
			if err := os.WriteFile(filepath.Join(dir, name), []byte("{}"), 0o600); err != nil {
				t.Fatal(err)
			}
		}
	}
	return dir
}

// starts is each way a node with an interface takes its directory, and the
// question beforehand. ran reports that it got as far as having it.
func starts(dir string) map[string]func() (ran bool, err error) {
	return map[string]func() (bool, error){
		"ExclusiveBeside": func() (ran bool, err error) {
			err = ExclusiveBeside(dir, true, remedy, func(*Store, *PassedOver) (func(func()), error) { ran = true; return nil, nil })
			return ran, err
		},
		"OccupyForRoot": func() (bool, error) {
			release, err := OccupyForRoot(dir, remedy)
			if err != nil {
				return false, err
			}
			release()
			return true, nil
		},
		"CheckRootsStart": func() (bool, error) {
			err := CheckRootsStart(dir, remedy)
			return err == nil, err
		},
	}
}

// Each thing the client keeps that is not root's refuses the start, by name,
// with a code nothing starts the daemon again on, and with nothing made or
// written. The question beforehand answers the same.
func TestAStartWithAnInterfaceTakesOnlyWhatIsRoots(t *testing.T) {
	const user = 4242
	theirs := append(Names(), "tailscale", "tailscale/tailscaled.state", "tailscale/profile-data", "tailscale/profile-data/1/some")
	for _, name := range theirs {
		dir := kept(t)
		at := filepath.Join(dir, name)
		if strings.HasSuffix(name, ".lock") {
			if err := os.WriteFile(at, nil, 0o600); err != nil {
				t.Fatal(err)
			}
		}
		before := listed(t, dir)
		back := AsRootOnLinux(func(path string, _ uint32) uint32 {
			if path == at {
				return user
			}
			return 0
		})
		t.Cleanup(back)
		for how, start := range starts(dir) {
			ran, err := start()
			if ran || !errors.Is(err, ErrStateNotRoots) {
				t.Errorf("%s with %s the user's = %t, %v, want ErrStateNotRoots", how, name, ran, err)
				continue
			}
			if code, _ := exitcodes.Of(err); code != exitcodes.Usage {
				t.Errorf("%s with %s the user's has the code %d, want %d", how, name, code, exitcodes.Usage)
			}
			if got := err.Error(); !strings.HasPrefix(got, at+" belongs to uid 4242, ") || !strings.HasSuffix(got, ". "+remedy+". Nothing in the directory was changed") {
				t.Errorf("%s with %s the user's says %q", how, name, got)
			}
			var other *OtherOwnerError
			if errors.As(err, &other) {
				t.Errorf("%s with %s the user's says the directory is", how, name)
			}
		}
		back()
		if after := listed(t, dir); !slices.Equal(before, after) {
			t.Errorf("with %s the user's the directory held %q and holds %q", name, before, after)
		}
	}
}

// A thing of the client's that is root's, and that its group or others may write
// to, refuses the start by name and mode. A link's own mode is nothing.
func TestAStartWithAnInterfaceTakesNothingOthersMayWriteTo(t *testing.T) {
	defer AsRootOnLinux(func(string, uint32) uint32 { return 0 })()
	for name, mode := range map[string]os.FileMode{"node.json": 0o602, "tailscale": 0o770, "tailscale/tailscaled.state": 0o620} {
		dir := kept(t)
		at := filepath.Join(dir, name)
		if err := os.Chmod(at, mode); err != nil {
			t.Fatal(err)
		}
		before := listed(t, dir)
		for how, start := range starts(dir) {
			ran, err := start()
			if code, _ := exitcodes.Of(err); ran || !errors.Is(err, ErrStateNotRoots) || code != exitcodes.Usage {
				t.Errorf("%s with %s of mode %o = %t, %v, want ErrStateNotRoots", how, name, mode, ran, err)
			} else if !strings.HasPrefix(err.Error(), fmt.Sprintf("%s may be written by more than root (mode %04o), ", at, mode)) {
				t.Errorf("%s with %s of mode %o says %q", how, name, mode, err)
			}
		}
		if after := listed(t, dir); !slices.Equal(before, after) {
			t.Errorf("the directory held %q and holds %q", before, after)
		}
	}
	dir := kept(t)
	if err := os.Symlink("nowhere", filepath.Join(dir, TSNetDir, "link")); err != nil {
		t.Fatal(err)
	}
	if err := CheckRootsStart(dir, remedy); err != nil {
		t.Errorf("CheckRootsStart with a link of root's = %v", err)
	}
}

// Each of the client's own names in the directory is a plain file or is missing,
// and the engine's is a directory or is missing. Anything else there refuses the
// start, whoever's it is and wherever a link leads, with what it is, and with
// what to do, which is not the install. Nothing is waited on or opened.
func TestAStartWithAnInterfaceTakesNothingElseByAFilesName(t *testing.T) {
	defer AsRootOnLinux(func(path string, _ uint32) uint32 {
		if strings.Contains(path, "theirs") {
			return 4242
		}
		return 0
	})()
	outside := t.TempDir()
	for _, name := range []string{"roots", "theirs"} {
		if err := errors.Join(os.Mkdir(filepath.Join(outside, name+"-dir"), 0o700),
			os.WriteFile(filepath.Join(outside, name), []byte("{}"), 0o600)); err != nil {
			t.Fatal(err)
		}
	}
	link := func(to string) func(at string) error {
		return func(at string) error { return os.Symlink(filepath.Join(outside, to), at) }
	}
	for what, tc := range map[string]struct {
		put  func(at string) error
		says string
		mode os.FileMode
	}{
		"a link of root's to a file of root's":           {link("roots"), "a symbolic link", os.ModeSymlink},
		"a link of root's to another account's file":     {link("theirs"), "a symbolic link", os.ModeSymlink},
		"a link of root's to a directory":                {link("roots-dir"), "a symbolic link", os.ModeSymlink},
		"a link of root's that leads nowhere":            {link("nowhere"), "a symbolic link", os.ModeSymlink},
		"a pipe of root's":                               {func(at string) error { return unix.Mkfifo(at, 0o600) }, "a pipe", os.ModeNamedPipe},
		"a directory in a file's name, or the other way": {nil, "", 0},
	} {
		for _, name := range append(Names(), TSNetDir) {
			dir := kept(t)
			at := filepath.Join(dir, name)
			put, says, mode, made := tc.put, tc.says, tc.mode, "a plain file"
			if name == TSNetDir {
				made = "a directory"
			}
			if put == nil {
				put, says, mode = func(at string) error { return os.Mkdir(at, 0o700) }, "a directory", os.ModeDir
				if name == TSNetDir {
					put, says, mode = func(at string) error { return os.WriteFile(at, nil, 0o600) }, "a plain file", 0
				}
			}
			if err := errors.Join(os.RemoveAll(at), put(at)); err != nil {
				t.Fatal(err)
			}
			before := listed(t, dir)
			for how, start := range starts(dir) {
				ran, err := start()
				var of *NotRootsError
				if code, _ := exitcodes.Of(err); ran || !errors.Is(err, ErrStateNotRoots) || !errors.As(err, &of) || code != exitcodes.Usage {
					t.Errorf("%s with %s by the name %s = %t, %v, want ErrStateNotRoots", how, what, name, ran, err)
					continue
				}
				if of.Path != at || of.Fault != FaultKind || of.UID != 0 || of.Mode.Type() != mode {
					t.Errorf("%s with %s by the name %s has %+v", how, what, name, of)
				}
				todo := "Remove it"
				switch {
				case mode == os.ModeSymlink && name == TSNetDir:
					todo = "Put the directory itself there, or remove the link"
				case mode == os.ModeSymlink:
					todo = "Put the plain file itself there, or remove the link"
				}
				want := at + " is " + says + ", and a node with an interface starts only where that is " + made + ", which the client makes itself, or is missing. " + todo + ". Nothing in the directory was changed"
				if got := err.Error(); got != want {
					t.Errorf("%s with %s by the name %s says %q, want %q", how, what, name, got, want)
				}
			}
			if after := listed(t, dir); !slices.Equal(before, after) {
				t.Errorf("with %s by the name %s the directory held %q and holds %q", what, name, before, after)
			}
		}
	}

	// Another account's is refused as what it is, and not as whose.
	dir := kept(t)
	at := filepath.Join(dir, nodeFile)
	if err := errors.Join(os.Remove(at), os.Symlink(filepath.Join(outside, "roots"), at)); err != nil {
		t.Fatal(err)
	}
	defer AsRootOnLinux(func(path string, _ uint32) uint32 {
		if path == at {
			return 4242
		}
		return 0
	})()
	for how, start := range starts(dir) {
		ran, err := start()
		var of *NotRootsError
		if ran || !errors.As(err, &of) || of.Fault != FaultKind || of.UID != 4242 || strings.Contains(err.Error(), remedy) {
			t.Errorf("%s with another account's link = %t, %v", how, ran, err)
		}
	}
}

// A relay or a proxy may be given its directory with a slash at the end, or from
// where the program stands. What is asked of it is the same: a link by the name of
// a file is refused, and one under the engine's directory is not.
func TestAStartWithAnInterfaceAsksTheSameHoweverTheDirectoryIsWritten(t *testing.T) {
	defer AsRootOnLinux(func(string, uint32) uint32 { return 0 })()
	dir := kept(t)
	if err := os.Symlink("nowhere", filepath.Join(dir, TSNetDir, nodeFile)); err != nil {
		t.Fatal(err)
	}
	t.Chdir(dir)
	written := []string{dir, dir + "/", dir + "/./", ".", "./", "../" + filepath.Base(dir) + "/"}
	for _, as := range written {
		release, err := OccupyForRoot(as, remedy)
		if err != nil {
			t.Errorf("OccupyForRoot(%q) = %v", as, err)
			continue
		}
		release()
	}
	if err := errors.Join(os.Remove(nodeFile), os.Symlink("nowhere", nodeFile)); err != nil {
		t.Fatal(err)
	}
	for _, as := range written {
		release, err := OccupyForRoot(as, remedy)
		if err == nil {
			release()
		}
		if of := new(NotRootsError); !errors.As(err, &of) || of.Fault != FaultKind {
			t.Errorf("OccupyForRoot(%q) with a link for %s = %v, want it refused for what that is", as, nodeFile, err)
		}
	}
}

// Each kind of thing the system has is told as what it is.
func TestTheModeOfARefusalIsTheThings(t *testing.T) {
	for _, tc := range []struct {
		st   unix.Stat_t
		mode os.FileMode
		kind string
	}{
		{unix.Stat_t{Mode: unix.S_IFREG | 0o640}, 0o640, "a plain file"},
		{unix.Stat_t{Mode: unix.S_IFDIR | 0o711}, os.ModeDir | 0o711, "a directory"},
		{unix.Stat_t{Mode: unix.S_IFLNK | 0o777}, os.ModeSymlink | 0o777, "a symbolic link"},
		{unix.Stat_t{Mode: unix.S_IFIFO | 0o600}, os.ModeNamedPipe | 0o600, "a pipe"},
		{unix.Stat_t{Mode: unix.S_IFSOCK | 0o600}, os.ModeSocket | 0o600, "a socket"},
		{unix.Stat_t{Mode: unix.S_IFBLK | 0o660}, os.ModeDevice | 0o660, "a device"},
	} {
		if mode := modeOf(&tc.st); mode != tc.mode || kindOf(mode) != tc.kind {
			t.Errorf("modeOf(%o) = %v, %s, want %v, %s", tc.st.Mode, mode, kindOf(mode), tc.mode, tc.kind)
		}
	}
}

// What is at fault can be told from the error, for each fault, by a program
// that writes its own sentence.
func TestTheRefusalSaysWhatIsAtFault(t *testing.T) {
	for name, tc := range map[string]struct {
		at    string
		uid   uint32
		mode  os.FileMode
		want  NotRootsError
		other bool
	}{
		"another account's file": {at: nodeFile, uid: 4242, want: NotRootsError{Fault: FaultOwner, UID: 4242}},
		"another account's file that others may write to": {at: nodeFile, uid: 4242, mode: 0o666,
			want: NotRootsError{Fault: FaultOwner, UID: 4242}},
		"the directory": {at: "", uid: 4242, want: NotRootsError{Fault: FaultOwner, UID: 4242}, other: true},
		"a file others may write to": {at: "tailscale/tailscaled.state", mode: 0o662,
			want: NotRootsError{Fault: FaultWritable, Mode: 0o662}},
		"a directory others may write in": {at: "tailscale/profile-data", mode: 0o770,
			want: NotRootsError{Fault: FaultWritable, Mode: os.ModeDir | 0o770}},
	} {
		dir := kept(t)
		at := filepath.Join(dir, tc.at)
		if tc.mode != 0 {
			if err := os.Chmod(at, tc.mode); err != nil {
				t.Fatal(err)
			}
		}
		back := AsRootOnLinux(func(path string, _ uint32) uint32 {
			if path == at {
				return tc.uid
			}
			return 0
		})
		t.Cleanup(back)
		for how, start := range starts(dir) {
			_, err := start()
			var of *NotRootsError
			if !errors.As(err, &of) || !errors.Is(err, ErrStateNotRoots) {
				t.Errorf("%s with %s = %v, want a NotRootsError", how, name, err)
				continue
			}
			if of.Path != at || of.Fault != tc.want.Fault || of.UID != tc.want.UID || of.Mode != tc.want.Mode {
				t.Errorf("%s with %s has %+v, want %+v", how, name, of, tc.want)
			}
			if other := new(OtherOwnerError); errors.As(err, &other) != tc.other {
				t.Errorf("%s with %s is the directory's: %t, want %t", how, name, !tc.other, tc.other)
			}
		}
		back()
	}
}

// Some of the client's names another account's and some root's, at the top of the
// directory and under the engine's: the first that is not root's is named, and
// once none is left the start has the directory.
func TestAStartWithAnInterfaceOnADirectoryOfTwoAccounts(t *testing.T) {
	dir := kept(t)
	theirs := map[string]bool{}
	for _, name := range []string{statusFile, modeFile, "tailscale/profile-data", "tailscale/profile-data/1/some"} {
		theirs[filepath.Join(dir, name)] = true
	}
	defer AsRootOnLinux(func(path string, _ uint32) uint32 {
		if theirs[path] {
			return 4242
		}
		return 0
	})()
	for _, name := range []string{statusFile, modeFile, "tailscale/profile-data", "tailscale/profile-data/1/some"} {
		for how, start := range starts(dir) {
			ran, err := start()
			var of *NotRootsError
			if ran || !errors.As(err, &of) || of.Path != filepath.Join(dir, name) || of.Fault != FaultOwner {
				t.Errorf("%s = %t, %v, want it refused for %s", how, ran, err, name)
			}
		}
		delete(theirs, filepath.Join(dir, name))
	}
	for how, start := range starts(dir) {
		if ran, err := start(); !ran {
			t.Errorf("%s once all is root's = %v", how, err)
		}
	}
}

// The store makes each of its names as a plain file: nothing in the package
// makes a link that is followed, a pipe, a device or a socket, and the one
// directory it makes is the state directory itself.
func TestTheStoreMakesPlainFilesAlone(t *testing.T) {
	files, err := filepath.Glob("*.go")
	if err != nil {
		t.Fatal(err)
	}
	makesOther := regexp.MustCompile("^(Symlink|Symlinkat|Mkfifo|Mkfifoat|Mknod|Mknodat|Listen|ListenUnix|ListenUnixgram|ListenPacket|Bind|CopyFS)$")
	makesDirectory := regexp.MustCompile("^Mkdir")
	var directories []string
	for _, file := range files {
		if strings.HasSuffix(file, "_test.go") {
			continue
		}
		tree, err := parser.ParseFile(token.NewFileSet(), file, nil, parser.SkipObjectResolution)
		if err != nil {
			t.Fatal(err)
		}
		ast.Inspect(tree, func(n ast.Node) bool {
			call, ok := n.(*ast.CallExpr)
			if !ok {
				return true
			}
			s, ok := call.Fun.(*ast.SelectorExpr)
			if !ok {
				return true
			}
			if makesOther.MatchString(s.Sel.Name) {
				t.Errorf("%s calls %s, and a start with an interface takes only plain files by the store's names", file, s.Sel.Name)
			}
			if makesDirectory.MatchString(s.Sel.Name) {
				directories = append(directories, types.ExprString(call.Args[0]))
			}
			return true
		})
	}
	slices.Sort(directories)
	if want := []string{"dir", "dir", "s.Dir", "s.Dir"}; !slices.Equal(directories, want) {
		t.Errorf("the store makes the directories %q, want %q, each the state directory", directories, want)
	}
	// And what it writes by each name is one.
	store := &Store{Dir: t.TempDir()}
	for _, name := range Names() {
		if err := store.writeDurable(name, struct{}{}, filePerm); err != nil {
			t.Fatal(err)
		}
		if info, err := os.Lstat(filepath.Join(store.Dir, name)); err != nil || !info.Mode().IsRegular() {
			t.Errorf("%s is %v, %v", name, info, err)
		}
	}
}

// The lock is taken on the directory that was looked at, whatever its name has
// come to lead to, and the store knows that it has.
func TestAStartWithAnInterfaceLocksWhatItLookedAt(t *testing.T) {
	dir := kept(t)
	was, swapped := dir+".was", false
	t.Cleanup(func() { os.RemoveAll(was) })
	defer AsRootOnLinux(func(path string, _ uint32) uint32 {
		if path == filepath.Join(dir, TSNetDir) && !swapped {
			swapped = true
			if err := errors.Join(os.Rename(dir, was), os.Mkdir(dir, 0o711)); err != nil {
				t.Error(err)
			}
		}
		return 0
	})()
	ran := false
	err := ExclusiveBeside(dir, true, remedy, func(store *Store, _ *PassedOver) (func(func()), error) {
		ran = true
		if err := store.Held(); !errors.Is(err, ErrReplaced) {
			t.Errorf("Held = %v, want ErrReplaced", err)
		}
		return nil, nil
	})
	if _, made := os.Lstat(filepath.Join(was, lockFile)); err != nil || !ran || !swapped || made != nil {
		t.Errorf("the start = %t, %v, with the lock file in the directory that was looked at: %v", ran, err, made)
	}
}

// Another program's files in the directory are whoever's they are. Where
// everything of the client's is root's, the start has the directory.
func TestAStartWithAnInterfaceAsksNothingOfAnotherProgramsFiles(t *testing.T) {
	dir := kept(t)
	defer AsRootOnLinux(func(path string, _ uint32) uint32 {
		for _, name := range []string{"jobs", "sessions"} {
			if strings.HasPrefix(path, filepath.Join(dir, name)) {
				return 4242
			}
		}
		return 0
	})()
	for how, start := range starts(dir) {
		if ran, err := start(); !ran || err != nil {
			t.Errorf("%s = %t, %v, want the directory", how, ran, err)
		}
	}
}

// The directory itself: another account's is what it is to everything else that
// takes one, and the daemon's refusal of it keeps the code it has, which is
// none. One that is root's and that others may write in is refused too.
func TestAStartWithAnInterfaceOnADirectoryThatIsNotRootsAlone(t *testing.T) {
	dir := kept(t)
	before := listed(t, dir)
	back := AsRootOnLinux(func(string, uint32) uint32 { return 4242 })
	defer func() { back() }()
	for how, start := range starts(dir) {
		ran, err := start()
		var other *OtherOwnerError
		if ran || !errors.Is(err, ErrStateNotRoots) || !errors.As(err, &other) || other.UID != 4242 || other.Dir != dir {
			t.Errorf("%s of the user's directory = %t, %v, want ErrStateNotRoots and OtherOwnerError", how, ran, err)
		}
		if err != nil && !strings.HasPrefix(err.Error(), dir+" belongs to uid 4242, ") {
			t.Errorf("%s of the user's directory says %q", how, err)
		}
		if code, fatal := exitcodes.Of(err); fatal != (how == "OccupyForRoot") || fatal && code != exitcodes.Usage {
			t.Errorf("%s of the user's directory has the code %d, %t", how, code, fatal)
		}
	}
	back()
	back = AsRootOnLinux(func(string, uint32) uint32 { return 0 })
	for _, mode := range []os.FileMode{0o770, 0o720, 0o707, 0o702} {
		if err := os.Chmod(dir, mode); err != nil {
			t.Fatal(err)
		}
		for how, start := range starts(dir) {
			if ran, err := start(); ran || !errors.Is(err, ErrOpenDir) {
				t.Errorf("%s of a directory with mode %o = %t, %v, want ErrOpenDir", how, mode, ran, err)
			}
		}
	}
	if after := listed(t, dir); !slices.Equal(before, after) {
		t.Errorf("the directory held %q and holds %q", before, after)
	}
}

// The question makes no directory, and a start makes the one it has. A link is
// followed by what follows one without an interface, and by nothing else.
func TestAStartWithAnInterfaceOnADirectoryThatIsMissingOrALink(t *testing.T) {
	defer AsRootOnLinux(func(string, uint32) uint32 { return 0 })()
	dir := filepath.Join(t.TempDir(), "state")
	if err := CheckRootsStart(dir, remedy); err != nil {
		t.Errorf("CheckRootsStart of a directory that is not there = %v", err)
	}
	if _, err := os.Lstat(dir); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("after CheckRootsStart the directory is there: %v", err)
	}
	link, nowhere := filepath.Join(t.TempDir(), "link"), filepath.Join(t.TempDir(), "link")
	for from, to := range map[string]string{link: kept(t), nowhere: dir} {
		if err := os.Symlink(to, from); err != nil {
			t.Fatal(err)
		}
	}
	for _, name := range []string{link, nowhere} {
		for _, how := range []string{"CheckRootsStart", "ExclusiveBeside"} {
			if ran, err := starts(name)[how](); ran || !errors.Is(err, ErrLinkedDir) {
				t.Errorf("%s by a link to %s = %t, %v, want ErrLinkedDir", how, name, ran, err)
			}
		}
	}
	if ran, err := starts(link)["OccupyForRoot"](); !ran {
		t.Errorf("OccupyForRoot by a link = %v", err)
	}
	for how, start := range starts(dir) {
		if ran, err := start(); !ran {
			t.Errorf("%s of a directory that is not there = %v", how, err)
		}
	}
}

// The rule is for root on Linux. Elsewhere, and for any other account, what
// takes the directory is what it is without an interface.
func TestOnlyRootOnLinuxIsHeldToWhatIsRoots(t *testing.T) {
	dir := kept(t)
	for name, tc := range map[string]struct {
		linux   bool
		account int
	}{"root on another system": {false, 0}, "another account": {true, 4243}} {
		back := AsRootOnLinux(func(path string, _ uint32) uint32 {
			if path == dir {
				return uint32(tc.account)
			}
			return 4242
		})
		onLinux = tc.linux
		account := As(tc.account)
		for how, start := range starts(dir) {
			if ran, err := start(); !ran {
				t.Errorf("%s: %s = %v, want the directory", name, how, err)
			}
		}
		account()
		back()
	}
}

// A name in the engine's directory may be another account's choice, and does not
// get to move the cursor of whoever reads the error.
func TestAStartWithAnInterfaceShowsANameWithNoControls(t *testing.T) {
	dir := kept(t)
	if err := os.WriteFile(filepath.Join(dir, TSNetDir, "a\x1b[2J"), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	defer AsRootOnLinux(func(path string, _ uint32) uint32 {
		if strings.Contains(path, "\x1b") {
			return 4242
		}
		return 0
	})()
	if err := CheckRootsStart(dir, remedy); !errors.Is(err, ErrStateNotRoots) || strings.Contains(err.Error(), "\x1b") {
		t.Errorf("CheckRootsStart = %q", err)
	}
}

// What cannot be looked at is an error, and no pass.
func TestAStartWithAnInterfaceOnWhatCannotBeLookedAt(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root reads every directory")
	}
	dir := kept(t)
	closed := filepath.Join(dir, TSNetDir, "a\x1b[2J")
	if err := os.Mkdir(closed, 0); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.Chmod(closed, 0o700) })
	before := len(Names())
	defer AsRootOnLinux(func(string, uint32) uint32 { return 0 })()
	for how, start := range starts(dir) {
		if ran, err := start(); ran || !errors.Is(err, os.ErrPermission) || errors.Is(err, ErrStateNotRoots) || strings.Contains(err.Error(), "\x1b") {
			t.Errorf("%s of %d names and a directory nobody can read = %t, %q, want the system's own error", how, before, ran, err)
		}
	}
}

// What a running daemon takes away just as it is looked at is missing, and no
// reason to refuse: a directory between the look at it and its opening, and a
// name between its being read and the look at it.
func TestTheQuestionTakesWhatHasJustGoneForMissing(t *testing.T) {
	for _, how := range []string{"CheckRootsStart", "ExclusiveBeside", "OccupyForRoot"} {
		dir := kept(t)
		engine := filepath.Join(dir, TSNetDir)
		for _, name := range []string{"first", "second"} {
			if err := os.WriteFile(filepath.Join(engine, name), nil, 0o600); err != nil {
				t.Fatal(err)
			}
		}
		gone := map[string]string{
			filepath.Join(engine, "first"):        filepath.Join(engine, "second"),
			filepath.Join(engine, "profile-data"): filepath.Join(engine, "profile-data"),
		}
		asked := 0
		back := AsRootOnLinux(func(path string, _ uint32) uint32 {
			if take, ok := gone[path]; ok {
				asked++
				if err := os.RemoveAll(take); err != nil {
					t.Error(err)
				}
			}
			return 0
		})
		ran, err := starts(dir)[how]()
		back()
		if !ran || asked != len(gone) {
			t.Errorf("%s = %t, %v, with %d of %d taken away", how, ran, err, asked, len(gone))
		}
	}
}

// The question may be asked of a directory a daemon is running on: while the
// daemon has the lock, and while its files and the engine's are being replaced.
func TestTheQuestionIsAskedBesideARunningDaemon(t *testing.T) {
	dir := kept(t)
	defer AsRootOnLinux(func(string, uint32) uint32 { return 0 })()
	err := ExclusiveBeside(dir, true, remedy, func(store *Store, _ *PassedOver) (func(func()), error) {
		stop, stopped := make(chan struct{}), make(chan error, 2)
		write := func(one func(n int) error) {
			for n := 0; ; n++ {
				select {
				case <-stop:
					stopped <- nil
					return
				default:
					if err := one(n); err != nil {
						stopped <- err
						return
					}
				}
			}
		}
		go write(func(n int) error { return store.SaveStatus(Status{Revision: int64(n), WrittenAt: time.Now()}) })
		engine := filepath.Join(dir, TSNetDir)
		go write(func(int) error {
			part := filepath.Join(engine, "part", "of")
			if err := os.MkdirAll(part, 0o700); err != nil {
				return err
			}
			if err := os.WriteFile(filepath.Join(part, "it"), nil, 0o600); err != nil {
				return err
			}
			if err := os.Rename(filepath.Join(part, "it"), filepath.Join(engine, "tailscaled.state")); err != nil {
				return err
			}
			return os.RemoveAll(filepath.Join(engine, "part"))
		})
		for range 1000 {
			if err := CheckRootsStart(dir, remedy); err != nil {
				t.Errorf("CheckRootsStart beside a daemon that writes = %v", err)
				break
			}
		}
		close(stop)
		return nil, errors.Join(<-stopped, <-stopped)
	})
	if err != nil {
		t.Fatal(err)
	}
}
