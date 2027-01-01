//go:build linux && directories_root

package supervise

import (
	"context"
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"golang.org/x/sys/unix"

	"github.com/sho/6net/client/internal/state"
)

// These give files away in fact, which takes root:
//
//	go test -tags directories_root -exec sudo -run '^TestRoot' ./internal/supervise
//
// They stay in directories of their own, and the accounts are numbers that no
// account has to have.

// reallyOnLinux is a state directory with a daemon's files in it and others',
// every one the account's that it is to come from, and the options to give it
// to the daemon's.
func reallyOnLinux(t *testing.T, iface bool) (opts Options, top string) {
	t.Helper()
	if os.Geteuid() != 0 {
		t.Fatal("this test takes root")
	}
	opts, top = onLinux(t, iface)
	opts.look = &rootsLook{top: opts.look.top, owner: func(_ string, uid uint32) uint32 { return uid }}
	opts.handing = nil
	mixed(t, opts, top)
	in := func(name string) string { return filepath.Join(opts.StateDir, name) }
	must(t, unix.Mkfifo(in("accounts/pipe"), 0o600))
	socket, err := net.Listen("unix", in("accounts/socket"))
	must(t, err)
	t.Cleanup(func() { socket.Close() })
	must(t, unix.Mknod(in("accounts/device"), unix.S_IFCHR|0o600, int(unix.Mkdev(1, 3))))
	// Nobody but its owner can look into these.
	must(t, os.MkdirAll(in("accounts/42"), 0o700))
	must(t, os.Chmod(in("accounts"), 0o700))
	must(t, os.WriteFile(in("accounts/42/spec.json"), nil, 0o600))
	if iface {
		for _, path := range append(strings.Split(everything(t, opts.StateDir), "\n"), opts.StateDir) {
			must(t, os.Lchown(path, serviceUID, serviceGID))
		}
	}
	must(t, os.Lchown(in("accounts/person"), person, person))
	must(t, os.Lchown(in("accounts/theirs"), person, person))
	return opts, top
}

func owner(t *testing.T, path string) [2]uint32 {
	t.Helper()
	var st unix.Stat_t
	must(t, unix.Lstat(path, &st))
	return [2]uint32{st.Uid, st.Gid}
}

// The state directory is given in fact, and nothing outside it is: not where a
// link leads, and not a file that has another name there.
func TestRootGivesTheStateDirectory(t *testing.T) {
	for _, iface := range []bool{true, false} {
		t.Run(fmt.Sprintf("interface %t", iface), func(t *testing.T) {
			opts, top := reallyOnLinux(t, iface)
			in := func(name string) string { return filepath.Join(opts.StateDir, name) }
			from, to := [2]uint32{0, 0}, [2]uint32{serviceUID, serviceGID}
			if iface {
				from, to = to, from
			}
			// One that a daemon has open, under a lock it does not let go.
			held, err := os.OpenFile(in("accounts/held.lock"), os.O_CREATE|os.O_RDWR, 0o600)
			must(t, err)
			defer held.Close()
			must(t, held.Chown(int(from[0]), int(from[1])))
			must(t, unix.Flock(int(held.Fd()), unix.LOCK_EX|unix.LOCK_NB))
			outside := owner(t, top)
			out := &strings.Builder{}
			opts.Out = out

			if err := handsOver(t.Context(), opts, &fakeRunner{}); err != nil {
				t.Fatalf("handsOver = %v", err)
			}
			for name, want := range map[string][2]uint32{
				".": to, "status.json": to, "tailscale": to, "tailscale/profile-data/1/some": to, "accounts": to, "accounts/deep/file": to,
				"accounts/42": to, "accounts/42/spec.json": to, "accounts/device": from, ".status.json.77": to,
				"accounts/pipe": to, "accounts/socket": to, "accounts/held.lock": to, "accounts/person": {person, person},
				"accounts/theirs": {person, person}, "accounts/theirs/deep/file": from, "accounts/link": from, unfinished: from,
			} {
				if got := owner(t, in(name)); got != want {
					t.Errorf("%s is %v's, want %v", name, got, want)
				}
			}
			said := leftLines(opts, map[bool]string{true: "root", false: "6net"}[iface], map[string]string{
				unfinished:        "it has another name as well",
				"accounts/person": "it is owned by uid 65534",
				"accounts/theirs": "it is a directory owned by uid 65534, and nothing in it was given either",
				"accounts/link":   "it is a symbolic link",
				"accounts/device": "it is a device",
			})
			if got := sortedLines(out.String()); !slices.Equal(got, said) {
				t.Errorf("it said:\n%s\nwant:\n%s", strings.Join(got, "\n"), strings.Join(said, "\n"))
			}
			if got := owner(t, top); got != outside {
				t.Errorf("where a link leads is %v's, and was %v's", got, outside)
			}
			again, err := os.Open(in("accounts/held.lock"))
			must(t, err)
			defer again.Close()
			if err := unix.Flock(int(again.Fd()), unix.LOCK_EX|unix.LOCK_NB); !errors.Is(err, unix.EWOULDBLOCK) {
				t.Errorf("the lock on the file that was given = %v, want it held still", err)
			}
			if info, err := os.Stat(opts.StateDir); err != nil || info.Mode().Perm() != 0o711&^umask() {
				t.Errorf("the state directory: %v, %v, want its mode left", info, err)
			}
		})
	}
}

