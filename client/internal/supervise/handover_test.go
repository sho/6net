package supervise

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/user"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/state"
)

// onLinux is rootsInstall on Linux, where the state directory is root's.
func onLinux(t *testing.T, iface bool) (opts Options, top string) {
	t.Helper()
	opts, top = rootsInstall(t)
	opts.GOOS, opts.Interface = "linux", iface
	opts.BinaryPath = rootsBinary(t)
	opts.CheckIngress = func(string) error { return nil }
	t.Cleanup(state.AsRootOnLinux(opts.look.owner))
	return opts, top
}

// handsOver looks at the directories and gives them as an install does, to
// whichever account: PrepareDirectories but for what it leaves to an install.
// Root takes the directory first, and then reads what it keeps of it.
func handsOver(ctx context.Context, opts Options, runner Runner) error {
	opts = opts.withDefaults()
	p, err := platformFor(opts)
	if err != nil {
		return err
	}
	if err := opts.directories(ctx, p, nil); err != nil {
		return err
	}
	if !opts.Interface {
		return opts.makeDirectories(ctx, runner, p, true)
	}
	if err := opts.makeStateDir(ctx, runner, p, true); err != nil {
		return err
	}
	taking, err := opts.take(ctx, runner, nil, nil)
	if err != nil || taking == nil {
		return err
	}
	defer taking.close()
	if taking.gives {
		if taking.keeps, err = opts.readKept(taking.g.d, taking.dir, nil, taking.from, true); err != nil {
			return err
		}
	}
	return taking.finish()
}

// belongs makes paths an account's.
func belongs(uid uint32, paths ...string) {
	for _, path := range paths {
		keepInode(path)
		given[fileAt(path)] = uid
	}
}

// whose is the uid the look has for path.
func whose(t *testing.T, opts Options, path string) uint32 {
	t.Helper()
	var st unix.Stat_t
	must(t, unix.Lstat(path, &st))
	return opts.look.owner(path, st.Uid)
}

