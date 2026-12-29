package supervise

import (
	"os"
	"path/filepath"
	"strconv"
	"testing"
)

// What the system says of a process is read from two files it keeps for
// each: the parent from stat, after a name that is the process's own to
// choose, and the control group from cgroup, on a machine with one
// hierarchy or with several.
func TestAProcesssParentAndGroupAreReadFromWhatTheSystemKeeps(t *testing.T) {
	proc := t.TempDir()
	put := func(pid int, stat, cgroup string) {
		t.Helper()
		of := filepath.Join(proc, strconv.Itoa(pid))
		if err := os.Mkdir(of, 0o755); err != nil {
			t.Fatal(err)
		}
		for name, text := range map[string]string{"stat": stat, "cgroup": cgroup} {
			if text == "" {
				continue
			}
			if err := os.WriteFile(filepath.Join(of, name), []byte(text), 0o644); err != nil {
				t.Fatal(err)
			}
		}
	}
	const rest = " 4242 4242 0 -1 4194560 100 0 0 0 1 1 0 0 20 0 1 0 100 1000 100\n"
	put(1, "4242 (6net) S 1"+rest, "0::/system.slice/6net-connector.service\n")
	put(2, "5000 (a) b) S 9 (c) R 4242"+rest, "0::/system.slice/6net-connector.service/payload\n")
	put(3, "6000 (sh) S 1"+rest, "12:pids:/system.slice/other.service\n1:name=systemd:/system.slice/6net-connector.service\n")
	put(4, "6001 (sh) S 1"+rest, "12:pids:/user.slice\n1:name=systemd:/system.slice/6net-connector.service\n0::/elsewhere\n")
	put(5, "7000 (sh) S 0"+rest, "0::/\n")
	put(10, "", "0::/\n")
	put(11, "11 (sh) S 1"+rest, "")
	put(12, "11 sh S 1"+rest, "0::/\n")
	put(13, "11 (sh) S"+"\n", "0::/\n")
	put(14, "11 (sh) S x"+rest, "0::/\n")
	put(15, "11 (sh) S -4"+rest, "0::/\n")
	put(16, "11 (sh) S 1"+rest, "12:pids:/system.slice/other.service\n")
	put(17, "11 (sh) S 1"+rest, "nonsense\n")

	for pid, want := range map[int]struct {
		parent int
		group  string
	}{
		1: {1, "/system.slice/6net-connector.service"},
		2: {4242, "/system.slice/6net-connector.service/payload"},
		3: {1, "/system.slice/6net-connector.service"},
		4: {1, "/system.slice/6net-connector.service"},
		5: {0, "/"},
	} {
		parent, group, err := kinOf(proc, pid)
		if err != nil || parent != want.parent || group != want.group {
			t.Errorf("process %d: parent %d, group %q, %v, want %d and %q", pid, parent, group, err, want.parent, want.group)
		}
	}
	for _, pid := range []int{9, 10, 11, 12, 13, 14, 15, 16, 17} {
		if parent, group, err := kinOf(proc, pid); err == nil {
			t.Errorf("process %d: parent %d, group %q, and it cannot be read", pid, parent, group)
		}
	}
}

// The unit's control group is found in the group its main process is in: up
// to the unit's own name, which a service that delegates has groups inside.
func TestTheUnitsGroupIsTheMainProcesssUpToTheUnitsName(t *testing.T) {
	const unit = "6net-connector.service"
	for group, want := range map[string]string{
		"/system.slice/6net-connector.service":                   "/system.slice/6net-connector.service",
		"/system.slice/6net-connector.service/supervisor":        "/system.slice/6net-connector.service",
		"/system.slice/6net-connector.service/a/b":               "/system.slice/6net-connector.service",
		"/machine.slice/box/system.slice/6net-connector.service": "/machine.slice/box/system.slice/6net-connector.service",
		"/system.slice/6net-connector.service.d":                 "",
		"/system.slice/another-6net-connector.service":           "",
		"/system.slice/6net-connector.service-old/payload":       "",
		"/user.slice/user-0.slice/session-3.scope":               "",
		"/": "",
		"":  "",
	} {
		if got := unitGroup(group, unit); got != want {
			t.Errorf("unitGroup(%q) = %q, want %q", group, got, want)
		}
	}
}

// Whose a process is, is three answers and not two: a process that could
// not be read may be the service's, and nothing is refused on it.
func TestAProcessIsTheServicesByItsNumberItsParentsOrItsGroup(t *testing.T) {
	const unit = "6net-connector.service"
	system := processes{
		4242: {1, serviceGroup},
		5000: {4242, loginGroup},
		5001: {5000, loginGroup},
		6000: {1, serviceGroup},
		6001: {1, serviceGroup + "/payload"},
		999:  {1, loginGroup},
		1000: {999, loginGroup},
		1001: {77, loginGroup},
		1002: {1, serviceGroup + ".d"},
		1:    {0, "/init.scope"},
	}
	for pid, want := range map[int]belonging{
		4242: theServices, 5000: theServices, 5001: theServices, 6000: theServices, 6001: theServices,
		999: notTheServices, 1000: notTheServices, 1002: notTheServices, 1: notTheServices,
		1001: mayBeTheServices, 31337: mayBeTheServices,
	} {
		if got := (Options{Kin: system.kin}).belongs(unit, 4242, pid); got != want {
			t.Errorf("process %d: %d, want %d", pid, got, want)
		}
	}
	// With the main process's own group unreadable, only a number or a
	// parent says yes, and nothing says no.
	blind := processes{5000: {4242, loginGroup}, 999: {1, loginGroup}}
	for pid, want := range map[int]belonging{4242: theServices, 5000: theServices, 999: mayBeTheServices} {
		if got := (Options{Kin: blind.kin}).belongs(unit, 4242, pid); got != want {
			t.Errorf("with the main process unreadable, process %d: %d, want %d", pid, got, want)
		}
	}
}
