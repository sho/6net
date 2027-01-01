package main

import (
	"go/ast"
	"go/parser"
	"go/token"
	"io/fs"
	"maps"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"testing"

	"github.com/sho/6net/client/sixnet"
)

// notKept is every variable of the client's own (SIXNET_*, OVERLAY_*) that is in
// its code and that a daemon in interface mode has not once its environment is
// settled (sixnet.SettleEnvironment), and why it does without.
var notKept = map[string]string{
	// Read before, or not at all: a daemon has its enrollment from the state
	// directory, and a program that reads these from the environment
	// (join.ReadEnv) does so before it settles that. The key is in one of them.
	"OVERLAY_ENROLLMENT_ID":    "the enrollment",
	"OVERLAY_EPHEMERAL":        "the enrollment",
	"OVERLAY_EXPIRES_AT":       "the enrollment",
	"OVERLAY_GATEWAY_ADDR":     "the enrollment",
	"OVERLAY_GATEWAY_CA":       "the enrollment",
	"OVERLAY_GATEWAY_INSECURE": "the enrollment",
	"OVERLAY_HEAD_URL":         "the enrollment",
	"OVERLAY_HOSTNAME":         "the enrollment",
	"OVERLAY_NONCE":            "the enrollment",
	"OVERLAY_PREAUTH_KEY":      "the enrollment",
	"OVERLAY_STATE_DIR":        "the enrollment",
	// Never read by a daemon in interface mode.
	"OVERLAY_INGRESS_SECRET":  "the gateway's, which has no interface",
	"OVERLAY_LEASE_ADDR":      "the gateway's, which has no interface",
	"OVERLAY_LEASE_ORG_SLOTS": "the gateway's, which has no interface",
	"OVERLAY_LEASE_SILENCE":   "the gateway's, which has no interface",
	"OVERLAY_UPSTREAM":        "the gateway's, which has no interface",
	"SIXNET_ACCOUNTS_ORIGIN":  "the account commands', which run no daemon",
	"SIXNET_CONTRACT_DIR":     "the tests'",
	"SIXNET_UPDATE":           "`6net update`'s and `6net status`'s, which run no daemon",
}

// readsEnvironment is every place in the client that reads the process's
// environment, or hands on what does, by file and function, with how often, and
// what a daemon in interface mode has to do with it.
var readsEnvironment = map[string]struct {
	times int
	what  string
}{
	"cmd/6net/account.go cmdLogin":                     {1, "a command that runs no daemon"},
	"cmd/6net/account.go cmdLogout":                    {2, "a command that runs no daemon"},
	"cmd/6net/account.go loadAuthenticatedClient":      {1, "a command that runs no daemon"},
	"cmd/6net/account.go defaultJoinAndExchange":       {1, "a command that runs no daemon"},
	"cmd/6net/account.go defaultOpenBrowser":           {5, "a command that runs no daemon"},
	"cmd/6net/main.go envSwitch":                       {1, "the filter's switches, before the settling"},
	"cmd/6net/main.go stateDir":                        {1, "before the settling"},
	"cmd/6net/main.go command":                         {2, "the switch for withdrawn connections and the debug variable, before the settling"},
	"cmd/6net/main.go joinAttach":                      {1, "a command that runs no daemon"},
	"cmd/6net/update.go updatesOff":                    {1, "a command that runs no daemon"},
	"internal/contracttest/read.go Read":               {3, "a test"},
	"internal/enroll/env.go Read":                      {1, "the enrollment, which a program reads before the settling"},
	"internal/enroll/env.go ReadOrRejoin":              {1, "the enrollment, which a program reads before the settling"},
	"internal/gateway/config.go Read":                  {1, "the gateway, which has no interface"},
	"internal/product/product.go UserDir":              {3, "a person's own state directory; a daemon is given its own"},
	"internal/supervise/install.go withDefaults":       {1, "an install"},
	"internal/supervise/install.go sourceStateDir":     {2, "an install"},
	"internal/supervise/install.go configDir":          {1, "an install"},
	"internal/sysenv/sysenv.go Elsewhere":              {1, "the PATH, which the settling sets"},
	"internal/sysenv/sysenv.go Fix":                    {2, "a command's own settling"},
	"internal/tsnode/environment.go SettleEnvironment": {1, "the settling itself"},
	"internal/tsnode/engine.go upInterface":            {2, "TS_LOGS_DIR, which the node sets itself, and the debug variable, which is kept"},
	"internal/tsnode/overlayonly.go setFor":            {1, "the router's kind of packet filter, which the node sets itself and puts back"},
	"internal/tsnode/up.go up":                         {1, "the debug variable, which is kept"},
	"release/sign/main.go run":                         {2, "a program of the release's"},
	"sixnet/egress/egress.go ProxyListenAddr":          {1, "the proxy's port, which is kept"},
	"sixnet/egress/egress.go RunProxy":                 {1, "the proxy's port, which is kept, and the enrollment where no Env is given, which is no interface"},
	"sixnet/egress/egress.go RunRelay":                 {1, "the enrollment where no Env is given, which is no interface"},
	"sixnet/join/join.go Run":                          {1, "the enrollment where no Env is given, which is no interface"},
}

