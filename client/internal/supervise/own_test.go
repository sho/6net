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
// or a socket, or gives one another name, by its path from the module, and
// where. What is made in the state directory is made by the store, by the
// engine in its own directory, and by the login.
var makesFiles = map[string]string{
	"internal/accountscli/auth.go":                  "the state directory: the login",
	"internal/state/attach.go":                      "the state directory: the store",
	"internal/state/exclusive.go":                   "the state directory: itself",
	"internal/state/hold.go":                        "the state directory: the store",
	"internal/state/lockfile.go":                    "the state directory: the store",
	"internal/state/state.go":                       "the state directory: the store",
	"internal/tsnode/engine.go":                     "the state directory: the engine's directory",
	"internal/supervise/handover.go":                "the state directory and the log directory, themselves",
	"internal/supervise/install.go":                 "the unit, and the binary's directory",
	"internal/selfupdate/binary.go":                 "the binary's directory",
	"internal/selfupdate/install.go":                "the binary's directory",
	"internal/selfupdate/pending.go":                "the binary's directory",
	"internal/overlayingress/ingress_linux.go":      "the system's directory for what runs",
	"sixnet/interface_lock.go":                      "the system's directory for what runs",
	"internal/thisbuild/program_darwin.go":          "the system's directory for caches",
	"internal/socks/socks.go":                       "where the person said the proxy's socket is to be",
	"internal/forward/forwardtest/forwardtest.go":   "a test's own directory",
	"internal/supervise/systemdtest/systemdtest.go": "a test's own directory",
	"release/sign/main.go":                          "where its caller said",
}

// Nothing makes a file that is not known to, so that whoever adds one comes by
// here, and by clientsOwn where it is in the state directory.
func TestEveryPlaceTheClientMakesFilesIsKnown(t *testing.T) {
	module, err := filepath.Abs(filepath.Join("..", ".."))
	must(t, err)
	makes := strings.Fields("Create CreateTemp Mkdir MkdirAll MkdirTemp Mkdirat Mkfifo Mkfifoat Mknod Mknodat WriteFile CopyFS " +
		"Rename Renameat Renameat2 RenameatxNp Link Linkat Symlink Symlinkat ListenUnix ListenUnixgram")
	found := map[string]bool{}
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
			if of, ok := s.X.(*ast.Ident); ok && slices.Contains([]string{"os", "unix", "syscall", "net"}, of.Name) &&
				(slices.Contains(makes, s.Sel.Name) || s.Sel.Name == "O_CREAT" || s.Sel.Name == "O_CREATE") {
				found[filepath.ToSlash(rel)] = true
			}
			return true
		})
		return err
	}))
	for path := range found {
		if makesFiles[path] == "" {
			t.Errorf("%s makes files, and makesFiles does not say where. What the client makes in the state directory has to be in clientsOwn", path)
		}
	}
	for path, where := range makesFiles {
		if !found[path] {
			t.Errorf("%s makes no files, and makesFiles has it in %s", path, where)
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
