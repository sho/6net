package supervise

import (
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
)

// madeTree makes directories, files and links under base from a list: a name
// ending in "/" is a directory, "name -> target" a link, anything else a
// file holding its own name.
func madeTree(t *testing.T, base string, entries ...string) {
	t.Helper()
	for _, entry := range entries {
		if name, target, ok := strings.Cut(entry, " -> "); ok {
			if err := os.MkdirAll(filepath.Dir(filepath.Join(base, name)), 0o755); err != nil {
				t.Fatal(err)
			}
			if err := os.Symlink(target, filepath.Join(base, name)); err != nil {
				t.Fatal(err)
			}
			continue
		}
		if strings.HasSuffix(entry, "/") {
			if err := os.MkdirAll(filepath.Join(base, entry), 0o755); err != nil {
				t.Fatal(err)
			}
			continue
		}
		if err := os.MkdirAll(filepath.Dir(filepath.Join(base, entry)), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(base, entry), []byte(entry), 0o600); err != nil {
			t.Fatal(err)
		}
	}
}

func sameAs(t *testing.T, info os.FileInfo, path string) bool {
	t.Helper()
	want, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	return os.SameFile(info, want)
}

// What a walk ends on is what it opened on the way, and is looked at
// through that. A name in the path that is made a link once the walk is
// over, to somewhere in this command's own file system, changes nothing
// about what the walk found: there is no second walk, by the system, for
// such a link to be followed on.
func TestWhatAWalkEndsOnIsNotLookedForAgainByItsPath(t *testing.T) {
	base := t.TempDir()
	root := filepath.Join(base, "root")
	outside := filepath.Join(base, "outside")
	madeTree(t, base, "root/srv/a/6net/node.json", "root/srv/moved/", "outside/6net/node.json", "outside/a/6net/")
	inside, err := os.Stat(filepath.Join(root, "srv/a/6net"))
	if err != nil {
		t.Fatal(err)
	}

	// Once the walk has ended, /srv/a is moved away and a link put there
	// that leads, for this command, out of the root.
	swaps := 0
	walked = func(at string) {
		if swaps++; swaps > 1 {
			return
		}
		if at != "/srv/a/6net" {
			t.Errorf("the walk ended at %q", at)
		}
		if err := os.Rename(filepath.Join(root, "srv/a"), filepath.Join(root, "srv/moved/a")); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink(filepath.Join(outside, "a"), filepath.Join(root, "srv/a")); err != nil {
			t.Fatal(err)
		}
	}
	t.Cleanup(func() { walked = nil })

	seen, err := seenUnder(root, "/srv/a/6net")
	if err != nil {
		t.Fatalf("seenUnder = %v", err)
	}
	if swaps != 1 {
		t.Fatalf("the path was changed %d times, want once", swaps)
	}
	if !os.SameFile(seen, inside) {
		t.Error("what was seen is not the directory the walk ended on")
	}
	if sameAs(t, seen, filepath.Join(outside, "a/6net")) {
		t.Error("what was seen is the directory outside the root, which the system finds by the path now")
	}
}

// The same for a place something is mounted at inside the directory: it is
// reached by a walk inside the root, and what that ends on is compared.
func TestAPlaceInsideTheDirectoryIsNotLookedForAgainByItsPath(t *testing.T) {
	base := t.TempDir()
	root := filepath.Join(base, "root")
	// The state directory is /srv/a/6net inside the root, for both: one
	// directory, as it is on a machine.
	madeTree(t, base, "root/srv/a/6net/tailscale/key", "root/srv/moved/", "outside/tailscale/key")
	ours := filepath.Join(root, "srv/a/6net")
	in, err := os.Open(root)
	if err != nil {
		t.Fatal(err)
	}
	defer in.Close()

	if got, err := apart(in, "/srv/a/6net", []string{"/srv/a/6net/tailscale"}, ours, nil); err != nil || got != "" {
		t.Fatalf("with nothing changed, apart = %q, %v", got, err)
	}

	// After the walk to the place, its name is made a link out of the root
	// to another directory. This command, looking by the name, now finds
	// the other; the process's side was walked to the first.
	swaps := 0
	walked = func(string) {
		if swaps++; swaps > 1 {
			return
		}
		if err := os.Rename(filepath.Join(ours, "tailscale"), filepath.Join(root, "srv/moved/tailscale")); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink(filepath.Join(base, "outside/tailscale"), filepath.Join(ours, "tailscale")); err != nil {
			t.Fatal(err)
		}
	}
	t.Cleanup(func() { walked = nil })
	got, err := apart(in, "/srv/a/6net", []string{"/srv/a/6net/tailscale"}, ours, nil)
	if err != nil || got != "tailscale" {
		t.Fatalf("with the place replaced after the walk, apart = %q, %v, want the place: the two sides are no longer one thing", got, err)
	}
}