// Root gives the state directory on Linux to the account the daemon runs as,
// where it is root's or that account's to have, and refuses any other with
// nothing made, run or given. The three that ask it answer alike.
func TestTheStateDirectoryOnLinuxIsOneTheDaemonsAccountMayHave(t *testing.T) {
	const (
		third   = "it is owned by uid 65534, which is neither root nor 6net"
		copied  = third + ". If you trust what it holds, have root copy it into a new directory (cp -R) and use that one"
		inRoots = third + ". Remove it, or make it root's if you know what it holds"
		above   = "it is owned by uid 65534, not root, so that account could change it"
		theirs  = "it is owned by uid 4242, not root, so that account could change it"
		written = "writable by accounts other than root"
		linked  = "it is a symbolic link, where there has to be a directory or nothing. Put the directory itself there"
		second  = "the file has another name as well, in a place that is not known"

		secondLock   = second + ". Remove it with no program running on the directory: each makes its own"
		linkedState  = "is a symbolic link, and a node with an interface starts only where that is a plain file"
		linkedFile   = "it is a symbolic link, where there has to be a file or nothing. Put the file itself there"
		notAFile     = "it is not a regular file, where there has to be one or nothing"
		linkedEngine = "is a symbolic link, and a node with an interface starts only where that is a directory"
	)
	// refused is what the refusal says for a daemon that is root, and for one
	// that is the service user. Empty is taken. start is what root's daemon says
	// at its start of a directory in which nothing is the service user's.
	type refused struct{ root, user, start string }
	both := func(why string) refused { return refused{root: why, user: why} }
	status := func(o *Options) string { return filepath.Join(o.StateDir, "status.json") }
	claims := func(o *Options) string { return filepath.Join(o.StateDir, "claims.json") }
	engine := func(o *Options) string { return filepath.Join(o.StateDir, state.TSNetDir) }
	for name, c := range map[string]struct {
		refused
		arrange func(t *testing.T, o *Options, top string) (path string)
	}{
		"root's": {arrange: func(*testing.T, *Options, string) string { return "" }},
		"the service user's, with everything in it": {arrange: func(t *testing.T, o *Options, top string) string {
			belongs(serviceUID, strings.Split(everything(t, o.StateDir), "\n")...)
			belongs(serviceUID, o.StateDir)
			return ""
		}},
		"missing": {arrange: func(t *testing.T, o *Options, top string) string {
			must(t, os.RemoveAll(o.StateDir))
			return ""
		}},
		"missing, with the directory above it": {arrange: func(t *testing.T, o *Options, top string) string {
			must(t, os.RemoveAll(filepath.Dir(o.StateDir)))
			return ""
		}},
		"a third account's": {both(copied), func(t *testing.T, o *Options, top string) string {
			belongs(person, o.StateDir)
			return o.StateDir
		}},
		"root's, in a third account's": {both(above), func(t *testing.T, o *Options, top string) string {
			belongs(person, filepath.Dir(o.StateDir))
			return filepath.Dir(o.StateDir)
		}},
		"missing, in a third account's": {both(above), func(t *testing.T, o *Options, top string) string {
			must(t, os.RemoveAll(o.StateDir))
			belongs(person, filepath.Dir(o.StateDir))
			return filepath.Dir(o.StateDir)
		}},
		"the service user's, in a third account's": {refused{root: above}, func(t *testing.T, o *Options, top string) string {
			belongs(serviceUID, o.StateDir)
			belongs(person, filepath.Dir(o.StateDir))
			return filepath.Dir(o.StateDir)
		}},
		"root's, in the service user's": {both(theirs), func(t *testing.T, o *Options, top string) string {
			belongs(serviceUID, filepath.Dir(o.StateDir))
			return filepath.Dir(o.StateDir)
		}},
		"root's, in one its group can write": {both(written), func(t *testing.T, o *Options, top string) string {
			must(t, os.Chmod(filepath.Dir(o.StateDir), 0o775))
			return filepath.Dir(o.StateDir)
		}},
		"root's, in one like /tmp": {both(written), func(t *testing.T, o *Options, top string) string {
			must(t, os.Chmod(filepath.Dir(o.StateDir), 0o777|os.ModeSticky))
			return filepath.Dir(o.StateDir)
		}},
		"root's, and its group can write it": {both(written), func(t *testing.T, o *Options, top string) string {
			must(t, os.Chmod(o.StateDir, 0o770))
			return o.StateDir
		}},
		"the service user's, and its group can write it": {refused{root: written}, func(t *testing.T, o *Options, top string) string {
			belongs(serviceUID, o.StateDir)
			must(t, os.Chmod(o.StateDir, 0o770))
			return o.StateDir
		}},
		"by a link of root's": {arrange: func(t *testing.T, o *Options, top string) string {
			must(t, os.Rename(filepath.Join(top, "lib"), filepath.Join(top, "real")))
			must(t, os.Symlink("real", filepath.Join(top, "lib")))
			return ""
		}},
		"by a link of a third account's": {both("it is a symbolic link owned by uid 65534, not root, so that account could repoint it"), func(t *testing.T, o *Options, top string) string {
			must(t, os.Rename(filepath.Join(top, "lib"), filepath.Join(top, "real")))
			must(t, os.Symlink("real", filepath.Join(top, "lib")))
			belongs(person, filepath.Join(top, "lib"))
			return filepath.Join(top, "lib")
		}},
		"with a state file of a third account's": {refused{root: inRoots, user: third}, func(t *testing.T, o *Options, top string) string {
			belongs(person, status(o))
			return status(o)
		}},
		"with a state file of the service user's": {arrange: func(t *testing.T, o *Options, top string) string {
			belongs(serviceUID, status(o))
			return ""
		}},
		"with a state file that is a link of root's": {refused{start: linkedState}, func(t *testing.T, o *Options, top string) string {
			replace(t, status(o), filepath.Join(top, "anything"))
			return status(o)
		}},
		// Anything of that account's makes the directory one that comes from it.
		"with a state file that is a link of the service user's": {arrange: func(t *testing.T, o *Options, top string) string {
			replace(t, status(o), filepath.Join(top, "anything"))
			belongs(serviceUID, status(o))
			return status(o)
		}},
		"with a link of the service user's beside the engine's state": {arrange: func(t *testing.T, o *Options, top string) string {
			link := filepath.Join(engine(o), "link")
			must(t, os.Symlink(filepath.Join(top, "anything"), link))
			belongs(serviceUID, link)
			return link
		}},
		// What comes from that account is removed, or is a file the install
		// reads, which is a plain one.
		"the service user's, with a state file that is a link of root's": {arrange: func(t *testing.T, o *Options, top string) string {
			replace(t, status(o), filepath.Join(top, "anything"))
			belongs(serviceUID, o.StateDir)
			return ""
		}},
		"the service user's, with a record that is a link of root's": {refused{root: linkedFile}, func(t *testing.T, o *Options, top string) string {
			replace(t, claims(o), filepath.Join(top, "anything"))
			belongs(serviceUID, o.StateDir)
			return claims(o)
		}},
		"the service user's, with a record that is a pipe": {refused{root: notAFile}, func(t *testing.T, o *Options, top string) string {
			must(t, unix.Mkfifo(claims(o), 0o600))
			belongs(serviceUID, o.StateDir, claims(o))
			return claims(o)
		}},
		"the service user's, with a directory for a record": {refused{root: notAFile}, func(t *testing.T, o *Options, top string) string {
			must(t, os.Mkdir(claims(o), 0o700))
			belongs(serviceUID, o.StateDir, claims(o))
			return claims(o)
		}},
		"the service user's, with a lock file with a second name": {refused{root: secondLock}, func(t *testing.T, o *Options, top string) string {
			at := filepath.Join(o.StateDir, state.LockFile)
			must(t, os.WriteFile(at, nil, 0o600))
			must(t, os.Link(at, filepath.Join(top, "second")))
			belongs(serviceUID, o.StateDir, at)
			return at
		}},
		"with a link of root's for the engine's directory": {refused{start: linkedEngine}, func(t *testing.T, o *Options, top string) string {
			must(t, os.Rename(engine(o), filepath.Join(top, "engine")))
			must(t, os.Symlink(filepath.Join(top, "engine"), engine(o)))
			return engine(o)
		}},
		"with a link of the service user's for the engine's directory": {refused{root: linked}, func(t *testing.T, o *Options, top string) string {
			must(t, os.Rename(engine(o), filepath.Join(top, "engine")))
			must(t, os.Symlink(filepath.Join(top, "engine"), engine(o)))
			belongs(serviceUID, engine(o))
			return engine(o)
		}},
		"the service user's, with a link for the engine's directory": {refused{root: linked}, func(t *testing.T, o *Options, top string) string {
			must(t, os.Rename(engine(o), filepath.Join(top, "engine")))
			must(t, os.Symlink(filepath.Join(top, "engine"), engine(o)))
			belongs(serviceUID, o.StateDir, engine(o))
			return engine(o)
		}},
		"with a link of root's for the engine's directory, to nothing": {refused{start: linkedEngine}, func(t *testing.T, o *Options, top string) string {
			replace(t, engine(o), filepath.Join(top, "nothing"))
			return engine(o)
		}},
		"the service user's, with a file for the engine's directory": {refused{root: "it is not a directory, where there has to be one or nothing"}, func(t *testing.T, o *Options, top string) string {
			must(t, os.RemoveAll(engine(o)))
			must(t, os.WriteFile(engine(o), nil, 0o600))
			belongs(serviceUID, o.StateDir, engine(o))
			return engine(o)
		}},
		"with a file for the engine's directory": {refused{start: "is a plain file, and a node with an interface starts only where that is a directory"}, func(t *testing.T, o *Options, top string) string {
			must(t, os.RemoveAll(engine(o)))
			must(t, os.WriteFile(engine(o), nil, 0o600))
			return engine(o)
		}},
		"with no engine's directory": {arrange: func(t *testing.T, o *Options, top string) string {
			must(t, os.RemoveAll(engine(o)))
			return ""
		}},
		"with a link of root's in the engine's directory": {arrange: func(t *testing.T, o *Options, top string) string {
			must(t, os.Symlink(top, filepath.Join(engine(o), "link")))
			return ""
		}},
		"with an engine's directory of the service user's, and a link of root's in it": {arrange: func(t *testing.T, o *Options, top string) string {
			must(t, os.Symlink(top, filepath.Join(engine(o), "link")))
			belongs(serviceUID, engine(o))
			return ""
		}},
		"with a state file everybody can write": {refused{start: "may be written by more than root (mode 0666)"}, func(t *testing.T, o *Options, top string) string {
			must(t, os.Chmod(status(o), 0o666))
			return status(o)
		}},
		"with a state file that is a pipe": {refused{start: "is a pipe, and a node with an interface starts only where that is a plain file"}, func(t *testing.T, o *Options, top string) string {
			at := filepath.Join(o.StateDir, state.Names()[len(state.Names())-1])
			must(t, unix.Mkfifo(at, 0o600))
			return at
		}},
		"with a directory for a state file": {refused{start: "is a directory, and a node with an interface starts only where that is a plain file"}, func(t *testing.T, o *Options, top string) string {
			must(t, os.Remove(status(o)))
			must(t, os.Mkdir(status(o), 0o700))
			return status(o)
		}},
		// It is root's, and goes to the service user alone.
		"with a file of root's with a second name": {refused{user: second}, func(t *testing.T, o *Options, top string) string {
			must(t, os.Link(status(o), filepath.Join(top, "second")))
			return status(o)
		}},
		"with a file of the service user's with a second name": {arrange: func(t *testing.T, o *Options, top string) string {
			must(t, os.Link(status(o), filepath.Join(top, "second")))
			belongs(serviceUID, status(o))
			return ""
		}},
		"the service user's, with a file of root's with a second name": {refused{user: second}, func(t *testing.T, o *Options, top string) string {
			must(t, os.Link(status(o), filepath.Join(top, "second")))
			belongs(serviceUID, o.StateDir)
			return status(o)
		}},
		"with an engine's directory of the service user's, and a file of root's in it with a second name": {refused{user: second}, func(t *testing.T, o *Options, top string) string {
			must(t, os.Link(filepath.Join(engine(o), "tailscaled.state"), filepath.Join(top, "second")))
			belongs(serviceUID, engine(o))
			return filepath.Join(engine(o), "tailscaled.state")
		}},
		"with an engine's file of a third account's": {refused{root: inRoots, user: third}, func(t *testing.T, o *Options, top string) string {
			at := filepath.Join(engine(o), "profile-data/1/some")
			belongs(person, at)
			return at
		}},
		"with an engine's directory of a third account's": {refused{root: inRoots, user: third}, func(t *testing.T, o *Options, top string) string {
			belongs(person, filepath.Join(engine(o), "profile-data"))
			return filepath.Join(engine(o), "profile-data")
		}},
		"with an engine's file with a second name": {refused{user: second}, func(t *testing.T, o *Options, top string) string {
			must(t, os.Link(filepath.Join(engine(o), "tailscaled.state"), filepath.Join(top, "second")))
			return filepath.Join(engine(o), "tailscaled.state")
		}},
		"with names that are not the daemon's": {arrange: func(t *testing.T, o *Options, top string) string {
			for _, name := range []string{"theirs", "second"} {
				must(t, os.WriteFile(filepath.Join(o.StateDir, name), nil, 0o666))
			}
			must(t, os.Link(filepath.Join(o.StateDir, "second"), filepath.Join(top, "second")))
			must(t, os.Symlink(top, filepath.Join(o.StateDir, "link")))
			belongs(person, filepath.Join(o.StateDir, "theirs"), filepath.Join(o.StateDir, "link"))
			return ""
		}},
		// The daemon's output goes to the journal.
		"and a log directory of a third account's": {arrange: func(t *testing.T, o *Options, top string) string {
			belongs(person, o.LogDir, filepath.Dir(o.LogDir))
			return ""
		}},
	} {
		for _, iface := range []bool{true, false} {
			t.Run(fmt.Sprintf("%s, interface %t", name, iface), func(t *testing.T) {
				opts, top := onLinux(t, iface)
				path := c.arrange(t, &opts, top)
				why, says := c.user, "supervise: the daemon this installs runs as 6net, and its state directory must be that account's already, or one only root can change: "
				if iface {
					why, says = c.root, "supervise: the daemon this installs runs as root, and its state directory must be one only root can change: "
				}
				starts := iface && c.start != "" // What the daemon's own start says.
				if starts {
					why = c.start
				}
				changed := 0
				give := opts.look.give
				opts.look.give = func(f *os.File, uid, gid int) error { changed++; return give(f, uid, gid) }
				before, runner := everything(t, top), &fakeRunner{}
				asked := CheckDirectories(opts)
				prepared := opts
				if why == "" {
					if asked != nil {
						t.Errorf("CheckDirectories = %v", asked)
					}
					if err := PrepareDirectories(t.Context(), prepared, &fakeRunner{}); err != nil {
						t.Errorf("PrepareDirectories = %v", err)
					}
					if err := Install(t.Context(), opts, runner); err != nil {
						t.Errorf("Install = %v", err)
					}
					want := uint32(serviceUID)
					if iface {
						want = 0
					}
					if got := whose(t, opts, opts.StateDir); got != want {
						t.Errorf("the state directory is uid %d's, want %d", got, want)
					}
					if iface {
						must(t, state.CheckRootsStart(opts.StateDir, ""))
					}
					return
				}
				if !errors.Is(asked, ErrUntrustedDirectory) || errors.Is(asked, ErrDirectoryUnread) {
					t.Fatalf("CheckDirectories = %v, want ErrUntrustedDirectory", asked)
				}
				if got := asked.Error(); starts {
					if !errors.Is(asked, state.ErrStateNotRoots) || !strings.HasPrefix(got, path+" "+why) {
						t.Errorf("CheckDirectories says\n%s\nwant\n%s %s…", got, path, why)
					}
				} else if !strings.HasPrefix(got, says+path+": ") || !strings.HasSuffix(got, why) {
					t.Errorf("CheckDirectories says\n%s\nwant\n%s%s: … %s", got, says, path, why)
				}
				if err := PrepareDirectories(t.Context(), prepared, runner); !errors.Is(err, ErrUntrustedDirectory) || err.Error() != asked.Error() {
					t.Errorf("PrepareDirectories = %v, and CheckDirectories = %v", err, asked)
				}
				err := Install(t.Context(), opts, runner)
				if !errors.Is(err, ErrUntrustedDirectory) || err.Error() != asked.Error()+". Nothing was written, and nothing was stopped" {
					t.Errorf("Install = %v, and CheckDirectories = %v", err, asked)
				}
				if len(runner.calls) != 0 || changed != 0 {
					t.Errorf("a refusal ran %v and gave %d things", runner.argv(), changed)
				}
				if after := everything(t, top); after != before {
					t.Errorf("a refusal changed something:\n%s\nwas:\n%s", after, before)
				}
			})
		}
	}
}

