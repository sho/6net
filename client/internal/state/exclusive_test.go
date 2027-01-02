package state

import (
	"errors"
	"go/ast"
	"go/parser"
	"go/token"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// A state directory belongs to the account its daemon runs as. A command run
// as another account, root included, is told whose it is before it has written
// anything there.
func TestAStateDirectoryThatIsAnotherAccountsIsSaidToBe(t *testing.T) {
	dir := t.TempDir()
	if err := OwnedByAnother(dir); err != nil {
		t.Fatalf("this account's own directory = %v", err)
	}
	if err := OwnedByAnother(filepath.Join(dir, "missing")); err != nil {
		t.Fatalf("a directory that is not there = %v", err)
	}

	// As another account would see it.
	euid = func() int { return os.Geteuid() + 1 }
	t.Cleanup(func() { euid = os.Geteuid })

	var other *OtherOwnerError
	if err := OwnedByAnother(dir); !errors.As(err, &other) || other.UID != os.Geteuid() || other.Dir != dir {
		t.Fatalf("another account's directory = %v", err)
	}
	ran := false
	err := Exclusive(dir, func(*Store) error { ran = true; return nil })
	if !errors.As(err, &other) || ran {
		t.Fatalf("exclusive = %v, ran %t: want the directory refused as another account's", err, ran)
	}
}

// Whose a link is says nothing about whose the directory it leads to is: root
// can make a link to a service account's state directory, and the link is
// root's. So the directory is opened without following a link and its owner is
// read from what was opened, and nothing is written through a link or into a
// directory that is another account's. The lock is the first thing an attach
// writes.
func TestNothingIsWrittenThroughALinkOrIntoAnotherAccountsDirectory(t *testing.T) {
	target := t.TempDir()
	link := filepath.Join(t.TempDir(), "state")
	if err := os.Symlink(target, link); err != nil {
		t.Fatal(err)
	}
	empty := func(t *testing.T) {
		t.Helper()
		if entries, err := os.ReadDir(target); err != nil || len(entries) != 0 {
			t.Fatalf("the directory holds %d file(s), %v: something was written there", len(entries), err)
		}
	}

	t.Run("a link to a directory", func(t *testing.T) {
		if err := OwnedByAnother(link); !errors.Is(err, ErrLinkedDir) {
			t.Fatalf("owned by another = %v, want %v", err, ErrLinkedDir)
		}
		release, err := (&Store{Dir: link}).LockAttach()
		if !errors.Is(err, ErrLinkedDir) {
			if release != nil {
				release()
			}
			t.Fatalf("lock = %v, want %v", err, ErrLinkedDir)
		}
		empty(t)
	})

	t.Run("a directory that is another account's", func(t *testing.T) {
		euid = func() int { return os.Geteuid() + 1 }
		t.Cleanup(func() { euid = os.Geteuid })

		var other *OtherOwnerError
		release, err := (&Store{Dir: target}).LockAttach()
		if !errors.As(err, &other) || other.UID != os.Geteuid() {
			if release != nil {
				release()
			}
			t.Fatalf("lock = %v, want the directory refused as another account's", err)
		}
		empty(t)
	})

	t.Run("this account's own directory", func(t *testing.T) {
		release, err := (&Store{Dir: target}).LockAttach()
		if err != nil {
			t.Fatal(err)
		}
		release()
		info, err := os.Lstat(filepath.Join(target, attachLockFile))
		if err != nil || !info.Mode().IsRegular() || info.Mode().Perm() != filePerm {
			t.Fatalf("the lock = %v, %v: want a private file", info, err)
		}
	})
}

// A command that removes something else before it takes the state directory
// asks first whether it will be given it. What is refused then is what
// Exclusive refuses, case for case, and asking writes nothing.
func TestWhatExclusiveRefusesIsRefusedBeforehand(t *testing.T) {
	made := func(mode os.FileMode) func(t *testing.T) string {
		return func(t *testing.T) string {
			dir := filepath.Join(t.TempDir(), "state")
			if err := os.Mkdir(dir, 0o700); err != nil {
				t.Fatal(err)
			}
			if err := os.Chmod(dir, mode); err != nil {
				t.Fatal(err)
			}
			return dir
		}
	}
	var other *OtherOwnerError
	for name, tc := range map[string]struct {
		dir     func(t *testing.T) string
		as      int
		refused func(error) bool
	}{
		"this account's, and private":            {made(0o700), os.Geteuid(), nil},
		"this account's, and listed by all":      {made(0o755), os.Geteuid(), nil},
		"writable by its group":                  {made(0o770), os.Geteuid(), func(err error) bool { return errors.Is(err, ErrOpenDir) }},
		"writable by its group alone of the two": {made(0o720), os.Geteuid(), func(err error) bool { return errors.Is(err, ErrOpenDir) }},
		"writable by everybody":                  {made(0o707), os.Geteuid(), func(err error) bool { return errors.Is(err, ErrOpenDir) }},
		"another account's":                      {made(0o700), os.Geteuid() + 1, func(err error) bool { return errors.As(err, &other) }},
		"another account's, asked by root":       {made(0o700), 0, func(err error) bool { return errors.As(err, &other) }},
		"another account's, and open as well":    {made(0o777), os.Geteuid() + 1, func(err error) bool { return errors.As(err, &other) }},
		"a link to this account's": {func(t *testing.T) string {
			link := filepath.Join(t.TempDir(), "link")
			if err := os.Symlink(made(0o700)(t), link); err != nil {
				t.Fatal(err)
			}
			return link
		}, os.Geteuid(), func(err error) bool { return errors.Is(err, ErrLinkedDir) }},
		"a path that is not absolute": {func(*testing.T) string { return "state" }, os.Geteuid(), func(err error) bool { return err != nil }},
		"the root":                    {func(*testing.T) string { return "/" }, os.Geteuid(), func(err error) bool { return err != nil }},
		"the root, by a longer name":  {func(*testing.T) string { return "/tmp/.." }, os.Geteuid(), func(err error) bool { return err != nil }},
	} {
		t.Run(name, func(t *testing.T) {
			if tc.as == os.Geteuid() && strings.Contains(name, "another") {
				t.Skip("root is not another account to root")
			}
			dir := tc.dir(t)
			before := listing(dir)
			back := As(tc.as)
			defer back()

			fit := Fit(dir)
			d, opened := OpenFit(dir)
			if d != nil {
				d.Close()
			}
			if got := listing(dir); got != before {
				t.Fatalf("asking changed the directory: %q, was %q", got, before)
			}
			ran := false
			took := Exclusive(dir, func(*Store) error { ran = true; return nil })

			if tc.refused == nil {
				if fit != nil || opened != nil || took != nil || !ran {
					t.Fatalf("Fit = %v, OpenFit = %v, Exclusive = %v, ran %t: want all three to take it", fit, opened, took, ran)
				}
				return
			}
			for what, err := range map[string]error{"Fit": fit, "OpenFit": opened, "Exclusive": took} {
				if err == nil || !tc.refused(err) {
					t.Errorf("%s = %v: want it refused, and for this", what, err)
				}
			}
			if ran {
				t.Error("Exclusive ran in a directory it should refuse")
			}
		})
	}

	// A directory that is not there is Exclusive's to make, and asking does
	// not make it.
	absent := filepath.Join(t.TempDir(), "absent")
	if err := Fit(absent); err != nil {
		t.Fatalf("Fit of a directory that is not there = %v", err)
	}
	if d, err := OpenFit(absent); !errors.Is(err, os.ErrNotExist) || d != nil {
		t.Fatalf("OpenFit of a directory that is not there = %v", err)
	}
	if _, err := os.Lstat(absent); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("asking made the directory: %v", err)
	}
}