// And for a place deeper than a name in the directory, where a name on the
// way to it is what is replaced. Looked for again by its path, even without
// following a link at its end, the place would be found through the link
// that name is now, where this command finds it too, and the two would be
// one thing. What the walk opened is the place the process has.
func TestAPlaceDeeperInsideTheDirectoryIsLookedAtAsItWasOpened(t *testing.T) {
	base := t.TempDir()
	root := filepath.Join(base, "root")
	madeTree(t, base, "root/srv/a/6net/tailscale/sub/key", "root/srv/moved/", "outside/tailscale/sub/key")
	ours := filepath.Join(root, "srv/a/6net")
	in, err := os.Open(root)
	if err != nil {
		t.Fatal(err)
	}
	defer in.Close()
	mounts := []string{"/srv/a/6net/tailscale/sub"}
	if got, err := apart(in, "/srv/a/6net", mounts, ours, nil); err != nil || got != "" {
		t.Fatalf("with nothing changed, apart = %q, %v", got, err)
	}
	swaps := 0
	walked = func(string) {
		if swaps++; swaps > 1 {
			return
		}
		if err := os.Rename(filepath.Join(ours, "tailscale"), filepath.Join(root, "srv/moved/tailscale")); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink(filepath.Join(base, "outside/tailscale"), filepath.Join(ours, "tailscale")); err != nil {
			t.Fatal(err)
		}
	}
	t.Cleanup(func() { walked = nil })
	got, err := apart(in, "/srv/a/6net", mounts, ours, nil)
	if err != nil || got != "tailscale/sub" {
		t.Fatalf("with a name on the way replaced after the walk, apart = %q, %v, want the place: the two sides are no longer one thing", got, err)
	}
	if swaps != 1 {
		t.Fatalf("the path was changed %d times, want once", swaps)
	}
}

// A name that was a link when the walk found it and is something else by
// the time its text is read is looked at again, as what it has become: a
// file is where the walk ends, and a directory is gone into.
func TestANameThatStopsBeingALinkIsLookedAtAgain(t *testing.T) {
	for name, c := range map[string]struct {
		becomes func(t *testing.T, at string)
		walk    string
		want    string
		isDir   bool
	}{
		"a file": {func(t *testing.T, at string) {
			if err := os.WriteFile(at, []byte("now a file"), 0o600); err != nil {
				t.Fatal(err)
			}
		}, "/srv/name", "/srv/name", false},
		"a directory, gone into": {func(t *testing.T, at string) {
			if err := os.MkdirAll(filepath.Join(at, "inner"), 0o755); err != nil {
				t.Fatal(err)
			}
		}, "/srv/name/inner", "/srv/name/inner", true},
	} {
		t.Run(name, func(t *testing.T) {
			root := t.TempDir()
			madeTree(t, root, "srv/name -> elsewhere", "srv/elsewhere/inner")
			in, err := os.Open(root)
			if err != nil {
				t.Fatal(err)
			}
			defer in.Close()
			at := filepath.Join(root, "srv/name")
			found := 0
			linkFound = func(dir *os.File, part string) {
				if found++; found > 1 || part != "name" {
					return
				}
				if err := os.Remove(at); err != nil {
					t.Fatal(err)
				}
				c.becomes(t, at)
			}
			t.Cleanup(func() { linkFound = nil })
			got, led, err := followUnder(in, c.walk)
			if err != nil || got != c.want {
				t.Fatalf("followUnder = %q, %v, want %q, which is what the name is now", got, err, c.want)
			}
			defer led.Close()
			if found != 1 {
				t.Fatalf("a link was found %d times, want once", found)
			}
			info, err := led.Stat()
			if err != nil || info.IsDir() != c.isDir || !sameAs(t, info, filepath.Join(root, c.want)) {
				t.Fatalf("what the walk ended on is not what the name is now: %v, %v", info, err)
			}
		})
	}
}