// Whose a directory is can go unanswered. It is no pass, and it is not asked
// of what is root's.
func TestAServiceUserWhoCannotBeLookedUpIsNoPass(t *testing.T) {
	broken := errors.New("the directory service does not answer")
	for _, iface := range []bool{true, false} {
		opts, _ := onLinux(t, iface)
		opts.Account = func(context.Context, string) (int, int, error) { return 0, 0, broken }
		if err := CheckDirectories(opts); err != nil {
			t.Errorf("interface %t: CheckDirectories of root's = %v", iface, err)
		}
		belongs(serviceUID, opts.StateDir)
		if err := CheckDirectories(opts); !errors.Is(err, ErrDirectoryUnread) || !errors.Is(err, broken) || errors.Is(err, ErrUntrustedDirectory) {
			t.Errorf("interface %t: CheckDirectories = %v, want ErrDirectoryUnread", iface, err)
		}
		// Where there is no such account nothing can be its own.
		opts.Account = func(_ context.Context, name string) (int, int, error) { return 0, 0, user.UnknownUserError(name) }
		err := CheckDirectories(opts)
		if !errors.Is(err, ErrUntrustedDirectory) {
			t.Fatalf("interface %t: CheckDirectories = %v, want ErrUntrustedDirectory", iface, err)
		}
		says(t, err, "it is owned by uid 4242, which is neither root nor 6net")
	}
}

// gives records what is given, in order, by its path below the state
// directory, `.` being the directory itself, and `back` the directory given
// back to the service user.
func gives(t *testing.T, opts *Options) *[]string {
	t.Helper()
	var names []string
	give := opts.look.give
	dir := opts.StateDir
	opts.look.give = func(f *os.File, uid, gid int) error {
		name, err := filepath.Rel(dir, f.Name())
		must(t, err)
		users := [2]int{uid, gid} == [2]int{serviceUID, serviceGID}
		if back := opts.Interface && name == "." && len(names) > 0 && users; back {
			name = "back"
		} else if !opts.Interface && !users {
			t.Errorf("%s was given to %d:%d, want %d:%d", name, uid, gid, serviceUID, serviceGID)
		} else if opts.Interface && (uid != 0 || gid != 0) {
			t.Errorf("%s was given to %d:%d, want root", name, uid, gid)
		}
		names = append(names, name)
		return give(f, uid, gid)
	}
	return &names
}

// mixed puts more of this program's in the state directory: a login with things
// beside it, and a file it had not finished, which has a second name.
func mixed(t *testing.T, opts Options, top string) {
	t.Helper()
	in := func(name string) string { return filepath.Join(opts.StateDir, name) }
	must(t, os.MkdirAll(in("accounts/deep"), 0o755))
	must(t, os.MkdirAll(in("accounts/theirs/deep"), 0o755))
	for _, name := range []string{"accounts/auth.json", "accounts/deep/file", "accounts/person", "accounts/theirs/deep/file", ".status.json.77", unfinished} {
		must(t, os.WriteFile(in(name), nil, 0o644))
	}
	must(t, os.Link(in(unfinished), filepath.Join(top, "second")))
	must(t, os.Symlink(top, in("accounts/link")))
}

const unfinished = ".node.json.4021"

// What the service user is given is everything of this program's that is root's,
// however deep. Links, a third account's things with what is in them, and a file
// with a second name are left, and a line says so of each. The directory goes
// last: while anything in it is looked at and changed, it is root's.
func TestTheStateDirectoryIsGivenWithWhatIsInIt(t *testing.T) {
	opts, top := onLinux(t, false)
	mixed(t, opts, top)
	in := func(name string) string { return filepath.Join(opts.StateDir, name) }
	belongs(person, in("accounts/person"), in("accounts/theirs"))
	names := gives(t, &opts)
	out := &strings.Builder{}
	opts.Out = out

	if err := handsOver(t.Context(), opts, &fakeRunner{}); err != nil {
		t.Fatalf("handsOver = %v", err)
	}
	order := *names
	want := []string{".", ".status.json.77", "accounts", "accounts/auth.json", "accounts/deep", "accounts/deep/file", "status.json", "tailscale", "tailscale/profile-data",
		"tailscale/profile-data/1", "tailscale/profile-data/1/some", "tailscale/tailscaled.state"}
	got := slices.Sorted(slices.Values(order))
	if !slices.Equal(got, want) {
		t.Errorf("gave %q\nwant %q", got, want)
	}
	for _, name := range want[1:] {
		if child, parent := slices.Index(order, name), slices.Index(order, filepath.Dir(name)); parent < child {
			t.Errorf("%s was given at %d and the directory it is in at %d", name, child, parent)
		}
	}
	for path, uid := range map[string]uint32{"accounts/person": person, "accounts/theirs": person, "accounts/theirs/deep/file": 0, unfinished: 0, "accounts/link": 0, "accounts/deep/file": serviceUID} {
		if got := whose(t, opts, in(path)); got != uid {
			t.Errorf("%s is uid %d's, want %d", path, got, uid)
		}
	}
	said := leftLines(opts, "6net", map[string]string{
		unfinished:        "it has another name as well",
		"accounts/person": "it is owned by uid 65534",
		"accounts/theirs": "it is a directory owned by uid 65534, and nothing in it was given either",
		"accounts/link":   "it is a symbolic link",
	})
	if got := sortedLines(out.String()); !slices.Equal(got, said) {
		t.Errorf("it said:\n%s\nwant:\n%s", strings.Join(got, "\n"), strings.Join(said, "\n"))
	}

	// What is right already is not touched.
	*names = nil
	if err := handsOver(t.Context(), opts, &fakeRunner{}); err != nil || len(*names) != 0 {
		t.Errorf("handsOver again = %v, and gave %q", err, *names)
	}
}

// Root is given the directory alone. With no identity in it and no enrollment,
// what is this program's there is removed, whatever it is and whatever is below
// it, and a line says so. What is outside that a name there leads to stays.
func TestRootTakesTheDirectoryWithNothingInIt(t *testing.T) {
	opts, top := onLinux(t, true)
	mixed(t, opts, top)
	in := func(name string) string { return filepath.Join(opts.StateDir, name) }
	belongs(serviceUID, append(strings.Split(everything(t, opts.StateDir), "\n"), opts.StateDir)...)
	belongs(person, in("accounts/person"), in("accounts/theirs"))
	must(t, os.Symlink(top, in(state.TSNetDir+"/link")))
	names, out := gives(t, &opts), &strings.Builder{}
	opts.Out = out

	must(t, handsOver(t.Context(), opts, &fakeRunner{}))
	if left, err := os.ReadDir(opts.StateDir); err != nil || len(left) != 0 || strings.Join(*names, " ") != "." {
		t.Errorf("gave %q, and there is %v, %v, want the directory given and nothing in it", *names, left, err)
	}
	if _, err := os.Lstat(filepath.Join(top, "second")); err != nil {
		t.Errorf("the other name of a file in it: %v", err)
	}
	if want := "removed the login in " + in(state.LoginDir) + ", which was the 6net account's: log in again as root\n" +
		"dropped what this program had kept there: status.json, tailscale\n"; out.String() != want {
		t.Errorf("it said\n%s\nwant\n%s", out, want)
	}
	*names = nil
	if err := handsOver(t.Context(), opts, &fakeRunner{}); err != nil || len(*names) != 0 {
		t.Errorf("handsOver again = %v, and gave %q", err, *names)
	}
}