// listing is a directory's mode and what it holds.
func listing(dir string) string {
	info, err := os.Lstat(dir)
	if err != nil {
		return err.Error()
	}
	entries, _ := os.ReadDir(dir)
	names := []string{info.Mode().String()}
	for _, entry := range entries {
		names = append(names, entry.Name())
	}
	return strings.Join(names, " ")
}

// A directory that was opened and checked is known again by its name only
// while the name still leads to it.
func TestSameDirIsTheDirectoryThatWasOpened(t *testing.T) {
	base := t.TempDir()
	dir := filepath.Join(base, "state")
	if err := os.Mkdir(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	d, err := OpenFit(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer d.Close()
	if !SameDir(d, dir) || !SameDir(d, dir+"/") {
		t.Fatal("the directory that was opened is not known by its name")
	}

	moved := filepath.Join(base, "moved")
	if err := os.Rename(dir, moved); err != nil {
		t.Fatal(err)
	}
	if SameDir(d, dir) {
		t.Fatal("a name that leads nowhere is taken for the directory")
	}
	if !SameDir(d, moved) {
		t.Fatal("the directory is not known by its new name")
	}
	// A link to the very directory, where it was: the name leads to it again,
	// and by a link, which nothing is written through.
	if err := os.Symlink(moved, dir); err != nil {
		t.Fatal(err)
	}
	if SameDir(d, dir) {
		t.Fatal("a link in the directory's place is taken for the directory")
	}
	if err := os.Remove(dir); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	if SameDir(d, dir) {
		t.Fatal("another directory in its place is taken for the directory")
	}
}

// A state directory has one meaning: the path as it is written, with nothing
// in it to work out. Every file in it is reached by joining a name to that
// path, which strikes `x/..` from it as text, while the system reads `..` as
// the directory above the one a link leads to. So a path with either in it,
// or with a slash at its end, which makes the system follow a link in the
// last place, would have its lock in one directory and its files in another.
// It is refused, and nothing is made or locked.
func TestAPathThatIsNotPlainIsNoStateDirectory(t *testing.T) {
	base, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	far := filepath.Join(base, "far")
	if err := os.MkdirAll(filepath.Join(far, "sub"), 0o700); err != nil {
		t.Fatal(err)
	}
	// near/x leads to far/sub, so near/x/../state is far/state to the system
	// and near/state as text.
	near := filepath.Join(base, "near")
	if err := os.Mkdir(near, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Join(far, "sub"), filepath.Join(near, "x")); err != nil {
		t.Fatal(err)
	}
	// A link in the last place, which a slash after it has the system follow.
	target := filepath.Join(base, "target")
	if err := os.Mkdir(target, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(target, filepath.Join(base, "link")); err != nil {
		t.Fatal(err)
	}
	plain := filepath.Join(base, "plain")
	if err := os.Mkdir(plain, 0o700); err != nil {
		t.Fatal(err)
	}

	for name, dir := range map[string]string{
		"`..` after a link":             near + "/x/../state",
		"`..` after a directory":        plain + "/../plain",
		"`.`":                           plain + "/.",
		"a doubled slash":               base + "//plain",
		"a slash at the end":            plain + "/",
		"a link with a slash after it":  filepath.Join(base, "link") + "/",
		"a link with `/.` after it":     filepath.Join(base, "link") + "/.",
		"a directory yet to be made/..": filepath.Join(base, "new") + "/../new2",
	} {
		t.Run(name, func(t *testing.T) {
			ran := false
			if err := Exclusive(dir, func(*Store) error { ran = true; return nil }); !errors.Is(err, ErrUncleanDir) || ran {
				t.Fatalf("exclusive on %s = %v, ran %t: want %v and nothing run", dir, err, ran, ErrUncleanDir)
			}
			if d, err := OpenFit(dir); !errors.Is(err, ErrUncleanDir) {
				if d != nil {
					d.Close()
				}
				t.Fatalf("open fit on %s = %v, want %v", dir, err, ErrUncleanDir)
			}
			if err := Fit(dir); !errors.Is(err, ErrUncleanDir) {
				t.Fatalf("fit on %s = %v, want %v", dir, err, ErrUncleanDir)
			}
			if err := OwnedByAnother(dir); !errors.Is(err, ErrUncleanDir) {
				t.Fatalf("owned by another on %s = %v, want %v", dir, err, ErrUncleanDir)
			}
		})
	}

	// Nothing was made by any of them, in either reading of the path.
	for _, made := range []string{filepath.Join(far, "state"), filepath.Join(near, "state"), filepath.Join(base, "new"), filepath.Join(base, "new2")} {
		if _, err := os.Lstat(made); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("%s was made (%v)", made, err)
		}
	}
	if entries, err := os.ReadDir(target); err != nil || len(entries) != 0 {
		t.Fatalf("the directory behind the link holds %d file(s), %v", len(entries), err)
	}

	// The plain path is taken, and what is written goes where the lock is.
	if err := Exclusive(plain, func(s *Store) error {
		if s.Dir != plain {
			t.Fatalf("the store is on %s, want %s", s.Dir, plain)
		}
		return nil
	}); err != nil {
		t.Fatalf("exclusive on the plain path = %v", err)
	}
}

// As stands another account in for the one a process runs as, which is for a
// test and nothing else: a command that called it would pass every owner
// check there is. AsRootOnLinux does that and says whose each file is. No file
// of the client that is not a test names either, nor does the stack harness's
// probe.
func TestNothingButATestStandsInAnotherAccount(t *testing.T) {
	const statePackage = "github.com/sho/6net/client/internal/state"
	module, err := filepath.Abs(filepath.Join("..", ".."))
	if err != nil {
		t.Fatal(err)
	}
	roots := []string{module}
	if probe := filepath.Join(module, "..", "stack", "probe"); isDir(probe) {
		roots = append(roots, probe)
	}
	forTests := map[string]bool{"As": true, "AsRootOnLinux": true}
	parsed := 0
	for _, root := range roots {
		err := filepath.WalkDir(root, func(path string, entry os.DirEntry, err error) error {
			if err != nil {
				return err
			}
			if entry.IsDir() {
				if name := entry.Name(); name == "testdata" || name == "vendor" || (strings.HasPrefix(name, ".") && path != root) {
					return filepath.SkipDir
				}
				return nil
			}
			if !strings.HasSuffix(path, ".go") || strings.HasSuffix(path, "_test.go") {
				return nil
			}
			file, err := parser.ParseFile(token.NewFileSet(), path, nil, parser.SkipObjectResolution)
			if err != nil {
				return err
			}
			parsed++
			// The name the state package goes by in this file.
			local := ""
			if file.Name.Name == "state" && filepath.Dir(path) == filepath.Join(module, "internal", "state") {
				local = "."
			}
			for _, spec := range file.Imports {
				if strings.Trim(spec.Path.Value, `"`) != statePackage {
					continue
				}
				local = "state"
				if spec.Name != nil {
					local = spec.Name.Name
				}
			}
			if local == "" {
				return nil
			}
			// A name of another package's (errors.As) is not this one's.
			others := map[*ast.Ident]bool{}
			ast.Inspect(file, func(node ast.Node) bool {
				switch n := node.(type) {
				case *ast.FuncDecl:
					// Where it is declared.
					if local == "." && n.Recv == nil && forTests[n.Name.Name] {
						return false
					}
				case *ast.SelectorExpr:
					if pkg, ok := n.X.(*ast.Ident); ok && pkg.Name == local && forTests[n.Sel.Name] {
						t.Errorf("%s names state.%s, which is for a test", path, n.Sel.Name)
					}
					others[n.Sel] = true
				case *ast.Ident:
					if local == "." && forTests[n.Name] && !others[n] {
						t.Errorf("%s names %s, which is for a test", path, n.Name)
					}
				}
				return true
			})
			return nil
		})
		if err != nil {
			t.Fatal(err)
		}
	}
	if parsed < 50 {
		t.Fatalf("only %d files were read: the client was not found from %s", parsed, module)
	}
}

func isDir(path string) bool {
	info, err := os.Stat(path)
	return err == nil && info.IsDir()
}

// A store knows the directory Exclusive locked for it, and says when its
// path has come to name another.
func TestAStoreSaysWhenItsDirectoryWasReplaced(t *testing.T) {
	base := t.TempDir()
	dir, aside := filepath.Join(base, "state"), filepath.Join(base, "aside")
	if err := (&Store{Dir: dir}).Held(); err != nil {
		t.Fatalf("a store nobody holds: %v", err)
	}
	err := Exclusive(dir, func(s *Store) error {
		if err := s.Held(); err != nil {
			t.Errorf("held, where it was locked: %v", err)
		}
		if err := os.Rename(dir, aside); err != nil {
			t.Fatal(err)
		}
		if err := s.Held(); !errors.Is(err, ErrReplaced) || !strings.Contains(err.Error(), dir) {
			t.Errorf("renamed away, with nothing in its place: %v", err)
		}
		if err := os.Mkdir(dir, 0o700); err != nil {
			t.Fatal(err)
		}
		if err := s.Held(); !errors.Is(err, ErrReplaced) {
			t.Errorf("another directory in its place: %v", err)
		}
		if err := os.Remove(dir); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink(aside, dir); err != nil {
			t.Fatal(err)
		}
		if err := s.Held(); !errors.Is(err, ErrReplaced) {
			t.Errorf("a link to the held directory in its place: %v", err)
		}
		if err := os.Remove(dir); err != nil {
			t.Fatal(err)
		}
		if err := os.Rename(aside, dir); err != nil {
			t.Fatal(err)
		}
		if err := s.Held(); err != nil {
			t.Errorf("put back: %v", err)
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
}

// A directory held past the end of what ran in it is in use to everything that
// takes one, and in this same program each says so. It is let go once: a second
// time takes nothing from whoever has it by then.
func TestADirectoryHeldPastTheEndIsLetGoOnce(t *testing.T) {
	dir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	// The umask may make it one that its group can write in, which is refused.
	if err := os.Chmod(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	ours := func(what string, err error) {
		t.Helper()
		if !errors.Is(err, ErrBusy) || !errors.Is(err, ErrHeldHere) || !strings.Contains(err.Error(), "this same program") {
			t.Errorf("%s = %v, want ErrBusy and ErrHeldHere, saying that the holder is this program", what, err)
		}
	}
	var letGo func()
	if err := ExclusiveUntil(dir, func(*Store) (func(func()), error) {
		return func(f func()) { letGo = f }, nil
	}); err != nil {
		t.Fatal(err)
	}
	ours("Exclusive", Exclusive(dir, func(*Store) error { return nil }))
	_, err = Occupy(dir)
	ours("Occupy", err)
	store, err := Hold(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	ours("Lock", store.Lock())

	letGo()
	release, err := Occupy(dir)
	if err != nil {
		t.Fatalf("it was not let go: %v", err)
	}
	defer release()
	letGo()
	_, err = Occupy(dir)
	ours("Occupy, beside the next one", err)
}