// A walk goes through a file nowhere, back above the root never, and
// answers the root for a path that is only the root.
func TestAWalkStaysInsideItsRoot(t *testing.T) {
	base := t.TempDir()
	root := filepath.Join(base, "root")
	madeTree(t, base,
		"root/srv/a/6net/node.json",
		"secret",
		"root/up -> ../../../..",
		"root/out -> "+base,
		"root/srv/back -> ../../../../srv/a",
		"root/srv/abs -> /srv/a/6net",
		"root/srv/file",
		"root/srv/dangling -> /nowhere",
		"root/srv/self -> self",
	)
	in, err := os.Open(root)
	if err != nil {
		t.Fatal(err)
	}
	defer in.Close()
	rootInfo, err := os.Stat(root)
	if err != nil {
		t.Fatal(err)
	}
	for name, want := range map[string]string{
		"/":                         "/",
		"":                          "/",
		"/../..":                    "/",
		"/up":                       "/",
		"/up/srv/a":                 "/srv/a",
		"/srv/back/6net":            "/srv/a/6net",
		"/srv/abs/node.json":        "/srv/a/6net/node.json",
		"/srv/abs/../../a/./6net//": "/srv/a/6net",
		"/srv/a/6net/node.json":     "/srv/a/6net/node.json",
	} {
		at, led, err := followUnder(in, name)
		if err != nil || at != want {
			t.Errorf("followUnder(%q) = %q, %v, want %q", name, at, err, want)
			continue
		}
		info, err := led.Stat()
		led.Close()
		if err != nil {
			t.Errorf("followUnder(%q): what it ended on cannot be looked at: %v", name, err)
			continue
		}
		if !sameAs(t, info, filepath.Join(root, want)) {
			t.Errorf("followUnder(%q) ended on something that is not %s under the root", name, want)
		}
		if want == "/" && !os.SameFile(info, rootInfo) {
			t.Errorf("followUnder(%q) left the root", name)
		}
	}
	// /out leads, for this command, to the directory above the root. For
	// the process it leads to that path inside its root, where there is
	// nothing.
	if _, _, err := followUnder(in, "/out/secret"); !errors.Is(err, fs.ErrNotExist) {
		t.Errorf("a link out of the root was followed out of it: %v", err)
	}
	for name, want := range map[string]error{
		"/srv/file/6net":      syscall.ENOTDIR,
		"/srv/file/":          syscall.ENOTDIR,
		"/srv/file/..":        syscall.ENOTDIR,
		"/srv/dangling":       fs.ErrNotExist,
		"/srv/dangling/x":     fs.ErrNotExist,
		"/srv/a/none":         fs.ErrNotExist,
		"/srv/self":           syscall.ELOOP,
		"/srv/a/6net/x/../..": fs.ErrNotExist,
	} {
		if at, led, err := followUnder(in, name); !errors.Is(err, want) {
			if err == nil {
				led.Close()
			}
			t.Errorf("followUnder(%q) = %q, %v, want %v", name, at, err, want)
		}
	}
}