// Another program's names are left in fact as they are, whoever's they are, a
// socket and a device too, and one nobody can look into.
func TestRootGivesNothingOfAnotherPrograms(t *testing.T) {
	for _, iface := range []bool{true, false} {
		for whom, uid := range map[string]int{"root's": 0, "the service user's": serviceUID, "a third account's": person} {
			t.Run(fmt.Sprintf("interface %t, %s", iface, whom), func(t *testing.T) {
				opts, _ := reallyOnLinux(t, iface)
				in := func(name string) string { return filepath.Join(opts.StateDir, name) }
				ours := strings.Split(everything(t, opts.StateDir), "\n")
				others(t, opts, uint32(uid))
				socket, err := net.Listen("unix", in("their-socket"))
				must(t, err)
				defer socket.Close()
				must(t, unix.Mknod(in("their-device"), unix.S_IFCHR|0o600, int(unix.Mkdev(1, 3))))
				was := map[string]string{}
				look := func(path string) string {
					var st unix.Stat_t
					must(t, unix.Lstat(path, &st))
					return fmt.Sprintf("%d:%d, mode %o, written %v, changed %v, inode %d", st.Uid, st.Gid, st.Mode, st.Mtim, st.Ctim, st.Ino)
				}
				for _, path := range strings.Split(everything(t, opts.StateDir), "\n") {
					if slices.Contains(ours, path) {
						continue
					}
					must(t, os.Lchown(path, uid, uid))
					was[path] = look(path)
				}
				if len(was) != 17 {
					t.Fatalf("%d names of another program's: the test set up something else", len(was))
				}
				out := &strings.Builder{}
				opts.Out = out
				must(t, handsOver(t.Context(), opts, &fakeRunner{}))
				for path, was := range was {
					if got := look(path); got != was {
						t.Errorf("%s is %s\nand was %s", path, got, was)
					}
					if strings.Contains(out.String(), path) {
						t.Errorf("it spoke of %s:\n%s", path, out)
					}
				}
			})
		}
	}
}