// A variable that the client reads and that is not kept stops working in a daemon
// in interface mode, and nothing says so but a line in the log. So whoever adds
// one comes by here: it is kept (sixnet.KeptVariables, ownVariables), or is one of
// notKept. Names are found where they are written whole, as most are read through
// a constant or a field of the product's. One that is put together as the program
// runs is not found, and whoever adds a place that reads the environment comes by
// here as well.
//
// What it does not see: os.CreateTemp and os.MkdirTemp where they are given no
// directory, which is TMPDIR's then, a dot import of os, and what a library reads.
func TestEveryVariableTheClientReadsIsKeptOrKnownNotToBe(t *testing.T) {
	module, err := filepath.Abs(filepath.Join("..", ".."))
	if err != nil {
		t.Fatal(err)
	}
	// The beginning of a name alone is one of these too, and nobody's.
	ours := regexp.MustCompile(`^(SIXNET|OVERLAY)_[A-Z0-9_]*$`)
	// The directories are HOME, XDG_* or TMPDIR, which are not kept.
	reads := strings.Fields("Getenv LookupEnv Environ ExpandEnv UserHomeDir UserConfigDir UserCacheDir TempDir")
	named, places := map[string]string{}, map[string]int{}
	err = filepath.WalkDir(module, func(path string, entry fs.DirEntry, err error) error {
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
		if err != nil {
			return err
		}
		for _, decl := range tree.Decls {
			in := rel
			if f, ok := decl.(*ast.FuncDecl); ok {
				in += " " + f.Name.Name
			}
			ast.Inspect(decl, func(n ast.Node) bool {
				switch n := n.(type) {
				case *ast.BasicLit:
					if value, err := strconv.Unquote(n.Value); n.Kind == token.STRING && err == nil && ours.MatchString(value) {
						named[value] = rel
					}
				case *ast.SelectorExpr:
					// By whatever name the package goes there, and as a value too.
					// A field of that name is an option a program hands in.
					if from, ok := n.X.(*ast.Ident); ok && imports(tree, from.Name) &&
						(slices.Contains(reads, n.Sel.Name) || from.Name == "envknob" && !strings.HasPrefix(n.Sel.Name, "Set")) {
						places[in]++
					}
				}
				return true
			})
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}

	p := sixnet.DefaultProduct()
	kept := append(sixnet.KeptVariables(p), ownVariables(p)...)
	for _, name := range slices.Sorted(maps.Keys(named)) {
		_, known := notKept[name]
		switch is := slices.Contains(kept, name); {
		case !is && !known:
			t.Errorf("%s, in %s, is not kept in interface mode, and nothing says here that it need not be", name, named[name])
		case is && known:
			t.Errorf("%s, in %s, is kept, and is said here not to be", name, named[name])
		}
	}
	for _, name := range slices.Concat(slices.Sorted(maps.Keys(notKept)), ownVariables(p), []string{p.NetDebugEnv}) {
		if named[name] == "" {
			t.Errorf("%s is nowhere in the client's code", name)
		}
	}
	for _, in := range slices.Sorted(maps.Keys(places)) {
		if places[in] != readsEnvironment[in].times {
			t.Errorf("%s reads the environment in %d places, want %d: say here what of it a daemon in interface mode needs", in, places[in], readsEnvironment[in].times)
		}
	}
	for in := range readsEnvironment {
		if places[in] == 0 {
			t.Errorf("%s reads the environment nowhere", in)
		}
	}
}

// imports says whether a file has a package by the name.
func imports(tree *ast.File, name string) bool {
	return slices.ContainsFunc(tree.Imports, func(spec *ast.ImportSpec) bool {
		if spec.Name != nil {
			return spec.Name.Name == name
		}
		path, _ := strconv.Unquote(spec.Path.Value)
		return path[strings.LastIndex(path, "/")+1:] == name
	})
}