// leftLines is what is said of the things that are left, by their names below
// the state directory, in order.
func leftLines(opts Options, to string, why map[string]string) (lines []string) {
	for name, why := range why {
		lines = append(lines, "left "+filepath.Join(opts.StateDir, name)+" as it is, and did not give it to "+to+": "+why)
	}
	slices.Sort(lines)
	return lines
}

// sortedLines is what was said of things left in the state directory, in order.
func sortedLines(said string) (lines []string) {
	for line := range strings.SplitSeq(said, "\n") {
		if strings.Contains(line, "did not give it to") {
			lines = append(lines, line)
		}
	}
	slices.Sort(lines)
	return lines
}

// What is the account's that the directory goes to is not spoken of, nor what
// was given. A line is said once, and a name somebody chose is fit to print.
func TestWhatIsLeftIsSaidOnce(t *testing.T) {
	opts, runner, _ := replacing(t, "linux")
	in := func(name string) string { return filepath.Join(opts.StateDir, state.LoginDir, name) }
	must(t, os.Mkdir(in("."), 0o700))
	must(t, os.Symlink("anywhere", in("its-own")))
	must(t, os.Symlink("anywhere", in("roots")))
	must(t, os.WriteFile(in("theirs\x1b[2J\nleft"), nil, 0o600))
	belongs(serviceUID, in("its-own"))
	belongs(person, in("theirs\x1b[2J\nleft"))
	out := &strings.Builder{}
	opts.Out = out
	if err := Install(t.Context(), opts, runner); err != nil {
		t.Fatal(err)
	}
	if got := strings.Count(strings.Join(runner.argv(), "\n"), "give 6net "); got != 1 {
		t.Errorf("the directory was given %d times, want once", got)
	}
	var left []string
	for _, line := range strings.Split(out.String(), "\n") {
		if strings.HasPrefix(line, "left ") {
			left = append(left, line)
		}
	}
	if len(left) != 2 || strings.Count(out.String(), "left "+in("roots")+" as it is, and did not give it to 6net: it is a symbolic link\n") != 1 || strings.Contains(out.String(), "\x1b") {
		t.Errorf("it said of what it left: %q", left)
	}
}

// However many things are left, a fixed number of them is named, and one line
// after those says how many more there are.
func TestWhatIsLeftIsNamedUpToANumber(t *testing.T) {
	const more = "left the same way, and not named here: "
	for name, c := range map[string]struct {
		links int
		last  string
	}{
		"as many as are named": {links: mostLeft},
		"one more":             {links: mostLeft + 1, last: more + "1 more"},
		"many more":            {links: mostLeft + 300, last: more + "300 more"},
	} {
		t.Run(name, func(t *testing.T) {
			opts, runner, _ := replacing(t, "linux")
			must(t, os.Mkdir(filepath.Join(opts.StateDir, state.LoginDir), 0o700))
			for i := range c.links {
				must(t, os.Symlink("anywhere", filepath.Join(opts.StateDir, state.LoginDir, fmt.Sprintf("link-%d", i))))
			}
			out := &strings.Builder{}
			opts.Out = out
			if err := Install(t.Context(), opts, runner); err != nil {
				t.Fatal(err)
			}
			if got := strings.Count(strings.Join(runner.argv(), "\n"), "give 6net "); got != 1 {
				t.Errorf("the directory was given %d times, want once", got)
			}
			if got := len(sortedLines(out.String())); got != mostLeft {
				t.Errorf("it named %d, want %d:\n%s", got, mostLeft, out)
			}
			var left []string
			for line := range strings.Lines(out.String()) {
				if strings.HasPrefix(line, "left ") {
					left = append(left, strings.TrimSuffix(line, "\n"))
				}
			}
			if last := left[len(left)-1]; c.last != "" && (last != c.last || strings.Count(out.String(), more) != 1) {
				t.Errorf("it ended with %q, want %q, once:\n%s", last, c.last, out)
			} else if c.last == "" && strings.Contains(out.String(), more) {
				t.Errorf("it said there are more:\n%s", out)
			}
		})
	}
}

// How many more were left is said too where the giving then fails, to either
// account.
func TestWhatIsLeftIsCountedWhereTheGivingFails(t *testing.T) {
	for _, iface := range []bool{true, false} {
		opts, _ := onLinux(t, iface)
		must(t, os.Mkdir(filepath.Join(opts.StateDir, state.LoginDir), 0o700))
		for i := range mostLeft + 2 {
			must(t, os.Symlink("anywhere", filepath.Join(opts.StateDir, state.LoginDir, fmt.Sprintf("link-%d", i))))
		}
		out, want := &strings.Builder{}, error(unix.EIO)
		opts.Out = out
		if iface {
			// Root's own login, with links of a third account's, in a directory
			// root's daemon then does not start on.
			want = ErrUntrustedDirectory
			for i := range mostLeft + 2 {
				belongs(person, filepath.Join(opts.StateDir, state.LoginDir, fmt.Sprintf("link-%d", i)))
			}
			opts.handing = func(context.Context, Runner, string, string) error {
				return os.Chmod(filepath.Join(opts.StateDir, "status.json"), 0o666)
			}
		}
		// To the service user the directory goes last.
		opts.look.give = func(f *os.File, uid, gid int) error {
			if f.Name() == opts.StateDir {
				return unix.EIO
			}
			return nil
		}
		if err := handsOver(t.Context(), opts, &fakeRunner{}); !errors.Is(err, want) {
			t.Fatalf("interface %t: handsOver = %v, want %v", iface, err, want)
		}
		if !strings.HasSuffix(out.String(), "\nleft the same way, and not named here: 2 more\n") {
			t.Errorf("interface %t: it said:\n%s", iface, out)
		}
	}
}

// What was left is kept as it was found too, every one, with where and why.
func TestWhatIsLeftIsKept(t *testing.T) {
	for _, iface := range []bool{true, false} {
		opts, top := onLinux(t, iface)
		mixed(t, opts, top)
		in := func(name string) string { return filepath.Join(opts.StateDir, name) }
		from := uint32(0)
		if iface {
			from = serviceUID
			belongs(serviceUID, append(strings.Split(everything(t, opts.StateDir), "\n"), opts.StateDir)...)
		}
		belongs(person, in("accounts/person"), in("accounts/theirs"))
		want := []leftThere{
			{path: unfinished, why: otherName, uid: from},
			{path: "accounts/link", why: symbolicLink, uid: from},
			{path: "accounts/person", why: thirdAccounts, uid: person},
			{path: "accounts/theirs", why: thirdAccounts, uid: person, dir: true},
		}
		for i := range mostLeft {
			name := fmt.Sprintf("accounts/z-%02d", i)
			must(t, os.Symlink("anywhere", in(name)))
			belongs(from, in(name))
			want = append(want, leftThere{path: name, why: symbolicLink, uid: from})
		}
		g, dir, err := opts.withDefaults().toGive(t.Context(), &fakeRunner{}, nil)
		must(t, err)
		defer dir.Close()
		must(t, g.clients(dir, false))
		slices.SortFunc(g.so.left, func(a, b leftThere) int { return strings.Compare(a.path, b.path) })
		if !slices.Equal(g.so.left, want) {
			t.Errorf("interface %t: kept %+v\nwant %+v", iface, g.so.left, want)
		}
	}
}