// A caller's names are given in fact, and nothing else of its is.
func TestRootGivesTheNamesOfACaller(t *testing.T) {
	for _, iface := range []bool{true, false} {
		t.Run(fmt.Sprintf("interface %t", iface), func(t *testing.T) {
			opts, top := onLinux(t, iface)
			opts.look = &rootsLook{top: opts.look.top, owner: func(_ string, uid uint32) uint32 { return uid }}
			opts.handing = nil
			names := append(aCallers(t, opts, top), OwnName{Name: "device"})
			in := func(name string) string { return filepath.Join(opts.StateDir, name) }
			must(t, unix.Mknod(in("device"), unix.S_IFCHR|0o600, int(unix.Mkdev(1, 3))))
			from, to := [2]uint32{serviceUID, serviceGID}, [2]uint32{0, 0}
			if !iface {
				from, to = to, from
			}
			for _, path := range strings.Split(everything(t, opts.StateDir), "\n") {
				must(t, os.Lchown(path, int(from[0]), int(from[1])))
			}
			must(t, os.Lchown(opts.StateDir, int(to[0]), int(to[1])))
			must(t, os.Lchown(in("jobs/person"), person, person))
			must(t, os.Lchown(in("jobs/theirs"), person, person))
			outside := owner(t, top)

			left, err := GiveNames(t.Context(), opts, names)
			must(t, err)
			slices.SortFunc(left, byPath)
			want := append([]Left{{Path: "device", Why: LeftDevice, UID: from[0]}}, callersLeft(from[0])...)
			if !slices.Equal(left, want) {
				t.Errorf("left %+v\nwant %+v", left, want)
			}
			for _, name := range append(callersGiven, ".") {
				if got := owner(t, in(name)); got != to {
					t.Errorf("%s is %v's, want %v", name, got, to)
				}
			}
			for _, name := range []string{"closed/inside", "unlisted", "unlisted/file", "jobs/theirs/file", "jobs/link", "jobs/second", "runner.json", "device", "status.json", "tailscale"} {
				if got := owner(t, in(name)); got != from {
					t.Errorf("%s is %v's, want it left %v's", name, got, from)
				}
			}
			if got := owner(t, top); got != outside {
				t.Errorf("where a link leads is %v's, and was %v's", got, outside)
			}
		})
	}
}

// What is given is what was opened. With another directory put in the place of
// the one that was looked at, by whoever can, the other one is not given.
func TestRootGivesNothingThatTookTheDirectorysPlace(t *testing.T) {
	for _, iface := range []bool{true, false} {
		opts, top := reallyOnLinux(t, iface)
		other := filepath.Join(top, "other")
		must(t, os.MkdirAll(filepath.Join(other, "deep"), 0o755))
		must(t, os.WriteFile(filepath.Join(other, "deep", "file"), nil, 0o600))
		opts.handing = func(context.Context, Runner, string, string) error {
			must(t, os.Rename(opts.StateDir, filepath.Join(top, "was")))
			must(t, os.Rename(other, opts.StateDir))
			return nil
		}
		if err := handsOver(t.Context(), opts, &fakeRunner{}); err != nil {
			t.Fatalf("handsOver = %v", err)
		}
		for _, name := range []string{".", "deep", "deep/file"} {
			if got := owner(t, filepath.Join(opts.StateDir, name)); got != [2]uint32{0, 0} {
				t.Errorf("interface %t: %s of the other directory is %v's, want root's", iface, name, got)
			}
		}
	}
}

// Directories that are missing are made and given: the state directory
// traversable and not listable, as the store keeps it.
func TestRootMakesTheDirectoriesThatAreMissing(t *testing.T) {
	for _, iface := range []bool{true, false} {
		opts, top := reallyOnLinux(t, iface)
		must(t, os.RemoveAll(filepath.Join(top, "lib")))
		must(t, os.RemoveAll(filepath.Join(top, "logs")))
		if err := PrepareDirectories(t.Context(), opts, &fakeRunner{}); err != nil {
			t.Fatalf("PrepareDirectories = %v", err)
		}
		want := [2]uint32{serviceUID, serviceGID}
		if iface {
			want = [2]uint32{0, 0}
		}
		logs := 0o755 &^ umask()
		if !iface {
			logs = 0o755
		}
		for path, mode := range map[string]os.FileMode{opts.StateDir: 0o711 &^ umask(), opts.LogDir: logs} {
			info, err := os.Lstat(path)
			must(t, err)
			if got := owner(t, path); got != want || info.Mode().Perm() != mode {
				t.Errorf("interface %t: %s is %v's with mode %v, want %v and %o", iface, path, got, info.Mode(), want, mode)
			}
			if got := owner(t, filepath.Dir(path)); got != [2]uint32{0, 0} {
				t.Errorf("interface %t: %s is %v's, want root's", iface, filepath.Dir(path), got)
			}
		}
	}
}

