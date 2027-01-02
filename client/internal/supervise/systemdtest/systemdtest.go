// Package systemdtest stands in for a systemd that has loaded a unit, where
// there is none that has: a test on a laptop, and the stack harness, whose
// units are files under a directory of their own.
//
// It answers `systemctl show` the way systemd 252 does, in its order and its
// spelling, which a test of this package holds to answers recorded from one
// (../testdata/systemd252). It reads units with a reader of its own, written
// from what systemd does and not from what the client writes, so that a
// client reading its unit one way and this another is a failed test.
package systemdtest

import (
	"cmp"
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"sort"
	"strconv"
	"strings"
)

// AsWritten answers for the unit files under root's /etc/systemd/system as a
// systemd that has just loaded them and started nothing: each unit runs the
// ExecStart commands of its [Service] section, has a /tmp of its own when
// that section's last PrivateTmp says so, and lists the *.conf files of its
// own `<unit>.d` there as its drop-ins, without applying them. A unit with
// no file there is not found.
//
// The value is what supervise.Options.Show takes. Making it marks root as a
// machine systemd started, which is the directory /run/systemd/system: the
// client asks nothing of a machine without it.
func AsWritten(root string) func(unit string, properties []string) (string, error) {
	_ = os.MkdirAll(filepath.Join(root, "run/systemd/system"), 0o755)
	return func(unit string, properties []string) (string, error) {
		fragment := filepath.Join(root, "etc/systemd/system", unit)
		text, err := os.ReadFile(fragment)
		if errors.Is(err, fs.ErrNotExist) {
			return Answer{Unit: unit, LoadState: "not-found"}.Show(properties), nil
		}
		if err != nil {
			return "", err
		}
		answer := Answer{Unit: unit, LoadState: "loaded", FragmentPath: fragment}
		section := ""
		for _, line := range strings.Split(string(text), "\n") {
			line = strings.TrimSpace(line)
			if strings.HasPrefix(line, "[") {
				section = line
				continue
			}
			if section != "[Service]" {
				continue
			}
			if value, ok := strings.CutPrefix(line, "ExecStart="); ok {
				answer.Commands = append(answer.Commands, words(value))
			}
			if value, ok := strings.CutPrefix(line, "User="); ok {
				answer.User = value
			}
			if value, ok := strings.CutPrefix(line, "PrivateTmp="); ok {
				switch strings.ToLower(value) {
				case "1", "yes", "y", "true", "t", "on":
					answer.PrivateTmp = true
				case "0", "no", "n", "false", "f", "off":
					answer.PrivateTmp = false
				}
			}
		}
		if len(answer.Commands) != 1 {
			// A service of Type=simple has one command.
			answer.LoadState = "bad-setting"
		}
		dropIns, _ := filepath.Glob(filepath.Join(fragment+".d", "*.conf"))
		sort.Strings(dropIns)
		answer.DropInPaths = dropIns
		return answer.Show(properties), nil
	}
}

// words splits a command line as systemd does one that is written with its
// double quotes and nothing more exotic: on spaces outside quotes, with `\\`
// and `\"` inside them, and `%%` for a percent sign. A `$$` stays as it is,
// which is how systemd keeps one until it starts the command.
func words(line string) []string {
	var out []string
	var word strings.Builder
	quoted, any := false, false
	for i := 0; i < len(line); i++ {
		c := line[i]
		switch {
		case quoted && c == '\\' && i+1 < len(line):
			i++
			word.WriteByte(line[i])
		case c == '"':
			quoted, any = !quoted, true
		case !quoted && (c == ' ' || c == '\t'):
			if any {
				out = append(out, word.String())
				word.Reset()
				any = false
			}
		case c == '%' && i+1 < len(line) && line[i+1] == '%':
			i++
			word.WriteByte('%')
			any = true
		default:
			word.WriteByte(c)
			any = true
		}
	}
	if any {
		out = append(out, word.String())
	}
	return out
}

// Answer is what systemd knows of a unit, as far as `systemctl show` is
// asked about it here.
type Answer struct {
	Unit, LoadState, FragmentPath string
	// Commands are the ExecStart commands, each as its words, the program
	// first.
	Commands    [][]string
	DropInPaths []string
	// PrivateTmp is whether the service is given a /tmp of its own.
	PrivateTmp bool
	// User is the account the unit names, and "" for none.
	User string
	// ActiveState is the state the service is in, "inactive" when empty, and
	// MainPID its daemon's process, 0 for none.
	ActiveState string
	MainPID     int
}

// Show is what `systemctl show <unit> -p <properties>` prints of it on
// systemd 252: the properties asked for and no others, in systemd's order.
func (a Answer) Show(properties []string) string {
	var b strings.Builder
	put := func(name, value string) {
		if slices.Contains(properties, name) {
			b.WriteString(name + "=" + value + "\n")
		}
	}
	put("MainPID", strconv.Itoa(a.MainPID))
	for _, argv := range a.Commands {
		put("ExecStart", "{ path="+argv[0]+" ; argv[]="+strings.Join(argv, " ")+" ; ignore_errors=no ; start_time=[n/a] ; stop_time=[n/a] ; pid=0 ; code=(null) ; status=0/0 }")
	}
	for _, name := range []string{"RootDirectory", "RootImage", "ExtensionDirectories", "ExtensionImages", "MountImages", "LogNamespace"} {
		put(name, "")
	}
	put("User", a.User)
	put("DynamicUser", "no")
	put("PAMName", "")
	put("InaccessiblePaths", "")
	put("PrivateTmp", map[bool]string{true: "yes", false: "no"}[a.PrivateTmp])
	put("PrivateDevices", "no")
	put("ProtectKernelModules", "no")
	put("ProtectHome", "no")
	for _, name := range []string{"BindPaths", "BindReadOnlyPaths", "TemporaryFileSystem"} {
		put(name, "")
	}
	put("Names", a.Unit)
	put("LoadState", a.LoadState)
	put("ActiveState", cmp.Or(a.ActiveState, "inactive"))
	put("FragmentPath", a.FragmentPath)
	put("DropInPaths", strings.Join(a.DropInPaths, " "))
	put("NeedDaemonReload", "no")
	return b.String()
}