// others puts another program's things in the state directory, an account's: a
// file, a directory with something in it, one that nobody can look into, a
// link, a pipe, and names that are nearly this program's. It answers what
// fails the test unless every one is as it was.
func others(t *testing.T, opts Options, uid uint32) (asTheyWere func()) {
	t.Helper()
	in := func(name string) string { return filepath.Join(opts.StateDir, name) }
	names := []string{"jobs", "jobs/42", "closed"}
	for _, name := range names {
		must(t, os.Mkdir(in(name), 0o770))
	}
	for _, name := range []string{"jobs/42/spec.json", "closed/inside", "machine.json", "machine.json.previous", "serve.lock",
		".node.json.old", "node.json.7", ".machine.json.7", "accounts.7", "tailscale.old"} {
		must(t, os.WriteFile(in(name), []byte("theirs"), 0o666))
		names = append(names, name)
	}
	must(t, os.Symlink(opts.LogDir, in("link")))
	must(t, unix.Mkfifo(in("pipe"), 0o622))
	names = append(names, "link", "pipe")
	all := make([]string, len(names))
	for i, name := range names {
		all[i] = in(name)
		belongs(uid, all[i])
	}
	must(t, os.Chmod(in("closed"), 0))
	t.Cleanup(func() { os.Chmod(in("closed"), 0o700) })

	look := func() (found []string) {
		for _, path := range all {
			if strings.HasPrefix(path, in("closed/")) && os.Geteuid() != 0 {
				continue
			}
			var st unix.Stat_t
			must(t, unix.Lstat(path, &st))
			found = append(found, fmt.Sprintf("%s: uid %d for %d:%d, mode %o, %d names, %d bytes, written %v, changed %v, inode %d",
				path, opts.look.owner(path, st.Uid), st.Uid, st.Gid, st.Mode, st.Nlink, st.Size, st.Mtim, st.Ctim, st.Ino))
		}
		return found
	}
	before := look()
	return func() {
		t.Helper()
		for i, now := range look() {
			if now != before[i] {
				t.Errorf("%s\nwas\n%s", now, before[i])
			}
		}
	}
}

// Another program's names in the state directory are left as they are, whoever's
// they are and whatever they are: none is opened, asked about or spoken of, to
// either account.
func TestAnotherProgramsNamesAreLeftAsTheyAre(t *testing.T) {
	for _, iface := range []bool{true, false} {
		for whom, uid := range map[string]uint32{"root's": 0, "the service user's": serviceUID, "a third account's": person} {
			t.Run(fmt.Sprintf("interface %t, %s", iface, whom), func(t *testing.T) {
				opts, top := onLinux(t, iface)
				if iface {
					belongs(serviceUID, append(strings.Split(everything(t, opts.StateDir), "\n"), opts.StateDir)...)
				}
				ours := strings.Split(everything(t, top), "\n")
				asTheyWere := others(t, opts, uid)
				out, was := &strings.Builder{}, opts.look.owner
				opts.Out = out
				opts.look.owner = func(at string, uid uint32) uint32 {
					if strings.HasPrefix(at, opts.StateDir+"/") && !slices.Contains(ours, at) {
						t.Errorf("asked whose %s is", at)
					}
					return was(at, uid)
				}
				gave := gives(t, &opts)
				if err := handsOver(t.Context(), opts, &fakeRunner{}); err != nil {
					t.Fatalf("handsOver = %v", err)
				}
				opts.look.owner = was
				want := []string{".", "status.json", "tailscale", "tailscale/profile-data", "tailscale/profile-data/1",
					"tailscale/profile-data/1/some", "tailscale/tailscaled.state"}
				if iface {
					want = want[:1] // What is in it is removed.
				}
				if !slices.Equal(slices.Sorted(slices.Values(*gave)), want) {
					t.Errorf("gave %q\nwant %q", *gave, want)
				}
				asTheyWere()
				if got := sortedLines(out.String()); len(got) != 0 {
					t.Errorf("it said %q", got)
				}
			})
		}
	}
}

// A directory whose names cannot be listed is an error, and not one with
// nothing in it: what it holds would be left with nothing said.
func TestADirectoryThatCannotBeListedIsNotGivenAsEmpty(t *testing.T) {
	opts, _ := onLinux(t, false)
	g, dir, err := opts.withDefaults().toGive(t.Context(), &fakeRunner{}, nil)
	must(t, err)
	must(t, dir.Close())
	for name, give := range map[string]func(*os.File) error{"the state directory": func(f *os.File) error { return g.clients(f, false) }, "one in it": g.below} {
		if err := give(dir); err == nil {
			t.Errorf("%s was given as one with nothing in it", name)
		}
	}
}

// A directory by the name of a file of this program's, or of one it had not
// finished, is given, and what is in it is not.
func TestADirectoryInTheNameOfAFileIsGivenAlone(t *testing.T) {
	for _, name := range []string{"mode.json", unfinished} {
		opts, _ := onLinux(t, false)
		at := filepath.Join(opts.StateDir, name)
		must(t, os.MkdirAll(filepath.Join(at, "deep"), 0o700))
		must(t, handsOver(t.Context(), opts, &fakeRunner{}))
		if it, in := whose(t, opts, at), whose(t, opts, filepath.Join(at, "deep")); it != serviceUID || in != 0 {
			t.Errorf("%s is uid %d's and what is in it uid %d's, want %d and 0", name, it, in, serviceUID)
		}
	}
}

// A name that was listed, and is gone when it is looked at or opened, is
// skipped: a daemon may be running, which writes a file under another name and
// renames it. It is so at the top, in the engine's directory and under the
// login, in the look and in the giving.
func TestANameThatIsGoneIsSkipped(t *testing.T) {
	for _, iface := range []bool{true, false} {
		for _, where := range []string{".", state.TSNetDir, "accounts/42"} {
			for _, kind := range []string{"files", "directories"} {
				for _, phase := range []string{"look", "giving"} {
					if phase == "look" && where != state.TSNetDir {
						// The look goes by names it knows everywhere else.
						continue
					}
					t.Run(fmt.Sprintf("interface %t, %s in %s, in the %s", iface, kind, where, phase), func(t *testing.T) {
						opts, _ := onLinux(t, iface)
						dir := filepath.Join(opts.StateDir, where)
						must(t, os.MkdirAll(dir, 0o700))
						if iface {
							belongs(serviceUID, opts.StateDir)
						}
						if iface && where != "accounts/42" { // One of that account's would say enough.
							belongs(serviceUID, dir)
						}
						// Whichever is come to first, the other was listed.
						one, other := filepath.Join(dir, ".node.json.1"), filepath.Join(dir, ".node.json.2")
						for _, path := range []string{one, other} {
							if kind == "files" {
								must(t, os.WriteFile(path, nil, 0o600))
							} else {
								must(t, os.Mkdir(path, 0o700))
							}
						}
						armed, gone := phase == "look", 0
						opts.handing = func(context.Context, Runner, string, string) error { armed = true; return nil }
						was := opts.look.owner
						opts.look.owner = func(at string, uid uint32) uint32 {
							if armed && (at == one || at == other) {
								// Both: the one that is being looked at too.
								must(t, os.RemoveAll(one))
								must(t, os.RemoveAll(other))
								gone++
							}
							return was(at, uid)
						}
						call := func() error { return handsOver(t.Context(), opts, &fakeRunner{}) }
						if phase == "look" {
							call = func() error { return CheckDirectories(opts) }
						}
						if err := call(); err != nil {
							t.Errorf("with names that go: %v", err)
						}
						if gone != 1 {
							t.Errorf("came to %d of the two names, want one, and the other gone", gone)
						}
					})
				}
			}
		}
	}
}

// The same beside a program that writes as a daemon does, all the while.
func TestTheDirectoryIsGivenBesideADaemonThatWrites(t *testing.T) {
	for _, iface := range []bool{true, false} {
		opts, _ := onLinux(t, iface)
		opts.handing = nil
		var dirs []string
		for _, where := range []string{".", state.TSNetDir, "accounts/42"} {
			dir := filepath.Join(opts.StateDir, where)
			must(t, os.MkdirAll(dir, 0o700))
			dirs = append(dirs, dir)
		}
		stop, stopped, wrote := make(chan struct{}), make(chan struct{}), 0
		go func() {
			defer close(stopped)
			for ; ; wrote++ {
				select {
				case <-stop:
					return
				default:
				}
				for _, dir := range dirs {
					tmp := filepath.Join(dir, fmt.Sprintf(".status.json.%d", wrote))
					if err := errors.Join(os.WriteFile(tmp, []byte("{}"), 0o600), os.Rename(tmp, filepath.Join(dir, "status.json"))); err != nil {
						t.Error(err)
						return
					}
				}
			}
		}()
		for range 300 {
			if err := PrepareDirectories(t.Context(), opts, &fakeRunner{}); err != nil {
				t.Errorf("interface %t: beside a daemon that writes: %v", iface, err)
				break
			}
		}
		close(stop)
		<-stopped
		if wrote < 10 {
			t.Errorf("interface %t: the daemon wrote %d times, which shows nothing", iface, wrote)
		}
	}
}

