package supervise

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/state"
)

// aCallers puts a caller's things in the state directory, and answers the names
// it gives. Not every one is given: `unlisted` is no name of its, and nothing
// says to go below `closed`.
func aCallers(t *testing.T, opts Options, top string) []OwnName {
	t.Helper()
	in := func(name string) string { return filepath.Join(opts.StateDir, name) }
	for _, name := range []string{"jobs/42", "jobs/theirs", "closed", "unlisted"} {
		must(t, os.MkdirAll(in(name), 0o750))
	}
	for _, name := range []string{"machine.json", "jobs/42/spec.json", "jobs/person", "jobs/theirs/file", "jobs/second", "closed/inside", "unlisted/file"} {
		must(t, os.WriteFile(in(name), []byte("theirs"), 0o640))
	}
	must(t, os.Link(in("jobs/second"), filepath.Join(top, "second")))
	must(t, os.Symlink(top, in("jobs/link")))
	must(t, os.Symlink(top, in("runner.json")))
	return []OwnName{{Name: "machine.json"}, {Name: "jobs", Below: true}, {Name: "closed"}, {Name: "runner.json"}, {Name: "missing", Below: true}}
}

// callersGiven is what is given of them, and callersLeft what is left, where
// everything but a third account's is the account's that uid is.
var callersGiven = []string{"closed", "jobs", "jobs/42", "jobs/42/spec.json", "machine.json"}

func callersLeft(uid uint32) []Left {
	return []Left{
		{Path: "jobs/link", Why: LeftLink, UID: uid},
		{Path: "jobs/person", Why: LeftThirdAccount, UID: person},
		{Path: "jobs/second", Why: LeftSecondName, UID: uid},
		{Path: "jobs/theirs", Why: LeftThirdAccount, UID: person, Dir: true},
		{Path: "runner.json", Why: LeftLink, UID: uid},
	}
}

func byPath(a, b Left) int { return strings.Compare(a.Path, b.Path) }

// daemonsOwn is a state directory that is the daemon's account's with what is
// in it, and to is that account. from is the other.
func daemonsOwn(t *testing.T, iface bool) (opts Options, top string, from, to uint32) {
	t.Helper()
	opts, top = onLinux(t, iface)
	from, to = serviceUID, 0
	if !iface {
		from, to = 0, serviceUID
		belongs(to, append(strings.Split(everything(t, opts.StateDir), "\n"), opts.StateDir)...)
	}
	return opts, top, from, to
}

// A caller's names go to the daemon's account by the rule the client's own go
// by, and nothing else in the directory does, one of the client's included.
// What is left is answered, and said.
func TestACallersNamesAreGiven(t *testing.T) {
	for _, iface := range []bool{true, false} {
		t.Run(fmt.Sprintf("interface %t", iface), func(t *testing.T) {
			opts, top, from, to := daemonsOwn(t, iface)
			names := aCallers(t, opts, top)
			in := func(name string) string { return filepath.Join(opts.StateDir, name) }
			for _, path := range strings.Split(everything(t, opts.StateDir), "\n") {
				if rel, _ := filepath.Rel(opts.StateDir, path); rel != "." && !strings.HasPrefix(rel, state.TSNetDir) {
					belongs(from, path)
				}
			}
			belongs(person, in("jobs/person"), in("jobs/theirs"))
			modes := func() (found []string) {
				for _, path := range strings.Split(everything(t, opts.StateDir), "\n") {
					info, err := os.Lstat(path)
					must(t, err)
					found = append(found, fmt.Sprintf("%s %v %v", path, info.Mode(), info.ModTime()))
				}
				return found
			}
			before := modes()
			gave, out := gives(t, &opts), &strings.Builder{}
			opts.Out = out

			left, err := GiveNames(t.Context(), opts, names)
			if err != nil {
				t.Fatalf("GiveNames = %v", err)
			}
			if got := slices.Sorted(slices.Values(*gave)); !slices.Equal(got, callersGiven) {
				t.Errorf("gave %q\nwant %q", got, callersGiven)
			}
			slices.SortFunc(left, byPath)
			if want := callersLeft(from); !slices.Equal(left, want) {
				t.Errorf("left %+v\nwant %+v", left, want)
			}
			for _, name := range callersGiven {
				if got := whose(t, opts, in(name)); got != to {
					t.Errorf("%s is uid %d's, want %d", name, got, to)
				}
			}
			for _, name := range []string{"closed/inside", "unlisted", "unlisted/file", "jobs/theirs/file", "status.json"} {
				if got := whose(t, opts, in(name)); got != from {
					t.Errorf("%s is uid %d's, want it left uid %d's", name, got, from)
				}
			}
			if after := modes(); !slices.Equal(after, before) {
				t.Errorf("there is\n%s\nwhere there was\n%s", strings.Join(after, "\n"), strings.Join(before, "\n"))
			}
			said := leftLines(opts, map[bool]string{true: "root", false: "6net"}[iface], map[string]string{
				"jobs/link":   "it is a symbolic link",
				"jobs/person": "it is owned by uid 65534",
				"jobs/second": "it has another name as well",
				"jobs/theirs": "it is a directory owned by uid 65534, and nothing in it was given either",
				"runner.json": "it is a symbolic link",
			})
			if got := sortedLines(out.String()); !slices.Equal(got, said) {
				t.Errorf("it said:\n%s\nwant:\n%s", strings.Join(got, "\n"), strings.Join(said, "\n"))
			}
		})
	}
}

