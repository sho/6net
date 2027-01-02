package state

import (
	"go/ast"
	"go/parser"
	"go/printer"
	"go/token"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

// A name the store gives a file it is writing is told from every other.
func TestUnfinishedIsAFileTheStoreWasWriting(t *testing.T) {
	for _, name := range Names() {
		for _, unfinished := range []string{"." + name + ".1", "." + name + ".4294967295"} {
			if !Unfinished(unfinished) {
				t.Errorf("%s is not one", unfinished)
			}
		}
		if Unfinished(name) {
			t.Errorf("%s is one", name)
		}
	}
	for _, name := range []string{".attach.offer", "..attach.offer.12", ".attach.offer.12"} {
		if !Unfinished(name) {
			t.Errorf("%s is not one", name)
		}
	}
	for _, name := range []string{"", ".", "..", "...", ".1", "..1", "node.json.1", ".node.json", ".node.json.", ".node.json.tmp", ".node.json.1a", ".node.json.-1",
		".node.json.1.2", ".node.json.007", ".node.json.4294967296", ".node.json.+1", "node.json.7", "xnode.json.7", ".node.json/1", ".machine.json.1", ".tailscale.1", "...attach.offer.1", ".attach.offer.", ".attach.offer.x", ".attach.offers.1", "attach.offer.1", "..node.json.1"} {
		if Unfinished(name) {
			t.Errorf("%q is one", name)
		}
	}
}

// What a file has for a name while it is written is one of those: as the store
// writes it, and by the two ways it has of making one.
func TestTheStoreWritesByUnfinishedNames(t *testing.T) {
	store := &Store{Dir: t.TempDir()}
	beside := 0
	store.onSync = func(what string) {
		if what != "file" {
			return
		}
		entries, err := os.ReadDir(store.Dir)
		if err != nil {
			t.Fatal(err)
		}
		for _, entry := range entries {
			if !slices.Contains(Names(), entry.Name()) {
				beside++
				if !Unfinished(entry.Name()) {
					t.Errorf("%s is not one", entry.Name())
				}
			}
		}
	}
	for _, name := range Names() {
		if err := store.writeDurable(name, struct{}{}, filePerm); err != nil {
			t.Fatal(err)
		}
	}
	if beside != len(Names()) {
		t.Errorf("saw %d files as they were written, want %d", beside, len(Names()))
	}

	for prefix, makes := range map[string]func() (*os.File, error){
		`attachOfferPrefix + "*"`: func() (*os.File, error) { return os.CreateTemp(store.Dir, attachOfferPrefix+"*") },
		`"." + name + ".*"`:       func() (*os.File, error) { return os.CreateTemp(store.Dir, "."+nodeFile+".*") },
		`"." + enrollmentFile + "."`: func() (*os.File, error) {
			dir, err := os.Open(store.Dir)
			if err != nil {
				return nil, err
			}
			defer dir.Close()
			f, _, err := createIn(int(dir.Fd()), store.Dir, "."+enrollmentFile+".")
			return f, err
		},
	} {
		f, err := makes()
		if err != nil {
			t.Fatal(err)
		}
		f.Close()
		if name := filepath.Base(f.Name()); !Unfinished(name) {
			t.Errorf("%s makes %s, which is not one", prefix, name)
		}
	}
	// And there is no other.
	files, err := filepath.Glob("*.go")
	if err != nil {
		t.Fatal(err)
	}
	var ways []string
	for _, file := range files {
		if strings.HasSuffix(file, "_test.go") {
			continue
		}
		set := token.NewFileSet()
		tree, err := parser.ParseFile(set, file, nil, parser.SkipObjectResolution)
		if err != nil {
			t.Fatal(err)
		}
		ast.Inspect(tree, func(n ast.Node) bool {
			call, ok := n.(*ast.CallExpr)
			if !ok {
				return true
			}
			called := ""
			switch f := call.Fun.(type) {
			case *ast.Ident:
				called = f.Name
			case *ast.SelectorExpr:
				called = f.Sel.Name
			}
			if called != "createIn" && called != "CreateTemp" && called != "MkdirTemp" {
				return true
			}
			by := &strings.Builder{}
			printer.Fprint(by, set, call.Args[len(call.Args)-1])
			ways = append(ways, by.String())
			return true
		})
	}
	slices.Sort(ways)
	if want := []string{`"." + enrollmentFile + "."`, `"." + lockFile + "."`, `"." + name + "."`, `"." + name + ".*"`, `attachOfferPrefix + "*"`}; !slices.Equal(ways, want) {
		t.Errorf("the store makes files by %q, want %q", ways, want)
	}
}

// What is deleted as an offer a command left is what this program names one by,
// and no other program's name that begins as one does.
func TestOnlyAnOfferIsDiscardedAsOne(t *testing.T) {
	s := &Store{Dir: t.TempDir()}
	theirs := []string{"..attach.offer.old", ".attach.offer.", ".attach.offer.7.bak", ".attach.offer.notes", ".attach.offers"}
	for _, name := range append(staleNames(), theirs...) {
		must(t, os.WriteFile(filepath.Join(s.Dir, name), nil, 0o600))
	}
	must(t, s.PurgeAttach())
	names, err := s.names()
	must(t, err)
	slices.Sort(names)
	if !slices.Equal(names, theirs) {
		t.Errorf("left %q, want %q", names, theirs)
	}
}

// Under is of the daemon's state, and another program's directory in the same
// place is not opened: one that cannot be read is no error.
func TestUnderIsOfTheDaemonsStateAlone(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "state")
	want := []string{".node.json.7", nodeFile, TSNetDir, filepath.Join(TSNetDir, "jobs"), filepath.Join(TSNetDir, "jobs", "file")}
	must(t, os.MkdirAll(filepath.Join(dir, TSNetDir, "jobs"), 0o700))
	for _, name := range []string{"jobs", LoginDir} {
		must(t, os.Mkdir(filepath.Join(dir, name), 0o700))
		must(t, os.WriteFile(filepath.Join(dir, name, "file"), nil, 0o600))
		must(t, os.Chmod(filepath.Join(dir, name), 0))
		t.Cleanup(func() { os.Chmod(filepath.Join(dir, name), 0o700) })
	}
	for _, name := range []string{".node.json.7", nodeFile, "machine.json", filepath.Join(TSNetDir, "jobs", "file")} {
		must(t, os.WriteFile(filepath.Join(dir, name), nil, 0o600))
	}
	held, err := Hold(dir)
	must(t, err)
	defer held.Close()
	for name, s := range map[string]*Store{"held": held, "by its name": {Dir: dir}} {
		if got, err := Under(s); err != nil || !slices.Equal(got, want) {
			t.Errorf("%s: Under = %q, %v, want %q", name, got, err, want)
		}
	}
}

// Every name the store writes a file by is a constant named as one, which is
// what Names is held to (supervise's TestTheLookKnowsEveryNameOfTheStateStore).
func TestTheStoreWritesByTheNamesItHas(t *testing.T) {
	files, err := filepath.Glob("*.go")
	must(t, err)
	wrote := 0
	for _, file := range files {
		if strings.HasSuffix(file, "_test.go") {
			continue
		}
		set := token.NewFileSet()
		tree, err := parser.ParseFile(set, file, nil, parser.SkipObjectResolution)
		must(t, err)
		ast.Inspect(tree, func(n ast.Node) bool {
			call, ok := n.(*ast.CallExpr)
			if !ok {
				return true
			}
			if f, ok := call.Fun.(*ast.SelectorExpr); !ok || f.Sel.Name != "writeJSON" && f.Sel.Name != "writeDurable" {
				return true
			}
			wrote++
			if name, ok := call.Args[0].(*ast.Ident); !ok || !strings.HasSuffix(name.Name, "File") {
				t.Errorf("%s writes a file by something else than a constant of this package's named ...File", set.Position(call.Pos()))
			}
			return true
		})
	}
	if wrote == 0 {
		t.Error("found nothing that writes")
	}
}