// What the daemon opens is looked at again as the directory is given: a file
// that is a third account's by then is not the daemon's to open.
func TestTheStateDirectoryIsLookedAtAgainAsItIsGiven(t *testing.T) {
	for _, iface := range []bool{true, false} {
		opts, _ := onLinux(t, iface)
		if iface {
			belongs(serviceUID, opts.StateDir, filepath.Join(opts.StateDir, state.TSNetDir))
		}
		status := filepath.Join(opts.StateDir, "status.json")
		opts.handing = func(context.Context, Runner, string, string) error { belongs(person, status); return nil }
		names := gives(t, &opts)
		err := handsOver(t.Context(), opts, &fakeRunner{})
		if !errors.Is(err, ErrUntrustedDirectory) {
			t.Fatalf("interface %t: handsOver = %v, want ErrUntrustedDirectory", iface, err)
		}
		says(t, err, status+": it is owned by uid 65534, which is neither root nor 6net")
		// Root has taken the directory by then. It takes nothing in it, and gives
		// it back.
		if got := strings.Join(*names, " "); (iface && got != ". back") || (!iface && got != "") {
			t.Errorf("interface %t: gave %q", iface, got)
		}
	}
}

// An install looks at the directory it holds, and gives that one, where the name
// comes to lead to another of root's between the steps: as it looks for the
// last time, and as it is about to give what it staged.
func TestAnInstallLooksAtAndGivesTheDirectoryItHolds(t *testing.T) {
	for name, staged := range map[string]bool{"as it looks for the last time": false, "as it gives what it staged": true} {
		t.Run(name, func(t *testing.T) {
			opts, runner, node := replacing(t, "linux")
			opts.Euid = func() int { return 0 }
			c := commandsOf(t, opts)
			e := elsewhere(t, opts.StateDir, false)
			other := everything(t, e.other)
			armed := false
			if staged {
				beforeStaging = func() { armed = true }
				t.Cleanup(func() { beforeStaging = nil })
			} else {
				runner.before = func(line string) error { armed = armed || line == c.stop; return nil }
			}
			was := opts.look.owner
			opts.look.owner = func(at string, uid uint32) uint32 {
				if armed && at == opts.StateDir {
					e.swap(t)
				}
				return was(at, uid)
			}
			var gave []string
			give := opts.look.give
			opts.look.give = func(f *os.File, uid, gid int) error {
				if e.done {
					gave = append(gave, f.Name())
				}
				return give(f, uid, gid)
			}

			err := Install(t.Context(), opts, runner)
			if !e.done || !errors.Is(err, state.ErrReplaced) {
				t.Fatalf("Install = %v (name changed: %t), want %v", err, e.done, state.ErrReplaced)
			}
			if len(gave) != 0 {
				t.Errorf("gave %q once the name led elsewhere", gave)
			}
			if got := strings.ReplaceAll(everything(t, e.now()), e.now(), e.other); got != other {
				t.Errorf("the other directory changed:\n%s\nwas:\n%s", got, other)
			}
			if staged {
				says(t, err, "The enrollment is not staged in "+opts.StateDir, "is left stopped", "still where it came from")
				return
			}
			says(t, err, "Nothing in "+opts.StateDir+" was changed")
			whole(t, e.was, node)
		})
	}
}

// The engine's directory is the service user's until root has it, and what that
// account puts in it last is gone from it after, whatever it leads to. What it
// led to is as it was.
func TestWhatTheServiceUserPutThereLastIsGone(t *testing.T) {
	m := changes(t)
	top, engines := filepath.Dir(m.opts.StateDir), filepath.Join(m.opts.StateDir, state.TSNetDir)
	elsewhere := filepath.Join(top, "elsewhere")
	must(t, os.Mkdir(elsewhere, 0o700))
	must(t, os.WriteFile(filepath.Join(elsewhere, "file"), []byte("another's"), 0o604))
	give, last := m.opts.look.give, 0
	m.opts.look.give = func(f *os.File, uid, gid int) error {
		if f.Name() == engines {
			last++
			must(t, os.Link(filepath.Join(elsewhere, "file"), filepath.Join(engines, "late")))
			must(t, os.Symlink(elsewhere, filepath.Join(engines, "later")))
			replace(t, filepath.Join(engines, "tailscaled.state"), filepath.Join(elsewhere, "file"))
		}
		return give(f, uid, gid)
	}
	must(t, Install(t.Context(), m.opts, m.runner))
	m.finished(t)
	names, err := os.ReadDir(engines)
	if last != 1 || err != nil || len(names) != 1 || names[0].Name() != "tailscaled.state" || !names[0].Type().IsRegular() {
		t.Errorf("given %d times, and the engine's directory has %v, %v, want its state file alone", last, names, err)
	}
	info, err := os.Stat(filepath.Join(elsewhere, "file"))
	if got := read(t, filepath.Join(elsewhere, "file")); err != nil || got != "another's" || info.Mode().Perm() != 0o604 {
		t.Errorf("what it led to is %q, %v, %v", got, info, err)
	}
}

// A log directory that is another account's, has something in it or was kept
// with a mode of its own is not the one that was made, whatever its name says.
func TestALogDirectoryThatIsNotTheOneMadeIsNotGiven(t *testing.T) {
	for name, c := range map[string]struct {
		mode   os.FileMode
		uid    uint32
		inside bool
		want   bool
	}{
		"just made":             {mode: logDirMade, want: true},
		"private and empty":     {mode: 0o700},
		"as a log directory is": {mode: 0o755},
		"a third account's":     {mode: logDirMade, uid: person},
		"with something in it":  {mode: logDirMade, inside: true},
	} {
		t.Run(name, func(t *testing.T) {
			opts, _ := onLinux(t, false)
			must(t, os.RemoveAll(opts.LogDir))
			must(t, os.Mkdir(opts.LogDir, 0o700))
			if c.inside {
				must(t, os.WriteFile(filepath.Join(opts.LogDir, "another's"), nil, 0o600))
				t.Cleanup(func() { os.Chmod(opts.LogDir, 0o700) })
			}
			must(t, os.Chmod(opts.LogDir, c.mode))
			belongs(c.uid, opts.LogDir)
			dir, err := os.Open(opts.LogDir)
			must(t, err)
			defer dir.Close()
			if got, err := opts.looks().justMade(dir); err != nil || got != c.want {
				t.Errorf("justMade = %t, %v, want %t", got, err, c.want)
			}
		})
	}
}

// Whom to give the log directory to is known before it is made: one that is
// there is never given.
func TestALogDirectoryIsNotMadeForAnAccountThatIsNotKnown(t *testing.T) {
	opts, _ := onLinux(t, false)
	must(t, os.RemoveAll(opts.LogDir))
	must(t, os.RemoveAll(opts.StateDir)) // No daemon has run on it.
	broken, asked, account := errors.New("the directory service does not answer"), 0, opts.Account
	opts.Account = func(ctx context.Context, name string) (int, int, error) {
		if asked++; asked > 1 {
			return 0, 0, broken
		}
		return account(ctx, name)
	}
	if err := PrepareDirectories(t.Context(), opts, &fakeRunner{}); !errors.Is(err, broken) {
		t.Errorf("PrepareDirectories = %v, want %v", err, broken)
	}
	if _, err := os.Lstat(opts.LogDir); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("the log directory: %v, want it not made", err)
	}
}

// The service user can change its directory until it is root's. What it did last
// is found then, and the directory is given back: root's install refuses it the
// next time too, and not only the first.
func TestWhatTheServiceUserDidLastIsRefusedEveryTime(t *testing.T) {
	for name, c := range map[string]struct {
		last func(t *testing.T, o Options, top string)
		why  string
	}{
		"everybody can write the directory": {func(t *testing.T, o Options, top string) {
			must(t, os.Chmod(o.StateDir, 0o777))
		}, "writable by accounts other than root"},
		"a link for the identity": {func(t *testing.T, o Options, top string) {
			replace(t, filepath.Join(o.StateDir, "node.json"), top)
		}, "it is a symbolic link, where there has to be a file or nothing"},
		"a lock file with a second name": {func(t *testing.T, o Options, top string) {
			must(t, os.WriteFile(filepath.Join(o.StateDir, state.LockFile), nil, 0o600))
			must(t, os.Link(filepath.Join(o.StateDir, state.LockFile), filepath.Join(top, "second")))
		}, "the file has another name as well"},
	} {
		t.Run(name, func(t *testing.T) {
			opts, top := onLinux(t, true)
			belongs(serviceUID, opts.StateDir)
			opts.handing = func(context.Context, Runner, string, string) error { c.last(t, opts, top); return nil }
			names := gives(t, &opts)
			for range 2 {
				err := handsOver(t.Context(), opts, &fakeRunner{})
				if !errors.Is(err, ErrUntrustedDirectory) {
					t.Fatalf("handsOver = %v, want ErrUntrustedDirectory", err)
				}
				says(t, err, c.why)
				if got := whose(t, opts, opts.StateDir); got != serviceUID || strings.Join(*names, " ") != ". back" {
					t.Errorf("the state directory is uid %d's, and it gave %q, want it given back", got, *names)
				}
				opts.handing = nil
			}
		})
	}
}

