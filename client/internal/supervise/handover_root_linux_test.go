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
	must(t, unix.Mkfifo(in("pipe"), 0o600))
	socket, err := net.Listen("unix", in("socket"))
	must(t, err)
	t.Cleanup(func() { socket.Close() })
	must(t, unix.Mknod(in("device"), unix.S_IFCHR|0o600, int(unix.Mkdev(1, 3))))
	// Another program's, which nobody but its owner can look into.
	must(t, os.MkdirAll(in("jobs/42"), 0o700))
	must(t, os.Chmod(in("jobs"), 0o700))
	must(t, os.WriteFile(in("jobs/42/spec.json"), nil, 0o600))
	if iface {
		for _, path := range append(strings.Split(everything(t, opts.StateDir), "\n"), opts.StateDir) {
			must(t, os.Lchown(path, serviceUID, serviceGID))
		}
	}
	must(t, os.Lchown(in("jobs/person"), person, person))
	must(t, os.Lchown(in("theirs"), person, person))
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
			held, err := os.OpenFile(in("held.lock"), os.O_CREATE|os.O_RDWR, 0o600)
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
				".": to, "status.json": to, "tailscale": to, "tailscale/profile-data/1/some": to, "jobs": to, "jobs/deep/file": to,
				"jobs/42": to, "jobs/42/spec.json": to, "device": from,
				"pipe": to, "socket": to, "held.lock": to,
				"jobs/person": {person, person}, "theirs": {person, person}, "theirs/deep/file": from, "jobs/link": from, "second": from,
			} {
				if got := owner(t, in(name)); got != want {
					t.Errorf("%s is %v's, want %v", name, got, want)
				}
			}
			said := leftLines(opts, map[bool]string{true: "root", false: "6net"}[iface], map[string]string{
				"second":      "it has another name as well",
				"jobs/person": "it is owned by uid 65534",
				"theirs":      "it is a directory owned by uid 65534, and nothing in it was given either",
				"jobs/link":   "it is a symbolic link",
				"device":      "it is a device",
			})
			if got := sortedLines(out.String()); !slices.Equal(got, said) {
				t.Errorf("it said:\n%s\nwant:\n%s", strings.Join(got, "\n"), strings.Join(said, "\n"))
			}
			if got := owner(t, top); got != outside {
				t.Errorf("where a link leads is %v's, and was %v's", got, outside)
			}
			again, err := os.Open(in("held.lock"))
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