// A name in the state directory that is a link leads out of it, and where
// it leads is compared for the process and for this command. The state
// directory here is one directory for both, /srv/a/6net inside the root, as
// it is on a machine; a link whose target is absolute then leads this
// command to that path, and the process to that path inside its root.
func TestALinkInTheDirectoryMustLeadBothToOneThing(t *testing.T) {
	for name, c := range map[string]struct {
		entries []string
		// theirs are made inside the process's root, at the absolute paths
		// the links name; same makes each of them the very file this
		// command finds there.
		theirs []string
		same   bool
		want   string
		fails  error
	}{
		"no links at all":                       {entries: []string{"node.json", "tailscale/tailscaled.state"}},
		"a relative link, inside the root":      {entries: []string{"node.json -> ../../ids/node.json", "ids:node.json"}},
		"an absolute link to the one file":      {entries: []string{"node.json -> BASE/ids/node.json", "abs:ids/node.json"}, theirs: []string{"ids/node.json"}, same: true},
		"an absolute link to another file":      {entries: []string{"node.json -> BASE/ids/node.json", "abs:ids/node.json"}, theirs: []string{"ids/node.json"}, want: "node.json"},
		"a link that leads nowhere for both":    {entries: []string{"node.json -> BASE/ids/node.json"}},
		"nowhere for the process only":          {entries: []string{"node.json -> BASE/ids/node.json", "abs:ids/node.json"}, want: "node.json"},
		"nowhere here only":                     {entries: []string{"node.json -> BASE/ids/node.json"}, theirs: []string{"ids/node.json"}, want: "node.json"},
		"the key directory a link to another":   {entries: []string{"tailscale -> BASE/keys", "abs:keys/tailscaled.state"}, theirs: []string{"keys/tailscaled.state"}, want: "tailscale"},
		"a link in the key directory, the same": {entries: []string{"tailscale/tailscaled.state -> BASE/keys/state", "abs:keys/state"}, theirs: []string{"keys/state"}, same: true},
		"a link in the key directory, another":  {entries: []string{"tailscale/tailscaled.state -> BASE/keys/state", "abs:keys/state"}, theirs: []string{"keys/state"}, want: "tailscale/tailscaled.state"},
		"a link one directory deeper":           {entries: []string{"tailscale/profile-data/x -> BASE/keys/state", "abs:keys/state"}, theirs: []string{"keys/state"}},
		"a link the process cannot follow":      {entries: []string{"node.json -> BASE/ids/node.json", "abs:ids/node.json"}, theirs: []string{"ids/node.json -> node.json"}, fails: syscall.ELOOP},
		"a link under a relative key directory": {entries: []string{"tailscale -> ../../keys", "keys:tailscaled.state -> BASE/k", "abs:k"}, theirs: []string{"k"}, want: "tailscale/tailscaled.state"},
	} {
		t.Run(name, func(t *testing.T) {
			base, err := filepath.EvalSymlinks(t.TempDir())
			if err != nil {
				t.Fatal(err)
			}
			root := filepath.Join(base, "root")
			dir := filepath.Join(root, "srv/a/6net")
			madeTree(t, root, "srv/a/6net/")
			for _, entry := range c.entries {
				entry = strings.ReplaceAll(entry, "BASE", base)
				switch {
				case strings.HasPrefix(entry, "abs:"):
					// What an absolute link leads this command to.
					madeTree(t, base, strings.TrimPrefix(entry, "abs:"))
				case strings.HasPrefix(entry, "ids:"):
					madeTree(t, filepath.Join(root, "srv/ids"), strings.TrimPrefix(entry, "ids:"))
				case strings.HasPrefix(entry, "keys:"):
					madeTree(t, filepath.Join(root, "srv/keys"), strings.TrimPrefix(entry, "keys:"))
				default:
					madeTree(t, dir, entry)
				}
			}
			for _, entry := range c.theirs {
				// The same path, inside the process's root.
				inRoot := filepath.Join(root, base)
				if _, target, ok := strings.Cut(entry, " -> "); ok {
					_ = target
					madeTree(t, inRoot, entry)
				} else if c.same {
					if err := os.MkdirAll(filepath.Dir(filepath.Join(inRoot, entry)), 0o755); err != nil {
						t.Fatal(err)
					}
					if err := os.Link(filepath.Join(base, entry), filepath.Join(inRoot, entry)); err != nil {
						t.Fatal(err)
					}
				} else {
					madeTree(t, inRoot, entry)
				}
			}
			found, err := apartAt(root, "/srv/a/6net", dir, "1 0 0:1 / / rw - x x rw\n", "1 0 0:1 / / rw - x x rw\n")
			if c.fails != nil {
				var link *linkError
				if !errors.Is(err, c.fails) || !errors.As(err, &link) || link.link != filepath.Join(dir, "node.json") {
					t.Fatalf("apartAt = %q, %v, want %v naming the link", found, err, c.fails)
				}
				return
			}
			// Each difference here is at a link, and names it.
			if err != nil || found != (difference{place: c.want, link: c.want}) {
				t.Fatalf("apartAt = %+v, %v, want %q at that link", found, err, c.want)
			}
		})
	}
}