// Where the name leads to another directory of root's as the one that is held
// is given, neither is.
func TestTheDirectoryThatIsGivenIsTheOneThatIsHeld(t *testing.T) {
	for _, c := range []struct{ iface, users bool }{{true, false}, {false, false}, {true, true}, {false, true}} {
		iface := c.iface
		opts, top := onLinux(t, iface)
		opts = opts.withDefaults()
		held, err := os.Open(opts.StateDir)
		must(t, err)
		defer held.Close()
		must(t, os.Rename(opts.StateDir, filepath.Join(top, "was")))
		must(t, os.Mkdir(opts.StateDir, 0o711))
		if c.users {
			belongs(serviceUID, filepath.Join(top, "was"), opts.StateDir)
		}
		names := gives(t, &opts)
		p, err := platformFor(opts)
		must(t, err)
		if given, err := opts.handOver(t.Context(), &fakeRunner{}, p, held); given || !errors.Is(err, state.ErrReplaced) || len(*names) != 0 {
			t.Errorf("interface %t: handOver = %v, and gave %q", iface, err, *names)
		}
		if err := opts.directories(t.Context(), p, held); !errors.Is(err, state.ErrReplaced) || !errors.Is(err, ErrDirectoryUnread) {
			t.Errorf("interface %t: directories = %v, want state.ErrReplaced", iface, err)
		}
	}
}

// A log directory is never refused, whoever's it is and whoever can write to
// the one it is in. One that is there is left, and one that is made is given
// to a daemon that is not root.
func TestTheLogDirectoryOnLinuxIsGivenOnlyWhereItIsMade(t *testing.T) {
	for name, c := range map[string]struct {
		there, empty, iface bool
		uid                 uint32
		says                bool
	}{
		"made, for the service user":                    {uid: serviceUID},
		"made, for root":                                {iface: true},
		"there and root's, for the service user":        {there: true, says: true},
		"there, root's and empty, for the service user": {there: true, empty: true, says: true},
		"there and its own, for the service user":       {there: true, uid: serviceUID},
		"there and a third account's":                   {there: true, uid: person, says: true},
		"there and the service user's, for root":        {there: true, iface: true, uid: serviceUID},
	} {
		t.Run(name, func(t *testing.T) {
			opts, _ := onLinux(t, c.iface)
			inside := filepath.Join(opts.LogDir, "inside")
			must(t, os.WriteFile(inside, nil, 0o600))
			if c.empty {
				must(t, os.RemoveAll(opts.LogDir))
				must(t, os.Mkdir(opts.LogDir, 0o755))
			}
			if c.there {
				belongs(c.uid, opts.LogDir)
			} else {
				must(t, os.RemoveAll(opts.LogDir))
			}
			// As /var/log is on Ubuntu, where its group can write it.
			must(t, os.Chmod(filepath.Dir(opts.LogDir), 0o775))
			out := &strings.Builder{}
			opts.Out = out
			must(t, CheckDirectories(opts))
			if err := PrepareDirectories(t.Context(), opts, &fakeRunner{}); err != nil {
				t.Fatalf("PrepareDirectories = %v", err)
			}
			if got := whose(t, opts, opts.LogDir); got != c.uid {
				t.Errorf("the log directory is uid %d's, want %d", got, c.uid)
			}
			line := "left the log directory " + opts.LogDir + " as it is: it was there already, and it is not 6net's\n"
			if got := strings.Contains(out.String(), line); got != c.says {
				t.Errorf("it said %q; that the directory was left: %t, want %t", out, got, c.says)
			}
			if c.there && !c.empty {
				if got := whose(t, opts, inside); got != 0 {
					t.Errorf("what is in the log directory is uid %d's, want it left", got)
				}
			}
		})
	}
	opts, _ := onLinux(t, false)
	must(t, os.RemoveAll(opts.LogDir))
	must(t, os.WriteFile(opts.LogDir, nil, 0o600))
	if err := PrepareDirectories(t.Context(), opts, &fakeRunner{}); !errors.Is(err, unix.ENOTDIR) {
		t.Errorf("PrepareDirectories with a file for a log directory = %v, want ENOTDIR", err)
	}
}

// A machine that cannot make the service user is told so with the runner's own
// error, which is no refusal of a directory, and nothing was made.
func TestAServiceUserThatCannotBeMadeIsNoRefusalOfADirectory(t *testing.T) {
	cannot := errors.New("useradd was not found")
	for name, call := range map[string]func(context.Context, Options, Runner) error{"Install": Install, "PrepareDirectories": PrepareDirectories} {
		t.Run(name, func(t *testing.T) {
			opts, top := onLinux(t, false)
			must(t, os.RemoveAll(filepath.Join(top, "lib")))
			must(t, os.RemoveAll(filepath.Join(top, "logs")))
			names := gives(t, &opts)
			before := everything(t, top)
			err := call(t.Context(), opts, &fakeRunner{fail: map[string]error{"getent": errors.New("exit status 2"), "useradd": cannot}})
			if !errors.Is(err, cannot) || errors.Is(err, ErrUntrustedDirectory) || errors.Is(err, ErrDirectoryUnread) {
				t.Errorf("%s = %v, want the runner's error and neither of the directory's", name, err)
			}
			says(t, err, "creating the 6net service user")
			if after := everything(t, top); after != before || len(*names) != 0 {
				t.Errorf("gave %q, and there is\n%s\nwhere there was\n%s", *names, after, before)
			}
		})
	}
}

// A daemon that runs keeps files in its directory open, and locked. The service
// user is given them all the same, and of root's they are gone. Nothing waits for
// the lock.
func TestAFileThatIsOpenAndLockedIsGiven(t *testing.T) {
	for _, iface := range []bool{true, false} {
		opts, _ := onLinux(t, iface)
		held := filepath.Join(opts.StateDir, ".watch.lock")
		f, err := os.OpenFile(held, os.O_CREATE|os.O_RDWR, 0o600)
		must(t, err)
		defer f.Close()
		must(t, unix.Flock(int(f.Fd()), unix.LOCK_EX|unix.LOCK_NB))
		if iface {
			belongs(serviceUID, opts.StateDir, held)
		}
		if err := handsOver(t.Context(), opts, &fakeRunner{}); err != nil {
			t.Fatalf("interface %t: handsOver = %v", iface, err)
		}
		if iface {
			if _, err := os.Lstat(held); !errors.Is(err, os.ErrNotExist) {
				t.Errorf("the file: %v, want it gone", err)
			}
		} else if got := whose(t, opts, held); got != serviceUID {
			t.Errorf("the file is uid %d's, want the service user's", got)
		}
	}
}

// On macOS both directories are made, as root's, with the modes an install
// makes them with, and no command is run.
func TestPrepareDirectoriesMakesBothOnMacOS(t *testing.T) {
	for _, goos := range []string{"darwin", "linux"} {
		opts, top := rootsInstall(t)
		opts.GOOS, opts.Interface = goos, true
		must(t, os.RemoveAll(filepath.Join(top, "lib")))
		must(t, os.RemoveAll(filepath.Join(top, "logs")))
		runner := &fakeRunner{}
		opts.handing = nil
		if err := PrepareDirectories(t.Context(), opts, runner); err != nil {
			t.Fatalf("%s: PrepareDirectories = %v", goos, err)
		}
		if len(runner.calls) != 0 {
			t.Errorf("%s: ran %v", goos, runner.argv())
		}
		for path, want := range map[string]os.FileMode{opts.StateDir: 0o711, opts.LogDir: 0o755} {
			info, err := os.Stat(path)
			if err != nil || info.Mode().Perm() != want&^umask() {
				t.Errorf("%s: %s: %v, %v, want mode %o", goos, path, info, err, want)
			}
		}
		if _, err := os.Lstat(filepath.Join(opts.Root, "etc")); err == nil {
			t.Errorf("%s: something was written for the service", goos)
		}
		another(t, opts, filepath.Dir(opts.StateDir))
		if err := PrepareDirectories(t.Context(), opts, runner); !errors.Is(err, ErrUntrustedDirectory) {
			t.Errorf("%s: PrepareDirectories = %v, want ErrUntrustedDirectory", goos, err)
		}
	}
}

