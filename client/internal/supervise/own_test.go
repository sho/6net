package supervise

import (
	"go/ast"
	"go/parser"
	"go/token"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/sho/6net/client/internal/accountscli"
	"github.com/sho/6net/client/internal/state"
)

// makesFiles is every file of the client that makes a file, a directory, a link
// or a socket, or gives one another name, by its path from the module, where, and
// in how many places in it. What is made in the state directory is made by the
// store, by the engine in its own directory, and by the login.
var makesFiles = map[string]struct {
	where string
	times int
}{
	"internal/accountscli/auth.go":                  {"the state directory: the login", 4},
	"internal/state/anew.go":                        {"the state directory: what an install writes anew", 2},
	"internal/state/attach.go":                      {"the state directory: the store", 6},
	"internal/state/exclusive.go":                   {"the state directory: itself", 2},
	"internal/state/hold.go":                        {"the state directory: the store", 2},
	"internal/state/lockfile.go":                    {"the state directory: the store", 1},
	"internal/state/pass_over.go":                   {"the state directory: the store", 1},
	"internal/state/state.go":                       {"the state directory: the store", 3},
	"internal/tsnode/engine.go":                     {"the state directory: the engine's directory", 1},
	"internal/tsnode/engine_state.go":               {"the state directory: the engine's directory", 2},
	"internal/supervise/handover.go":                {"the state directory and the log directory, themselves", 7},
	"internal/supervise/install.go":                 {"the unit's directory, and the binary's", 4},
	"internal/supervise/unitfile.go":                {"the unit, in the supervisor's directory", 3},
	"internal/selfupdate/binary.go":                 {"the binary's directory", 5},
	"internal/selfupdate/install.go":                {"the binary's directory", 2},
	"internal/selfupdate/pending.go":                {"the binary's directory", 2},
	"internal/overlayingress/ingress_linux.go":      {"the system's directory for what runs", 1},
	"sixnet/interface_lock.go":                      {"the system's directory for what runs", 1},
	"internal/thisbuild/program_darwin.go":          {"the system's directory for caches", 2},
	"internal/socks/socks.go":                       {"where the person said the proxy's socket is to be", 3},
	"internal/forward/forwardtest/forwardtest.go":   {"a test's own directory", 1},
	"internal/supervise/systemdtest/systemdtest.go": {"a test's own directory", 1},
	"release/sign/main.go":                          {"where its caller said", 1},
}

// Nothing makes a file that is not known to, and nothing that is known to makes
// one more, so that whoever adds one comes by here, and by clientsOwn where it is
// in the state directory. An os.Root makes files as well, so a name that says
// nothing else is looked for whatever it is called on.
func TestEveryPlaceTheClientMakesFilesIsKnown(t *testing.T) {
	module, err := filepath.Abs(filepath.Join("..", ".."))
	must(t, err)
	makes := strings.Fields("CreateTemp Mkdir MkdirAll MkdirTemp Mkdirat Mkfifo Mkfifoat Mknod Mknodat WriteFile CopyFS " +
		"Rename Renameat Renameat2 RenameatxNp Linkat Symlink Symlinkat ListenUnix ListenUnixgram O_CREAT O_CREATE")
	// These are other things' names too.
	ofTheSystem := []string{"Create", "Link"}
	found := map[string]int{}
	must(t, filepath.WalkDir(module, func(path string, entry fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if entry.IsDir() {
			if name := entry.Name(); name == "testdata" || strings.HasPrefix(name, ".") && path != module {
				return filepath.SkipDir
			}
			return nil
		}
		if !strings.HasSuffix(path, ".go") || strings.HasSuffix(path, "_test.go") {
			return nil
		}
		tree, err := parser.ParseFile(token.NewFileSet(), path, nil, parser.SkipObjectResolution)
		if err != nil {
			return err
		}
		rel, err := filepath.Rel(module, path)
		ast.Inspect(tree, func(n ast.Node) bool {
			s, ok := n.(*ast.SelectorExpr)
			if !ok {
				return true
			}
			of, _ := s.X.(*ast.Ident)
			if slices.Contains(makes, s.Sel.Name) || of != nil && slices.Contains([]string{"os", "unix", "syscall", "root"}, of.Name) && slices.Contains(ofTheSystem, s.Sel.Name) {
				found[filepath.ToSlash(rel)]++
			}
			return true
		})
		return err
	}))
	for path, times := range found {
		if known := makesFiles[path]; known.times != times {
			t.Errorf("%s makes files in %d places, and makesFiles has it %q in %d. What the client makes in the state directory has to be in clientsOwn", path, times, known.where, known.times)
		}
	}
	for path, known := range makesFiles {
		if found[path] == 0 {
			t.Errorf("%s makes no files, and makesFiles has it in %s", path, known.where)
		}
	}
}

// What the store and the login make in a state directory, written in full, is
// what clientsOwn has: nothing the client makes there is left behind by a
// hand-over, and nothing it has is a name the client never uses.
func TestTheClientOwnsEveryNameItMakes(t *testing.T) {
	dir := t.TempDir()
	s := &state.Store{Dir: dir}
	seen := map[string]bool{}
	after := func(err error) {
		t.Helper()
		must(t, err)
		entries, err := os.ReadDir(dir)
		must(t, err)
		for _, entry := range entries {
			seen[entry.Name()] = true
		}
	}
	attach, err := s.LockAttach()
	after(err)
	attach()
	watch, err := s.LockWatch()
	after(err)
	watch()
	release, err := state.Occupy(dir)
	after(err)
	release()
	after(s.SaveNode(state.Node{NodeID: "node_01", NodeCredential: "secret", LastRevision: state.NoRevision}))
	after(s.SaveEnrollment(state.Enrollment{EnrollmentID: "enr_01"}))
	after(s.StartClaims("node_01", state.Claim{Via: state.ViaLogin}))
	after(s.SaveIngress(state.IngressStatus{}))
	after(s.SaveNetCheck(state.NetCheck{}))
	after(s.SaveMode(state.Mode{NodeID: "node_01", At: now}))
	after(s.SaveStatus(state.Status{}))
	after(s.OfferAttach(state.AttachRequest{}))
	after(s.SaveAttachOutcome(state.AttachOutcome{}))
	after((&accountscli.AuthStore{Dir: dir}).Save(accountscli.Credentials{Token: "secret", Origin: accountscli.DefaultOrigin}))
	// What the daemon is taking, for as long as it does, and the engine's.
	after(os.Rename(filepath.Join(dir, "attach.json"), filepath.Join(dir, ".attach.taken")))
	after(os.Mkdir(filepath.Join(dir, state.TSNetDir), 0o700))

	var made, own []string
	for name := range seen {
		made = append(made, name)
	}
	for _, n := range clientsOwn(made) {
		own = append(own, n.name)
		if below := n.name == state.TSNetDir || n.name == state.LoginDir; n.below != below {
			t.Errorf("%s is given with what is below it: %t, want %t", n.name, n.below, below)
		}
	}
	slices.Sort(made)
	slices.Sort(own)
	if !slices.Equal(made, own) {
		t.Errorf("the client makes %q\nand owns %q", made, own)
	}
}