// Everything that was left is answered, and a number of it is named on Out.
func TestEverythingLeftOfACallersIsAnswered(t *testing.T) {
	opts, _, _, _ := daemonsOwn(t, false)
	must(t, os.Mkdir(filepath.Join(opts.StateDir, "jobs"), 0o700))
	for i := range mostLeft + 7 {
		must(t, os.Symlink("anywhere", filepath.Join(opts.StateDir, "jobs", fmt.Sprint(i))))
	}
	out := &strings.Builder{}
	opts.Out = out
	left, err := GiveNames(t.Context(), opts, []OwnName{{"jobs", true}})
	if err != nil || len(left) != mostLeft+7 {
		t.Errorf("GiveNames answered %d, %v, want %d", len(left), err, mostLeft+7)
	}
	if named := len(sortedLines(out.String())); named != mostLeft || !strings.Contains(out.String(), "not named here: 7 more\n") {
		t.Errorf("it named %d, want %d and that there are 7 more:\n%s", named, mostLeft, out)
	}
}

// A name that is not one in the directory itself, or is the client's, is
// refused before anything is given, on either system.
func TestACallersNameIsOneOfItsOwn(t *testing.T) {
	refused := []string{"", ".", "..", "/", "jobs/42", "jobs/", "/jobs", "../jobs", "a\x00b", state.TSNetDir, state.LoginDir, unfinished, ".attach.offer.9"}
	for _, goos := range []string{"linux", "darwin"} {
		for _, name := range append(refused, state.Names()...) {
			opts, _, _, _ := daemonsOwn(t, false)
			opts.GOOS = goos
			must(t, os.WriteFile(filepath.Join(opts.StateDir, "machine.json"), nil, 0o600))
			gave := gives(t, &opts)
			left, err := GiveNames(t.Context(), opts, []OwnName{{Name: "machine.json"}, {Name: name, Below: true}})
			if err == nil || left != nil || len(*gave) != 0 || !strings.Contains(err.Error(), fmt.Sprintf("%q", name)) {
				t.Errorf("%s: GiveNames of %q = %v, %v, and gave %q, want it refused", goos, name, left, err, *gave)
			}
		}
	}
	for _, name := range []string{"machine.json", "...", ".hidden", "node.json.old", "a b"} {
		if err := callersOwn(name); err != nil {
			t.Errorf("%q: %v", name, err)
		}
	}
}