func umask() os.FileMode {
	was := unix.Umask(0)
	unix.Umask(was)
	return os.FileMode(was)
}

// The system is asked for an account as it knows it.
func TestAnAccountIsLookedUp(t *testing.T) {
	if uid, _, err := accountOf(t.Context(), "root"); err != nil || uid != 0 {
		t.Errorf("accountOf(root) = %d, %v", uid, err)
	}
	var unknown user.UnknownUserError
	if _, _, err := accountOf(t.Context(), "sixnet-no-such-account"); !errors.As(err, &unknown) {
		t.Errorf("accountOf an account that is not there = %v, want user.UnknownUserError", err)
	}
	if _, err := findTool("getent"); err == nil {
		ended, cancel := context.WithCancel(t.Context())
		cancel()
		if _, _, err := accountOf(ended, "root"); err == nil || errors.As(err, &unknown) {
			t.Errorf("accountOf with no time = %v, want an error that is no answer", err)
		}
	}
}

// What could not be given is an error, and so is a caller whose time is up: no
// part of a directory is left ungiven with no word of it.
func TestWhatCouldNotBeGivenIsAnError(t *testing.T) {
	for _, iface := range []bool{true, false} {
		opts, _ := onLinux(t, iface)
		opts.handing = nil
		some := "some"
		if iface {
			// The engine's directory is what root is given of what is in it.
			opts, some = changes(t).opts, state.TSNetDir
			belongs(serviceUID, append(strings.Split(everything(t, opts.StateDir), "\n"), opts.StateDir)...)
		}
		names := gives(t, &opts)
		ended, cancel := context.WithCancel(t.Context())
		cancel()
		if err := handsOver(ended, opts, &fakeRunner{}); !errors.Is(err, context.Canceled) || len(*names) != 0 {
			t.Errorf("interface %t: handsOver with no time = %v, and gave %q", iface, err, *names)
		}
		give := opts.look.give
		opts.look.give = func(f *os.File, uid, gid int) error {
			if filepath.Base(f.Name()) == some {
				return &os.PathError{Op: "chown", Path: f.Name(), Err: unix.EPERM}
			}
			return give(f, uid, gid)
		}
		if err := handsOver(t.Context(), opts, &fakeRunner{}); !errors.Is(err, unix.EPERM) || errors.Is(err, ErrUntrustedDirectory) {
			t.Errorf("interface %t: handsOver = %v, want EPERM", iface, err)
		}
		// It goes on from there, and to the service user the directory went last.
		want := uint32(0)
		if iface {
			want = serviceUID
		}
		if got := whose(t, opts, opts.StateDir); got != want {
			t.Errorf("interface %t: the state directory is uid %d's, want %d", iface, got, want)
		}
		opts.look.give = give
		must(t, handsOver(t.Context(), opts, &fakeRunner{}))
	}
}

// An error that comes up once something was given says that it was, and what to
// do. One that comes before, one that refuses a path, and one after which the
// directory could not be given back do not: to run install again is no answer
// to those.
func TestAGivingThatFailsPartWaySaysSo(t *testing.T) {
	top := func(name string) bool { return name == "6net" || name == "state" }
	const partWay = ". Part of the directory may have been given by then: run install again"
	fails := func(at func(name string, uid int) bool) func(*testing.T, *Options) {
		return func(t *testing.T, o *Options) {
			give := o.look.give
			o.look.give = func(f *os.File, uid, gid int) error {
				if at(filepath.Base(f.Name()), uid) {
					return &os.PathError{Op: "chown", Path: f.Name(), Err: unix.EIO}
				}
				return give(f, uid, gid)
			}
		}
	}
	// Of what is in it root is given the engine's directory.
	inside := fails(func(name string, _ int) bool { return name == state.TSNetDir })
	refuses := func(t *testing.T, o *Options) {
		o.handing = func(context.Context, Runner, string, string) error {
			belongs(person, filepath.Join(o.StateDir, "status.json"))
			return nil
		}
	}
	// By count: what is in a directory is given in the order the system lists it.
	nth := func(n int) func(*testing.T, *Options) {
		return fails(func(string, int) bool { n--; return n == 0 })
	}
	for name, c := range map[string]struct {
		iface, roots  bool
		how           func(*testing.T, *Options)
		want, refused bool
	}{
		"to the service user, the second thing":           {how: nth(2), want: true},
		"to the service user, the directory itself":       {how: fails(func(name string, _ int) bool { return top(name) }), want: true},
		"to the service user, the first thing":            {how: nth(1)},
		"to root, something in it":                        {iface: true, how: inside, want: true},
		"to root, something in a directory that is its":   {iface: true, roots: true, how: inside, want: true},
		"to root, the directory itself":                   {iface: true, how: fails(func(name string, _ int) bool { return top(name) })},
		"to root, and the directory cannot be given back": {iface: true, how: fails(func(name string, uid int) bool { return name == state.TSNetDir || top(name) && uid != 0 })},
		"to root, and a path in it is refused":            {iface: true, refused: true, how: refuses},
		"to root, a path in it is refused, and the directory cannot be given back": {iface: true, refused: true, how: func(t *testing.T, o *Options) {
			refuses(t, o)
			fails(func(name string, uid int) bool { return top(name) && uid != 0 })(t, o)
		}},
	} {
		t.Run(name, func(t *testing.T) {
			opts, _ := onLinux(t, c.iface)
			if c.iface {
				opts = changes(t).opts
				if c.roots {
					belongs(0, opts.StateDir)
				}
			}
			c.how(t, &opts)
			err := handsOver(t.Context(), opts, &fakeRunner{})
			if err == nil {
				t.Fatal("handsOver passed")
			}
			if got := errors.Is(err, ErrUntrustedDirectory); got != c.refused {
				t.Errorf("handsOver = %v; that it is ErrUntrustedDirectory: %t, want %t", err, got, c.refused)
			}
			if got := strings.Count(err.Error(), partWay) == 1; got != c.want {
				t.Errorf("handsOver = %v; that it may be given in part: %t, want %t", err, got, c.want)
			}
		})
	}
}

// PrepareDirectories takes no state directory by a name an install refuses.
func TestPrepareDirectoriesRefusesTheNamesAnInstallDoes(t *testing.T) {
	opts, top := onLinux(t, true)
	link := filepath.Join(top, "link")
	must(t, os.Symlink(opts.StateDir, link))
	opts.StateDir = link
	if err := PrepareDirectories(t.Context(), opts, &fakeRunner{}); !errors.Is(err, state.ErrLinkedDir) {
		t.Errorf("PrepareDirectories of a link = %v, want ErrLinkedDir", err)
	}
	if _, err := os.Lstat("/proc/self/cwd"); err != nil {
		return
	}
	opts.StateDir = "/proc/self/cwd/state"
	want := stateDirNotByProc(opts.withDefaults())
	if err := PrepareDirectories(t.Context(), opts, &fakeRunner{}); want == nil || err == nil || err.Error() != want.Error() {
		t.Errorf("PrepareDirectories by /proc = %v, want %v", err, want)
	}
}

// A directory that is gone since it was opened has nothing in it.
func TestADirectoryThatIsGoneHasNothingInIt(t *testing.T) {
	path := filepath.Join(t.TempDir(), "going")
	must(t, os.Mkdir(path, 0o700))
	dir, err := os.Open(path)
	must(t, err)
	defer dir.Close()
	must(t, os.Remove(path))
	if names, err := namesInside(dir); err != nil || len(names) != 0 {
		t.Errorf("namesInside = %q, %v", names, err)
	}
}

// The uid and the gid of an account are two numbers.
func TestAnAccountsGroupIsItsOwn(t *testing.T) {
	passwd, err := os.ReadFile("/etc/passwd")
	if err != nil {
		t.Skip(err)
	}
	for line := range strings.SplitSeq(string(passwd), "\n") {
		f := strings.Split(line, ":")
		if len(f) < 4 || f[2] == f[3] {
			continue
		}
		uid, gid, err := accountOf(t.Context(), f[0])
		if got := fmt.Sprintf("%d:%d", uid, gid); err != nil || got != f[2]+":"+f[3] {
			t.Errorf("accountOf(%s) = %s, %v, want %s:%s", f[0], got, err, f[2], f[3])
		}
		return
	}
	t.Skip("no account here has a gid that is not its uid")
}