// A file of a third account's is refused in fact, with nothing given.
func TestRootRefusesAThirdAccountsStateFile(t *testing.T) {
	for _, iface := range []bool{true, false} {
		opts, _ := reallyOnLinux(t, iface)
		file := filepath.Join(opts.StateDir, state.TSNetDir, "tailscaled.state")
		must(t, os.Lchown(file, person, person))
		was := owner(t, opts.StateDir)
		if err := PrepareDirectories(t.Context(), opts, &fakeRunner{}); !errors.Is(err, ErrUntrustedDirectory) {
			t.Errorf("interface %t: PrepareDirectories = %v, want ErrUntrustedDirectory", iface, err)
		}
		if got := owner(t, opts.StateDir); got != was {
			t.Errorf("interface %t: the state directory is %v's, and was %v's", iface, got, was)
		}
	}
}

// A link for the engine's directory is refused in fact for root's daemon, and
// nothing is given. The service user's daemon may have one.
func TestRootRefusesALinkForTheEnginesDirectory(t *testing.T) {
	for _, iface := range []bool{true, false} {
		for _, uid := range []int{0, serviceUID} {
			opts, top := reallyOnLinux(t, iface)
			must(t, os.Lchown(opts.StateDir, 0, 0))
			engine := filepath.Join(opts.StateDir, state.TSNetDir)
			must(t, os.Rename(engine, filepath.Join(top, "engine")))
			must(t, os.Symlink(filepath.Join(top, "engine"), engine))
			must(t, os.Lchown(engine, uid, uid))
			status := filepath.Join(opts.StateDir, "status.json")
			was := owner(t, status)
			err := handsOver(t.Context(), opts, &fakeRunner{})
			if !iface {
				if err != nil {
					t.Errorf("uid %d's link, for the service user: %v", uid, err)
				}
				continue
			}
			if !errors.Is(err, ErrUntrustedDirectory) {
				t.Errorf("uid %d's link: %v, want ErrUntrustedDirectory", uid, err)
			} else {
				says(t, err, engine+": it is a symbolic link", "Put the directory itself there")
			}
			if got := owner(t, status); got != was {
				t.Errorf("uid %d's link: a state file is %v's, and was %v's", uid, got, was)
			}
		}
	}
}

// Root's install takes the service user's directory in fact, and gives it back
// in fact where it is refused, with the lock file it made.
func TestRootGivesItselfTheServiceUsersDirectoryAtAnInstall(t *testing.T) {
	for _, refused := range []bool{false, true} {
		t.Run(fmt.Sprintf("refused %t", refused), func(t *testing.T) {
			if os.Geteuid() != 0 {
				t.Fatal("this test takes root")
			}
			m := changes(t)
			m.opts.look = &rootsLook{top: m.opts.look.top, owner: func(_ string, uid uint32) uint32 { return uid }}
			inside := strings.Split(everything(t, m.opts.StateDir), "\n")
			for _, path := range append(inside, m.opts.StateDir) {
				must(t, os.Lchown(path, serviceUID, serviceGID))
			}
			if refused {
				m.opts.handing = func(context.Context, Runner, string, string) error {
					return os.Link(filepath.Join(m.opts.StateDir, "node.json"), filepath.Join(filepath.Dir(m.opts.StateDir), "second"))
				}
			}
			want := [2]uint32{0, 0}
			err := Install(t.Context(), m.opts, m.runner)
			if refused {
				want = [2]uint32{serviceUID, serviceGID}
				if !errors.Is(err, ErrUntrustedDirectory) {
					t.Fatalf("Install = %v, want ErrUntrustedDirectory", err)
				}
				m.asItWas(t)
			} else if err != nil {
				t.Fatalf("Install: %v", err)
			} else {
				m.finished(t)
			}
			for _, path := range append(inside, m.opts.StateDir, filepath.Join(m.opts.StateDir, lockFile)) {
				if got := owner(t, path); got != want {
					t.Errorf("%s is %v's, want %v", path, got, want)
				}
			}
			if last := map[bool]string{true: m.c.resume, false: m.c.start}[refused]; ranLast(m.runner) != last {
				t.Errorf("the last command was %q, want %q", ranLast(m.runner), last)
			}
		})
	}
}