// Nothing is given in a directory that is not the daemon's account's yet, or
// that an install would refuse for whose it is.
func TestACallersNamesWaitForTheDirectory(t *testing.T) {
	for name, c := range map[string]struct {
		iface   bool
		arrange func(t *testing.T, opts Options)
		want    error
		says    string
	}{
		"root's, for the service user":  {false, func(t *testing.T, o Options) { belongs(0, o.StateDir) }, ErrStateNotGiven, "runs as (6net): "},
		"the service user's, for root":  {true, func(t *testing.T, o Options) { belongs(serviceUID, o.StateDir) }, ErrStateNotGiven, " is the 6net account's. Nothing was changed"},
		"missing, for root":             {true, func(t *testing.T, o Options) { must(t, os.RemoveAll(o.StateDir)) }, ErrStateNotGiven, " is missing. Nothing was changed"},
		"missing, for the service user": {false, func(t *testing.T, o Options) { must(t, os.RemoveAll(o.StateDir)) }, ErrStateNotGiven, " is missing. Nothing was changed"},
		"a third account's, for root":   {true, func(t *testing.T, o Options) { belongs(person, o.StateDir) }, ErrUntrustedDirectory, "it is owned by uid 65534"},
		"a third account's":             {false, func(t *testing.T, o Options) { belongs(person, o.StateDir) }, ErrUntrustedDirectory, "it is owned by uid 65534"},
		"a link": {true, func(t *testing.T, o Options) {
			must(t, os.Rename(o.StateDir, o.StateDir+".real"))
			must(t, os.Symlink(o.StateDir+".real", o.StateDir))
		}, state.ErrLinkedDir, "named by a link"},
	} {
		t.Run(name, func(t *testing.T) {
			opts, top, _, _ := daemonsOwn(t, c.iface)
			names := aCallers(t, opts, top)
			c.arrange(t, opts)
			gave := gives(t, &opts)
			left, err := GiveNames(t.Context(), opts, names)
			if !errors.Is(err, c.want) || left != nil || len(*gave) != 0 {
				t.Fatalf("GiveNames = %v, %v, and gave %q, want %v", left, err, *gave, c.want)
			}
			says(t, err, opts.StateDir, c.says)
		})
	}
}

// What could not be given is an error, with what was left until then, and the
// same call goes on from there.
func TestACallersNamesThatCouldNotBeGivenAreAnError(t *testing.T) {
	opts, top, from, _ := daemonsOwn(t, false)
	aCallers(t, opts, top)
	names := []OwnName{{Name: "runner.json"}, {Name: "closed"}, {Name: "machine.json"}}
	give := opts.look.give
	opts.look.give = func(f *os.File, uid, gid int) error {
		if filepath.Base(f.Name()) == "machine.json" {
			return unix.EIO
		}
		return give(f, uid, gid)
	}
	want := []Left{{Path: "runner.json", Why: LeftLink, UID: from}}
	left, err := GiveNames(t.Context(), opts, names)
	if !errors.Is(err, unix.EIO) || errors.Is(err, ErrStateNotGiven) || !slices.Equal(left, want) {
		t.Errorf("GiveNames = %+v, %v, want %+v and EIO", left, err, want)
	}
	opts.look.give = give
	gave := gives(t, &opts)
	if left, err := GiveNames(t.Context(), opts, names); err != nil || !slices.Equal(left, want) || !slices.Equal(*gave, []string{"machine.json"}) {
		t.Errorf("GiveNames again = %+v, %v, and gave %q", left, err, *gave)
	}
}

// On macOS the daemon is root, and there is nobody to give anything to.
func TestACallersNamesAreLeftOnMacOS(t *testing.T) {
	opts, top := rootsInstall(t)
	opts.GOOS = "darwin"
	names := aCallers(t, opts, top)
	gave, out := gives(t, &opts), &strings.Builder{}
	opts.Out = out
	if left, err := GiveNames(t.Context(), opts, names); left != nil || err != nil || len(*gave) != 0 || out.Len() != 0 {
		t.Errorf("GiveNames = %v, %v, gave %q and said %q", left, err, *gave, out)
	}
}