// What a link leads to, when it is a directory, has its own mounts compared
// as the state directory's are, and a link to a directory with a mount of
// the one thing inside it is no difference.
func TestMountsUnderWhereALinkLeadsAreCompared(t *testing.T) {
	base, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	root := filepath.Join(base, "root")
	madeTree(t, root, "srv/a/6net/tailscale -> ../../keys", "srv/keys/tailscaled.state")
	mounts := func(points ...string) string {
		var text strings.Builder
		for _, point := range append([]string{"/"}, points...) {
			text.WriteString("1 0 0:1 / " + point + " rw - x x rw\n")
		}
		return text.String()
	}
	// The process has a mount at /srv/keys/tailscaled.state, which is where
	// the link leads and not under the name the unit gives.
	dir := filepath.Join(root, "srv/a/6net")
	got, err := placeAt(root, "/srv/a/6net", dir, mounts("/srv/keys/tailscaled.state", "/srv/keys/gone"), mounts())
	if err != nil || got != "" {
		t.Fatalf("a mount of the one file where the link leads: apartAt = %q, %v", got, err)
	}
	// Looked for where the link leads, by the path with no link in it: a
	// place that cannot be walked there is an error, and is one only if it
	// is looked for at all. The link is not the key directory's name, whose
	// own links are gone through and would find the loop by themselves.
	madeTree(t, root, "srv/a/6net/certs -> ../../store", "srv/store/loop -> loop")
	if got, err := placeAt(root, "/srv/a/6net", dir, mounts(), mounts()); err != nil || got != "" {
		t.Fatalf("no mount under where the link leads: apartAt = %q, %v", got, err)
	}
	if got, err := placeAt(root, "/srv/a/6net", dir, mounts("/srv/store/loop"), mounts()); !errors.Is(err, syscall.ELOOP) {
		t.Fatalf("a mount recorded under where the link leads was not looked at: apartAt = %q, %v", got, err)
	}

	// This command's own mounts under where the link leads are looked at
	// as the process's are: a place only this command has something
	// mounted at is one the two may differ at. Here it is a name that
	// leads the process to a file inside its root and this command to
	// another, outside it.
	madeTree(t, root, "srv/store/x -> "+filepath.Join(base, "k"))
	madeTree(t, base, "k")
	madeTree(t, filepath.Join(root, base), "k")
	if found, err := apartAt(root, "/srv/a/6net", dir, mounts(), mounts()); err != nil || found != (difference{}) {
		t.Fatalf("nobody has a mount there: apartAt = %+v, %v", found, err)
	}
	found, err := apartAt(root, "/srv/a/6net", dir, mounts(), mounts(filepath.Join(root, "srv/store/x")))
	if err != nil || found != (difference{place: "certs/x", link: "certs"}) {
		t.Fatalf("a mount of this command's under where the link leads: apartAt = %+v, %v, want the place under the link", found, err)
	}
}

// resolveUnder is where name leads for a process whose root directory is
// root, as a path written from that root with no link left in it: the path
// followUnder answers, for the tests that look only at that.
func resolveUnder(root, name string) (string, error) {
	dir, err := os.Open(root)
	if err != nil {
		return "", err
	}
	defer dir.Close()
	at, led, err := followUnder(dir, name)
	if err != nil {
		return "", err
	}
	led.Close()
	return at, nil
}

// placeAt is the place apartAt finds, and placeUnder the one apartUnder
// does, for the tests that look only at where.
func placeAt(theirRoot, theirs, ours, theirList, ourList string) (string, error) {
	found, err := apartAt(theirRoot, theirs, ours, theirList, ourList)
	return found.place, err
}

func placeUnder(theirRoot, dir, theirList, ourList string) (string, error) {
	found, err := apartUnder(theirRoot, dir, theirList, ourList)
	return found.place, err
}
