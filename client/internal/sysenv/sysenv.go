// Package sysenv is the environment this program gives a command of the
// system's that it runs as root: where such a command is found, and what it
// is told. It is this program's own, and nothing of the environment the
// program was started in, which root may not have chosen.
package sysenv

import (
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
)

// Dirs are the directories a supervisor's or the system's own command is
// run from, in the order they are looked in. Each is one only root can put a
// program in. On macOS they are four, which have all of the system's own.
//
// Elsewhere there is a fifth, where NixOS has them, which has no /usr/bin to
// speak of:
// /run/current-system is a link the system's activation makes, as root, in
// /run, which is root's and which nobody else can write in, and it leads
// into /nix/store, which is mounted read-only and written only by the Nix
// daemon. On any other Linux there is no such path, and only root could
// make one.
var Dirs = dirs(runtime.GOOS)

func dirs(goos string) []string {
	all := []string{"/usr/bin", "/bin", "/usr/sbin", "/sbin"}
	if goos != "darwin" {
		all = append(all, "/run/current-system/sw/bin")
	}
	return all
}

// Env is the environment every such command is run with: a PATH of Dirs and
// a fixed locale, and nothing else. systemctl and busctl take the bus they
// talk to from DBUS_SYSTEM_BUS_ADDRESS and a good deal else from SYSTEMD_*
// variables, so an environment somebody else arranged could have them ask
// another manager than the machine's, as surely as a PATH could have another
// program answer. The locale is fixed too: what they print is compared with
// what was recorded from them in that one.
func Env() []string {
	return []string{"PATH=" + strings.Join(Dirs, ":"), "LC_ALL=C"}
}

// FixPath makes Dirs this process's PATH, and leaves the rest of its environment
// as it is.
//
// It is for a program that has root run the system's commands by name for as
// long as it lives, and whose environment is its own to settle: one that embeds
// a node in interface mode. The engine finds the commands it runs (resolvconf,
// systemctl, iptables and others) through the process's PATH. The daemon of
// `6net` settles the rest as well (tsnode.SettleEnvironment). Like Fix, it is not
// put back.
func FixPath() {
	os.Setenv("PATH", strings.Join(Dirs, ":"))
}

// Elsewhere are the entries of this process's PATH that are none of Dirs, as
// PATH has them: where a command it runs by name may come from besides. An empty
// entry, which is the directory the process is in, is one. After FixPath and Fix
// there are none.
func Elsewhere() []string {
	return slices.DeleteFunc(filepath.SplitList(os.Getenv("PATH")), func(dir string) bool {
		return slices.Contains(Dirs, dir)
	})
}

// Fix makes Env this process's own environment, and leaves it so.
//
// It is for a program whose whole job, from here on, is one that finds the
// system's commands through the process's PATH and gives it no way to hand
// them an environment (the resolver cleanup, which is code this program
// does not own). It is not put back afterwards: an environment is the whole
// process's, and one that is changed and changed back is two moments at
// which anything else the process is doing may read either. So a program
// that has more to do in the environment it was started in does not call
// this. It runs the job as a command of its own, with Env.
//
// PATH is written first, so that it is the caller's and then this one, and
// at no moment in between a third thing. Whatever is left that cannot be
// taken out by its name (an entry with no name, or with no "=", which a
// program can be started with and which would be handed on to every command
// run from here) is taken out with everything else, and Env written again:
// for that moment there is no PATH at all, which finds no program, the
// caller's least of all.
func Fix() {
	fixed := map[string]bool{}
	for _, entry := range Env() {
		name, value, _ := strings.Cut(entry, "=")
		os.Setenv(name, value)
		fixed[name] = true
	}
	for _, entry := range os.Environ() {
		if name, _, ok := strings.Cut(entry, "="); ok && name != "" && !fixed[name] {
			os.Unsetenv(name)
		}
	}
	if len(os.Environ()) != len(fixed) {
		os.Clearenv()
		for _, entry := range Env() {
			name, value, _ := strings.Cut(entry, "=")
			os.Setenv(name, value)
		}
	}
}
